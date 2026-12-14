//! Guard for execution adoption: a running turn survives ANY backend exit, and the next backend
//! adopts it (Node era: `server/test/execution-adoption.test.ts`, deleted in 1f40427).
//!
//! The owner's requirement (2026-09-30): a web-server restart must not drop a running turn or
//! background worker. Real boundary, isolated stores: the actual binary on temp stores with a fake
//! `claude` on a PATH that holds no real agent CLI. Backend A starts a turn and is SIGKILLed
//! mid-turn; backend B starts on the same stores. Nothing here touches the owner's stores or runs
//! a live agent.

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

const CONVERSATION: &str = "adopted-chat";

/// Adoption signals and deletes what the journals name, so it runs only where execution is on: a
/// temp store needs the explicit opt-in (the copied-store guard, `serve()`).
fn adopting() -> Options {
    Options::default().executing()
}

/// Rows of a fresh hello, by conversation id.
async fn row_of(backend: &Backend, id: &str) -> Option<Value> {
    let mut ws = Ws::open(backend).await;
    let hello = ws.hello().await;
    ws.close().await;
    hello["rows"].as_array().and_then(|rows| rows.iter().find(|r| r["id"] == id).cloned())
}

async fn run_state(backend: &Backend, id: &str) -> String {
    row_of(backend, id).await.and_then(|r| r["run"].as_str().map(str::to_owned)).unwrap_or_else(|| "idle".into())
}

async fn wait_run_state(backend: &Backend, id: &str, want: &str) {
    for _ in 0..200 {
        if run_state(backend, id).await == want {
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("conversation never became {want}; log:\n{}", backend.log());
}

fn journals(stores: &Stores) -> Vec<String> {
    let entries = std::fs::read_dir(stores.data().join("executions")).map(|d| d.flatten().collect::<Vec<_>>()).unwrap_or_default();
    entries.iter().map(|e| e.file_name().to_string_lossy().into_owned()).collect()
}

/// Start a turn on backend A, return the fake CLI's pid once it is mid-turn.
async fn start_turn_on(a: &Backend, stores: &Stores) -> u32 {
    let mut ws = Ws::open(a).await;
    ws.hello().await;
    ws.send(create_chat("make", CONVERSATION, &stores.workspace(), Some("SCENARIO:holder please"))).await;
    ws.until("created", |f| f["type"] == "ack" && f["commandId"] == "make").await;
    eventually("the turn mid-flight", Duration::from_secs(30), || stores.marker("holder.midturn"), |m| *m);
    ws.close().await;
    stores.read_marker("holder.pid").trim().parse().expect("the fake CLI's pid")
}

#[tokio::test]
async fn a_turn_outlives_a_sigkilled_backend_and_the_next_backend_adopts_it() {
    let stores = Stores::new();
    stores.write_bin("claude", FAKE_CLAUDE);
    let mut a = Backend::start(&stores, &adopting());
    let cli = start_turn_on(&a, &stores).await;
    assert!(journals(&stores).iter().any(|f| f.ends_with(".json")), "a running turn has a journal: {:?}", journals(&stores));

    // The abrupt death. The CLI must still be there, and must still be able to WRITE: a pipe to a
    // dead backend would kill it on its next line (SIGPIPE), which is what this guards.
    a.kill();
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(process_alive(cli), "the turn died with its backend");

    let b = Backend::start(&stores, &adopting());
    // The adoption line is logged from the watcher task, a beat after the listener is up.
    eventually(
        "the adoption log line",
        Duration::from_secs(10),
        || b.log(),
        |l| l.contains("[adopt] a previous backend's turn is still running"),
    );
    assert_eq!(run_state(&b, CONVERSATION).await, "running", "an adopted turn holds its conversation busy");

    // No second writer: a message queued now must wait for the adopted process (2026-09-30
    // "already has an active writer"), not start a second CLI on the same session.
    let mut ws = Ws::open(&b).await;
    ws.hello().await;
    ws.send(json!({ "type": "queue_message", "commandId": "q", "conversationId": CONVERSATION, "content": "SCENARIO:second" })).await;
    ws.until("queued", |f| f["type"] == "ack" && f["commandId"] == "q").await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(spawned(&stores, "second"), 0, "a second writer started beside the adopted turn");
    assert!(process_alive(cli));

    // The adopted turn goes on writing after its backend died, and finishes.
    stores.touch_marker("holder.go");
    eventually("the adopted CLI to finish", Duration::from_secs(20), || stores.marker("holder.exited"), |m| *m);
    // Its journal goes with it, and its attempt ends interrupted (the dead backend never recorded
    // an end), and only then does the queued message run.
    eventually("the journal to be retired", Duration::from_secs(20), || journals(&stores), |j| j.is_empty());
    eventually("the queued turn to run after the adopted one", Duration::from_secs(30), || spawned(&stores, "second"), |n| *n == 1);
    let diagnostics = eventually(
        "an attempt diagnostics",
        Duration::from_secs(10),
        || b.api("GET", &format!("/api/conversations/{CONVERSATION}/diagnostics"), None).1,
        |d| d["latestAttempt"].is_object() || d["attempts"].is_array(),
    );
    assert!(diagnostics.to_string().contains("interrupted"), "the adopted attempt ends interrupted: {diagnostics}");
    ws.close().await;
}

#[tokio::test]
async fn a_turn_whose_process_died_with_the_backend_is_retired_at_boot() {
    let stores = Stores::new();
    stores.write_bin("claude", FAKE_CLAUDE);
    let mut a = Backend::start(&stores, &adopting());
    let cli = start_turn_on(&a, &stores).await;
    a.kill();
    // The machine slept and woke: the backend AND the turn are gone, the journal is not.
    signal_pid(cli, "KILL");
    eventually("the CLI to die", Duration::from_secs(5), || process_alive(cli), |alive| !*alive);
    assert!(!journals(&stores).is_empty());

    let b = Backend::start(&stores, &adopting());
    wait_run_state(&b, CONVERSATION, "idle").await;
    eventually("the dead turn's journal and output files to go", Duration::from_secs(10), || journals(&stores), |j| j.is_empty());
}

/// The copied-store guard covers adoption too: a backend on a store it was not opted in for never
/// signals a process or deletes a journal that a COPIED `executions/` names.
#[tokio::test]
async fn a_backend_without_the_execution_opt_in_leaves_the_journals_alone() {
    let stores = Stores::new();
    stores.write_bin("claude", FAKE_CLAUDE);
    let mut a = Backend::start(&stores, &adopting());
    let cli = start_turn_on(&a, &stores).await;
    a.kill();

    let b = Backend::start(&stores, &Options::default());
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(process_alive(cli), "a copied store's journal named a live process, and it was signalled");
    assert!(journals(&stores).iter().any(|f| f.ends_with(".json")), "the journal was deleted: {:?}", journals(&stores));
    assert_eq!(run_state(&b, CONVERSATION).await, "idle");
}
