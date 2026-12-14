//! Tasks: units of owned work; todos are child tasks. Updates are compare-and-swap on
//! `revision`. Pausing, cancelling or handing a task to a new owner bumps its `epoch`, which
//! cancels runs queued under the old epoch.

use crate::error::{CoreError, Result};
use crate::runs::cancel_queued;
use crate::store::{Mutation, Store, collect, corrupt, get_buddy, idempotent, new_id, now_iso, record_fact, require};
use crate::types::*;
use rusqlite::{Connection, OptionalExtension, Row, Transaction, params};
use serde_json::json;

const TASK_COLS: &str = "id, workspace_id, owner_id, parent_id, title, done_criteria, status, paused, epoch, next_action, \
    blocked_reason, evidence, position, revision, created_at, updated_at, pin";

fn task_row(r: &Row) -> rusqlite::Result<Task> {
    Ok(Task {
        id: r.get(0)?,
        workspace_id: r.get(1)?,
        owner_id: r.get(2)?,
        parent_id: r.get(3)?,
        title: r.get(4)?,
        done_criteria: r.get(5)?,
        status: r.get(6)?,
        paused: r.get(7)?,
        epoch: r.get(8)?,
        next_action: r.get(9)?,
        blocked_reason: r.get(10)?,
        evidence: parse_evidence(&r.get::<_, String>(11)?).map_err(corrupt)?,
        position: r.get(12)?,
        revision: r.get(13)?,
        created_at: r.get(14)?,
        updated_at: r.get(15)?,
        pin: r.get(16)?,
    })
}

pub(crate) fn get_task(conn: &Connection, id: &str) -> Result<Task> {
    conn.prepare_cached(&format!("SELECT {TASK_COLS} FROM task WHERE id = ?1"))?
        .query_row([id], task_row)
        .optional()?
        .ok_or_else(|| CoreError::not_found("task", id))
}

/// Characters of `next_action` / `blocked_reason` a task summary carries; the full text is
/// `get_task` (the task page).
pub const SUMMARY_TEXT_CHARS: usize = 160;

impl Store {
    pub fn upsert_task(&mut self, actor: &Actor, write: TaskWrite) -> Result<Task> {
        self.write(|tx| {
            let id = match write {
                TaskWrite::Create { owner_id, parent_id, title, done_criteria, key } => {
                    create(tx, actor, owner_id, parent_id, title, done_criteria, &key)?
                }
                TaskWrite::Update { task_id, base_revision, changes, key } => update(tx, actor, &task_id, base_revision, changes, &key)?,
            };
            get_task(tx, &id)
        })
    }

    pub fn get_task(&self, id: &str) -> Result<Task> {
        get_task(&self.conn, id)
    }

    pub fn task_detail(&mut self, actor: &Actor, task_id: &str, comments: i64) -> Result<TaskDetail> {
        let task = self.get_task(task_id)?;
        let channel = self.open_channel(actor, ChannelRef::Task { task_id: task.id.clone() })?;
        let children = self.list_tasks(TaskQuery::Children { parent_id: task.id.clone() })?;
        let page = self.list_posts(actor, PostQuery::Channel { channel_id: channel.id.clone() }, None, comments)?;
        Ok(TaskDetail { task, channel, children, comments: page.posts })
    }

    pub fn list_tasks(&self, query: TaskQuery) -> Result<Vec<Task>> {
        let (filter, arg) = match query {
            TaskQuery::Owner { buddy_id } => ("owner_id = ?1 ORDER BY updated_at DESC", buddy_id),
            TaskQuery::Workspace { workspace_id } => ("workspace_id = ?1 ORDER BY updated_at DESC", workspace_id),
            TaskQuery::Children { parent_id } => ("parent_id = ?1 ORDER BY position", parent_id),
        };
        let sql = format!("SELECT {TASK_COLS} FROM task WHERE {filter}");
        collect(self.conn.prepare_cached(&sql)?.query_map([arg], task_row)?)
    }

    /// The workspace directory's Task list: `list_tasks(Workspace)` with the free text clipped to
    /// `SUMMARY_TEXT_CHARS`. Same WHERE and ORDER BY as that query, so it plans identically.
    pub fn list_task_summaries(&self, workspace_id: &str) -> Result<Vec<TaskSummary>> {
        self.summaries("workspace_id", workspace_id)
    }

    /// A Buddy's page list: `list_tasks(Owner)` as summaries (the page reads titles and status).
    pub fn list_owner_task_summaries(&self, buddy_id: &str) -> Result<Vec<TaskSummary>> {
        self.summaries("owner_id", buddy_id)
    }

    // Fix-guard: next_action was 37% of an 821 KB directory polled every 15 s although the doc
    // said "no free text"; clipping it in SQL keeps the bytes out of the row read too
    // (guard: tests/task_summaries.rs).
    fn summaries(&self, column: &str, arg: &str) -> Result<Vec<TaskSummary>> {
        let sql = format!(
            "SELECT id, workspace_id, owner_id, parent_id, title, status, paused, \
             substr(next_action, 1, {SUMMARY_TEXT_CHARS}), substr(blocked_reason, 1, {SUMMARY_TEXT_CHARS}), \
             position, pin, revision, created_at, updated_at FROM task WHERE {column} = ?1 ORDER BY updated_at DESC"
        );
        collect(self.conn.prepare_cached(&sql)?.query_map([arg], |r| {
            Ok(TaskSummary {
                id: r.get(0)?,
                workspace_id: r.get(1)?,
                owner_id: r.get(2)?,
                parent_id: r.get(3)?,
                title: r.get(4)?,
                status: r.get(5)?,
                paused: r.get(6)?,
                next_action: r.get(7)?,
                blocked_reason: r.get(8)?,
                position: r.get(9)?,
                pin: r.get(10)?,
                revision: r.get(11)?,
                created_at: r.get(12)?,
                updated_at: r.get(13)?,
            })
        })?)
    }

    /// Each Buddy's unfinished top-level tasks in a workspace, and how many of them are blocked:
    /// the directory card's "3 open · 1 blocked". A Buddy with none is absent. The filter repeats
    /// `task_live`'s WHERE term for term, which is what lets SQLite use that partial index.
    pub fn task_counts(&self, workspace_id: &str) -> Result<Vec<TaskCount>> {
        let sql = "SELECT owner_id, count(*), sum(status = 'blocked') FROM task
             WHERE workspace_id = ?1 AND parent_id IS NULL AND status IN ('open','in_progress','blocked','review')
             GROUP BY owner_id";
        collect(
            self.conn
                .prepare_cached(sql)?
                .query_map([workspace_id], |r| Ok(TaskCount { buddy_id: r.get(0)?, open: r.get(1)?, blocked: r.get(2)? }))?,
        )
    }
}

fn create(
    tx: &Transaction,
    actor: &Actor,
    owner_id: String,
    parent_id: Option<String>,
    title: String,
    done_criteria: String,
    key: &str,
) -> Result<String> {
    require(tx, actor, Op::WriteTask, &Subject::Buddy { id: owner_id.clone() })?;
    let owner = get_buddy(tx, &owner_id)?;
    let m = Mutation {
        actor,
        workspace_id: &owner.workspace_id,
        buddy_id: Some(&owner_id),
        task_id: parent_id.as_deref(),
        op: "task.create",
        payload: json!({"owner": owner_id, "parent": parent_id, "title": title, "done_criteria": done_criteria}),
        key: Some(key),
    };
    idempotent(tx, &m, |tx| {
        if let Some(parent) = &parent_id {
            let parent_ws = get_task(tx, parent)?.workspace_id;
            if parent_ws != owner.workspace_id {
                return Err(CoreError::Invalid(format!("parent {parent} is in workspace {parent_ws}")));
            }
        }
        let position = appended_position(tx, parent_id.as_deref())?;
        let id = new_id("task");
        let now = now_iso();
        tx.execute(
            "INSERT INTO task (id, workspace_id, owner_id, parent_id, title, done_criteria, status, position, created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'open', ?7, ?8, ?8)",
            params![id, owner.workspace_id, owner_id, parent_id, title, done_criteria, position, now],
        )?;
        Ok(id)
    })
}

fn update(tx: &Transaction, actor: &Actor, task_id: &str, base_revision: i64, c: TaskChanges, key: &str) -> Result<String> {
    let task = get_task(tx, task_id)?;
    require(tx, actor, Op::WriteTask, &Subject::Buddy { id: task.owner_id.clone() })?;
    if let Some(new_owner) = &c.owner_id {
        require(tx, actor, Op::WriteTask, &Subject::Buddy { id: new_owner.clone() })?;
    }
    // Authority for a move: placing a task under a parent writes into that parent's subtree, so
    // the actor also needs write_task on the PARENT's owner (self-or-transitive-manager; the owner
    // always) — stricter than create, which checks only the new task's owner. Top level: no more.
    if let Some(ParentRef::Task { id }) = &c.parent {
        require(tx, actor, Op::WriteTask, &Subject::Buddy { id: get_task(tx, id)?.owner_id })?;
    }
    let m = Mutation {
        actor,
        workspace_id: &task.workspace_id,
        buddy_id: Some(&task.owner_id),
        task_id: Some(task_id),
        op: "task.update",
        payload: json!({"base": base_revision, "title": c.title, "done_criteria": c.done_criteria, "status": c.status.map(|s| s.as_str()),
            "next_action": c.next_action, "blocked_reason": c.blocked_reason, "evidence": c.evidence, "paused": c.paused,
            "position": c.position, "pin": c.pin, "owner": c.owner_id, "parent": c.parent}),
        key: Some(key),
    };
    idempotent(tx, &m, |tx| {
        if task.revision != base_revision {
            return Err(CoreError::RevisionConflict { expected: base_revision, current: task.revision });
        }
        // A move to the parent it already has is no move. A moved task appends (create's rule)
        // unless the same write names its position.
        let parent_id = match &c.parent {
            Some(parent) => checked_move(tx, &task, parent)?,
            None => task.parent_id.clone(),
        };
        let moved = parent_id != task.parent_id;
        let position = match moved {
            true => c.position.map_or_else(|| appended_position(tx, parent_id.as_deref()), Ok)?,
            false => c.position.unwrap_or(task.position),
        };
        let next = Task {
            title: c.title.unwrap_or(task.title.clone()),
            done_criteria: c.done_criteria.unwrap_or(task.done_criteria.clone()),
            status: c.status.unwrap_or(task.status),
            next_action: c.next_action.or(task.next_action.clone()),
            blocked_reason: c.blocked_reason.or(task.blocked_reason.clone()),
            evidence: c.evidence.unwrap_or(task.evidence.clone()),
            paused: c.paused.unwrap_or(task.paused),
            position,
            pin: c.pin.unwrap_or(task.pin),
            parent_id,
            owner_id: c.owner_id.unwrap_or(task.owner_id.clone()),
            revision: task.revision + 1,
            updated_at: now_iso(),
            ..task.clone()
        };
        if next.status == TaskStatus::Blocked && next.blocked_reason.as_deref().unwrap_or("").trim().is_empty() {
            return Err(CoreError::Invalid("a blocked task needs a blocked_reason".into()));
        }
        // A pin is a Home-level selection: only a top-level task (an initiative) can carry one.
        // Post-move parent: a pinned task moves under a parent only if this write unpins it.
        if next.pin < 0 || (next.pin > 0 && next.parent_id.is_some()) {
            return Err(CoreError::Invalid("only a top-level task can be pinned (pin >= 0; 0 unpins)".into()));
        }
        // A move keeps the epoch: runs belong to the task, not its place. Oompa portfolio admission
        // re-walks ancestry per request (oompa-portfolio.ts `portfolioTask`): new roots judge it.
        // Pattern: fix-guards (docs/patterns.md#fix-guards)
        // Unpausing used to bump the epoch too, silently cancelling a request queued while the
        // task was paused (it showed `task_paused`, then vanished instead of running). Only
        // pausing invalidates. Guard: buddies-v2 "task_paused ... becomes claimable".
        let invalidates = (next.paused && !task.paused)
            || next.owner_id != task.owner_id
            || (next.status == TaskStatus::Cancelled && task.status != TaskStatus::Cancelled);
        let epoch = task.epoch + i64::from(invalidates);
        tx.execute(
            "UPDATE task SET title = ?2, done_criteria = ?3, status = ?4, next_action = ?5, blocked_reason = ?6, evidence = ?7,
               paused = ?8, position = ?9, owner_id = ?10, epoch = ?11, revision = ?12, updated_at = ?13, pin = ?14, parent_id = ?15
             WHERE id = ?1",
            params![
                task.id,
                next.title,
                next.done_criteria,
                next.status,
                next.next_action,
                next.blocked_reason,
                evidence_json(&next.evidence),
                next.paused,
                next.position,
                next.owner_id,
                epoch,
                next.revision,
                next.updated_at,
                next.pin,
                next.parent_id
            ],
        )?;
        cancel_queued(tx, "task_epoch_stale", None, "task_id = ?2 AND task_epoch < ?3", params![next.updated_at, task.id, epoch])?;
        // The keyed payload is the idempotency hash, so it cannot hold the old parent (write-time
        // state); an unkeyed `task.move` fact, written once with the update, keeps it.
        if moved {
            let payload = json!({"from": task.parent_id, "to": next.parent_id, "revision": next.revision});
            record_fact(tx, &Mutation { op: "task.move", payload, key: None, ..m }, &task.id)?;
        }
        Ok(task.id.clone())
    })
}

/// Where a new child of `parent` goes (create's rule): after its siblings; top level takes 0.
fn appended_position(tx: &Transaction, parent: Option<&str>) -> Result<i64> {
    let sql = "SELECT coalesce(max(position), -1) + 1 FROM task WHERE parent_id = ?1";
    parent.map_or(Ok(0), |parent| Ok(tx.query_row(sql, [parent], |r| r.get(0))?))
}

/// κ for a move: the new `parent_id`, or a typed refusal. Runs inside the idempotent work, so a
/// replayed move is not re-judged against the tree it has since changed.
fn checked_move(tx: &Transaction, task: &Task, parent: &ParentRef) -> Result<Option<String>> {
    let ParentRef::Task { id } = parent else { return Ok(None) };
    let parent = get_task(tx, id)?;
    // The new parent's ancestor chain, itself included (PK lookups; UNION stops on a cycle).
    let sql =
        "WITH RECURSIVE up(id) AS (SELECT ?1 UNION SELECT t.parent_id FROM task t JOIN up ON t.id = up.id WHERE t.parent_id IS NOT NULL)
               SELECT EXISTS(SELECT 1 FROM up WHERE id = ?2)";
    let cycle: bool = tx.prepare_cached(sql)?.query_row(params![id, task.id], |r| r.get(0))?;
    let refusal = match () {
        _ if parent.workspace_id != task.workspace_id => format!("it is in workspace {}", parent.workspace_id),
        _ if parent.status == TaskStatus::Cancelled => "it is cancelled".to_string(),
        _ if cycle => "that is the task's own subtree (a cycle)".to_string(),
        _ => return Ok(Some(parent.id)),
    };
    Err(CoreError::Invalid(format!("cannot move {} under {id}: {refusal}", task.id)))
}
