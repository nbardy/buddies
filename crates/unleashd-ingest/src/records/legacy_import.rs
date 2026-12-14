//! One-time import of the Node server's records (`conversation-records.sqlite`) into this store.
//!
//! Pattern: fix-guards (docs/patterns.md#fix-guards). The Rust server (1f40427) opened a fresh
//! `records-v1.sqlite` and never read the Node-era file: 26,428 records (664 done, every Buddy and
//! Builder kind, configs, 10 deletions) vanished from the list, Buddy conversations re-listed as
//! plain chats under their session ids, and deleted ones came back through discovery.
//! Guards: the `legacy_*` tests in tests/records.rs.
//!
//! Non-destructive by construction:
//! - the legacy file is never opened: a clone of it (main file + WAL) next to the store is
//!   attached, read and removed, so the original stays the backup, byte for byte;
//! - before the merge this store is copied to `<stem>.pre-legacy-import-<unix>.sqlite`;
//! - the merge and the `legacy_records_imported` meta key commit in ONE transaction, so an
//!   interrupted import leaves nothing and the next boot redoes it; a finished one never reruns.
//!
//! Merge rule: a legacy record is the conversation the owner knew. A record here that is
//! `external_discovered` (made by this server's discovery since the cutover) and shares the
//! legacy record's id or one of its (provider, session id) bindings is dropped, so the legacy id
//! wins. Any other record here (made by the owner since the cutover) is kept over a legacy one
//! with the same id. Rows are copied verbatim (the files share schema 3, both written by this
//! crate); each imported row is then decoded, and one that no longer decodes is dropped and named
//! in `rejected`, never allowed to break the whole list.

use super::store::{Records, RecordsError, Result, load};
use rusqlite::{OptionalExtension, TransactionBehavior};
use std::path::{Path, PathBuf};

const DONE_KEY: &str = "legacy_records_imported";

#[derive(Debug, PartialEq, Eq)]
pub enum LegacyImport {
    /// No legacy file beside the store (a fresh install).
    Absent,
    /// A previous boot finished the import (meta `legacy_records_imported`).
    AlreadyImported,
    Imported(LegacyImportCounts),
}

#[derive(Debug, PartialEq, Eq)]
pub struct LegacyImportCounts {
    pub records: usize,
    pub sessions: usize,
    pub inputs: usize,
    /// Discovered records here that a legacy record replaced.
    pub folded: usize,
    /// Ids of legacy records skipped because an owner-made record here holds the same id (a
    /// stable Buddy thread id the Rust server re-created, say). Named so boot logs each one.
    pub kept_existing: Vec<String>,
    /// Legacy records that no longer decode, with the reason; dropped from the import.
    pub rejected: Vec<(String, String)>,
    /// The copy of this store taken before the merge.
    pub backup: PathBuf,
}

impl Records {
    /// Merge `legacy` into this store once. `store_path` is this store's own file (it names the
    /// pre-import copy and the scratch clone of the legacy file).
    pub fn import_legacy(&mut self, store_path: &Path, legacy: &Path) -> Result<LegacyImport> {
        if self.legacy_imported()? {
            return Ok(LegacyImport::AlreadyImported);
        }
        if !legacy.exists() {
            return Ok(LegacyImport::Absent);
        }
        let backup = sibling(store_path, &format!("pre-legacy-import-{}.sqlite", chrono::Utc::now().timestamp()));
        // VACUUM INTO: one consistent file including this store's WAL, taken outside any
        // transaction (the statement refuses one).
        self.conn.execute("VACUUM INTO ?1", [backup.to_string_lossy().into_owned()])?;

        let scratch = sibling(store_path, "legacy-import");
        let _ = std::fs::remove_dir_all(&scratch);
        std::fs::create_dir_all(&scratch)?;
        let clone = scratch.join("conversation-records.sqlite");
        let outcome = clone_with_wal(legacy, &clone).and_then(|()| {
            self.conn.execute("ATTACH DATABASE ?1 AS legacy", [clone.to_string_lossy().into_owned()])?;
            let merged = self.merge(backup.clone());
            // DETACH refuses inside a transaction; `merge` has committed or rolled back by now.
            let detached = self.conn.execute("DETACH DATABASE legacy", []);
            let outcome = merged?;
            detached?;
            Ok(outcome)
        });
        let _ = std::fs::remove_dir_all(&scratch);
        // Fix-guard: a failed import is retried every boot, and each retry took a fresh copy, so a
        // permanent failure (a foreign schema) grew one store-sized file per boot. Nothing was
        // written, so the copy is not needed.
        // Guard: `an_absent_legacy_file_imports_nothing_and_a_foreign_schema_commits_nothing`.
        if !matches!(outcome, Ok(LegacyImport::Imported(_))) {
            let _ = std::fs::remove_file(&backup);
        }
        outcome
    }

    fn legacy_imported(&self) -> Result<bool> {
        let found: Option<i64> = self.conn.query_row("SELECT value FROM meta WHERE key = ?1", [DONE_KEY], |r| r.get(0)).optional()?;
        Ok(found.is_some())
    }

    fn merge(&mut self, backup: PathBuf) -> Result<LegacyImport> {
        let version: Option<i64> =
            self.conn.query_row("SELECT value FROM legacy.meta WHERE key = 'records_schema'", [], |r| r.get(0)).optional()?;
        // 2 differs from 3 only by the added tables (store.rs), which are checked one by one.
        if !matches!(version, Some(2 | 3)) {
            return Err(RecordsError::Schema("legacy conversation-records.sqlite".into(), version.unwrap_or(0)));
        }
        let has_table = |name: &str| -> Result<bool> {
            let q = "SELECT EXISTS(SELECT 1 FROM legacy.sqlite_schema WHERE type = 'table' AND name = ?1)";
            Ok(self.conn.query_row(q, [name], |r| r.get(0))?)
        };
        let (has_inputs, has_rejects) = (has_table("conversation_input")?, has_table("conversation_record_reject")?);
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        // Re-checked under the write lock: a second server booting at once may have finished it.
        let done: Option<i64> = tx.query_row("SELECT value FROM meta WHERE key = ?1", [DONE_KEY], |r| r.get(0)).optional()?;
        if done.is_some() {
            return Ok(LegacyImport::AlreadyImported);
        }
        // Foreign keys are on (open_connection): the delete cascades to sessions and inputs.
        let folded = tx.execute(
            "DELETE FROM main.conversation_record WHERE provenance = 'external_discovered' AND (
               conversation_id IN (SELECT conversation_id FROM legacy.conversation_record)
               OR conversation_id IN (
                 SELECT s.conversation_id FROM main.conversation_session s
                 JOIN legacy.conversation_session l ON l.provider = s.provider AND l.session_id = s.session_id))",
            [],
        )?;
        let kept_existing: Vec<String> = {
            let mut stmt = tx.prepare(
                "SELECT conversation_id FROM legacy.conversation_record WHERE conversation_id IN (SELECT conversation_id FROM main.conversation_record)",
            )?;
            stmt.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?
        };
        tx.execute_batch(
            "DROP TABLE IF EXISTS temp.legacy_imported;
             CREATE TEMP TABLE legacy_imported (id TEXT PRIMARY KEY) WITHOUT ROWID;
             INSERT INTO temp.legacy_imported SELECT conversation_id FROM legacy.conversation_record
               WHERE conversation_id NOT IN (SELECT conversation_id FROM main.conversation_record);",
        )?;
        let cols = "conversation_id, status, deleted_at, done, kind, provenance, working_directory, config,
          config_revision, record_revision, last_resolved, current_session, session_bindings, creation, created_at,
          updated_at, import_defaults";
        tx.execute(
            &format!(
                "INSERT INTO main.conversation_record ({cols}) SELECT {cols} FROM legacy.conversation_record
                 WHERE conversation_id IN (SELECT id FROM temp.legacy_imported)"
            ),
            [],
        )?;
        let mut rejected = Vec::new();
        {
            let mut ids = tx.prepare("SELECT id FROM temp.legacy_imported")?;
            let ids: Vec<String> = ids.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?;
            for id in ids {
                if let Err(error) = load(&tx, &id) {
                    rejected.push((id, error.to_string()));
                }
            }
        }
        for (id, _) in &rejected {
            tx.execute("DELETE FROM main.conversation_record WHERE conversation_id = ?1", [id])?;
            tx.execute("DELETE FROM temp.legacy_imported WHERE id = ?1", [id])?;
        }
        let records: usize = tx.query_row("SELECT count(*) FROM temp.legacy_imported", [], |r| r.get(0))?;
        let sessions = tx.execute(
            "INSERT OR IGNORE INTO main.conversation_session (provider, session_id, conversation_id)
             SELECT provider, session_id, conversation_id FROM legacy.conversation_session
             WHERE conversation_id IN (SELECT id FROM temp.legacy_imported)",
            [],
        )?;
        let inputs = match has_inputs {
            true => tx.execute(
                "INSERT OR IGNORE INTO main.conversation_input (id, conversation_id, position, body, queued_at, executing_at)
                 SELECT id, conversation_id, position, body, queued_at, executing_at FROM legacy.conversation_input
                 WHERE conversation_id IN (SELECT id FROM temp.legacy_imported)",
                [],
            )?,
            false => 0,
        };
        if has_rejects {
            tx.execute(
                "INSERT OR IGNORE INTO main.conversation_record_reject (source_path, reason, detail, content)
                 SELECT source_path, reason, detail, content FROM legacy.conversation_record_reject",
                [],
            )?;
        }
        tx.execute("DROP TABLE temp.legacy_imported", [])?;
        tx.execute("INSERT INTO meta (key, value) VALUES (?1, ?2)", rusqlite::params![DONE_KEY, chrono::Utc::now().timestamp()])?;
        tx.commit()?;
        Ok(LegacyImport::Imported(LegacyImportCounts { records, sessions, inputs, folded, kept_existing, rejected, backup }))
    }
}

/// `records-v1.sqlite` + `x` -> `records-v1.x` beside it.
fn sibling(store_path: &Path, suffix: &str) -> PathBuf {
    let stem = store_path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "records".into());
    store_path.with_file_name(format!("{stem}.{suffix}"))
}

/// The main file and its WAL (APFS clones them). The `-shm` is not copied: it is a cache SQLite
/// rebuilds from the WAL, and the original's may describe a state the copies do not share.
fn clone_with_wal(legacy: &Path, clone: &Path) -> Result<()> {
    std::fs::copy(legacy, clone)?;
    let wal = PathBuf::from(format!("{}-wal", legacy.display()));
    if wal.exists() {
        std::fs::copy(&wal, format!("{}-wal", clone.display()))?;
    }
    Ok(())
}
