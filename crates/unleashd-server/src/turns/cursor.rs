//! Cursor print-mode events and the per-process plugin from agent-cli's cursor-mcp-plugin.ts.
use super::{CliEvent, Fold, MCP_AUTH_ENV, MCP_SERVER, McpAccess, failed, s, write_private};
use serde_json::{Value, json};
use std::io::{Error, Result};
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// Cursor silently drops a failed plugin. Check the turn's grant against our stateless loopback
/// endpoint before spawning. HTTP/1.0 closes after one JSON batch, with no chunking or redirects.
async fn probe(mcp: &McpAccess) -> Result<()> {
    let port = mcp
        .url
        .strip_prefix("http://127.0.0.1:")
        .and_then(|s| s.strip_suffix("/mcp"))
        .and_then(|p| p.parse::<u16>().ok())
        .ok_or_else(|| Error::other("expected the loopback Buddy endpoint"))?;
    let body = json!([
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{}},
        {"jsonrpc":"2.0","method":"notifications/initialized"},
        {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
    ])
    .to_string();
    let mut socket = tokio::net::TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, port)).await?;
    let request = format!(
        "POST /mcp HTTP/1.0\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        mcp.bearer,
        body.len()
    );
    socket.write_all(request.as_bytes()).await?;
    let mut reply = String::new();
    socket.take(1 << 20).read_to_string(&mut reply).await?;
    let Some((headers, body)) = reply.split_once("\r\n\r\n") else { return Err(Error::other("missing MCP response")) };
    if headers.split_whitespace().nth(1) != Some("200") {
        return Err(Error::other("Buddy MCP rejected the turn grant"));
    }
    let batch: Value = serde_json::from_str(body)?;
    if batch[0]["result"]["serverInfo"]["name"] != MCP_SERVER || !batch[1]["result"]["tools"].is_array() {
        return Err(Error::other("Buddy MCP did not initialize and list tools"));
    }
    Ok(())
}

// Pattern: capability-grants (docs/patterns.md#capability-grants)
/// Keep the bearer in the process environment. The plugin lives beside the execution journal
/// so it survives backend adoption without touching the owner's or the workspace's settings.
pub(super) async fn plugin(dir: &Path, id: &str, mcp: &McpAccess) -> Result<PathBuf> {
    tokio::time::timeout(Duration::from_secs(5), probe(mcp)).await.map_err(|_| Error::other("Buddy MCP did not respond in 5s"))??;
    let root = dir.join(format!("{id}.cursor"));
    let plugin = root.join("agent-cli");
    let manifest = plugin.join(".cursor-plugin");
    let config = json!({"mcpServers": { MCP_SERVER: {
        "url": mcp.url, "headers": {"Authorization": format!("${{env:{MCP_AUTH_ENV}}}")}
    }}});
    tokio::fs::DirBuilder::new().mode(0o700).create(&root).await?;
    let write = async {
        tokio::fs::create_dir_all(&manifest).await?;
        write_private(&manifest.join("plugin.json"), &json!({"name":"agent-cli"})).await?;
        write_private(&plugin.join(".mcp.json"), &config).await
    };
    if let Err(error) = write.await {
        remove_plugin(dir, id).await;
        return Err(error);
    }
    Ok(plugin)
}

pub(super) async fn remove_plugin(dir: &Path, id: &str) {
    // Only UUIDs created by prepare() can own a plugin, even when replaying an old journal.
    if uuid::Uuid::parse_str(id).is_ok() {
        let _ = tokio::fs::remove_dir_all(dir.join(format!("{id}.cursor"))).await;
    }
}

impl Fold {
    pub(super) fn cursor(&mut self, v: &Value, out: &mut Vec<CliEvent>) {
        match s(v, "type") {
            Some("system") if s(v, "subtype") == Some("init") => self.model = s(v, "model").map(str::to_owned),
            // Cursor repeats buffered text before tools (model_call_id) and at the end (no
            // timestamp). Only live deltas count, including consecutive identical tokens.
            Some("assistant") if v["timestamp_ms"].is_number() && v["model_call_id"].is_null() => {
                if let Some(parts) = v["message"]["content"].as_array() {
                    for part in parts {
                        if let Some(text) = s(part, "text").filter(|t| !t.is_empty() && part["type"] == "text") {
                            out.push(CliEvent::Text(text.to_string()));
                        }
                    }
                }
            }
            Some("tool_call") if s(v, "subtype") == Some("started") => {
                if let Some(call) = v["tool_call"].as_object() {
                    for (key, body) in call {
                        let Some(kind) = key.strip_suffix("ToolCall") else { continue };
                        let args = &body["args"];
                        let (name, input) = match kind {
                            "mcp" => {
                                let provider = s(args, "providerIdentifier").unwrap_or("mcp");
                                let server = provider.strip_prefix("plugin-agent-cli-").unwrap_or(provider);
                                (format!("mcp__{server}__{}", s(args, "toolName").unwrap_or("tool")), &args["args"])
                            }
                            _ => (kind.to_string(), args),
                        };
                        out.push(CliEvent::Tool { name, input: input.clone() });
                    }
                }
            }
            Some("error") if s(v, "severity") != Some("warning") => {
                out.push(failed(s(v, "message").or_else(|| s(v, "error")).unwrap_or("Cursor returned an error")));
            }
            Some("result") if !matches!(self.completion, Some(Err(_))) => {
                if v["is_error"] == true || s(v, "subtype") != Some("success") {
                    out.push(failed(s(v, "error").or_else(|| s(v, "message")).or_else(|| s(v, "result")).unwrap_or("Cursor turn failed")));
                    return;
                }
                if self.text.is_empty()
                    && let Some(text) = s(v, "result").filter(|t| !t.is_empty())
                {
                    out.push(CliEvent::Text(text.to_string()));
                }
                out.push(CliEvent::Complete);
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::turns::{Harness, invocation};

    #[test]
    fn cursor_resume_preserves_the_model_and_streams_each_delta_once() {
        let mut spec = super::super::tests::spec(Harness::Cursor);
        spec.model = Some("grok-4.7-xhigh-fast".into());
        spec.mcp = None;
        let call = invocation(&spec);
        assert_eq!(call.program, "agent");
        assert_eq!(call.stdin.as_deref(), Some("hi"));
        assert_eq!(
            call.args,
            [
                "--print",
                "--output-format",
                "stream-json",
                "--stream-partial-output",
                "--force",
                "--model",
                "grok-4.7-xhigh-fast",
                "--resume",
                "s1"
            ]
        );
        let mut fold = Fold::new(Harness::Cursor);
        fold.line(r#"{"type":"system","subtype":"init","session_id":"s1","model":"Grok 4.7"}"#);
        for _ in 0..2 {
            fold.line(r#"{"type":"assistant","timestamp_ms":1,"message":{"content":[{"type":"text","text":"ha"}]}}"#);
        }
        fold.line(r#"{"type":"assistant","timestamp_ms":2,"model_call_id":"call","message":{"content":[{"type":"text","text":"haha"}]}}"#);
        let tool = fold.line(r#"{"type":"tool_call","subtype":"started","tool_call":{"mcpToolCall":{"args":{"providerIdentifier":"plugin-agent-cli-unleashd_buddy","toolName":"inbox","args":{}}}}}"#);
        assert_eq!(tool, [CliEvent::Tool { name: "mcp__unleashd_buddy__inbox".into(), input: json!({}) }]);
        fold.line(r#"{"type":"assistant","message":{"content":[{"type":"text","text":"haha"}]}}"#);
        fold.line(r#"{"type":"result","subtype":"success","is_error":false,"result":"haha"}"#);
        assert_eq!(fold.text, "haha");
        assert_eq!(fold.completion, Some(Ok(())));
        assert_eq!(fold.model.as_deref(), Some("Grok 4.7"));
        assert_eq!(fold.session_id.as_deref(), Some("s1"));
    }

    #[test]
    fn cursor_errors_survive_the_final_result() {
        let mut fold = Fold::new(Harness::Cursor);
        fold.line(r#"{"type":"error","message":"model unavailable"}"#);
        fold.line(r#"{"type":"result","subtype":"success","is_error":false}"#);
        assert!(matches!(fold.completion, Some(Err((msg, _))) if msg == "model unavailable"));
    }

    #[tokio::test]
    async fn invalid_grants_cannot_start_cursor() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/mcp", socket.local_addr().unwrap());
        crate::buddies_mcp::serve_endpoint(vec![socket], state);
        let error = plugin(dir.path(), "ex1", &McpAccess { url, bearer: "invalid".into() }).await.unwrap_err();
        assert!(error.to_string().contains("rejected the turn grant"), "{error}");
    }
}
