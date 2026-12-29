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
# The separate memory reviewer starts when the turn settles. Only count the Buddy's own prompts.
[ "$2" = "--sandbox" ] && exit 1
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
      if [ -f "$FAKE_DIR/no-answer" ]; then
        case "$line" in
          *hit-limit*)
            printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fake-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 16m45s.\n"}}}}' ;;
          *split-limit*)
            printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fake-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\n⚠ Individual quota rea"}}}}'
            printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fake-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ched. Please upgrade your subscription to increase your limits. Resets in 16m45s.\n"}}}}' ;;
        esac
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
        continue
      fi
      if [ -f "$FAKE_DIR/chat" ]; then
        case "$line" in
          *original*)
            pending=$id
            /usr/bin/curl -s -X POST "$url" -H "Authorization: $auth" -H 'Content-Type: application/json' \
              -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' > "$FAKE_DIR/initialized"
            continue ;;
          *violet*)
            [ -n "$pending" ] || exit 1
            printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$pending"
            pending=$id
            continue ;;
          *retry*)
            if [ -n "$pending" ]; then
              printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32602,"message":"refused"}}\n' "$id"
              continue
            fi ;;
        esac
        printf '%s\n' "$line" >> "$FAKE_DIR/restarted"
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
        continue
      fi
      if [ -f "$FAKE_DIR/steer" ]; then
        printf '%s\n' "$line" >> "$FAKE_DIR/prompts"
        # Real agy 1.6.5 ends only the previous request when a prompt steers a running turn.
        if [ -z "$pending" ]; then pending=$id; continue; fi
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$pending"
        pending=$id
        case "$line" in
          *'violet'*) ;;
          *) continue ;;
        esac
        echo $$ > "$FAKE_DIR/steer.pid"
        while [ ! -f "$FAKE_DIR/reply" ] && [ -d "$FAKE_DIR" ]; do sleep 0.05; done
        /usr/bin/curl -s -X POST "$url" -H "Authorization: $auth" -H 'Content-Type: application/json' \
          --data-binary "@$FAKE_DIR/reply" > "$FAKE_DIR/mcp.reply"
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
        continue
      fi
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

fn hire_gemini(stores: &Stores) -> (Backend, String, String) {
    stores.write_bin("agy", FAKE_AGY);
    stores.write_bin("claude", FAKE_CLAUDE);
    let backend = Backend::start(stores, &Options::default().executing().env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"));
    let workspace = create_workspace(&backend, stores, "agy-mcp");
    let (status, hired) = backend.api(
        "POST",
        "/api/buddies",
        Some(json!({ "workspaceId": workspace, "slug": "gem", "name": "gem", "role": "r", "provider": "gemini", "key": "hire-gem" })),
    );
    assert_eq!(status, 201, "{hired}");
    let buddy = hired["id"].as_str().unwrap().to_string();
    (backend, buddy, workspace)
}

fn thread(stores: &Stores) -> (Backend, String, String, String) {
    let (backend, buddy, workspace) = hire_gemini(stores);
    let (status, channel) = backend.api(
        "POST",
        &format!("/api/buddies/workspaces/{workspace}/channels"),
        Some(json!({ "name": "mem", "purpose": "p", "key": "ch" })),
    );
    assert_eq!(status, 201, "{channel}");
    let posts = format!("/api/buddies/channels/{}/posts", channel["id"].as_str().unwrap());
    let (status, post) = backend.api("POST", &posts, Some(json!({ "body": format!("[@gem](buddy:{buddy}) remember this"), "key": "p1" })));
    assert_eq!(status, 201, "{post}");

    (backend, buddy, channel["id"].as_str().unwrap().into(), post["post"]["id"].as_str().unwrap().into())
}

#[test]
fn a_gemini_buddy_turn_gets_the_buddy_mcp_server_and_can_write_memory() {
    let stores = Stores::new();
    let (backend, buddy, _, _) = thread(&stores);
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

#[test]
fn gemini_steers_without_a_tool() {
    let stores = Stores::new();
    stores.touch_marker("steer");
    let (backend, buddy, channel, root) = thread(&stores);
    let prompts = |count| {
        eventually(
            "prompt in the original session",
            Duration::from_secs(20),
            || stores.read_marker("prompts"),
            |p| p.lines().count() == count,
        )
    };
    assert!(prompts(1).contains("invoke_subagent"));
    let respond = || backend.api("GET", &format!("/api/buddies/channels/{channel}/responding"), None).1;
    for (i, correction) in ["launch two helpers", "make it violet"].iter().enumerate() {
        let (status, post) = backend.api(
            "POST",
            &format!("/api/buddies/channels/{channel}/posts"),
            Some(json!({ "body": correction, "replyToId": root, "key": format!("follow-{i}") })),
        );
        assert_eq!(status, 201, "{post}");
        let log = prompts(i + 2);
        let last: Value = serde_json::from_str(log.lines().last().unwrap()).unwrap();
        assert_eq!(last["params"]["sessionId"], "fake-session");
        let text = last["params"]["prompt"][0]["text"].as_str().unwrap();
        assert!(text.contains(correction) && !text.contains("BUDDY_SOUL"), "{text}");
        if i == 1 {
            assert!(!text.contains("launch two helpers"));
        }
        eventually("only the live reply remains visible", Duration::from_secs(10), respond, |rows| {
            rows.as_array().is_some_and(|a| a.len() == 1 && a[0]["state"] == "replying")
        });
    }
    let answer = json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"post","arguments":{
        "channel":{"id":channel},"replyToId":root,"body":"violet","key":"corrected"
    }}});
    std::fs::write(stores.fake().join("answer"), answer.to_string()).unwrap();
    std::fs::rename(stores.fake().join("answer"), stores.fake().join("reply")).unwrap();
    let settled = eventually(
        "one execution, both corrections consumed",
        Duration::from_secs(20),
        || runs(&backend, &buddy),
        |rows| rows.iter().filter(|r| r["errorCode"] == "consumed").count() == 2 && rows.iter().any(|r| r["status"] == "complete"),
    );
    assert_eq!(settled.len(), 3);
    assert_eq!(stores.read_marker("prompts").lines().count(), 3);
    assert!(!stores.read_marker("mcp.reply").contains("new messages arrived"));
}

#[tokio::test]
async fn gemini_dm_failures_survive_reload() {
    let stores = Stores::new();
    stores.touch_marker("no-answer");
    let (backend, buddy, _) = hire_gemini(&stores);
    let (_, chat) = backend.api("POST", &format!("/api/buddies/{buddy}/direct"), Some(json!({})));
    let id = chat["conversationId"].as_str().unwrap();
    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    for (input, cause) in [
        ("hit-limit", "Gemini individual quota reached. Reset time: "),
        ("split-limit", "Gemini individual quota reached. Reset time: "),
        ("empty", "Gemini ended the turn without a reply."),
    ] {
        ws.send(json!({"type":"queue_message","commandId":input,"conversationId":id,"content":input})).await;
        let note = ws
            .until("the DM to explain the failure", |f| {
                assert!(f["type"] != "chunk" || f["conversationId"] != id, "duplicate quota warning: {f}");
                f["type"] == "message" && f["role"] == "system" && f["conversationId"] == id
            })
            .await;
        assert!(note["body"]["text"].as_str().unwrap().starts_with(cause));
        let detail = eventually(
            "the DM to settle",
            Duration::from_secs(20),
            || backend.api("GET", &format!("/api/conversations/{id}"), None).1,
            |d| d["row"]["run"] == "idle",
        );
        assert_eq!(detail["latestAttempt"]["state"], "failed");
        assert_eq!(detail["latestAttempt"]["terminalCause"], "provider_error");
        let (_, page) = backend.api("GET", &format!("/api/conversations/{id}/messages?limit=50"), None);
        let last = page["messages"].as_array().unwrap().last().unwrap();
        assert_eq!(last["role"], "system");
        assert_eq!(last["body"]["text"], note["body"]["text"]);
    }
    ws.close().await;
}

#[tokio::test]
async fn a_chat_interrupt_keeps_the_queue() {
    let stores = Stores::new();
    stores.touch_marker("chat");
    let (backend, buddy, _) = hire_gemini(&stores);
    let (status, chat) = backend.api("POST", &format!("/api/buddies/{buddy}/direct"), Some(json!({})));
    assert_eq!(status, 200, "{chat}");
    let id = chat["conversationId"].as_str().unwrap();
    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    let input = |kind: &str, text: &str| json!({"type":kind,"commandId":text,"conversationId":id,"content":text});
    ws.send(input("queue_message", "original")).await;
    eventually(
        "a foreground Buddy gets the delegation guidance",
        Duration::from_secs(20),
        || stores.read_marker("initialized"),
        |s| s.contains("invoke_subagent"),
    );
    ws.send(input("queue_message", "later")).await;
    ws.send(input("interrupt_and_send", "violet")).await;
    ws.until("the driver accepts the interrupt", |frame| {
        frame["type"] == "message" && frame["role"] == "user" && frame["body"]["text"] == "violet"
    })
    .await;
    let detail = || backend.api("GET", &format!("/api/conversations/{id}"), None).1;
    let queue = detail()["queue"].clone();
    assert_eq!(queue.as_array().unwrap().len(), 2, "{queue}");
    assert_eq!(queue[0]["content"], "original");
    assert_eq!(queue[1]["content"], "later");
    assert_eq!(stores.read_marker("agy.argv").lines().count(), 1, "the same process must still be alive");

    // A rejected interrupt falls back to the normal new turn. It runs before the pending message.
    ws.send(input("interrupt_and_send", "retry")).await;
    eventually("the queue to drain", Duration::from_secs(30), detail, |d| d["queue"].as_array().is_some_and(Vec::is_empty));
    let resumed: Vec<_> = stores
        .read_marker("restarted")
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).unwrap()["params"]["prompt"][0]["text"].clone())
        .collect();
    assert_eq!(resumed, vec![json!("retry"), json!("later")], "{}", backend.log());
    ws.close().await;
}
