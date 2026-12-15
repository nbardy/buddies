//! Guard: a Gemini (agy) Buddy turn gets the Buddy MCP server, as Claude and Codex turns do.
//!
//! Incident (2026-12-15 memory audit, B1): the agy arm of `turns::invocation` passed only
//! `--print=<prompt>`, so no Gemini Buddy could call doc_write, post or inbox (12 active Buddies,
//! "unleashd_buddy MCP tools were not attached"), and the turn announced no session.
//!
//! Real boundary: a backend on temp stores with Buddy execution opted in and a fake `agy` on PATH
//! that speaks ACP. It records its argv, environment and every ACP request, and when prompted calls
//! the MCP endpoint it was given with the bearer it was given (doc_write to working memory). The
//! test reads that doc back through the owner API.

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

/// A fake `agy acp`: answers every request with one result shape (enough for initialize,
/// session/new, set_model and prompt), and on `session/prompt` writes working memory over MCP.
const FAKE_AGY: &str = r#"#!/bin/sh
echo "$*" >> "$FAKE_DIR/agy.argv"
env | grep -c UNLEASHD_MCP_AUTHORIZATION >> "$FAKE_DIR/agy.env"
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$FAKE_DIR/agy.acp"
  id=$(printf '%s' "$line" | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
  case "$line" in
    *'"method":"session/new"'*)
      url=$(printf '%s' "$line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
      auth=$(printf '%s' "$line" | sed -n 's/.*"value":"\([^"]*\)".*/\1/p')
      ;;
    *'"method":"session/prompt"'*)
      /usr/bin/curl -s -X POST "$url" -H "Authorization: $auth" -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"doc_write","arguments":{"kind":"working","content":"written by agy over MCP","baseRevision":0,"reason":"probe","key":"fake-agy-1"}}}' \
        > "$FAKE_DIR/mcp.reply"
      printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fake-session","update":{"sessionUpdate":"tool_call","toolCallId":"t1","name":"mcp_unleashd_buddy_doc_write","rawInput":{"kind":"working"}}}}'
      printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fake-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"saved"}}}}'
      ;;
  esac
  [ -n "$id" ] && printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"fake-session","stopReason":"end_turn"}}\n' "$id"
done
"#;

#[test]
fn a_gemini_buddy_turn_gets_the_buddy_mcp_server_and_can_write_memory() {
    let stores = Stores::new();
    stores.write_bin("agy", FAKE_AGY);
    stores.write_bin("claude", FAKE_CLAUDE);
    let backend = Backend::start(&stores, &Options::default().executing().env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"));
    let workspace = create_workspace(&backend, &stores, "agy-mcp");
    let (status, hired) = backend.api(
        "POST",
        "/api/buddies",
        Some(json!({ "workspaceId": workspace, "slug": "gem", "name": "gem", "role": "r", "provider": "gemini", "key": "hire-gem" })),
    );
    assert_eq!(status, 201, "{hired}");
    let buddy = hired["id"].as_str().unwrap().to_string();
    let (status, channel) = backend.api(
        "POST",
        &format!("/api/buddies/workspaces/{workspace}/channels"),
        Some(json!({ "name": "mem", "purpose": "p", "key": "ch" })),
    );
    assert_eq!(status, 201, "{channel}");
    let posts = format!("/api/buddies/channels/{}/posts", channel["id"].as_str().unwrap());
    let (status, post) = backend.api("POST", &posts, Some(json!({ "body": format!("[@gem](buddy:{buddy}) remember this"), "key": "p1" })));
    assert_eq!(status, 201, "{post}");

    let reply = eventually("the fake agy to call MCP", Duration::from_secs(60), || stores.read_marker("mcp.reply"), |r| !r.is_empty());
    assert!(!reply.contains("\"error\""), "doc_write over the turn's grant failed: {reply}\n{}", backend.log());

    let argv = stores.read_marker("agy.argv");
    assert!(argv.starts_with("acp --dangerously-skip-permissions"), "agy argv: {argv}");
    assert_eq!(stores.read_marker("agy.env").trim(), "0", "the bearer must not reach agy's environment");
    let acp = stores.read_marker("agy.acp");
    let new: Value = acp
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .find(|m| m["method"] == "session/new")
        .unwrap_or_else(|| panic!("no session/new in {acp}"));
    let server = &new["params"]["mcpServers"][0];
    assert_eq!(server["name"], "unleashd_buddy", "{new}");
    assert_eq!(server["type"], "http", "{new}");
    assert!(server["url"].as_str().is_some_and(|u| u.starts_with("http://127.0.0.1:") && u.ends_with("/mcp")), "{new}");
    let header = &server["headers"][0];
    assert_eq!(header["name"], "Authorization", "{new}");
    assert!(header["value"].as_str().is_some_and(|v| v.starts_with("Bearer ") && !v.contains(TOKEN)), "{new}");

    let (status, doc) = backend.api("GET", &format!("/api/buddies/{buddy}/docs/working"), None);
    assert_eq!(status, 200, "{doc}");
    assert!(doc.to_string().contains("written by agy over MCP"), "{doc}");

    // The turn succeeds and binds agy's conversation id as its session. (The run itself fails
    // "without a channel post": this fake writes memory but does not post a reply.)
    let run = eventually(
        "the run to settle",
        Duration::from_secs(60),
        || runs(&backend, &buddy),
        |r| r.first().is_some_and(|r| !matches!(r["status"].as_str(), Some("queued" | "running" | "claimed"))),
    );
    let seat = run[0]["conversationId"].as_str().unwrap();
    let (_, detail) = backend.api("GET", &format!("/api/conversations/{seat}"), None);
    assert_eq!(detail["latestAttempt"]["state"], "succeeded", "{detail}\n{}", backend.log());
    assert_eq!(detail["sessionId"], "fake-session", "{detail}");
}
