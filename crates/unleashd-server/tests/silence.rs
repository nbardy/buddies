//! Guard: a provider that goes silent is noticed, and ended only on strong evidence
//! (docs/patterns.md#provider-silence, `silence.rs`).
//!
//! Real boundary: the actual binary on temp stores with a fake `claude` on PATH, the notice and end
//! thresholds shortened to milliseconds (`UNLEASHD_TURN_SILENCE_*_MS`; production is 15 min, 3 h and 30 min).
//! - A CLI that writes one line and then idles with no child process and no CPU use: the owner's
//!   live attempt shows "silence", one error-journal entry is written, and the turn ends as
//!   `provider_idle_timeout` (never `user_stop`).
//! - A CLI waiting on a child process (a long build, `agent-build`) is noticed and NEVER ended.
//! - The channel thread's "replying" row carries that silence and the child's command line
//!   (task_01a2bcd8: a turn blocked on a macOS privacy prompt sat silent 2 h behind "replying").

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

/// Writes its init line, then waits: with `exec sleep` the CLI IS the sleeper (no child process).
const IDLE_CLAUDE: &str = r#"#!/bin/sh
cat >/dev/null
printf '%s\n' '{"type":"system","subtype":"init","session_id":"fake-idle"}'
exec sleep 600
"#;

/// Writes its init line, then waits on a child for a while, as a CLI waiting on a build does.
const BUILDING_CLAUDE: &str = r#"#!/bin/sh
cat >/dev/null
printf '%s\n' '{"type":"system","subtype":"init","session_id":"fake-building"}'
sleep 7 &
wait
"#;

fn options() -> Options {
    Options::default()
        .executing()
        .env("UNLEASHD_TURN_SILENCE_NOTICE_MS", "600")
        .env("UNLEASHD_TURN_SILENCE_END_MS", "1800")
        .env("UNLEASHD_TURN_SILENCE_QUIET_MS", "900")
}

fn attempt(frame: &Value) -> Option<&Value> {
    (frame["type"] == "patch" && frame["patch"]["t"] == "attempt").then(|| &frame["patch"]["latestAttempt"])
}

#[tokio::test]
async fn a_silent_idle_provider_is_noticed_then_ended_as_a_hung_provider() {
    let stores = Stores::new();
    stores.write_bin("claude", IDLE_CLAUDE);
    let backend = Backend::start(&stores, &options());
    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    ws.send(create_chat("make", "silent-chat", &stores.workspace(), Some("hello"))).await;
    let notice = ws.until("a silence notice", |f| attempt(f).is_some_and(|a| a["lastActivity"]["providerEventType"] == "silence")).await;
    let shown = &attempt(&notice).unwrap();
    assert_eq!(shown["state"], "running", "a notice is shown on a live turn: {shown}");
    let ended = ws.until("the attempt ending", |f| attempt(f).is_some_and(|a| a["terminalCause"].is_string())).await;
    let ended = attempt(&ended).unwrap();
    assert_eq!((ended["state"].as_str(), ended["terminalCause"].as_str()), (Some("failed"), Some("provider_idle_timeout")), "{ended}");
    assert_eq!(ended["startedAt"], shown["startedAt"], "a notice must not move the turn's start");
    ws.close().await;

    let (status, errors) = backend.api("GET", "/api/diagnostics/errors", None);
    assert_eq!(status, 200, "{errors}");
    let silent: Vec<&Value> = errors["groups"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|e| e["message"].as_str().is_some_and(|m| m.contains("written no output")))
        .collect();
    assert_eq!(silent.len(), 1, "one journal group for the silence: {errors}");
    assert_eq!(silent[0]["count"], 1, "written once, however many notices follow: {errors}");
    // The conversation id is read into `context` only when it is a uuid (these tests name theirs), so it is in the text.
    assert!(silent[0]["message"].as_str().unwrap().contains("conversation=silent-chat"), "{errors}");
    assert!(silent[0]["context"]["attemptId"].is_string(), "{errors}");
}

#[tokio::test]
async fn a_provider_waiting_on_a_child_process_is_noticed_and_never_ended() {
    let stores = Stores::new();
    stores.write_bin("claude", BUILDING_CLAUDE);
    let backend = Backend::start(&stores, &options());
    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    ws.send(create_chat("make", "building-chat", &stores.workspace(), Some("hello"))).await;
    let mut noticed = false;
    let deadline = std::time::Instant::now() + Duration::from_secs(25);
    let ended = loop {
        assert!(std::time::Instant::now() < deadline, "the turn never ended; log:\n{}", backend.log());
        let frame = ws.next_json().await;
        let Some(a) = attempt(&frame) else { continue };
        noticed |= a["lastActivity"]["providerEventType"] == "silence";
        if a["terminalCause"].is_string() {
            break a.clone();
        }
    };
    // The child outlived END (1.8 s) and QUIET (0.9 s) by a wide margin and the turn was left alone:
    // it ended only when the shell exited without a result.
    assert!(noticed, "silence is still shown");
    assert_eq!(ended["terminalCause"], "process_exit", "{ended}");
    ws.close().await;
}

/// A reply that went quiet under a sleeping child (as `find ~/Downloads` did under a TCC prompt).
const BLOCKED_CLAUDE: &str = r#"#!/bin/sh
cat >/dev/null
printf '%s\n' '{"type":"system","subtype":"init","session_id":"fake-blocked"}'
sleep 31337 &
wait
"#;

#[test]
fn a_silent_thread_reply_says_what_it_waits_on() {
    let stores = Stores::new();
    stores.write_bin("claude", BLOCKED_CLAUDE);
    let backend = Backend::start(&stores, &options().env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"));
    let workspace = create_workspace(&backend, &stores, "quiet");
    let buddy = hire(&backend, &workspace, "waiter");
    let (status, channel) = backend.api(
        "POST",
        &format!("/api/buddies/workspaces/{workspace}/channels"),
        Some(json!({ "name": "quiet", "purpose": "p", "key": "ch" })),
    );
    assert_eq!(status, 201, "{channel}");
    let channel = channel["id"].as_str().unwrap().to_string();
    let (status, root) = backend.api(
        "POST",
        &format!("/api/buddies/channels/{channel}/posts"),
        Some(json!({ "body": format!("[@waiter](buddy:{buddy}) go"), "key": "p1" })),
    );
    assert_eq!(status, 201, "{root}");
    let rows = eventually(
        "a replying row with a silence",
        Duration::from_secs(30),
        || backend.api("GET", &format!("/api/buddies/channels/{channel}/responding"), None).1,
        |rows| rows.as_array().is_some_and(|r| r.iter().any(|row| row["silence"].is_object())),
    );
    let row = rows.as_array().unwrap().iter().find(|row| row["silence"].is_object()).unwrap();
    assert_eq!(row["state"], "replying", "{rows}");
    assert!(row["silence"]["waitingOn"].as_str().is_some_and(|c| c.contains("sleep 31337")), "{rows}");
    assert!(row["silence"]["conversationId"].is_string(), "{rows}");
    // The existing guard: a live child is noticed, never ended. The row is still replying later.
    std::thread::sleep(Duration::from_millis(3000));
    let (_, later) = backend.api("GET", &format!("/api/buddies/channels/{channel}/responding"), None);
    assert!(later.as_array().is_some_and(|r| r.iter().any(|row| row["state"] == "replying")), "ended: {later}");
}
