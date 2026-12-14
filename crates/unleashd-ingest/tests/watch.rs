//! The watcher end to end: a real FSEvents + kqueue watch on a temp root, appends timed from the
//! write to the committed `Changes` event.

mod common;

use common::*;
use serde_json::json;
use std::sync::mpsc::channel;
use std::time::{Duration, Instant};
use unleashd_ingest::model::{Format, Root};
use unleashd_ingest::watch::{self, IngestEvent};

fn user(text: &str) -> String {
    format!("{}\n", json!({ "type": "user", "timestamp": "2026-09-22T00:00:00.000Z", "cwd": "/w", "message": { "content": text } }))
}

/// Regression guard for the fixed 50 ms settle window (T12: append → onChange p50 68–74 ms, every
/// append waited the window out) and for FSEvents-only watching (~10–20 ms before the batch even
/// starts). A growing file is watched directly and a batch closes 2 ms after its last event, so the
/// median stays in single-digit milliseconds; the bound leaves room for a loaded machine.
#[test]
fn appends_reach_on_change_within_single_digit_ms() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("claude");
    let file = root.join("-w").join("s.jsonl");
    write(&file, &user("first"));
    let (tx, rx) = channel();
    let (handle, _) = watch::start(
        vec![Root { format: Format::Claude, path: root.to_string_lossy().into_owned() }],
        dir.path().join("ingest.sqlite"),
        move |e| {
            if let IngestEvent::Changes(c) = e
                && !c.session_ids.is_empty()
            {
                let _ = tx.send(Instant::now());
            }
        },
    )
    .unwrap();
    while rx.recv_timeout(Duration::from_millis(200)).is_ok() {} // the initial scan's commits
    let mut latencies = Vec::new();
    for n in 0..9 {
        let wrote = Instant::now();
        append(&file, &user(&format!("append {n}")));
        let seen = rx.recv_timeout(Duration::from_secs(5)).expect("append delivered");
        latencies.push(seen.duration_since(wrote));
        // Let the FSEvents copy of this write arrive and find the file unchanged.
        std::thread::sleep(Duration::from_millis(60));
        while rx.try_recv().is_ok() {}
    }
    handle.stop();
    latencies.sort();
    let median = latencies[latencies.len() / 2];
    eprintln!("append → onChange: {latencies:?}");
    assert!(median < Duration::from_millis(30), "append → onChange median {median:?} (all {latencies:?})");
}

/// Codex rolls an old rollout to `.jsonl.zst` while the watcher runs: the plain file's bytes become
/// the compressed ones and the file is renamed. One session must survive the rename with every
/// message, and the watcher must report it. Guard for the in-place rename the engine test only
/// simulates by calling `changed` itself.
#[test]
fn a_rollout_renamed_to_zst_while_watched_stays_one_session() {
    let dir = tempfile::tempdir().unwrap();
    let id = "01a14b64-cef5-7b50-a333-7823c702469f";
    let line = |kind: &str, payload: serde_json::Value| {
        format!("{}\n", json!({ "timestamp": "2026-09-10T07:00:00.000Z", "type": kind, "payload": payload }))
    };
    let user = |text: &str| {
        line("response_item", json!({ "type": "message", "role": "user", "content": [{ "type": "input_text", "text": text }] }))
    };
    let text = line("session_meta", json!({ "id": id, "cwd": "/w" })) + &user("before") + &user("after");
    let root = dir.path().join("codex");
    let plain = root.join(format!("2026/09/10/rollout-2026-09-10T07-00-00-{id}.jsonl"));
    write(&plain, &text);
    let db = dir.path().join("ingest.sqlite");
    let (tx, rx) = channel();
    let (handle, _) = watch::start(vec![Root { format: Format::Codex, path: root.to_string_lossy().into_owned() }], db.clone(), move |e| {
        if let IngestEvent::Changes(c) = e {
            let _ = tx.send(c);
        }
    })
    .unwrap();
    while rx.recv_timeout(Duration::from_millis(200)).is_ok() {} // the initial scan's commits
    let packed = ruzstd::encoding::compress_to_vec(text.as_bytes(), ruzstd::encoding::CompressionLevel::Fastest);
    std::fs::write(&plain, packed).unwrap();
    std::fs::rename(&plain, plain.with_extension("jsonl.zst")).unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    let listed = loop {
        let _ = rx.recv_timeout(Duration::from_millis(200));
        let rows = unleashd_ingest::store::Reader::open(&db).unwrap().list_sessions(0).unwrap().1;
        if rows.iter().any(|r| r.source_path.ends_with(".jsonl.zst")) || Instant::now() > deadline {
            break rows;
        }
    };
    handle.stop();
    let summary: Vec<(String, u32)> = listed.iter().map(|r| (r.session_id.clone(), r.message_count)).collect();
    assert_eq!(summary, [(id.to_string(), 2)], "one session, both messages, after the rename: {listed:?}");
    assert!(listed[0].source_path.ends_with(".jsonl.zst"), "{}", listed[0].source_path);
}
