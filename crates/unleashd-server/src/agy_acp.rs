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
//! Stdout rows: `{"event":"init","conversation_id"}`, `{"event":"acp_update","update"}`,
//! `{"event":"usage","usage"}` (agy's own count for the prompt, from the `session/prompt` result:
//! `turnUsage` in its capabilities, measured on agy 1.5.31) and one final
//! `{"event":"result","result":{"status":"SUCCESS"|"ERROR",…}}`. An error that is agy not having
//! the session to resume says so with `"sessionGone":true` (the host starts a new session once).

use crate::turns::MCP_AUTH_ENV;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{Receiver, Sender, channel};
use tungstenite::client::{IntoClientRequest, connect_with_config};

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
    /// Absent in a launch written before this field: `Bypass`, what every turn ran with.
    #[serde(default)]
    pub permissions: Permissions,
    /// Only a Buddy answering a thread can receive owner prompts over its loopback grant.
    #[serde(default)]
    pub steer: bool,
}

/// What agy may do without asking, and what the driver answers when it asks.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Permissions {
    /// A Buddy turn: `--dangerously-skip-permissions`, agy approves every tool itself.
    #[default]
    Bypass,
    /// The memory reviewer: `--sandbox`, and of the requests agy sends (it runs reads and
    /// commands it judges read-only, such as `git log`, without asking; measured on agy 1.5.31,
    /// 2026-12-15) only the launch's own MCP server and read/search kinds are allowed.
    ReadOnly,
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
        .args(match launch.permissions {
            Permissions::Bypass => ["acp", "--dangerously-skip-permissions"],
            Permissions::ReadOnly => ["acp", "--sandbox"],
        })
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
    let steering = tx.clone();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines() {
            let Ok(line) = line else { break };
            if tx.send(Input::Line(line)).is_err() {
                break;
            }
        }
        // The steering reader can outlive agy's stdout, so EOF needs its own signal.
        let _ = tx.send(Input::Closed);
    });
    let mut acp = Acp {
        stdin: Some(stdin),
        lines,
        next_id: 0,
        session: None,
        prompting: false,
        server: launch.mcp.as_ref().map(|m| m.name.clone()),
        permissions: launch.permissions,
        denied: Vec::new(),
        spoke_since_denial: false,
        session_gone: false,
    };
    let ran = acp.turn(&launch, authorization, &prompt, steering);
    let code = match &ran {
        Ok(()) => {
            emit(&json!({ "event": "result", "result": { "status": "SUCCESS" } }));
            0
        }
        Err(message) => {
            let mut result = json!({ "status": "ERROR", "error": message });
            if acp.session_gone {
                result["sessionGone"] = json!(true);
            }
            emit(&json!({ "event": "result", "result": result }));
            1
        }
    };
    finish(&mut child, acp.stdin.take(), ran.is_err());
    code
}

/// The arguments (after the program) that delete one agy conversation.
pub const CLEAN_CONVERSATION: [&str; 3] = ["conversations", "clean", "--yes"];

/// Delete an agy conversation this driver created and the host will never hear of (it is announced
/// by `init`, which has not been sent): agy keeps every ACP session as a conversation file, and
/// ingest would list it as the owner's chat. Fix-guard (2026-12-16): a failed `session/set_model`
/// left one behind per failed turn. Guard: tests/agy_driver.rs `a_failed_set_model_deletes_the_conversation_it_created`.
fn forget_conversation(binary: &str, id: &str) {
    let cleaned =
        Command::new(binary).args(CLEAN_CONVERSATION).arg(id).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::inherit()).status();
    if !cleaned.is_ok_and(|status| status.success()) {
        eprintln!("agy-acp: could not delete agy conversation {id} after a failed set_model");
    }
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

/// The answer to agy's `session/request_permission` (ACP `RequestPermissionOutcome`). `Bypass`
/// cancels: a bypassed agy asks for nothing it may not do. `ReadOnly` allows a call of the
/// launch's own MCP server (agy wraps it as `call_mcp_tool {ServerName, ToolName}`) and a
/// read/search kind, and rejects everything else (an edit, a command agy did not run on its own).
pub fn permission_outcome(params: &Value, permissions: Permissions, server: Option<&str>) -> Value {
    let cancelled = json!({ "outcome": { "outcome": "cancelled" } });
    if permissions == Permissions::Bypass {
        return cancelled;
    }
    let allowed = permits(params, server);
    let wanted: &[&str] = if allowed { &["allow_once", "allow_always"] } else { &["reject_once", "reject_always"] };
    let options = params["options"].as_array().map(Vec::as_slice).unwrap_or_default();
    wanted
        .iter()
        .find_map(|kind| options.iter().find(|o| o["kind"] == *kind))
        .and_then(|o| o["optionId"].as_str())
        .map_or(cancelled, |id| json!({ "outcome": { "outcome": "selected", "optionId": id } }))
}

/// Whether a `ReadOnly` session allows this request: its own MCP server, or a read/search kind.
fn permits(params: &Value, server: Option<&str>) -> bool {
    let call = &params["toolCall"];
    let input = call.get("rawInput").filter(|v| v.is_object()).or_else(|| call.get("args")).unwrap_or(&Value::Null);
    let own_mcp = call["name"] == "call_mcp_tool" && server.is_some_and(|server| input["ServerName"] == server);
    own_mcp || matches!(call["kind"].as_str(), Some("read" | "search"))
}

/// How many times a turn that ended on a refusal is told to carry on.
const MAX_CONTINUES: usize = 3;

// Pattern: sum-types (docs/patterns.md#sum-types)
enum Input {
    Line(String),
    Closed,
    Steer { text: String, accepted: Sender<()> },
}

// Pattern: execution-adoption (docs/patterns.md#execution-adoption)
// The driver survives the backend. Reconnect on the same loopback port after adoption, with
// the same grant, without forwarding the bearer on redirects or passing it to agy's shell.
fn listen_for_posts(url: &str, authorization: &str, tx: Sender<Input>) {
    let Some(port) = url.strip_prefix("http://127.0.0.1:").and_then(|s| s.strip_suffix("/mcp")).and_then(|s| s.parse::<u16>().ok()) else {
        eprintln!("agy-acp: steering requires a loopback Buddy endpoint");
        return;
    };
    let Ok(mut request) = format!("ws://127.0.0.1:{port}/steer").into_client_request() else { return };
    let Ok(auth) = authorization.parse() else { return };
    request.headers_mut().insert("Authorization", auth);
    std::thread::spawn(move || {
        loop {
            match connect_with_config(request.clone(), None, 0) {
                Ok((mut socket, _)) => {
                    while let Ok(tungstenite::Message::Text(text)) = socket.read() {
                        let (accepted, ack) = channel();
                        if tx.send(Input::Steer { text: text.to_string(), accepted }).is_err() || ack.recv().is_err() {
                            return;
                        }
                        if socket.send(tungstenite::Message::text("accepted")).is_err() {
                            break;
                        }
                    }
                }
                // A revoked grant, a non-thread run or an older host. Normal MCP delivery still works.
                Err(tungstenite::Error::Http(_)) => return,
                Err(error) => eprintln!("agy-acp: steering unavailable, retrying: {error}"),
            }
            std::thread::sleep(std::time::Duration::from_secs(1));
        }
    });
}

struct Acp {
    stdin: Option<ChildStdin>,
    lines: Receiver<Input>,
    next_id: u64,
    session: Option<String>,
    prompting: bool,
    server: Option<String>,
    permissions: Permissions,
    /// Tools refused during the current prompt, and whether the model said anything after the last.
    denied: Vec<String>,
    spoke_since_denial: bool,
    /// `session/resume` failed because agy has no such session (see `SESSION_GONE`).
    session_gone: bool,
}

/// What agy answers `session/resume` for a session it does not hold (probed on agy 1.5.31,
/// 2026-12-16: `Failed to read session <id>; retry, or load it with session/load`). It says exactly
/// the same for a conversation it HAS and could not read (an unreadable or damaged file, same probe),
/// so the words alone would drop the owner's history on a read error: `not_stored` must agree.
const SESSION_GONE: &str = "Failed to read session";

/// agy's store was listed and holds no conversation `id`. Any doubt (no HOME, an unlistable
/// directory) is `false`: the turn fails and the session is kept.
/// Guard: tests/agy_driver.rs `a_session_agy_holds_but_cannot_read_is_never_reported_gone`.
fn not_stored(id: &str) -> bool {
    let Some(home) = std::env::var_os("HOME") else { return false };
    let Ok(entries) = std::fs::read_dir(std::path::Path::new(&home).join(".gemini/antigravity-cli/conversations")) else { return false };
    for entry in entries {
        let Ok(entry) = entry else { return false };
        let name = entry.file_name();
        let Some((stem, extension)) = name.to_str().and_then(|name| name.split_once('.')) else { continue };
        // SQLite's side files outlive a deleted conversation.
        if stem == id && !extension.ends_with("-wal") && !extension.ends_with("-shm") {
            return false;
        }
    }
    true
}

impl Acp {
    fn turn(&mut self, launch: &Launch, authorization: Option<String>, prompt: &str, steering: Sender<Input>) -> Result<(), String> {
        self.request("initialize", json!({ "protocolVersion": 1, "clientCapabilities": {} }))?;
        let cwd = std::env::current_dir().map_err(|e| format!("no working directory: {e}"))?;
        let params = json!({ "cwd": cwd, "mcpServers": mcp_servers(launch.mcp.as_ref(), authorization.as_deref()) });
        let session = match &launch.resume {
            Some(id) => {
                let mut params = params;
                params["sessionId"] = json!(id);
                if let Err(message) = self.request("session/resume", params) {
                    self.session_gone = message.contains(SESSION_GONE) && not_stored(id);
                    return Err(message);
                }
                id.clone()
            }
            None => {
                let created = self.request("session/new", params)?;
                created["sessionId"].as_str().filter(|id| !id.is_empty()).ok_or("agy acp returned no session ID")?.to_string()
            }
        };
        self.session = Some(session.clone());
        // agy's model ids carry the effort (`gemini-4-neon-high`); effort alone is a config option.
        let configured = match (&launch.model, &launch.effort) {
            (Some(model), effort) => {
                let model_id = effort.as_ref().map_or_else(|| model.clone(), |effort| format!("{model}-{effort}"));
                self.request("session/set_model", json!({ "sessionId": session, "modelId": model_id })).map(drop)
            }
            (None, Some(effort)) => self
                .request("session/set_config_option", json!({ "sessionId": session, "configId": "thought_level", "value": effort }))
                .map(drop),
            (None, None) => Ok(()),
        };
        // A conversation this turn created and could not configure was never announced: delete it
        // (a resumed one is the owner's history and stays).
        if let Err(message) = configured {
            if launch.resume.is_none() {
                forget_conversation(&launch.binary, &session);
            }
            return Err(message);
        }
        emit(&json!({ "event": "init", "conversation_id": session }));
        self.prompting = true;
        if let (true, Permissions::Bypass, Some(mcp), Some(auth)) =
            (launch.steer, launch.permissions, &launch.mcp, authorization.as_deref())
        {
            listen_for_posts(&mcp.url, auth, steering);
        }
        let mut text = prompt.to_string();
        for round in 0..=MAX_CONTINUES {
            let result = self.request("session/prompt", json!({ "sessionId": session, "prompt": [{ "type": "text", "text": text }] }))?;
            // agy counts the prompt's tokens itself (`turnUsage`); an agy that does not say leaves no row.
            if result["usage"].is_object() {
                emit(&json!({ "event": "usage", "usage": result["usage"] }));
            }
            match result["stopReason"].as_str() {
                Some("end_turn") => {}
                other => return Err(format!("agy acp stopped: {}", other.unwrap_or("without a stop reason"))),
            }
            // Fix-guard (2026-12-15, Neon reviews all failed "ended without a report"): when this
            // driver refuses a request, agy marks the tool failed and ENDS the turn as a success
            // with no text (probed on agy 1.5.31: reject and cancel alike), so the model never
            // sees the refusal. The only way back to it is another prompt in the same session.
            // Guard: tests/memory_curation.rs case `denied`.
            if self.denied.is_empty() || self.spoke_since_denial || round == MAX_CONTINUES {
                return Ok(());
            }
            text = format!(
                "Your request to use {} was refused: this session is read-only, so you cannot create or edit files or run commands. Do not retry it. Continue the task with only reads and this session's MCP tools, and finish with your report.",
                self.denied.join(", ")
            );
            self.denied.clear();
        }
        Ok(())
    }

    /// Record a refused permission request: named in the stream (the turn's receipt), never silent.
    fn deny(&mut self, params: &Value) {
        let call = &params["toolCall"];
        let input = call.get("rawInput").filter(|v| v.is_object()).or_else(|| call.get("args")).unwrap_or(&Value::Null);
        let name = match (call["name"].as_str(), input["ToolName"].as_str()) {
            (Some("call_mcp_tool"), Some(tool)) => format!("call_mcp_tool {}.{tool}", input["ServerName"].as_str().unwrap_or("?")),
            (Some(name), _) => name.to_string(),
            _ => call["title"].as_str().unwrap_or("a tool").to_string(),
        };
        emit(&json!({ "event": "permission_denied", "tool": name, "kind": call["kind"], "title": call["title"] }));
        self.denied.push(name);
        self.spoke_since_denial = false;
    }

    fn send(&mut self, message: &Value) -> Result<(), String> {
        let stdin = self.stdin.as_mut().ok_or("agy acp input is closed")?;
        writeln!(stdin, "{message}").and_then(|()| stdin.flush()).map_err(|e| format!("agy acp input failed: {e}"))
    }

    /// Send one request and wait for its answer, handling what arrives meanwhile.
    fn request(&mut self, method: &str, params: Value) -> Result<Value, String> {
        self.next_id += 1;
        let mut id = self.next_id;
        self.send(&json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }))?;
        let mut replaced = None;
        loop {
            let line = match self.lines.recv() {
                Ok(Input::Line(line)) => line,
                Ok(Input::Closed) | Err(_) => return Err(format!("agy acp exited during {method}")),
                Ok(Input::Steer { text, accepted }) => {
                    // agy 1.6.5 ends the prior request as soon as it accepts a steering prompt
                    // (22 ms in the live probe). Only the newest id can finish the turn.
                    // Guard: gemini_steers_without_a_tool.
                    self.next_id += 1;
                    self.send(&json!({ "jsonrpc": "2.0", "id": self.next_id, "method": "session/prompt",
                        "params": { "sessionId": self.session, "prompt": [{ "type": "text", "text": text }] }
                    }))?;
                    replaced = Some((id, accepted));
                    id = self.next_id;
                    continue;
                }
            };
            if line.trim().is_empty() {
                continue;
            }
            let message: Value = serde_json::from_str(&line).map_err(|_| "agy acp emitted invalid JSON".to_string())?;
            match (message.get("id"), message["method"].as_str()) {
                (None, Some("session/update")) => self.update(&message["params"]),
                (None, _) => {}
                // A request from agy: a permission prompt is answered by the launch's permissions
                // (`permission_outcome`); other client-side operations are declined.
                (Some(request_id), Some(asked)) => {
                    let reply = match asked {
                        "session/request_permission" => {
                            let outcome = permission_outcome(&message["params"], self.permissions, self.server.as_deref());
                            if self.permissions == Permissions::ReadOnly && !permits(&message["params"], self.server.as_deref()) {
                                self.deny(&message["params"]);
                            }
                            json!({ "jsonrpc": "2.0", "id": request_id, "result": outcome })
                        }
                        _ => {
                            json!({ "jsonrpc": "2.0", "id": request_id, "error": { "code": -32601, "message": format!("Unsupported ACP client method: {asked}") } })
                        }
                    };
                    self.send(&reply)?;
                }
                (Some(answer), None) if replaced.as_ref().is_some_and(|(old, _)| answer.as_u64() == Some(*old)) => {
                    if let Some((_, accepted)) = replaced.take()
                        && message["result"]["stopReason"] == "end_turn"
                    {
                        let _ = accepted.send(());
                    }
                }
                (Some(answer), None) if answer.as_u64() == Some(id) => {
                    if let Some(error) = message.get("error") {
                        // A refused correction leaves the original prompt running and the post queued.
                        if let Some((old, _)) = replaced.take() {
                            eprintln!("agy-acp: steering prompt rejected, keeping original turn");
                            id = old;
                            continue;
                        }
                        return Err(error["message"].as_str().unwrap_or("agy acp request failed").to_string());
                    }
                    return Ok(message.get("result").cloned().unwrap_or_else(|| json!({})));
                }
                (Some(_), None) => {}
            }
        }
    }

    fn update(&mut self, params: &Value) {
        if !self.prompting || params["sessionId"].as_str() != self.session.as_deref() {
            return;
        }
        let mut update = params["update"].clone();
        if !update.is_object() {
            return;
        }
        if update["sessionUpdate"] == "agent_message_chunk" && update["content"]["text"].as_str().is_some_and(|t| !t.trim().is_empty()) {
            self.spoke_since_denial = true;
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

    /// The two requests agy 1.5.31 really sent a non-bypassed session (probe, 2026-12-15).
    fn permission_request(tool_call: Value) -> Value {
        json!({ "sessionId": "s", "toolCall": tool_call, "options": [
            { "optionId": "allow", "name": "Allow", "kind": "allow_once" },
            { "optionId": "deny", "name": "Deny", "kind": "reject_once" },
        ]})
    }

    #[test]
    fn a_read_only_session_allows_its_own_mcp_server_and_rejects_edits_and_commands() {
        let server = Some("unleashd_buddy");
        let mcp = |server_name: &str| {
            permission_request(json!({ "name": "call_mcp_tool", "kind": "execute", "title": "MCP Tool doc_read",
                "args": { "Arguments": { "kind": "working" }, "ServerName": server_name, "ToolName": "doc_read" },
                "rawInput": { "Arguments": { "kind": "working" }, "ServerName": server_name, "ToolName": "doc_read" } }))
        };
        let edit = permission_request(json!({ "name": "write_file", "kind": "edit", "title": "File b.txt",
            "rawInput": { "Content": "x", "Path": "/w/b.txt" } }));
        let command = permission_request(json!({ "name": "run_command", "kind": "execute", "title": "touch c.txt",
            "rawInput": { "CommandLine": "touch c.txt" } }));
        let selected = |id: &str| json!({ "outcome": { "outcome": "selected", "optionId": id } });
        assert_eq!(permission_outcome(&mcp("unleashd_buddy"), Permissions::ReadOnly, server), selected("allow"));
        assert_eq!(permission_outcome(&mcp("other"), Permissions::ReadOnly, server), selected("deny"));
        assert_eq!(permission_outcome(&edit, Permissions::ReadOnly, server), selected("deny"));
        assert_eq!(permission_outcome(&command, Permissions::ReadOnly, server), selected("deny"));
        let read = permission_request(json!({ "name": "read_file", "kind": "read", "rawInput": { "Path": "/w/a.txt" } }));
        assert_eq!(permission_outcome(&read, Permissions::ReadOnly, server), selected("allow"));
        assert_eq!(permission_outcome(&edit, Permissions::Bypass, server), json!({ "outcome": { "outcome": "cancelled" } }));
        // A launch from before `permissions` existed is a bypassed Buddy turn.
        let old: Launch =
            serde_json::from_value(json!({ "binary": "agy", "model": null, "effort": null, "resume": null, "mcp": null })).unwrap();
        assert_eq!(old.permissions, Permissions::Bypass);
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
