//! Guard: a run's pick (`run.config`) decides the harness its turn spawns.
//!
//! Incident 2026-12-15: the owner @mentioned a Buddy in a channel thread with the composer's
//! per-reply pick codex / gpt-6.3-astra / persistent. The run stored the pick, but the turn spawned
//! `agy`, the Buddy's Gemini profile, in the thread seat: the port made every run place from the
//! profile and never applied `run.config` (fix-guard at `buddies_channels::run_conversation`).
//!
//! Real boundary: a backend on temp stores with Buddy execution opted in and fake CLIs on PATH that
//! record their argv. The first post (no pick) must run the profile; the follow-up with a codex pick
//! must spawn codex with the picked model and effort, in the seat's next generation.

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

/// Records its argv and one line per launch, and ends at once; the turn's outcome does not matter.
fn recorder(name: &str) -> String {
    format!(
        "#!/bin/sh\necho \"$*\" >> \"$FAKE_DIR/{name}.argv\"\necho launch >> \"$FAKE_DIR/{name}.launches\"\ncat > /dev/null 2>&1 &\necho ok\n"
    )
}

fn settled(backend: &Backend, buddy: &str, count: usize) -> Vec<Value> {
    eventually(
        &format!("{count} settled delivery runs"),
        Duration::from_secs(60),
        || runs(backend, buddy),
        |runs| runs.len() >= count && runs.iter().all(|r| !matches!(r["status"].as_str(), Some("queued" | "running" | "claimed"))),
    )
}

#[test]
fn a_deliver_run_with_a_codex_pick_spawns_codex_on_a_gemini_buddy() {
    let stores = Stores::new();
    for cli in ["codex", "agy"] {
        stores.write_bin(cli, &recorder(cli));
    }
    stores.write_bin("claude", FAKE_CLAUDE);
    let backend = Backend::start(&stores, &Options::default().executing().env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"));
    let workspace = create_workspace(&backend, &stores, "pick");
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
        Some(json!({ "name": "picks", "purpose": "p", "key": "ch" })),
    );
    assert_eq!(status, 201, "{channel}");
    let posts = format!("/api/buddies/channels/{}/posts", channel["id"].as_str().unwrap());
    let mention = format!("[@gem](buddy:{buddy})");

    // No pick: the profile decides (agy), as before the fix.
    let (status, root) = backend.api("POST", &posts, Some(json!({ "body": format!("{mention} first"), "key": "p1" })));
    assert_eq!(status, 201, "{root}");
    let root_id = root["post"]["id"].as_str().or(root["id"].as_str()).unwrap().to_string();
    eventually("agy to run the unpicked delivery", Duration::from_secs(60), || stores.marker("agy.argv"), |m| *m);
    let first = settled(&backend, &buddy, 1);
    let profile_seat = first[0]["conversationId"].as_str().unwrap_or_default().to_string();

    // The per-reply pick: codex / gpt-6.3-astra / persistent.
    let pick = json!({
        "provider": "codex",
        "model": { "mode": "explicit", "modelId": "gpt-6.3-astra" },
        "reasoning": { "mode": "explicit", "effort": "persistent" },
    });
    let (status, reply) = backend.api(
        "POST",
        &posts,
        Some(json!({
            "body": format!("{mention} again"), "replyToId": root_id, "key": "p2",
            "mentionConfigs": [{ "buddyId": buddy, "config": pick }],
        })),
    );
    assert_eq!(status, 201, "{reply}");
    let argv =
        eventually("codex to run the picked delivery", Duration::from_secs(60), || stores.read_marker("codex.argv"), |a| !a.is_empty());
    assert!(argv.contains("-m gpt-6.3-astra"), "codex argv: {argv}\n{}", backend.log());
    assert!(argv.contains("-c model_reasoning_effort=persistent"), "codex argv: {argv}");
    assert_eq!(stores.read_marker("agy.launches").lines().count(), 1, "agy ran the picked turn too:\n{}", backend.log());

    let picked = settled(&backend, &buddy, 2).into_iter().find(|r| r["config"]["provider"] == "codex").expect("the picked run");
    assert_eq!(picked["input"]["kind"], "deliver", "{picked}");
    assert_eq!(picked["config"]["model"], "gpt-6.3-astra", "{picked}");
    let seat = picked["conversationId"].as_str().unwrap();
    assert_ne!(seat, profile_seat, "a provider change opens the seat's next generation");
    let (_, detail) = backend.api("GET", &format!("/api/conversations/{seat}"), None);
    let config = detail["config"]["config"].clone();
    let config = if config.is_null() { detail["config"].clone() } else { config };
    assert_eq!(config["provider"], "codex", "{detail}");
}
