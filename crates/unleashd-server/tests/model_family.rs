//! Guard: a Buddy runs the newest model of its model's family (docs/patterns.md#model-family).
//!
//! Incident 2026-12-15: gpt-6.3-astra shipped and every Buddy pinned to gpt-6.2-astra kept running
//! 6.2; the owner re-pinned 36 Buddies by hand. Worker configs (`run.config`: a post's mention pick,
//! an MCP worker, a retry) named old family members the same way (fix-guard at
//! `conversations::effective_config`).
//!
//! Real boundary: a backend on temp stores with Buddy execution opted in and a fake codex on PATH
//! that records its argv. Each case waits for its own launch before the next starts.

mod common;

use common::*;
use serde_json::json;
use std::time::Duration;

const CODEX: &str = "#!/bin/sh\necho \"$*\" >> \"$FAKE_DIR/codex.argv\"\ncat > /dev/null 2>&1 &\necho ok\n";

#[test]
fn buddies_and_workers_run_their_familys_newest_model_unless_pinned() {
    let stores = Stores::new();
    stores.write_bin("codex", CODEX);
    stores.write_bin("claude", FAKE_CLAUDE);
    let backend = Backend::start(&stores, &Options::default().executing().env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"));
    let workspace = create_workspace(&backend, &stores, "family");
    let hire = |slug: &str| {
        let body = json!({
            "workspaceId": workspace, "slug": slug, "name": slug, "role": "r", "provider": "codex",
            "model": "gpt-6.2-astra", "reasoningEffort": "high", "key": format!("hire-{slug}"),
        });
        let (status, hired) = backend.api("POST", "/api/buddies", Some(body));
        assert_eq!(status, 201, "{hired}");
        hired["id"].as_str().unwrap().to_string()
    };
    let (rolling, pinned) = (hire("rolling"), hire("pinned"));
    let (status, patched) = backend.api("PATCH", &format!("/api/buddies/{pinned}"), Some(json!({ "modelExact": true, "key": "pin" })));
    assert_eq!(status, 200, "{patched}");
    assert_eq!(patched["modelExact"], true, "{patched}");

    let (status, channel) = backend.api(
        "POST",
        &format!("/api/buddies/workspaces/{workspace}/channels"),
        Some(json!({ "name": "family", "purpose": "p", "key": "ch" })),
    );
    assert_eq!(status, 201, "{channel}");
    let posts = format!("/api/buddies/channels/{}/posts", channel["id"].as_str().unwrap());
    let launches = |n: usize| {
        eventually(&format!("codex launch {n}"), Duration::from_secs(60), || stores.read_marker("codex.argv"), |a| a.lines().count() >= n)
            .lines()
            .nth(n - 1)
            .unwrap()
            .to_string()
    };

    // The profile names gpt-6.2-astra: the Buddy runs gpt-6.3-astra, at the profile's effort.
    let (status, post) = backend.api("POST", &posts, Some(json!({ "body": format!("[@rolling](buddy:{rolling}) one"), "key": "p1" })));
    assert_eq!(status, 201, "{post}");
    let argv = launches(1);
    assert!(argv.contains("-m gpt-6.3-astra") && argv.contains("model_reasoning_effort=high"), "{argv}\n{}", backend.log());

    // An exact pin stays put.
    let (status, post) = backend.api("POST", &posts, Some(json!({ "body": format!("[@pinned](buddy:{pinned}) two"), "key": "p2" })));
    assert_eq!(status, 201, "{post}");
    let argv = launches(2);
    assert!(argv.contains("-m gpt-6.2-astra"), "{argv}\n{}", backend.log());

    // A worker config (`run.config`) naming gpt-6-astra at `minimal`, which 6.3 lacks: the newest
    // Astra at the nearest level it offers.
    let pick = json!({
        "provider": "codex",
        "model": { "mode": "explicit", "modelId": "gpt-6-astra" },
        "reasoning": { "mode": "explicit", "effort": "minimal" },
    });
    let body = json!({
        "body": format!("[@pinned](buddy:{pinned}) three"), "key": "p3",
        "mentionConfigs": [{ "buddyId": pinned, "config": pick }],
    });
    let (status, post) = backend.api("POST", &posts, Some(body));
    assert_eq!(status, 201, "{post}");
    let argv = launches(3);
    assert!(argv.contains("-m gpt-6.3-astra") && argv.contains("model_reasoning_effort=low"), "{argv}\n{}", backend.log());
}
