//! Docs: soul, working and long-term memory and shared docs in one revisioned store. Notes are
//! not docs: they are agent_notes/*.md files in the workspace.
//! Writes are compare-and-swap on the revision the writer read; every revision is kept with its
//! sha256. Soul files on disk are never written here.

use crate::error::{CoreError, Result};
use crate::store::{Mutation, Store, collect, corrupt, get_buddy, idempotent, idempotent_write, new_id, now_iso, require, sha256_hex};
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

// Pattern: fifo-working-memory (docs/patterns.md#fifo-working-memory)
// Owner, 2026-12-16: "working memory is like just FIFO and long term memory is the one that gets
// refined and compressed". A Buddy's working write appends; the server evicts whole entries from
// the oldest end in the same transaction; the evicted text is kept on the revision (`provenance`)
// and is the input to the long-term refine. Guards: `working_appends_and_evicts_oldest_entries`
// (tests/core.rs) and tests/memory_fifo.rs.
fn is_heading(line: &str) -> bool {
    let hashes = line.chars().take_while(|c| *c == '#').count();
    (1..=6).contains(&hashes) && line[hashes..].starts_with(char::is_whitespace)
}
fn is_bullet(line: &str) -> bool {
    let mut chars = line.chars();
    match chars.next() {
        Some('-' | '*' | '+') => chars.next().is_some_and(char::is_whitespace),
        Some(c) if c.is_ascii_digit() => {
            let rest = line.trim_start_matches(|c: char| c.is_ascii_digit());
            line.len() - rest.len() <= 3 && (rest.starts_with(". ") || rest.starts_with(") "))
        }
        _ => false,
    }
}

/// A fence marker's character and run length when `line` opens a fenced code block (three or
/// more backticks or tildes; a backtick fence's info string has no backtick, so a line of inline
/// code that opens and closes with three backticks opens nothing).
fn opens_fence(line: &str) -> Option<(char, usize)> {
    let t = line.trim_start();
    let ch = t.chars().next().filter(|c| matches!(c, '`' | '~'))?;
    let run = t.chars().take_while(|c| *c == ch).count();
    (run >= 3 && !(ch == '`' && t[run..].contains('`'))).then_some((ch, run))
}

/// Whether `line` closes the fence `(ch, run)`: at least as many of the same character, nothing else.
fn closes_fence(line: &str, (ch, run): (char, usize)) -> bool {
    let t = line.trim();
    t.chars().count() >= run && t.chars().all(|c| c == ch)
}

// Fix-guard (2026-12-16 review): a fenced block with a blank line or a line starting `- ` or `#`
// inside it was cut into several entries, so FIFO eviction could push out half a code block and
// the refine read the other half. Inside a fence nothing splits. Guard: `a_fenced_block_is_one_entry`.
/// A working doc's entries, oldest first. An entry is a top-level bullet (or numbered item) with
/// the lines nested under it, or a paragraph; a heading travels with the entry below it; a fenced
/// code block stays inside the entry that opened it, blank lines and all. Text that is none of
/// these (a trailing heading) is an entry of its own, so nothing is dropped.
pub fn entries(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut heads: Vec<&str> = Vec::new();
    let mut current: Vec<&str> = Vec::new();
    let mut after_blank = false;
    let mut fence: Option<(char, usize)> = None;
    fn flush<'a>(current: &mut Vec<&'a str>, heads: &mut Vec<&'a str>, out: &mut Vec<String>) {
        // An unterminated fence may end in blank lines; an entry never does.
        while current.last().is_some_and(|l| l.is_empty()) {
            current.pop();
        }
        if !current.is_empty() {
            let lines: Vec<&str> = heads.drain(..).chain(current.drain(..)).collect();
            out.push(lines.join("\n"));
        }
    }
    for line in text.lines().map(str::trim_end) {
        if let Some(open) = fence {
            current.push(line);
            if closes_fence(line, open) {
                fence = None;
            }
            continue;
        }
        if line.is_empty() {
            after_blank = true;
            continue;
        }
        let top_level = !line.starts_with(char::is_whitespace);
        if top_level && is_heading(line) {
            flush(&mut current, &mut heads, &mut out);
            heads.push(line);
        } else if top_level && is_bullet(line) {
            flush(&mut current, &mut heads, &mut out);
            current.push(line);
        } else if top_level && after_blank {
            flush(&mut current, &mut heads, &mut out);
            current.push(line);
        } else {
            current.push(line);
        }
        fence = opens_fence(line);
        after_blank = false;
    }
    flush(&mut current, &mut heads, &mut out);
    if !heads.is_empty() {
        out.push(heads.join("\n"));
    }
    out
}

/// Entries back into a doc: a bullet follows the entry before it on the next line, everything
/// else is separated by a blank line, so `entries(join_entries(e)) == e`.
pub fn join_entries(entries: &[String]) -> String {
    let mut out = String::new();
    for (i, entry) in entries.iter().enumerate() {
        if i > 0 {
            out.push_str(if is_bullet(entry.lines().next().unwrap_or_default()) { "\n" } else { "\n\n" });
        }
        out.push_str(entry);
    }
    out
}

/// What an append left out: the oldest entries, whole.
#[derive(Debug, Clone)]
pub struct Appended {
    pub doc: Doc,
    /// Entries this append evicted, oldest first; empty for a replayed key.
    pub evicted: Vec<String>,
}

/// An entry evicted from working memory, with the working revision that evicted it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Evicted {
    pub revision: i64,
    pub entry: String,
}

// Fix-guard (2026-12-15 memory audit, item 11): four working docs opened with "Prior working
// content preserved verbatim." or "[all earlier working memory preserved verbatim]" over nothing;
// the Buddy believed context it had lost. A doc write replaces the whole doc, so a claim that
// earlier text is kept, unchanged or omitted is always false.
// Fix-guard (2026-12-16 review): the first pattern matched the claim ANYWHERE in a sentence, so
// "all sections kept in agent_notes/x.md" and "existing entries unchanged since the migration" were
// refused, and "rest unchanged" (which the reviewer prompt names) was not. A placeholder STANDS IN
// for text: it is a whole sentence, line or bracket that says only that. A sentence with a date,
// a path or a reason after the claim says something else and passes. Guard:
// `placeholders_are_whole_markers_not_sentences_that_mention_unchanged_text`.
const PLACEHOLDER_NOUN: &str =
    "content|contents|memory|memories|entries|items|sections|text|lines|bullets|context|details|doc|document|history";
const PLACEHOLDER_QUALIFIER: &str = "prior|earlier|previous|existing|older|remaining|other";

/// The first stand-in in `content`: a line, sentence or bracketed span that says only that other
/// text is kept (`prior working content preserved verbatim`, `(rest of the doc unchanged)`,
/// `rest unchanged`).
pub fn placeholder(content: &str) -> Option<String> {
    static MARKER: LazyLock<Regex> = LazyLock::new(|| {
        let (noun, q) = (PLACEHOLDER_NOUN, PLACEHOLDER_QUALIFIER);
        let subject = format!(
            r"(?:the\s+)?(?:rest|remainder)(?:\s+of\s+(?:the\s+)?(?:[a-z-]+\s+){{0,3}}?(?:{noun}))?|(?:all\s+(?:of\s+)?(?:the\s+)?(?:(?:{q})\s+)?|(?:the\s+)?(?:{q})\s+)(?:[a-z-]+\s+){{0,3}}?(?:{noun})"
        );
        Regex::new(&format!(
            r"^(?:{subject})(?:\s+(?:is|are|was|were|remains?|stays?|has\s+been|have\s+been|being|left|here))*\s+(?:preserved|retained|kept|unchanged|omitted|elided|untouched|intact|as\s+before|as\s+is|the\s+same)(?:\s+(?:verbatim|as\s+before|as\s+is|here|above|below|intact|in\s+full|unchanged|from\s+before|the\s+same|exactly))*$"
        ))
        .expect("placeholder pattern")
    });
    static BRACKETED: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\[([^\]\n]{1,160})\]|\(([^)\n]{1,160})\)").expect("bracket pattern"));
    static SENTENCE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[.;!?:]\s+|\s[\u2014\u2013-]\s|\.\.\.").expect("sentence pattern"));
    static LIST_NUMBER: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^\d+[.)]\s+").expect("list pattern"));
    let is_marker = |span: &str| {
        let span = span.trim_matches(|c: char| !c.is_alphanumeric());
        let span = LIST_NUMBER.replace(span, "").to_lowercase();
        MARKER.is_match(&span.split_whitespace().collect::<Vec<_>>().join(" "))
    };
    content.lines().find_map(|line| {
        let bracketed = BRACKETED.captures_iter(line).filter_map(|c| c.get(1).or_else(|| c.get(2))).map(|m| m.as_str());
        std::iter::once(line).chain(bracketed).chain(SENTENCE.split(line)).find(|span| is_marker(span)).map(|span| span.trim().to_string())
    })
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

    /// A Buddy's own working-memory write (the MCP `doc_write` of kind working): APPEND `content`
    /// as the newest entries, then evict whole entries from the oldest end, in this same
    /// transaction, until the doc fits its cap. No base revision (appends do not conflict); the
    /// idempotency key makes a replay append once. One entry longer than the cap is refused. The
    /// evicted text rides on the new revision (`provenance`), where the long-term refine finds it.
    pub fn append_working(&mut self, actor: &Actor, buddy_id: &str, content: &str, reason: &str, key: &str) -> Result<Appended> {
        let cap = WORKING_MAX_CHARS;
        let doc = DocRef { buddy_id: buddy_id.to_string(), scope: DocScope::Buddy, kind: DocKind::Working, name: String::new() };
        self.write(|tx| {
            require(tx, actor, Op::WriteDoc, &Subject::Buddy { id: buddy_id.to_string() })?;
            if let Some(claim) = placeholder(content) {
                return Err(CoreError::DocPlaceholder(claim));
            }
            // An indented first line would read as a continuation of the entry before it.
            let added = entries(content.trim_start());
            if added.is_empty() {
                return Err(CoreError::Invalid("nothing to append: write at least one bullet or paragraph".into()));
            }
            if let Some(long) = added.iter().map(|e| e.chars().count()).filter(|n| *n > cap).max() {
                return Err(CoreError::DocTooLarge { kind: "working", cap, got: long });
            }
            let workspace_id = doc_workspace(tx, &doc)?;
            let (scope_kind, scope_id) = doc.scope.columns(buddy_id);
            let m = Mutation {
                actor,
                workspace_id: &workspace_id,
                buddy_id: Some(buddy_id),
                task_id: None,
                op: "doc.write",
                payload: json!({"doc": [scope_kind, scope_id, "working", ""], "append": true,
                    "sha256": sha256_hex(content.as_bytes()), "reason": reason}),
                key: Some(key),
            };
            let mut evicted = Vec::new();
            let (id, fresh) = idempotent_write(tx, &m, |tx| {
                let mut all = find(tx, &doc)?.map(|d| entries(&d.content)).unwrap_or_default();
                all.extend(added);
                let mut start = 0;
                while start + 1 < all.len() && join_entries(&all[start..]).chars().count() > cap {
                    start += 1;
                }
                evicted = all.drain(..start).collect();
                let provenance = json!({"append": {"evicted": evicted}}).to_string();
                put_doc(tx, actor, &workspace_id, &doc, &join_entries(&all), reason, &provenance, None)
            })?;
            let doc = tx.query_row(&format!("SELECT {DOC_COLS} FROM doc WHERE id = ?1"), [id], doc_row)?;
            Ok(Appended { doc, evicted: if fresh { evicted } else { Vec::new() } })
        })
    }

    /// Entries evicted from a Buddy's working memory by appends after working revision `after`,
    /// oldest first: the long-term refine's pending input. Read from the revision history, so a
    /// restart between eviction and refine loses nothing.
    pub fn working_evictions(&self, actor: &Actor, buddy_id: &str, after: i64) -> Result<Vec<Evicted>> {
        require(&self.conn, actor, Op::ReadDoc, &Subject::Buddy { id: buddy_id.to_string() })?;
        let mut stmt = self.conn.prepare_cached(
            "SELECT r.revision, r.provenance FROM doc_revision r JOIN doc d ON d.id = r.doc_id
             WHERE d.buddy_id = ?1 AND d.kind = 'working' AND d.scope_kind = 'buddy' AND r.revision > ?2
               AND CASE WHEN json_valid(r.provenance) THEN coalesce(json_extract(r.provenance, '$.append.evicted'), '[]') != '[]' END
             ORDER BY r.revision",
        )?;
        let rows: Vec<(i64, String)> = collect(stmt.query_map(params![buddy_id, after], |r| Ok((r.get(0)?, r.get(1)?)))?)?;
        let mut out = Vec::new();
        for (revision, provenance) in rows {
            let parsed: serde_json::Value = serde_json::from_str(&provenance)?;
            for entry in parsed["append"]["evicted"].as_array().into_iter().flatten().filter_map(|e| e.as_str()) {
                out.push(Evicted { revision, entry: entry.to_string() });
            }
        }
        Ok(out)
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
    put_doc(tx, actor, workspace_id, &input.doc, &input.content, &input.reason, "{}", Some(input.base_revision))
}

/// Write the next revision of a doc: compare-and-swap on `base` when given (a replace), else
/// unconditionally (an append computed from the current content inside this transaction).
#[allow(clippy::too_many_arguments)]
fn put_doc(
    tx: &Transaction,
    actor: &Actor,
    workspace_id: &str,
    doc: &DocRef,
    content: &str,
    reason: &str,
    provenance: &str,
    base: Option<i64>,
) -> Result<String> {
    let current = find(tx, doc)?;
    let current_revision = current.as_ref().map_or(0, |d| d.revision);
    if let Some(base) = base.filter(|base| *base != current_revision) {
        return Err(CoreError::RevisionConflict { expected: base, current: current_revision });
    }
    let now = now_iso();
    let revision = current_revision + 1;
    let id = current.map_or_else(|| new_id("doc"), |d| d.id);
    let (scope_kind, scope_id) = doc.scope.columns(&doc.buddy_id);
    tx.execute(
        "INSERT INTO doc (id, buddy_id, workspace_id, scope_kind, scope_id, kind, name, revision, content, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
         ON CONFLICT(id) DO UPDATE SET revision = excluded.revision, content = excluded.content, updated_at = excluded.updated_at",
        params![id, doc.buddy_id, workspace_id, scope_kind, scope_id, doc.kind, doc.name, revision, content, now],
    )?;
    tx.execute(
        "INSERT INTO doc_revision (doc_id, revision, content, reason, author, provenance, sha256, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        params![id, revision, content, reason, actor.key(), provenance, sha256_hex(content.as_bytes()), now],
    )?;
    Ok(id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_fenced_block_is_one_entry() {
        let fenced = "- build notes\n```sh\nmake\n\n- run\n# comment\n```\n  tail line";
        let text = format!("- first\n\n{fenced}\n- last");
        assert_eq!(entries(&text), ["- first", fenced, "- last"]);
        assert_eq!(entries(&join_entries(&entries(&text))), entries(&text), "the doc round-trips");
        // A paragraph that opens a fence, a longer fence that holds a shorter one, and a tilde fence.
        let nested = "Intro\n````md\n```\n- inner\n```\n\n# not a heading\n````";
        assert_eq!(entries(&format!("{nested}\n\n~~~\n- a\n\n- b\n~~~")), [nested, "~~~\n- a\n\n- b\n~~~"]);
        // Unterminated: the rest of the doc stays in the entry, without trailing blank lines.
        assert_eq!(entries("- a\n```\ncode\n\n- not new\n\n"), ["- a\n```\ncode\n\n- not new"]);
        // Inline triple backticks on one line open no fence.
        assert_eq!(entries("```x``` inline\n- next"), ["```x``` inline", "- next"]);
    }

    // The 2026-12-15 stand-ins are refused; a sentence that merely mentions unchanged text is not.
    #[test]
    fn placeholders_are_whole_markers_not_sentences_that_mention_unchanged_text() {
        for claim in [
            "Prior working content preserved verbatim.",
            "[all earlier working memory preserved verbatim]",
            "(rest of the doc unchanged)",
            "Previous entries retained as before.",
            "- new item\n(rest of the doc unchanged)\n",
            "rest unchanged",
            "The rest is unchanged.",
            "[...] remainder of the long-term memory kept",
            "- Existing entries omitted for brevity - earlier entries elided",
            "1. all earlier content kept",
            "Everything fine. All other sections untouched.",
            "Notes (earlier items preserved verbatim) below",
            "ALL PRIOR CONTENT PRESERVED VERBATIM",
            "...rest of the document unchanged...",
        ] {
            assert!(placeholder(claim).is_some(), "{claim:?} stands in for text it does not contain");
        }
        for sentence in [
            "the rest is unchanged since Monday",
            "prior content moved to agent_notes/x.md",
            "Existing entries unchanged since the migration",
            "all sections kept in agent_notes/x.md",
            "- Engine results table: agent_notes/2026-10-06_engine.md (raw logs preserved verbatim there)",
            "- Existing tests unchanged by d260458e7",
            "The remainder of the plan is the owner's call",
            "Previous entries retained in the revision history, not here",
            "Earlier decisions were omitted from the summary because they were superseded",
            "all items kept for the 2026-12 audit",
            "Rest day on Sunday",
            "other details are in the soul",
            "Prior art: agent_notes/prior.md",
        ] {
            assert_eq!(placeholder(sentence), None, "{sentence:?} is an ordinary sentence");
        }
    }
}
