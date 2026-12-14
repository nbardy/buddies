//! Guard for SQLite lock ownership (Node era: `server/test/sqlite-locks.test.ts`, deleted in
//! 1f40427; rule: docs/patterns.md#store-descriptor-isolation).
//!
//! Incident 2026-09-30, two live SIGBUS deaths: the uploads GC read every file under the app data
//! and Buddies directories, the SQLite stores included, from inside the backend. POSIX locks belong
//! to the process, so each `close()` released the stores' locks; the next outside opener then
//! believed it was alone, reset the -shm the backend had mapped (SIGBUS) and, on close,
//! checkpointed and deleted the backend's WAL. This boots the real backend on temp stores, lets it
//! write, then opens every store from this (second) process: with the locks held, that opener must
//! leave the WAL and -shm alone.
//!
//! The Rust backend has no uploads GC (nothing scans the data directory); what stays guarded is the
//! outcome: whatever the backend does, it keeps a connection per store open.

mod common;

use common::*;
use std::path::Path;

fn size(file: &str) -> Option<u64> {
    std::fs::metadata(file).ok().map(|m| m.len())
}

fn sidecars(store: &Path) -> (Option<u64>, Option<u64>) {
    (size(&format!("{}-wal", store.display())), size(&format!("{}-shm", store.display())))
}

#[tokio::test]
async fn the_live_backend_keeps_its_sqlite_locks() {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options::default());
    // Make every store carry real traffic: a conversation (records, ingest list), a Buddy (buddies).
    let mut ws = Ws::open(&backend).await;
    ws.hello().await;
    ws.send(create_chat("c", "locks-chat", &stores.workspace(), None)).await;
    ws.until("created", |f| f["type"] == "ack").await;
    let workspace = create_workspace(&backend, &stores, "Locks");
    hire(&backend, &workspace, "locker");

    let all = [
        stores.data().join("ingest-v1.sqlite"),
        stores.data().join("records-v1.sqlite"),
        stores.data().join("attempts-v1.sqlite"),
        stores.buddies().join("buddies-v3.sqlite"),
    ];
    for store in &all {
        let (wal, shm) = sidecars(store);
        assert!(wal.is_some() && shm.is_some(), "{}: the backend holds no open WAL connection", store.display());

        // A read-write outside connection, like the sqlite3 CLI. Were it the only lock holder it
        // would re-initialise -shm on open and checkpoint + delete the WAL on close.
        let outside = rusqlite::Connection::open(store).expect("outside open");
        let tables: i64 = outside.query_row("SELECT count(*) FROM sqlite_master", [], |r| r.get(0)).expect("outside read");
        assert!(tables > 0);
        drop(outside);

        // The backend may append meanwhile, so "kept" is: still present and no smaller.
        let (wal_after, shm_after) = sidecars(store);
        let kept = |before: Option<u64>, after: Option<u64>| matches!((before, after), (Some(b), Some(a)) if a >= b);
        assert!(
            kept(wal, wal_after) && kept(shm, shm_after),
            "{}: an outside opener found no lock held by the backend (before {:?}, after {:?})",
            store.display(),
            (wal, shm),
            (wal_after, shm_after)
        );
    }
    drop(ws);
}
