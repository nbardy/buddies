//! Guard for execution adoption: a running turn survives ANY backend exit, and the next backend
//! adopts it (Node era: `server/test/execution-adoption.test.ts`, deleted in 1f40427).
//!
//! The owner's requirement (2026-09-30): a web-server restart must not drop a running turn or
//! background worker. Real boundary, isolated stores: the actual binary on temp stores with a fake
//! `claude` on a PATH that holds no real agent CLI. Backend A starts a turn and is SIGKILLed
//! mid-turn; backend B starts on the same stores. Nothing here touches the owner's stores or runs
//! a live agent.
//!
//! The Buddy case (2026-12-15: an adopted turn lost its tools, its run and its queue) is the last
//! test: a fake CLI calls the Buddy MCP endpoint from the argv it was given, before and after its
//! backend is SIGKILLed and replaced.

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

// ── A Buddy turn keeps working as a Buddy turn ───────────────────────────────────────────────────

/// `tooluser` calls `tools/list` on the endpoint named in its own argv (the URL and bearer the
/// backend configured at launch), once at the start and once after `tooluser.go`, and records the
/// answers; `second` is a turn that must wait for it. The URL and bearer are recorded for the test.
const FAKE_BUDDY_CLAUDE: &str = r#"#!/bin/sh
prompt=$(cat)
scenario=$(printf '%s' "$prompt" | sed -n 's/.*SCENARIO:\([a-z]*\).*/\1/p' | tail -1)
say() { printf '%s\n' "$1"; }
text() { say "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"$1\"}}}"; }
say "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"fake-$scenario-$$\"}"
if [ -z "$scenario" ]; then text ok; say '{"type":"result","subtype":"success"}'; exit 0; fi
echo "$scenario $$" >> "$FAKE_DIR/spawns.log"
if [ "$scenario" = tooluser ]; then
  url=$(printf '%s' "$*" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
  echo "$url" > "$FAKE_DIR/tooluser.url"
  echo "$UNLEASHD_MCP_AUTHORIZATION" > "$FAKE_DIR/tooluser.auth"
  rpc() { /usr/bin/curl -s -m 10 -X POST "$url" -H "Authorization: $UNLEASHD_MCP_AUTHORIZATION" -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'; }
  rpc > "$FAKE_DIR/tooluser.before"
  echo $$ > "$FAKE_DIR/tooluser.pid"
  text 'one;'
  echo $$ > "$FAKE_DIR/tooluser.midturn"
  while [ ! -e "$FAKE_DIR/tooluser.go" ]; do sleep 0.05; done
  rpc > "$FAKE_DIR/tooluser.after"
  text 'during;'
else
  text 'queued ran;'
fi
say '{"type":"result","subtype":"success"}'
echo $$ > "$FAKE_DIR/$scenario.exited"
"#;

const LEASE_MS: u64 = 1_500;

fn buddy_backend() -> Options {
    adopting().env("UNLEASHD_BUDDY_RUN_LEASE_MS", LEASE_MS.to_string()).env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100")
}

fn mcp_call(url: &str, bearer: &str) -> (u16, String) {
    let port: u16 = url.rsplit(':').next().and_then(|rest| rest.split('/').next()).and_then(|p| p.parse().ok()).expect("endpoint port");
    let body = br#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#;
    let reply = http(port, "POST", "/mcp", &[("content-type", "application/json"), ("authorization", bearer)], body);
    (reply.status, reply.text())
}

fn run_status(backend: &Backend, buddy: &str, attempt: u64) -> Option<String> {
    post_run(backend, buddy, attempt).and_then(|r| r["status"].as_str().map(str::to_owned))
}

/// 2026-12-15, the owner's persistent Astra turn: the backend restarted, the turn lived, and (a) its
/// Buddy tools died with the old endpoint, (b) its run ended `lease_expired` with the turn still
/// working, (c) the freed seat took the next delivery and failed it "is running a turn". One
/// backend SIGKILL later, all three must hold: the same endpoint answers the same bearer, the lease
/// is renewed across several leases, a message sent meanwhile waits and then runs, the run settles
/// complete from the turn's real output, and the grant is dead after.
#[tokio::test]
async fn a_buddy_turn_keeps_its_tools_its_run_and_its_queue_across_a_backend_restart() {
    let stores = Stores::new();
    stores.write_bin("claude", FAKE_BUDDY_CLAUDE);
    let mut a = Backend::start(&stores, &buddy_backend());
    let workspace = create_workspace(&a, &stores, "adopt-buddy");
    let buddy = hire(&a, &workspace, "tools");
    let request = ask(&a, &buddy, "tooluser");
    eventually("the turn mid-flight", Duration::from_secs(60), || stores.marker("tooluser.midturn"), |m| *m);
    let (url, bearer) = (stores.read_marker("tooluser.url").trim().to_string(), stores.read_marker("tooluser.auth").trim().to_string());
    let before = stores.read_marker("tooluser.before");
    assert!(before.contains("\"tools\""), "the tool call works before the restart: {before:?}\n{}", a.log());
    let grants_file = std::fs::read_dir(stores.data().join("executions"))
        .unwrap()
        .flatten()
        .find(|e| e.path().extension().is_some_and(|x| x == "grant"))
        .expect("a journaled Buddy turn leaves its grant file")
        .path();
    let grant = std::fs::read_to_string(&grants_file).unwrap();
    assert!(!grant.contains(bearer.trim_start_matches("Bearer ")), "the grant file holds a hash, never the bearer");
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&grants_file).unwrap().permissions().mode() & 0o777, 0o600);
    }

    a.kill();
    let b = Backend::start(&stores, &buddy_backend());
    eventually(
        "the turn to keep its tools",
        Duration::from_secs(10),
        || b.log(),
        |l| l.contains("[adopt] a previous backend's turn keeps its tools"),
    );
    let kept: u16 = serde_json::from_slice::<Value>(&std::fs::read(stores.data().join("buddy-mcp.json")).unwrap()).unwrap()["port"]
        .as_u64()
        .unwrap() as u16;
    assert!(url.contains(&format!(":{kept}/")), "the endpoint stayed on {url}, the file says {kept}");
    let (status, _) = mcp_call(&url, &bearer);
    assert_eq!(status, 200, "the old bearer works at the old address on the new backend:\n{}", b.log());

    // The lease is renewed by the adopting backend: three leases pass and the run is still running.
    for _ in 0..(3 * LEASE_MS / 250) {
        assert_eq!(run_status(&b, &buddy, 1).as_deref(), Some("running"), "{}", b.log());
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    assert!(post_run(&b, &buddy, 2).is_none(), "no resume of a run that never died");

    // A message sent to the Buddy's thread meanwhile queues behind the turn.
    let (_, dm) = b.api("POST", &format!("/api/buddies/{buddy}/direct"), Some(json!({})));
    let channel = dm["channelId"].as_str().expect("dm channel").to_string();
    let (status, posted) = b.api(
        "POST",
        &format!("/api/buddies/channels/{channel}/posts"),
        Some(json!({ "body": "Next. SCENARIO:second", "replyToId": request, "key": "meanwhile" })),
    );
    assert_eq!(status, 201, "{posted}");
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(spawned(&stores, "second"), 0, "a second turn started beside the adopted one");

    // The turn makes one more tool call after the restart and finishes.
    stores.touch_marker("tooluser.go");
    eventually("the adopted turn to exit", Duration::from_secs(20), || stores.marker("tooluser.exited"), |m| *m);
    eventually("the adopted run to complete", Duration::from_secs(30), || run_status(&b, &buddy, 1), |s| s.as_deref() == Some("complete"));
    assert_eq!(stores.read_marker("tooluser.after"), before, "the same tools answered after the restart");
    eventually("the queued message to run after the turn", Duration::from_secs(30), || spawned(&stores, "second"), |n| *n == 1);
    assert!(!b.log().contains("lost its lease"), "{}", b.log());
    let (_, posts) = b.api("GET", &format!("/api/buddies/channels/{channel}/posts"), None);
    assert!(!posts.to_string().contains("Couldn"), "no 'Couldn't reply' notice: {posts}");

    // Settled: the grant is dead (the token is readable by the agent's shell) and nothing is left.
    let (status, _) = mcp_call(&url, &bearer);
    assert_eq!(status, 401, "a settled turn's grant is revoked");
    eventually(
        "the journal and grant file to go",
        Duration::from_secs(10),
        || journals(&stores),
        |j| !j.iter().any(|f| f.starts_with(grants_file.file_stem().unwrap().to_str().unwrap())),
    );
}
