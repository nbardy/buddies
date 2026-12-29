//! Regression for two "cursor turns cannot run on this server" replies. A real temporary
//! backend launches a stand-in Cursor CLI, which replies to the mention using the injected grant.
mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

const CURSOR: &str = r#"#!/bin/sh
set -eu
cat > "$FAKE_DIR/prompt"
printf '%s\n' "$@" > "$FAKE_DIR/argv"
while [ "$1" != "--plugin-dir" ]; do shift; done
plugin=$2
test -f "$plugin/.cursor-plugin/plugin.json"
cp "$plugin/.mcp.json" "$FAKE_DIR/config"
url=$(sed -n 's/.*"url":"\([^"]*\)".*/\1/p' "$FAKE_DIR/config")
case "$(cat "$FAKE_DIR/argv" "$FAKE_DIR/config")" in
  *"$UNLEASHD_MCP_AUTHORIZATION"*) exit 1 ;;
esac
echo '{"type":"system","subtype":"init","session_id":"cursor-session","model":"Sonnet 5.6 Max"}'
for i in $(seq 1 200); do [ ! -f "$FAKE_DIR/send" ] || break; sleep 0.05; done
/usr/bin/curl -fsS -X POST "$url" -H "Authorization: $UNLEASHD_MCP_AUTHORIZATION" -H 'Content-Type: application/json' \
    --data-binary "@$FAKE_DIR/send" > "$FAKE_DIR/reply"
echo '{"type":"result","subtype":"success","is_error":false,"result":"sent"}'
"#;

#[test]
fn a_cursor_mention_can_reply_through_the_turns_plugin() {
    let stores = Stores::new();
    stores.write_bin("cursor-agent", CURSOR);
    stores.write_bin("claude", FAKE_CLAUDE);
    let backend = Backend::start(&stores, &Options::default().executing().env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"));
    let (_, catalog) = backend.api("GET", "/api/provider-catalog", None);
    let cursor = catalog["providers"].as_array().unwrap().iter().find(|p| p["id"] == "cursor").unwrap();
    assert_eq!(cursor["supportsRequiredMcp"], true);
    for id in ["grok-4.7-xhigh-fast", "claude-sonnet-5-6-max", "claude-opus-5-6-low"] {
        assert!(cursor["models"].as_array().unwrap().iter().any(|m| m["id"] == id && m.get("reasoning").is_none()), "{id}");
    }
    let workspace = create_workspace(&backend, &stores, "cursor");
    let (status, hired) = backend.api("POST", "/api/buddies", Some(json!({
        "workspaceId":workspace, "slug":"cu", "name":"cu", "role":"test", "provider":"cursor", "model":"claude-sonnet-5-6-max", "key":"hire"
    })));
    assert_eq!(status, 201, "{hired}");
    let buddy = hired["id"].as_str().unwrap();
    let (status, channel) = backend.api(
        "POST",
        &format!("/api/buddies/workspaces/{workspace}/channels"),
        Some(json!({
            "name":"cursor","purpose":"test","key":"ch"
        })),
    );
    assert_eq!(status, 201, "{channel}");
    let id = channel["id"].as_str().unwrap();
    let (status, posted) = backend.api(
        "POST",
        &format!("/api/buddies/channels/{id}/posts"),
        Some(json!({
            "body":format!("[@cu](buddy:{buddy}) say hello"),"key":"ask"
        })),
    );
    assert_eq!(status, 201, "{posted}");
    let send = json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"post","arguments":{
        "channel":{"id":id},"replyToId":posted["post"]["id"],"body":"hello","key":"reply"
    }}});
    std::fs::write(stores.fake().join("request"), send.to_string()).unwrap();
    std::fs::rename(stores.fake().join("request"), stores.fake().join("send")).unwrap();
    let rows = eventually(
        "Cursor to settle",
        Duration::from_secs(45),
        || runs(&backend, buddy),
        |r| r.first().is_some_and(|row| matches!(row["status"].as_str(), Some("complete" | "failed" | "cancelled"))),
    );
    assert_eq!(rows[0]["status"], "complete", "{rows:?}\n{}\n{}", stores.read_marker("reply"), backend.log());
    let argv = stores.read_marker("argv");
    assert!(argv.contains("--model\nclaude-sonnet-5-6-max\n") && argv.contains("--approve-mcps"), "{argv}");
    assert!(stores.read_marker("prompt").contains("say hello") && !argv.contains("say hello"));
    let config: Value = serde_json::from_str(&stores.read_marker("config")).unwrap();
    assert_eq!(config["mcpServers"]["unleashd_buddy"]["headers"]["Authorization"], "${env:UNLEASHD_MCP_AUTHORIZATION}");
    let plugin = argv.lines().skip_while(|a| *a != "--plugin-dir").nth(1).unwrap();
    assert!(!std::path::Path::new(plugin).exists(), "stale plugin after settlement");
    let conversation = rows[0]["conversationId"].as_str().unwrap();
    let (_, detail) = backend.api("GET", &format!("/api/conversations/{conversation}"), None);
    assert_eq!(detail["sessionId"], "cursor-session", "{detail}");
}
