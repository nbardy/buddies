//! Guard for the copied-store execution gate (Node era: `server/test/copied-store-guard.test.ts`,
//! deleted in 1f40427; code: `config.rs` `execution_enabled`, `serve()`).
//!
//! Incident 2026-09-30 22:09: a throwaway backend booted on a COPY of the live Buddies DB with an
//! agent CLI on PATH ended 10 `interrupted` runs, queued their failure notices and launched 5 real
//! codex workers. A backend on a non-default store must start with Buddy execution disabled unless
//! `UNLEASHD_BUDDY_EXECUTION=1`. The fake CLI writes a marker when launched; the control boot
//! (opted in) proves the seeded store really would have launched it, so an absent marker is not an
//! accident of the seed.

mod common;

use common::*;
use std::path::Path;
use std::time::Duration;

/// A CLI that only records that it was launched (never a real agent).
const BAIT_CLI: &str = "#!/bin/sh\necho \"$@\" >> \"$FAKE_DIR/agent-launched\"\ncat > /dev/null\n";

fn copy_tree(from: &Path, to: &Path) {
    let status = std::process::Command::new("cp").arg("-R").arg(format!("{}/.", from.display())).arg(to).status().unwrap();
    assert!(status.success());
}

/// A store with a request queued for a Buddy, seeded through a backend that cannot run it.
fn seeded() -> (Stores, String) {
    let stores = Stores::new();
    stores.write_bin("claude", BAIT_CLI);
    stores.write_bin("codex", BAIT_CLI);
    let mut seed = Backend::start(&stores, &Options::default());
    let workspace = create_workspace(&seed, &stores, "Team");
    let buddy = hire(&seed, &workspace, "lead");
    ask(&seed, &buddy, "queued");
    assert!(!stores.marker("agent-launched"), "the seeding backend must not run the request");
    seed.kill();
    (stores, buddy)
}

fn copy_of(seed: &Stores) -> Stores {
    let copy = Stores::new();
    copy.write_bin("claude", BAIT_CLI);
    copy.write_bin("codex", BAIT_CLI);
    copy_tree(&seed.buddies(), &copy.buddies());
    copy_tree(&seed.data(), &copy.data());
    copy
}

#[test]
fn a_backend_on_a_copied_store_launches_no_agent_unless_execution_is_opted_in() {
    let (seed, buddy) = seeded();

    // Control: the same store, opted in, launches the bait CLI.
    let control = copy_of(&seed);
    let opted_in = Backend::start(&control, &Options::default().executing());
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while !control.marker("agent-launched") && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
    }
    let why = || {
        let run = runs(&opted_in, &buddy).into_iter().next().unwrap_or_default();
        let id = run["conversationId"].as_str().unwrap_or_default().to_string();
        let messages = opted_in.api("GET", &format!("/api/conversations/{id}/messages?afterSeq=-1&limit=20"), None).1;
        format!("{} / {messages}", run["error"])
    };
    assert!(control.marker("agent-launched"), "the bait store never launched the fake CLI; its run says {}:\n{}", why(), opted_in.log());
    assert!(opted_in.log().contains("[buddies-runner] started"), "{}", opted_in.log());

    // Guarded: a copy on a non-default store path with no opt-in stays quiet.
    let guarded = copy_of(&seed);
    let backend = Backend::start(&guarded, &Options::default());
    std::thread::sleep(Duration::from_secs(5));
    assert!(!guarded.marker("agent-launched"), "a copied store launched an agent:\n{}", guarded.read_marker("agent-launched"));
    assert!(backend.log().contains("Execution disabled"), "{}", backend.log());
    assert!(!backend.log().contains("[buddies-runner] started"));
}
