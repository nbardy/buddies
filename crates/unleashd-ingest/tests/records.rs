//! Conversation records (T23a): compare-and-set under a real two-writer race, the query-plan
//! guard, and the two behaviours config-store.ts carried incident comments for. The one-time importer
//! and its tests were deleted after the 2026-09-27 swap (last at 03fc931).

use rusqlite::Connection;
use std::sync::{Arc, Barrier};
use unleashd_ingest::model::Provider;
use unleashd_ingest::records::*;

const T0: i64 = 1_790_000_000_000;

fn config(model: &str) -> ConversationConfig {
    ConversationConfig {
        provider: Provider::Codex,
        model: ModelSelection::Explicit { model_id: model.into(), exact: false },
        reasoning: ReasoningSelection::Default,
    }
}

fn resolved(model: &str) -> ResolvedExecutionConfig {
    ResolvedExecutionConfig { provider: Provider::Codex, model_id: model.into(), reasoning_effort: Some("high".into()) }
}

fn binding(session: &str) -> SessionBinding {
    SessionBinding { provider: Provider::Codex, session_id: session.into(), buddy_audience_key: None, latest_usage: None }
}

fn new_record(id: &str) -> NewRecord {
    NewRecord {
        conversation_id: id.into(),
        kind: ConversationKind::Chat,
        session_bindings: vec![],
        current_session: Some(binding(&format!("{id}-s1"))),
        working_directory: Some("/work".into()),
        creation: None,
        config: config("gpt-a"),
        last_resolved_config: Some(resolved("gpt-a")),
        provenance: Provenance::User,
    }
}

fn set(id: &str, expected: i64, model: &str) -> SetConfig {
    SetConfig {
        conversation_id: id.into(),
        expected_config_revision: expected,
        config: config(model),
        last_resolved_config: resolved(model),
        provenance: None,
    }
}

#[test]
fn set_config_is_compare_and_set_across_two_racing_writers() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("records.sqlite");
    let mut a = Records::open(&db).unwrap();
    assert!(matches!(a.create(new_record("c1"), T0).unwrap(), CreateOutcome::Created { .. }));

    // Two connections (the shape of two processes), released together on the same revision.
    let rounds = 40;
    let b = Arc::new(std::sync::Mutex::new(Records::open(&db).unwrap()));
    let a = Arc::new(std::sync::Mutex::new(a));
    for round in 0..rounds {
        let barrier = Arc::new(Barrier::new(2));
        let spawn = |records: Arc<std::sync::Mutex<Records>>, model: &'static str| {
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                let mut records = records.lock().unwrap();
                barrier.wait();
                records.set_config(set("c1", round, model), T0 + round).unwrap()
            })
        };
        let (x, y) = (spawn(a.clone(), "gpt-x"), spawn(b.clone(), "gpt-y"));
        let outcomes = [x.join().unwrap(), y.join().unwrap()];
        let committed: Vec<_> =
            outcomes.iter().filter_map(|o| if let SetConfigOutcome::Committed { record } = o { Some(record) } else { None }).collect();
        let conflicts: Vec<_> = outcomes
            .iter()
            .filter_map(|o| if let SetConfigOutcome::RevisionConflict { current } = o { Some(current) } else { None })
            .collect();
        assert_eq!((committed.len(), conflicts.len()), (1, 1), "round {round}: exactly one writer wins: {outcomes:?}");
        // The loser is handed the winner's record, not a stale read.
        assert_eq!(conflicts[0], committed[0]);
        assert_eq!(committed[0].config_revision, round + 1);
    }
    let reader = Records::open(&db).unwrap();
    let last = reader.get("c1").unwrap().unwrap();
    assert_eq!((last.config_revision, last.record_revision), (rounds, rounds));

    // A stale expectation, a tombstone and a missing id are typed outcomes, not errors.
    let mut w = b.lock().unwrap();
    assert!(
        matches!(w.set_config(set("c1", 0, "gpt-z"), T0).unwrap(), SetConfigOutcome::RevisionConflict { current } if current.config_revision == rounds)
    );
    assert!(w.mark_deleted("c1", T0).unwrap());
    assert!(matches!(w.set_config(set("c1", rounds, "gpt-z"), T0).unwrap(), SetConfigOutcome::Tombstoned { .. }));
    assert!(matches!(w.set_config(set("nope", 0, "gpt-z"), T0).unwrap(), SetConfigOutcome::Missing));
    assert!(matches!(w.create(new_record("c1"), T0).unwrap(), CreateOutcome::Exists { .. }));
}

#[test]
fn rebinding_the_same_session_keeps_its_usage_and_a_new_session_starts_fresh() {
    // config-store.ts: "Re-binding the SAME session (an audience-key change) must not discard its
    // measured usage" — the context meter would drop to zero on every Buddy audience change.
    let dir = tempfile::tempdir().unwrap();
    let mut r = Records::open(&dir.path().join("r.sqlite")).unwrap();
    r.create(new_record("c1"), T0).unwrap();
    let usage = ProviderTurnUsage {
        context_tokens: 1000,
        output_tokens: 10,
        cached_input_tokens: None,
        cache_write_tokens: None,
        context_window: None,
        observed_at: "2026-09-25T10:00:00.000Z".into(),
    };
    r.set_current_session_usage("c1", "c1-s1", usage.clone(), T0).unwrap();
    // A late usage write for a session that is not current is dropped.
    let late = r.set_current_session_usage("c1", "other", usage.clone(), T0).unwrap().unwrap();
    assert_eq!(late.current_session.as_ref().unwrap().session_id, "c1-s1");

    let rebound = SessionBinding { buddy_audience_key: Some("aud-2".into()), ..binding("c1-s1") };
    let same = r.set_current_session("c1", rebound, T0).unwrap().unwrap();
    assert_eq!(same.current_session.as_ref().unwrap().latest_usage, Some(usage));
    assert_eq!(same.current_session.as_ref().unwrap().buddy_audience_key.as_deref(), Some("aud-2"));

    let moved = r.set_current_session("c1", binding("c1-s2"), T0).unwrap().unwrap();
    assert_eq!(moved.current_session.as_ref().unwrap().latest_usage, None);
    assert_eq!(moved.session_bindings.iter().map(|b| b.session_id.as_str()).collect::<Vec<_>>(), ["c1-s1"]);
    // Both sessions resolve to the conversation through the index.
    for s in ["c1-s1", "c1-s2"] {
        assert_eq!(r.find_by_session(Provider::Codex, s).unwrap().unwrap().conversation_id, "c1");
    }
}

#[test]
fn the_first_message_lease_is_exclusive_for_fifteen_seconds() {
    // Two dispatchers must not both deliver a creation message; a crashed one must not strand it.
    let dir = tempfile::tempdir().unwrap();
    let mut r = Records::open(&dir.path().join("r.sqlite")).unwrap();
    let input = NewRecord {
        creation: Some(ConversationCreation { initial_message: Some("hello".into()), ..Default::default() }),
        ..new_record("c1")
    };
    r.create(input, T0).unwrap();
    assert!(r.claim_initial_message_dispatch("c1", "tok-a", T0).unwrap().is_some());
    assert!(r.claim_initial_message_dispatch("c1", "tok-b", T0 + 14_999).unwrap().is_none(), "lease held");
    assert!(r.claim_initial_message_dispatch("c1", "tok-b", T0 + 15_000).unwrap().is_some(), "an expired lease is re-claimable");
    assert!(r.complete_initial_message_dispatch("c1", "tok-a", T0 + 15_001).unwrap().is_none(), "the old holder lost it");
    let done = r.complete_initial_message_dispatch("c1", "tok-b", T0 + 15_002).unwrap().unwrap();
    let creation = done.creation.unwrap();
    assert_eq!(creation.initial_message_dispatched_at.as_deref(), Some("2026-09-21T14:13:35.002Z"), "formatted as Date.toISOString");
    assert_eq!((creation.initial_message_dispatch_claim_token, creation.initial_message_dispatch_claimed_at), (None, None));
    assert!(r.claim_initial_message_dispatch("c1", "tok-c", T0 + 99_999).unwrap().is_none(), "delivered once");
}

#[test]
fn a_fork_summary_carries_its_lineage_before_any_transcript_exists() {
    // The list's bare row reads `resumedFrom` from the summary; the 2026-12 port dropped it, so a
    // fresh fork showed no lineage until its transcript landed. Guard: this test (SUMMARY_ROWS column 13).
    let dir = tempfile::tempdir().unwrap();
    let mut r = Records::open(&dir.path().join("r.sqlite")).unwrap();
    let fork = NewRecord {
        creation: Some(ConversationCreation { resumed_from_conversation_id: Some("c0".into()), ..Default::default() }),
        ..new_record("c1")
    };
    r.create(fork, T0).unwrap();
    r.create(new_record("c2"), T0).unwrap();
    let mut summaries = r.list_summaries().unwrap();
    summaries.sort_by(|a, b| a.conversation_id.cmp(&b.conversation_id));
    let lineage: Vec<Option<&str>> = summaries.iter().map(|s| s.resumed_from_conversation_id.as_deref()).collect();
    assert_eq!(lineage, [Some("c0"), None]);
}

#[test]
fn two_connections_open_a_new_file_at_once() {
    // Regression (T23b): concurrent opens of a fresh file raced on the WAL switch and the schema
    // row, and one failed (`database is locked` / `UNIQUE constraint failed: meta.key`).
    for _ in 0..50 {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("r.sqlite");
        let barrier = Arc::new(Barrier::new(8));
        let opens: Vec<_> = (0..8)
            .map(|_| {
                let (db, barrier) = (db.clone(), barrier.clone());
                std::thread::spawn(move || {
                    barrier.wait();
                    Records::open(&db).map(|_| ())
                })
            })
            .collect();
        for open in opens {
            open.join().unwrap().unwrap();
        }
    }
}

#[test]
fn no_record_read_or_write_scans_a_table() {
    // Pattern: fix-guards (docs/patterns.md#fix-guards). config-store.ts read all ~7,800 files
    // (42 MB, ~3.2 s) on a lookup miss; a by-session lookup that scans would bring that back.
    let dir = tempfile::tempdir().unwrap();
    let mut r = Records::open(&dir.path().join("r.sqlite")).unwrap();
    for i in 0..50 {
        r.create(new_record(&format!("c{i}")), T0).unwrap();
    }
    Connection::open(dir.path().join("r.sqlite")).unwrap().execute_batch("ANALYZE").unwrap();
    for (query, plan) in r.plans().unwrap() {
        for step in &plan {
            assert!(!step.starts_with("SCAN"), "full scan in `{query}`: {plan:?}");
        }
    }
}

#[test]
fn records_and_the_ingest_store_share_one_file_without_interfering() {
    // T23b may keep one file for backups; both schemas must open in either order and keep their data.
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("unleashd.sqlite");
    let mut records = Records::open(&db).unwrap();
    records.create(new_record("c1"), T0).unwrap();
    let writer = unleashd_ingest::store::Writer::open(&db).unwrap();
    assert_eq!(writer.rev().unwrap(), 0);
    drop(writer);
    let reopened = Records::open(&db).unwrap();
    assert_eq!(reopened.get("c1").unwrap().unwrap().conversation_id, "c1");
    assert!(unleashd_ingest::store::Reader::open(&db).unwrap().list_sessions(0).unwrap().1.is_empty());
}

// Step 6 (durable owner messages). A pending owner message is a row from the moment it is sent.
#[test]
fn pending_inputs_keep_order_survive_a_reopen_and_settle_once() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("r.sqlite");
    let mut r = Records::open(&db).unwrap();
    r.create(new_record("c1"), T0).unwrap();
    assert!(r.put_input("c1", "m1", "{}", "2026-10-07T00:00:01.000Z").unwrap());
    assert!(r.put_input("c1", "m2", "{}", "2026-10-07T00:00:02.000Z").unwrap());
    assert!(r.put_input("c1", "m3", "{}", "2026-10-07T00:00:03.000Z").unwrap());
    assert!(!r.put_input("c1", "m3", "{}", "later").unwrap(), "a retried id is not queued twice");
    assert!(!r.put_input("nope", "mx", "{}", "t").unwrap(), "no conversation, no row");
    assert!(r.promote_input("m3").unwrap());
    assert!(r.mark_input_executing("m3", "2026-10-07T00:00:09.000Z").unwrap());
    assert!(!r.promote_input("m3").unwrap(), "an executing message does not move");
    drop(r);

    // A new backend: the same rows, same order, executing stamp kept.
    let mut r = Records::open(&db).unwrap();
    let rows = r.list_inputs("c1").unwrap();
    assert_eq!(rows.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["m3", "m1", "m2"]);
    assert_eq!(rows[0].executing_at.as_deref(), Some("2026-10-07T00:00:09.000Z"));
    assert_eq!(r.conversations_with_inputs().unwrap(), ["c1"]);
    assert!(r.settle_input("m1").unwrap());
    assert!(!r.settle_input("m1").unwrap(), "a row settles exactly once");
    r.purge("c1").unwrap();
    assert!(r.list_inputs("c1").unwrap().is_empty(), "deleting the conversation takes its messages");
}

// Step 6 migration: a live-shaped v2 file (records, no `conversation_input`) is copied at v2, then
// opened at v3 with every record intact. Without the copy an older build could not come back.
#[test]
fn a_v2_file_is_copied_then_migrated_with_its_records_intact() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("conversation-records.sqlite");
    let mut r = Records::open(&db).unwrap();
    for i in 0..5 {
        r.create(new_record(&format!("c{i}")), T0).unwrap();
    }
    drop(r);
    let conn = Connection::open(&db).unwrap();
    conn.execute_batch("DROP TABLE conversation_input; UPDATE meta SET value = 2 WHERE key = 'records_schema'").unwrap();
    let count = |c: &Connection, table: &str| c.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get::<_, i64>(0)).unwrap();
    let before = (count(&conn, "conversation_record"), count(&conn, "conversation_session"));
    drop(conn);
    assert_eq!(before, (5, 5));

    let r = Records::open(&db).unwrap();
    let conn = Connection::open(&db).unwrap();
    let version: i64 = conn.query_row("SELECT value FROM meta WHERE key = 'records_schema'", [], |r| r.get(0)).unwrap();
    assert_eq!(version, 3);
    assert_eq!((count(&conn, "conversation_record"), count(&conn, "conversation_session")), before, "no record lost");
    assert_eq!(count(&conn, "conversation_input"), 0);
    assert_eq!(r.get("c3").unwrap().unwrap().conversation_id, "c3");

    let backups: Vec<_> = std::fs::read_dir(dir.path())
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.to_string_lossy().contains(".before-input-v3.records-v2."))
        .collect();
    assert_eq!(backups.len(), 1, "exactly one pre-migration copy");
    let copy = Connection::open(&backups[0]).unwrap();
    let old: i64 = copy.query_row("SELECT value FROM meta WHERE key = 'records_schema'", [], |r| r.get(0)).unwrap();
    assert_eq!((old, count(&copy, "conversation_record")), (2, 5), "the copy is the old schema with every record");
    drop(r);
    Records::open(&db).unwrap();
    let copies = std::fs::read_dir(dir.path())
        .unwrap()
        .filter(|e| e.as_ref().unwrap().path().to_string_lossy().ends_with(".sqlite") && e.as_ref().unwrap().path() != db)
        .count();
    assert_eq!(copies, 1, "a current file takes no further copy");
}

#[test]
fn invalidating_a_missing_session_survives_reopen_and_preserves_history() {
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("records.sqlite");
    {
        let mut r = Records::open(&db).unwrap();
        r.create(new_record("c1"), T0).unwrap();
        r.invalidate_current_session("c1", "c1-s1", T0).unwrap();
    }
    let mut r = Records::open(&db).unwrap();
    let record = r.get("c1").unwrap().unwrap();
    assert!(record.current_session.is_none());
    assert_eq!(record.session_bindings, vec![binding("c1-s1")]);
    assert!(r.find_by_session(Provider::Codex, "c1-s1").unwrap().is_some());
    r.set_current_session("c1", binding("c1-s2"), T0).unwrap();
    let current = r.invalidate_current_session("c1", "c1-s1", T0).unwrap().unwrap();
    assert_eq!(current.current_session, Some(binding("c1-s2")));
}

fn buddy_kind() -> ConversationKind {
    let context: BuddyContext = serde_json::from_value(serde_json::json!({ "buddyId": "b1", "workspaceId": "w1" })).unwrap();
    ConversationKind::Buddy { context, visibility: BuddyVisibility::Foreground }
}

fn discovered(id: &str, session: &str) -> NewRecord {
    NewRecord { current_session: Some(binding(session)), provenance: Provenance::ExternalDiscovered, ..new_record(id) }
}

fn bytes_of(path: &std::path::Path) -> (Vec<u8>, Option<Vec<u8>>) {
    let wal = std::fs::read(format!("{}-wal", path.display())).ok();
    (std::fs::read(path).unwrap(), wal)
}

/// A Node-era store (same crate, same schema) and the Rust server's fresh one after discovery.
fn legacy_and_current(dir: &std::path::Path) -> (std::path::PathBuf, Records, std::path::PathBuf, Records) {
    let legacy_path = dir.join("conversation-records.sqlite");
    let mut legacy = Records::open(&legacy_path).unwrap();
    legacy.create(new_record("done-chat"), T0).unwrap();
    legacy.set_done("done-chat", true, T0 + 1).unwrap();
    legacy.create(NewRecord { kind: buddy_kind(), current_session: Some(binding("buddy-s")), ..new_record("buddy-conv") }, T0).unwrap();
    legacy.create(new_record("gone"), T0).unwrap();
    legacy.mark_deleted("gone", T0 + 1).unwrap();
    legacy.create(new_record("queued"), T0).unwrap();
    assert!(legacy.put_input("queued", "in-1", "{}", "2026-01-01T00:00:00.000Z").unwrap());
    legacy.create(new_record("owner-collides"), T0).unwrap();

    let current_path = dir.join("records-v1.sqlite");
    let mut current = Records::open(&current_path).unwrap();
    // Discovery re-listed the Buddy conversation under its session id, and the deleted one too.
    current.create(discovered("buddy-s", "buddy-s"), T0 + 5).unwrap();
    current.create(discovered("gone", "gone-s1"), T0 + 5).unwrap();
    current.create(discovered("unrelated", "unrelated-s"), T0 + 5).unwrap();
    current.create(new_record("owner-collides"), T0 + 5).unwrap();
    current.set_done("owner-collides", true, T0 + 6).unwrap();
    (legacy_path, legacy, current_path, current)
}

#[test]
fn legacy_records_import_once_with_done_kinds_and_discovered_duplicates_folded() {
    let dir = tempfile::tempdir().unwrap();
    // `_legacy` stays open: its writes sit in the WAL, so the import must read a clone of both.
    let (legacy_path, _legacy, current_path, mut current) = legacy_and_current(dir.path());
    let before = bytes_of(&legacy_path);
    assert!(before.1.is_some(), "the legacy writes are in its WAL");

    let LegacyImport::Imported(counts) = current.import_legacy(&current_path, &legacy_path).unwrap() else {
        panic!("first boot imports");
    };
    assert_eq!((counts.records, counts.folded, counts.inputs), (4, 2, 1));
    assert_eq!(counts.kept_existing, vec!["owner-collides".to_string()]);
    assert!(counts.rejected.is_empty());
    assert!(counts.backup.exists() && counts.backup.to_string_lossy().contains("records-v1.pre-legacy-import-"));
    let backup = Records::open(&counts.backup).unwrap();
    assert_eq!(backup.list_summaries().unwrap().len(), 4, "the pre-import copy holds the store as it was");

    let summaries = current.list_summaries().unwrap();
    let by_id = |id: &str| summaries.iter().find(|s| s.conversation_id == id);
    assert!(by_id("done-chat").unwrap().done, "a legacy done record is listed done");
    assert_eq!(by_id("buddy-conv").unwrap().kind, buddy_kind(), "the legacy Buddy kind survives");
    assert!(by_id("buddy-s").is_none(), "the discovered duplicate is folded into the legacy id");
    assert_eq!(current.find_by_session(Provider::Codex, "buddy-s").unwrap().unwrap().conversation_id, "buddy-conv");
    assert_eq!(by_id("gone").unwrap().status, RecordStatus::Deleted, "a deletion is not resurrected");
    assert_eq!(by_id("gone").unwrap().provenance, Provenance::User);
    assert!(by_id("unrelated").is_some(), "a discovered record no legacy record claims stays");
    assert!(by_id("owner-collides").unwrap().done, "an owner-made record keeps its id over a legacy one");
    assert_eq!(current.list_inputs("queued").unwrap().len(), 1, "queued owner messages come along");
    assert_eq!(bytes_of(&legacy_path), before, "the legacy file is never written");
    assert!(!dir.path().join("records-v1.legacy-import").exists(), "the scratch clone is removed");

    // Second boot: a no-op, no second copy, even with a new discovered duplicate around.
    current.create(discovered("late", "late-s"), T0 + 9).unwrap();
    assert_eq!(current.import_legacy(&current_path, &legacy_path).unwrap(), LegacyImport::AlreadyImported);
    drop(current);
    let mut reopened = Records::open(&current_path).unwrap();
    assert_eq!(reopened.import_legacy(&current_path, &legacy_path).unwrap(), LegacyImport::AlreadyImported);
    assert_eq!(reopened.list_summaries().unwrap().len(), summaries.len() + 1);
    let copies = std::fs::read_dir(dir.path())
        .unwrap()
        .filter(|e| {
            let name = e.as_ref().unwrap().file_name().to_string_lossy().into_owned();
            name.contains("pre-legacy-import") && name.ends_with(".sqlite")
        })
        .count();
    assert_eq!(copies, 1, "one pre-import copy");
    assert_eq!(bytes_of(&legacy_path), before);
}

#[test]
fn an_absent_legacy_file_imports_nothing_and_a_foreign_schema_commits_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let current_path = dir.path().join("records-v1.sqlite");
    let mut current = Records::open(&current_path).unwrap();
    let legacy_path = dir.path().join("conversation-records.sqlite");
    assert_eq!(current.import_legacy(&current_path, &legacy_path).unwrap(), LegacyImport::Absent);

    let foreign = Connection::open(&legacy_path).unwrap();
    foreign
        .execute_batch("CREATE TABLE meta (key TEXT PRIMARY KEY, value INTEGER NOT NULL); INSERT INTO meta VALUES ('records_schema', 9);")
        .unwrap();
    drop(foreign);
    assert!(matches!(current.import_legacy(&current_path, &legacy_path), Err(RecordsError::Schema(_, 9))));
    let meta: i64 = Connection::open(&current_path)
        .unwrap()
        .query_row("SELECT count(*) FROM meta WHERE key = 'legacy_records_imported'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(meta, 0, "a failed import is retried next boot");
    assert!(matches!(current.import_legacy(&current_path, &legacy_path), Err(RecordsError::Schema(_, 9))));
    let copies = std::fs::read_dir(dir.path())
        .unwrap()
        .filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().contains("pre-legacy-import"))
        .count();
    assert_eq!(copies, 0, "a failed import leaves no pre-import copy behind, boot after boot");
}

// Guard: a failed turn's text lives in `conversation_note` (the transcript cannot hold it); notes
// keep their write order and anchors across a reopen, and a missing conversation takes none.
#[test]
fn notes_persist_in_order_across_a_reopen() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("r.sqlite");
    let mut r = Records::open(&path).unwrap();
    r.create(new_record("c1"), T0).unwrap();
    r.add_notes("c1", 0, &[("user", "hello"), ("system", "spawn failed")], 5).unwrap();
    r.add_notes("c1", 3, &[("system", "again")], 9).unwrap();
    r.add_notes("nope", 0, &[("system", "lost")], 9).unwrap();
    drop(r);
    let r = Records::open(&path).unwrap();
    let notes: Vec<(u32, String, String)> = r.list_notes("c1").unwrap().into_iter().map(|n| (n.anchor, n.role, n.text)).collect();
    assert_eq!(
        notes,
        [(0, "user".into(), "hello".into()), (0, "system".into(), "spawn failed".into()), (3, "system".into(), "again".into())]
    );
    assert!(r.list_notes("nope").unwrap().is_empty());
}
