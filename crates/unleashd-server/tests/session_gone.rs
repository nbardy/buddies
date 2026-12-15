//! Guard: a provider session the CLI no longer has is cleared and the turn runs once on a new one
//! (docs/turn-lifecycle.md#session-gone, `conversations::start_over`); any other failure keeps it.
//!
//! Real boundary: the actual binary on temp stores with a fake `claude` that rejects `--resume` the
//! way the real one does (`resume_target_not_found`) or with a rate limit.

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

/// Logs each spawn as `new` or `resume <id>`. `$FAKE_DIR/reject` holds what a resume answers.
const CLAUDE: &str = r#"#!/bin/sh
cat > "$FAKE_DIR/prompt"
resume=""; session=""; previous=""
for a in "$@"; do
  case "$previous" in --resume) resume="$a" ;; --session-id) session="$a" ;; esac
  previous="$a"
done
if [ -n "$resume" ]; then
  echo "resume $resume" >> "$FAKE_DIR/log"
  cat "$FAKE_DIR/reject"; exit 1
fi
echo "new $session" >> "$FAKE_DIR/log"
printf '%s\n' "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"$session\"}"
printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"answered"}}}'
printf '%s\n' '{"type":"result","subtype":"success"}'
"#;
const GONE: &str = r#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: x"],"startup_failure_reason":"resume_target_not_found"}"#;
const LIMIT: &str = r#"{"type":"result","subtype":"success","is_error":true,"result":"429 rate limited"}"#;

fn log(stores: &Stores) -> Vec<String> {
    stores.read_marker("log").lines().map(str::to_string).collect()
}

/// The turn's `message_complete` precedes its settle: wait until the seat is free again.
fn idle(backend: &Backend) {
    eventually(
        "the conversation to settle",
        Duration::from_secs(20),
        || backend.api("GET", "/api/conversations/c1", None).1,
        |d| d["queue"].as_array().is_some_and(Vec::is_empty),
    );
}

fn note_count(page: &Value, text: &str) -> usize {
    page.to_string().matches(text).count()
}

#[tokio::test]
async fn only_a_session_the_cli_lost_is_replaced_and_the_turn_runs_once_more() {
    let stores = Stores::new();
    stores.write_bin("claude", CLAUDE);
    let backend = Backend::start(&stores, &Options::default().executing().env("FAKE_DIR", stores.fake().display().to_string()));
    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    ws.send(create_chat("make", "c1", &stores.workspace(), Some("first"))).await;
    ws.until("the first turn", |f| f["type"] == "message_complete").await;
    idle(&backend);
    let first = log(&stores);
    assert_eq!(first.len(), 1, "{first:?}");
    let session = first[0].strip_prefix("new ").unwrap().to_string();

    // A rate limit on the resume: the session is kept and nothing runs again.
    std::fs::write(stores.fake().join("reject"), LIMIT).unwrap();
    ws.send(json!({ "type": "queue_message", "commandId": "second", "conversationId": "c1", "content": "second" })).await;
    ws.until("the limited turn", |f| f["type"] == "message_complete").await;
    idle(&backend);
    assert_eq!(log(&stores)[1..], [format!("resume {session}")], "a 429 never resets a session");

    // The CLI lost it: cleared, said, and run once on a new session with the same prompt.
    std::fs::write(stores.fake().join("reject"), GONE).unwrap();
    ws.send(json!({ "type": "queue_message", "commandId": "third", "conversationId": "c1", "content": "third" })).await;
    ws.until("the notice", |f| {
        f["type"] == "message" && f["role"] == "system" && f["body"]["text"].as_str().is_some_and(|t| t.contains("Started a new session"))
    })
    .await;
    ws.until("the retried turn", |f| f["type"] == "message_complete" && f["reason"] == "success").await;
    idle(&backend);
    let spawns = log(&stores);
    assert_eq!(spawns.len(), 4, "resumed once, started once: {spawns:?}");
    assert_eq!(spawns[2], format!("resume {session}"));
    assert!(spawns[3].starts_with("new ") && !spawns[3].contains(&session), "{spawns:?}");
    assert_eq!(stores.read_marker("prompt").trim(), "third", "a chat's prompt is sent as typed");
    let (_, page) = backend.api("GET", "/api/conversations/c1/messages?limit=50", None);
    assert_eq!(note_count(&page, "Started a new session"), 1, "{page}");
    ws.close().await;
}
