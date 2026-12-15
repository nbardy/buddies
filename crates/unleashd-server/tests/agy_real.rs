//! Opt-in check against the REAL `agy` (a few cents of Neon): `UNLEASHD_REAL_AGY_HOME=$HOME cargo test
//! -p unleashd-server --test agy_real -- --ignored --nocapture`.
//!
//! What it settles (2026-12-16): that a Gemini Buddy turn's tool calls carry their real names
//! (`mcp__unleashd_buddy__<tool>`) both in the live frames and in the transcript ingest reads back
//! from agy's own conversation store, and that agy's token usage reaches the turn. The unit tests use
//! hand-written ACP; this uses what agy 1.5.x really sends.
//!
//! Isolation: the backend's HOME is the temp tree, so agy writes its conversation under it and the
//! owner's `~/.gemini` conversations are never touched. Only the sign-in files are copied in (and
//! removed with the temp tree). The agy conversation is also deleted explicitly at the end.

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

fn seed_agy_home(from: &std::path::Path, to: &std::path::Path) {
    // The ingest watcher watches roots that exist when the backend boots: agy's conversations
    // directory is there on any machine that has run agy, and not in a fresh temp HOME.
    std::fs::create_dir_all(to.join(".gemini/antigravity-cli/conversations")).unwrap();
    for (dir, file) in [
        (".gemini", "oauth_creds.json"),
        (".gemini", "google_accounts.json"),
        (".gemini", "google_account_id"),
        (".gemini", "installation_id"),
        (".gemini/antigravity-cli", "antigravity-oauth-token"),
        (".gemini/antigravity-cli", "installation_id"),
    ] {
        std::fs::create_dir_all(to.join(dir)).unwrap();
        std::fs::copy(from.join(dir).join(file), to.join(dir).join(file)).unwrap_or_else(|e| panic!("{dir}/{file}: {e}"));
    }
}

fn tool_names(value: &Value, found: &mut Vec<String>) {
    match value {
        Value::Object(map) => {
            if let Some(name) = map.get("name").and_then(Value::as_str).filter(|n| n.contains("unleashd_buddy") || n.starts_with("mcp")) {
                found.push(name.to_string());
            }
            map.values().for_each(|v| tool_names(v, found));
        }
        Value::Array(items) => items.iter().for_each(|v| tool_names(v, found)),
        _ => {}
    }
}

#[tokio::test]
#[ignore = "calls the real agy (a billed Neon turn); set UNLEASHD_REAL_AGY_HOME"]
async fn a_real_neon_buddy_turn_names_its_tools_live_and_in_the_ingested_transcript() {
    let Some(real_home) = std::env::var_os("UNLEASHD_REAL_AGY_HOME").map(std::path::PathBuf::from) else { return };
    let stores = Stores::new();
    seed_agy_home(&real_home, &stores.home());
    let agy = real_home.join(".local/bin/agy");
    stores.write_bin("agy", &format!("#!/bin/sh\nexec {} \"$@\"\n", agy.display()));
    let backend = Backend::start(&stores, &Options::default().executing().env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "500"));
    let workspace = create_workspace(&backend, &stores, "real-agy");
    let (status, hired) = backend.api(
        "POST",
        "/api/buddies",
        Some(json!({ "workspaceId": workspace, "slug": "neon", "name": "neon", "role": "tester", "provider": "gemini",
            "model": "gemini-4-neon", "reasoningEffort": "low", "key": "hire-neon" })),
    );
    assert_eq!(status, 201, "{hired}");
    let buddy = hired["id"].as_str().unwrap().to_string();
    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    let (_, dm) = backend.api("POST", &format!("/api/buddies/{buddy}/direct"), Some(json!({})));
    let channel = dm["channelId"].as_str().unwrap().to_string();
    let body = "Call your Buddy tool doc_read once with {\"kind\":\"working\"}, then reply with the single word done.";
    let (status, posted) = backend.api(
        "POST",
        &format!("/api/buddies/channels/{channel}/posts"),
        Some(json!({ "kind": "request", "body": body, "key": "real-1" })),
    );
    assert_eq!(status, 201, "{posted}");

    // Live frames until the run ends.
    let (mut live, mut conversation) = (Vec::new(), None::<String>);
    let deadline = std::time::Instant::now() + Duration::from_secs(240);
    loop {
        assert!(std::time::Instant::now() < deadline, "the real turn never ended; log:\n{}", backend.log());
        let frame = ws.next_json().await;
        if frame["type"] == "message" {
            tool_names(&frame["body"], &mut live);
            conversation.get_or_insert_with(|| frame["conversationId"].as_str().unwrap_or_default().to_string());
        }
        if frame["type"] == "message_complete" {
            break;
        }
    }
    ws.close().await;
    let run = eventually(
        "the run to end",
        Duration::from_secs(60),
        || runs(&backend, &buddy),
        |r| r.iter().all(|run| matches!(run["status"].as_str(), Some("complete" | "failed" | "cancelled"))),
    );
    let conversation = run[0]["conversationId"].as_str().map(str::to_string).or(conversation).expect("the run's conversation");
    println!("run: {}", run[0]);
    println!("live tool names: {live:?}");

    // The transcript ingest reads back from agy's own store (waited for, but a miss is reported, not hidden).
    let mut ingested = Vec::new();
    let mut page = Value::Null;
    for _ in 0..30 {
        page = backend.api("GET", &format!("/api/conversations/{conversation}/messages?limit=200"), None).1;
        ingested.clear();
        tool_names(&page, &mut ingested);
        if !ingested.is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    println!("ingested page: {page}");
    println!("ingested tool names: {ingested:?}");
    // Keep the agy conversation file for inspection (it is deleted with the temp tree otherwise).
    if let Some(keep) = std::env::var_os("UNLEASHD_REAL_AGY_KEEP").map(std::path::PathBuf::from) {
        std::fs::create_dir_all(&keep).unwrap();
        for entry in std::fs::read_dir(stores.home().join(".gemini/antigravity-cli/conversations")).into_iter().flatten().flatten() {
            let _ = std::fs::copy(entry.path(), keep.join(entry.file_name()));
        }
    }
    let (_, detail) = backend.api("GET", &format!("/api/conversations/{conversation}"), None);
    println!("latestTurn: {}", detail["latestTurn"]);

    assert!(live.iter().any(|n| n.starts_with("mcp__unleashd_buddy__")), "live: {live:?}");
    assert!(ingested.iter().any(|n| n.starts_with("mcp__unleashd_buddy__")), "ingested: {ingested:?}");
    assert!(detail["latestTurn"]["usage"]["contextTokens"].as_i64().is_some_and(|n| n > 0), "usage: {}", detail["latestTurn"]);

    // Clean up the agy conversation (it lives under the temp HOME, which also goes away).
    let conversations = stores.home().join(".gemini/antigravity-cli/conversations");
    for entry in std::fs::read_dir(&conversations).into_iter().flatten().flatten() {
        let id = entry.path().file_stem().unwrap().to_string_lossy().into_owned();
        let _ = std::process::Command::new(&agy).env("HOME", stores.home()).args(["conversations", "clean", "--yes", &id]).status();
    }
}
