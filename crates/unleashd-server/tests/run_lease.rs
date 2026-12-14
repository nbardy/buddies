//! Guards for the run lease: a lease is its holder's HEARTBEAT, separate from its deadline
//! (Node era: `server/test/run-lease.test.ts`, deleted in 1f40427; Pattern: lease-heartbeat in
//! docs/patterns.md). Until the lease was a heartbeat it WAS the 24 h deadline, so a run whose
//! holder died stayed `running` until the next boot swept every held run: 9.5 h overnight
//! 2026-09-30, and the boot sweep also ended runs another live backend still held.
//!
//! Real boundary, isolated stores: actual backend processes sharing ONE Buddies database the way a
//! worktree backend shares the owner's, each with its own data dir, and a fake `claude` on a PATH
//! with no real agent CLI. The lease and the claim-gate tick are shortened by env so the clocks are
//! observable in seconds.

mod common;

use common::*;
use std::time::Duration;

const LEASE_MS: u64 = 1_000;

fn holder(stores: &Stores, name: &str) -> Options {
    Options { data_dir: Some(stores.root.path().join(format!("data-{name}"))), ..Options::default() }
        .executing()
        .env("UNLEASHD_BUDDY_RUN_LEASE_MS", LEASE_MS.to_string())
        .env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100")
}

fn status_of(backend: &Backend, buddy: &str) -> Option<String> {
    post_run(backend, buddy, 1).and_then(|r| r["status"].as_str().map(str::to_owned))
}

/// Watches a run for `ms`, failing the moment it is no longer running.
fn stays_running(backend: &Backend, buddy: &str, ms: u64, what: &str) {
    let until = std::time::Instant::now() + Duration::from_millis(ms);
    while std::time::Instant::now() < until {
        let run = post_run(backend, buddy, 1);
        assert_eq!(run.as_ref().and_then(|r| r["status"].as_str()), Some("running"), "{what}: {run:?}\n{}", backend.log());
        std::thread::sleep(Duration::from_millis(250));
    }
}

fn start_turn(stores: &Stores, backend: &Backend, slug: &str, scenario: &str) -> String {
    let workspace = create_workspace(backend, stores, &format!("lease-{scenario}"));
    let buddy = hire(backend, &workspace, slug);
    ask(backend, &buddy, scenario);
    eventually(&format!("{scenario} mid-turn"), Duration::from_secs(60), || stores.marker(&format!("{scenario}.midturn")), |m| *m);
    buddy
}

#[test]
fn a_holder_that_dies_while_the_other_backend_stays_up_is_cleared_within_the_lease() {
    let stores = Stores::new();
    stores.write_bin("claude", FAKE_CLAUDE);
    let mut a = Backend::start(&stores, &holder(&stores, "a"));
    let buddy = start_turn(&stores, &a, "held", "held");

    // A second backend on the same Buddy store boots while A still drives the turn. Before the
    // lease was a heartbeat, its startup sweep ended every held run, A's live one included.
    let b = Backend::start(&stores, &holder(&stores, "b"));
    stays_running(&b, &buddy, 2 * LEASE_MS, "A's live, renewing run survives B's boot");

    // A dies, provider and all, while B stays up: nobody renews A's lease and nobody restarts.
    a.kill();
    signal_pid(stores.read_marker("held.pid").trim().parse().unwrap(), "KILL");
    let started = std::time::Instant::now();
    let run = eventually(
        "the dead holder's run to leave running",
        // The lease, plus B's claim backstop, plus slack. A 24 h lease never gets here.
        Duration::from_millis(LEASE_MS + 10_000),
        || post_run(&b, &buddy, 1),
        |r| r.as_ref().is_some_and(|r| r["status"] != "running"),
    )
    .unwrap();
    assert!(started.elapsed() < Duration::from_millis(LEASE_MS + 10_000));
    assert_eq!(run["status"], "failed", "{run}");
    assert_eq!(run["errorCode"], "lease_expired", "{run}");
    // Cleared like any failed settle, and then the request it was executing continues ONCE, so its
    // sender is not left waiting (the crate's `a_request_whose_holder_died_resumes_once...`).
    eventually("the one resume of the request", Duration::from_secs(30), || post_run(&b, &buddy, 2), |r| r.is_some());
}

/// A silent turn is alive for exactly as long as its holder renews: the renewal ticks on the
/// holder's clock, never on provider progress (a silent hour-long think would need an hour-long
/// lease), so a turn with no output at all outlives several leases and still completes.
#[test]
fn a_silent_turn_outlives_its_lease_because_its_holder_renews() {
    let stores = Stores::new();
    stores.write_bin("claude", FAKE_CLAUDE);
    let a = Backend::start(&stores, &holder(&stores, "c"));
    let buddy = start_turn(&stores, &a, "silent", "holder");
    stays_running(&a, &buddy, 3 * LEASE_MS, "a silent, heartbeating turn");
    stores.touch_marker("holder.go");
    let done =
        eventually("the silent run to settle", Duration::from_secs(60), || status_of(&a, &buddy), |s| s.as_deref() != Some("running"));
    assert_eq!(done.as_deref(), Some("complete"), "{}", a.log());
}

/// Incident 2026-10-06T16:53:14Z: the Mac slept 306 s, longer than the 300 s lease, with the
/// backend and its turns frozen together. At wake the backend's overdue claim-gate tick ran before
/// the turns' heartbeat renewals and ended five live runs as `lease_expired`. SIGSTOP is that sleep
/// for one process: wall time runs, the backend does not. The gate renews the holder's own runs
/// BEFORE it expires lapsed leases.
#[test]
fn a_live_turn_keeps_its_run_across_a_freeze_of_its_backend_longer_than_the_lease() {
    let stores = Stores::new();
    stores.write_bin("claude", FAKE_CLAUDE);
    let a = Backend::start(&stores, &holder(&stores, "d"));
    let buddy = start_turn(&stores, &a, "frozen", "holder");
    stays_running(&a, &buddy, LEASE_MS, "renewing before the freeze");

    a.signal("STOP");
    std::thread::sleep(Duration::from_millis(2 * LEASE_MS));
    a.signal("CONT");

    stays_running(&a, &buddy, 2 * LEASE_MS, "a live turn after its backend woke");
    assert!(post_run(&a, &buddy, 2).is_none(), "no resume of a run that never died");
}
