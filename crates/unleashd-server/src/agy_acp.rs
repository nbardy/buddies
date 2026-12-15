//! The Antigravity turn driver: `unleashd-server agy-acp <launch>` runs ONE Gemini turn through
//! `agy acp` (the Agent Client Protocol over stdio) and prints it as JSONL on stdout, the stream
//! `turns::Fold` reads for `Harness::Agy`. Port of `vendor/agent-cli-tool/src/agy-acp-driver.cjs`
//! (the Node server's route, removed in the cutover 1f40427), compiled into this binary so a turn
//! needs neither Node nor the submodule at run time.
//!
//! Why ACP and not `agy --print`: print mode takes MCP servers only from the owner's global
//! `~/.gemini/config/mcp_config.json` (its `--settings` rejects `mcpServers`), and a turn's grant
//! must never be written there. ACP's `session/new` takes per-session servers and agy (>= 1.5)
//! does not persist their headers.
//!
//! The driver is a child process, not a task inside the backend: the execution journal names it,
//! so a turn survives a backend exit exactly as every other harness does (turn adoption).
//!
//! Stdout rows: `{"event":"init","conversation_id"}`, `{"event":"acp_update","update"}` and one
//! final `{"event":"result","result":{"status":"SUCCESS"|"ERROR",…}}`.

use crate::turns::MCP_AUTH_ENV;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{Receiver, channel};

/// The first argument that selects the driver instead of the server.
pub const SUBCOMMAND: &str = "agy-acp";

/// One turn's launch, the driver's only argument (JSON). The MCP bearer is never in it: it rides
/// `MCP_AUTH_ENV`, which the driver reads and then withholds from agy's environment.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Launch {
    /// The resolved `agy` program.
    pub binary: String,
    pub model: Option<String>,
    pub effort: Option<String>,
    /// The agy conversation to continue; `None` starts a new one.
    pub resume: Option<String>,
    pub mcp: Option<LaunchMcp>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LaunchMcp {
    pub name: String,
    pub url: String,
}

/// Run the driver; the process exit code.
pub fn main(launch: &str) -> i32 {
    let launch: Launch = match serde_json::from_str(launch) {
        Ok(launch) => launch,
        Err(error) => {
            eprintln!("agy-acp: bad launch: {error}");
            return 2;
        }
    };
    let mut prompt = String::new();
    if let Err(error) = std::io::stdin().read_to_string(&mut prompt) {
        eprintln!("agy-acp: prompt unreadable: {error}");
        return 2;
    }
    let authorization = std::env::var(MCP_AUTH_ENV).ok();
    let mut child = match Command::new(&launch.binary)
        .args(["acp", "--dangerously-skip-permissions"])
        // The bearer reaches agy only inside `session/new`, never its env (and so its shell).
        .env_remove(MCP_AUTH_ENV)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            let message = match error.kind() {
                std::io::ErrorKind::NotFound => {
                    "Couldn't start gemini: the `agy` command was not found on this server's PATH. Open Setup to install it, then send your message again.".to_string()
                }
                _ => format!("Couldn't start gemini: agy failed to start: {error}"),
            };
            emit(&json!({ "event": "result", "result": { "status": "ERROR", "error": message } }));
            return 1;
        }
    };
    let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        return 1;
    };
    let (tx, lines) = channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            let Ok(line) = line else { break };
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let mut acp =
        Acp { stdin: Some(stdin), lines, next_id: 0, session: None, prompting: false, server: launch.mcp.as_ref().map(|m| m.name.clone()) };
    let ran = acp.turn(&launch, authorization, &prompt);
    let code = match &ran {
        Ok(()) => {
            emit(&json!({ "event": "result", "result": { "status": "SUCCESS" } }));
            0
        }
        Err(message) => {
            emit(&json!({ "event": "result", "result": { "status": "ERROR", "error": message } }));
            1
        }
    };
    finish(&mut child, acp.stdin.take(), ran.is_err());
    code
}

/// Close agy's stdin so it exits; a failed turn may have left it mid-request, so it is killed.
fn finish(child: &mut Child, stdin: Option<ChildStdin>, failed: bool) {
    drop(stdin);
    if failed {
        let _ = child.kill();
    }
    let _ = child.wait();
}

fn emit(row: &Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{row}");
    let _ = out.flush();
}

/// The session's MCP servers as ACP `session/new` takes them.
pub fn mcp_servers(mcp: Option<&LaunchMcp>, authorization: Option<&str>) -> Value {
    Value::Array(
        mcp.into_iter()
            .map(|m| {
                let headers: Vec<Value> =
                    authorization.map(|value| json!({ "name": "Authorization", "value": value })).into_iter().collect();
                json!({ "type": "http", "name": m.name, "url": m.url, "headers": headers })
            })
            .collect(),
    )
}

/// ACP joins server and tool with ONE underscore (`mcp_unleashd_buddy_post`), which is ambiguous;
/// the configured server name splits it into the `mcp__server__tool` every other harness reports.
pub fn canonical_tool(name: &str, server: Option<&str>) -> Option<String> {
    let tool = name.strip_prefix("mcp_")?.strip_prefix(server?)?.strip_prefix('_')?;
    Some(format!("mcp__{}__{tool}", server?))
}

struct Acp {
    stdin: Option<ChildStdin>,
    lines: Receiver<String>,
    next_id: u64,
    session: Option<String>,
    prompting: bool,
    server: Option<String>,
}

impl Acp {
    fn turn(&mut self, launch: &Launch, authorization: Option<String>, prompt: &str) -> Result<(), String> {
        self.request("initialize", json!({ "protocolVersion": 1, "clientCapabilities": {} }))?;
        let cwd = std::env::current_dir().map_err(|e| format!("no working directory: {e}"))?;
        let params = json!({ "cwd": cwd, "mcpServers": mcp_servers(launch.mcp.as_ref(), authorization.as_deref()) });
        let session = match &launch.resume {
            Some(id) => {
                let mut params = params;
                params["sessionId"] = json!(id);
                self.request("session/resume", params)?;
                id.clone()
            }
            None => {
                let created = self.request("session/new", params)?;
                created["sessionId"].as_str().filter(|id| !id.is_empty()).ok_or("agy acp returned no session ID")?.to_string()
            }
        };
        self.session = Some(session.clone());
        // agy's model ids carry the effort (`gemini-4-neon-high`); effort alone is a config option.
        match (&launch.model, &launch.effort) {
            (Some(model), effort) => {
                let model_id = effort.as_ref().map_or_else(|| model.clone(), |effort| format!("{model}-{effort}"));
                self.request("session/set_model", json!({ "sessionId": session, "modelId": model_id }))?;
            }
            (None, Some(effort)) => {
                self.request("session/set_config_option", json!({ "sessionId": session, "configId": "thought_level", "value": effort }))?;
            }
            (None, None) => {}
        }
        emit(&json!({ "event": "init", "conversation_id": session }));
        self.prompting = true;
        let result = self.request("session/prompt", json!({ "sessionId": session, "prompt": [{ "type": "text", "text": prompt }] }))?;
        match result["stopReason"].as_str() {
            Some("end_turn") => Ok(()),
            other => Err(format!("agy acp stopped: {}", other.unwrap_or("without a stop reason"))),
        }
    }

    fn send(&mut self, message: &Value) -> Result<(), String> {
        let stdin = self.stdin.as_mut().ok_or("agy acp input is closed")?;
        writeln!(stdin, "{message}").and_then(|()| stdin.flush()).map_err(|e| format!("agy acp input failed: {e}"))
    }

    /// Send one request and wait for its answer, handling what arrives meanwhile.
    fn request(&mut self, method: &str, params: Value) -> Result<Value, String> {
        self.next_id += 1;
        let id = self.next_id;
        self.send(&json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }))?;
        loop {
            let line = self.lines.recv().map_err(|_| format!("agy acp exited during {method}"))?;
            if line.trim().is_empty() {
                continue;
            }
            let message: Value = serde_json::from_str(&line).map_err(|_| "agy acp emitted invalid JSON".to_string())?;
            match (message.get("id"), message["method"].as_str()) {
                (None, Some("session/update")) => self.update(&message["params"]),
                (None, _) => {}
                // A request from agy. Headless permission prompts are cancelled (the CLI's own
                // bypass flag approves tools); other client-side operations are declined.
                (Some(request_id), Some(asked)) => {
                    let reply = match asked {
                        "session/request_permission" => {
                            json!({ "jsonrpc": "2.0", "id": request_id, "result": { "outcome": { "outcome": "cancelled" } } })
                        }
                        _ => {
                            json!({ "jsonrpc": "2.0", "id": request_id, "error": { "code": -32601, "message": format!("Unsupported ACP client method: {asked}") } })
                        }
                    };
                    self.send(&reply)?;
                }
                (Some(answer), None) if answer.as_u64() == Some(id) => {
                    if let Some(error) = message.get("error") {
                        return Err(error["message"].as_str().unwrap_or("agy acp request failed").to_string());
                    }
                    return Ok(message.get("result").cloned().unwrap_or_else(|| json!({})));
                }
                (Some(_), None) => {}
            }
        }
    }

    fn update(&self, params: &Value) {
        if !self.prompting || params["sessionId"].as_str() != self.session.as_deref() {
            return;
        }
        let mut update = params["update"].clone();
        if !update.is_object() {
            return;
        }
        if update["sessionUpdate"] == "tool_call"
            && let Some(name) = update["name"].as_str().and_then(|n| canonical_tool(n, self.server.as_deref()))
        {
            update["name"] = json!(name);
        }
        emit(&json!({ "event": "acp_update", "update": update }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn acp_tool_names_split_on_the_configured_server() {
        let server = Some("unleashd_buddy");
        assert_eq!(canonical_tool("mcp_unleashd_buddy_doc_write", server).as_deref(), Some("mcp__unleashd_buddy__doc_write"));
        assert_eq!(canonical_tool("mcp_other_tool", server), None);
        assert_eq!(canonical_tool("run_command", server), None);
        assert_eq!(canonical_tool("mcp_unleashd_buddy_post", None), None);
    }

    #[test]
    fn the_session_server_carries_the_bearer_as_a_header() {
        let mcp = LaunchMcp { name: "unleashd_buddy".into(), url: "http://127.0.0.1:9/mcp".into() };
        let servers = mcp_servers(Some(&mcp), Some("Bearer tok"));
        assert_eq!(
            servers,
            json!([{ "type": "http", "name": "unleashd_buddy", "url": "http://127.0.0.1:9/mcp",
                     "headers": [{ "name": "Authorization", "value": "Bearer tok" }] }])
        );
        assert_eq!(mcp_servers(None, Some("Bearer tok")), json!([]));
    }
}
