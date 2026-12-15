//! Docs: soul, working and long-term memory and shared docs in one revisioned store. Notes are
//! not docs: they are agent_notes/*.md files in the workspace.
//! Writes are compare-and-swap on the revision the writer read; every revision is kept with its
//! sha256. Soul files on disk are never written here.

use crate::error::{CoreError, Result};
use crate::store::{Mutation, Store, collect, corrupt, get_buddy, idempotent, new_id, now_iso, require, sha256_hex};
use crate::types::*;
use regex::Regex;
use rusqlite::{Connection, OptionalExtension, Row, Transaction, params};
use serde_json::json;
use std::sync::LazyLock;

/// Working memory's write-time cap, in characters (PLANNING_MEMORY.md "Scope, storage and limits").
pub const WORKING_MAX_CHARS: usize = 2_000;
/// Long-term memory's write-time cap, in characters.
pub const LONG_TERM_MAX_CHARS: usize = 4_000;

impl DocKind {
    /// The write-time character cap of a memory kind. Soul and shared docs have none here.
    pub fn cap(self) -> Option<usize> {
        match self {
            DocKind::Working => Some(WORKING_MAX_CHARS),
            DocKind::LongTerm => Some(LONG_TERM_MAX_CHARS),
            DocKind::Soul | DocKind::Shared => None,
        }
    }
}

// Fix-guard (2026-12-15 memory audit, section 2): the documented 2,000/4,000 caps lived only in
// the reviewer prompt, the tool allowed 40,000, and 44 docs ran 46% over (16 past the briefing's
// cut, so Buddies never saw their newest lines). A doc already over its cap stays readable; the
// next write must fit. Guard: `memory_caps_and_placeholders_are_write_time_rejections` (tests/core.rs).
/// The one content rule of a doc write: within the kind's cap, and no placeholder for text it
/// does not contain.
pub fn check_content(kind: DocKind, content: &str) -> Result<()> {
    if let Some(cap) = kind.cap() {
        let got = content.chars().count();
        if got > cap {
            return Err(CoreError::DocTooLarge { kind: kind.as_str(), cap, got });
        }
    }
    match placeholder(content) {
        Some(claim) => Err(CoreError::DocPlaceholder(claim)),
        None => Ok(()),
    }
}

// Fix-guard (2026-12-15 memory audit, item 11): four working docs opened with "Prior working
// content preserved verbatim." or "[all earlier working memory preserved verbatim]" over nothing;
// the Buddy believed context it had lost. A doc write replaces the whole doc, so a claim that
// earlier text is kept, unchanged or omitted is always false.
/// The first phrase in `content` that claims earlier text is kept outside it.
pub fn placeholder(content: &str) -> Option<String> {
    static CLAIM: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r"(?i)\b(?:prior|earlier|previous|existing|older|remaining|all|(?:rest|remainder)\s+of(?:\s+the)?)\s+(?:[a-z-]+\s+){0,3}?(?:content|contents|memory|entries|items|sections|text|lines|bullets|context|details|doc|document)\b[^.\n\]\)]{0,40}?\b(?:preserved|retained|kept|unchanged|omitted|elided|as\s+before)\b",
        )
        .expect("placeholder pattern")
    });
    CLAIM.find(content).map(|m| m.as_str().to_string())
}

/// Turns that completed, and memory that landed, since an instant (`MemoryLiveness`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MemoryLiveness {
    /// Buddy runs settled `complete`.
    pub completed_turns: i64,
    /// `memory_review` receipts with status `complete`.
    pub reviews: i64,
    /// `doc.write` mutations of any doc.
    pub doc_writes: i64,
}

const DOC_COLS: &str = "id, buddy_id, workspace_id, scope_kind, scope_id, kind, name, revision, content, updated_at";

fn doc_row(r: &Row) -> rusqlite::Result<Doc> {
    Ok(Doc {
        id: r.get(0)?,
        buddy_id: r.get(1)?,
        workspace_id: r.get(2)?,
        scope: DocScope::from_columns(&r.get::<_, String>(3)?, r.get(4)?).map_err(corrupt)?,
        kind: r.get(5)?,
        name: r.get(6)?,
        revision: r.get(7)?,
        content: r.get(8)?,
        updated_at: r.get(9)?,
    })
}

fn find(conn: &Connection, doc: &DocRef) -> Result<Option<Doc>> {
    let (scope_kind, scope_id) = doc.scope.columns(&doc.buddy_id);
    let sql = format!("SELECT {DOC_COLS} FROM doc WHERE buddy_id = ?1 AND scope_kind = ?2 AND scope_id = ?3 AND kind = ?4 AND name = ?5");
    Ok(conn.prepare_cached(&sql)?.query_row(params![doc.buddy_id, scope_kind, scope_id, doc.kind, doc.name], doc_row).optional()?)
}

/// The one address rule: a memory kind (soul, working, long_term) is Buddy-scoped. A
/// Workspace-scoped memory would split one Buddy's memory into copies again (2026-09-26).
fn check_address(doc: &DocRef) -> Result<()> {
    match (&doc.scope, doc.kind) {
        (DocScope::Workspace { .. }, DocKind::Soul | DocKind::Working | DocKind::LongTerm) => {
            Err(CoreError::Invalid(format!("{} is Buddy-scoped", doc.kind.as_str())))
        }
        (DocScope::Workspace { .. }, DocKind::Shared) | (DocScope::Buddy, _) => Ok(()),
    }
}

/// A doc lives in its buddy's workspace, except workspace-scoped shared docs.
fn doc_workspace(tx: &Connection, doc: &DocRef) -> Result<String> {
    check_address(doc)?;
    match &doc.scope {
        DocScope::Buddy => Ok(get_buddy(tx, &doc.buddy_id)?.workspace_id),
        DocScope::Workspace { workspace_id } => Ok(workspace_id.clone()),
    }
}

impl Store {
    /// The current doc, or None when it was never written.
    pub fn read_doc(&self, actor: &Actor, doc: DocRef) -> Result<Option<Doc>> {
        require(&self.conn, actor, Op::ReadDoc, &Subject::Buddy { id: doc.buddy_id.clone() })?;
        check_address(&doc)?;
        find(&self.conn, &doc)
    }

    pub fn write_doc(&mut self, actor: &Actor, input: DocWrite) -> Result<Doc> {
        self.write(|tx| {
            require(tx, actor, Op::WriteDoc, &Subject::Buddy { id: input.doc.buddy_id.clone() })?;
            check_content(input.doc.kind, &input.content)?;
            let workspace_id = doc_workspace(tx, &input.doc)?;
            let (scope_kind, scope_id) = input.doc.scope.columns(&input.doc.buddy_id);
            let m = Mutation {
                actor,
                workspace_id: &workspace_id,
                buddy_id: Some(&input.doc.buddy_id),
                task_id: None,
                op: "doc.write",
                payload: json!({"doc": [scope_kind, scope_id, input.doc.kind.as_str(), input.doc.name],
                    "base": input.base_revision, "sha256": sha256_hex(input.content.as_bytes()), "reason": input.reason}),
                key: Some(&input.key),
            };
            let id = idempotent(tx, &m, |tx| cas_write(tx, actor, &workspace_id, &input))?;
            Ok(tx.query_row(&format!("SELECT {DOC_COLS} FROM doc WHERE id = ?1"), [id], doc_row)?)
        })
    }

    /// Settled-complete runs, complete memory reviews and doc writes since `since` (RFC 3339, the
    /// stores' own `now_iso` format), across every workspace: the memory liveness alarm's read.
    pub fn memory_liveness(&self, since: &str) -> Result<MemoryLiveness> {
        let mut completed_turns = 0;
        let mut runs = self.conn.prepare_cached(
            "SELECT count(*) FROM run WHERE workspace_id = ?1 AND ended_at IS NOT NULL AND ended_at >= ?2 AND status = 'complete'",
        )?;
        for workspace in self.list_workspaces()? {
            completed_turns += runs.query_row(params![workspace.id, since], |r| r.get::<_, i64>(0))?;
        }
        let (reviews, doc_writes) = self
            .conn
            .prepare_cached(
                "SELECT coalesce(sum(op = 'memory_review' AND json_extract(payload, '$.status') = 'complete'), 0),
                    coalesce(sum(op = 'doc.write'), 0)
             FROM event WHERE at >= ?1",
            )?
            .query_row([since], |r| Ok((r.get(0)?, r.get(1)?)))?;
        Ok(MemoryLiveness { completed_turns, reviews, doc_writes })
    }

    /// A buddy's docs of one kind across every scope.
    pub fn list_docs(&self, actor: &Actor, buddy_id: &str, kind: DocKind) -> Result<Vec<Doc>> {
        require(&self.conn, actor, Op::ReadDoc, &Subject::Buddy { id: buddy_id.to_string() })?;
        let sql = format!("SELECT {DOC_COLS} FROM doc WHERE buddy_id = ?1 AND kind = ?2 ORDER BY updated_at DESC");
        collect(self.conn.prepare_cached(&sql)?.query_map(params![buddy_id, kind], doc_row)?)
    }

    pub fn doc_revisions(&self, actor: &Actor, doc_id: &str) -> Result<Vec<DocRevision>> {
        let buddy_id: String = self
            .conn
            .prepare_cached("SELECT buddy_id FROM doc WHERE id = ?1")?
            .query_row([doc_id], |r| r.get(0))
            .optional()?
            .ok_or_else(|| CoreError::not_found("doc", doc_id))?;
        require(&self.conn, actor, Op::ReadDoc, &Subject::Buddy { id: buddy_id })?;
        let mut stmt = self.conn.prepare_cached(
            "SELECT doc_id, revision, content, reason, author, provenance, sha256, created_at FROM doc_revision
             WHERE doc_id = ?1 ORDER BY revision",
        )?;
        collect(stmt.query_map([doc_id], |r| {
            Ok(DocRevision {
                doc_id: r.get(0)?,
                revision: r.get(1)?,
                content: r.get(2)?,
                reason: r.get(3)?,
                author: r.get(4)?,
                provenance: r.get(5)?,
                sha256: r.get(6)?,
                created_at: r.get(7)?,
            })
        })?)
    }
}

fn cas_write(tx: &Transaction, actor: &Actor, workspace_id: &str, input: &DocWrite) -> Result<String> {
    let current = find(tx, &input.doc)?;
    let current_revision = current.as_ref().map_or(0, |d| d.revision);
    if current_revision != input.base_revision {
        return Err(CoreError::RevisionConflict { expected: input.base_revision, current: current_revision });
    }
    let now = now_iso();
    let revision = current_revision + 1;
    let id = current.map_or_else(|| new_id("doc"), |d| d.id);
    let (scope_kind, scope_id) = input.doc.scope.columns(&input.doc.buddy_id);
    tx.execute(
        "INSERT INTO doc (id, buddy_id, workspace_id, scope_kind, scope_id, kind, name, revision, content, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
         ON CONFLICT(id) DO UPDATE SET revision = excluded.revision, content = excluded.content, updated_at = excluded.updated_at",
        params![id, input.doc.buddy_id, workspace_id, scope_kind, scope_id, input.doc.kind, input.doc.name, revision, input.content, now],
    )?;
    tx.execute(
        "INSERT INTO doc_revision (doc_id, revision, content, reason, author, sha256, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        params![id, revision, input.content, input.reason, actor.key(), sha256_hex(input.content.as_bytes()), now],
    )?;
    Ok(id)
}
