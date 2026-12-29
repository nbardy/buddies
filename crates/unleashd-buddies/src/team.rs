//! Team admin: creating buddies and changing their profile, manager, limits and status. Owner
//! only (`Op::Admin`); a buddy never edits the team (02 §8.3 `team_admin`).

use crate::error::{CoreError, Result};
use crate::runs::cancel_queued;
use crate::store::{Mutation, Store, get_buddy, idempotent, manages, new_id, now_iso, require, workspace_row};
use crate::types::*;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::json;

impl Store {
    /// The same folder resolution as registration, without scanning every workspace per turn.
    pub fn get_workspace(&self, id: &str) -> Result<Workspace> {
        get_workspace(&self.conn, id)
    }

    /// Registers a folder, preserving workspace identity when its checkout moves.
    // Pattern: one-write-path (docs/patterns.md#one-write-path)
    // Fix-guard: the 2026-10-14 rename duplicated the workspace and stranded Buddy turns.
    // Reuse only one missing checkout with matching history; never merge active clones.
    // Guard: bootstrap follows a renamed checkout without duplicating its team.
    pub fn create_workspace(&mut self, actor: &Actor, input: WorkspaceInput) -> Result<Workspace> {
        crate::folder_probe::PROBE.clear();
        self.write(|tx| {
            require(tx, actor, Op::Admin, &Subject::Owner)?;
            let exact = workspace_at(tx, &input.root_path)?;
            let found = match exact {
                Some(found) => Some(found),
                None => {
                    let mut candidates = Vec::new();
                    if let Some(identity) = &input.repository_identity {
                        let mut stmt = tx.prepare_cached("SELECT id, name, root_path, created_at, folders, repository_identity FROM workspace WHERE repository_identity = ?1")?;
                        for candidate in stmt.query_map([identity], workspace_row)? {
                            let candidate = candidate?;
                            let mut missing = true;
                            for folder in candidate.folders.as_ref().unwrap() {
                                // Permission or I/O errors are not evidence that a checkout moved.
                                if std::path::Path::new(folder).try_exists()? { missing = false; }
                            }
                            if missing { candidates.push(candidate); }
                        }
                    }
                    if candidates.len() > 1 {
                        return Err(CoreError::Invalid("multiple missing workspaces share this repository history; registration is ambiguous".into()));
                    }
                    candidates.pop()
                }
            };
            if let Some(found) = found {
                let mut folders = found.folders.unwrap();
                folders.retain(|folder| folder != &input.root_path);
                folders.push(input.root_path.clone());
                tx.execute("UPDATE workspace SET root_path = ?2, folders = ?3, repository_identity = coalesce(?4, repository_identity) WHERE id = ?1",
                    params![found.id, input.root_path, serde_json::to_string(&folders)?, input.repository_identity])?;
                return get_workspace(tx, &found.id);
            }
            let id = new_id("project");
            let m = Mutation {
                actor,
                workspace_id: &id,
                buddy_id: None,
                task_id: None,
                op: "workspace.create",
                payload: json!({"name": input.name, "root_path": input.root_path}),
                key: None,
            };
            idempotent(tx, &m, |tx| {
                tx.execute(
                    "INSERT INTO workspace (id, name, root_path, created_at, folders, repository_identity) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![id, input.name, input.root_path, now_iso(), serde_json::to_string(&vec![&input.root_path])?, input.repository_identity],
                )?;
                // Fix-guard: a fresh install's Home posts to #general, and the crate gave new
                // workspaces no channel, so Home rendered no composer (fresh-install trial
                // 2026-10-05, agent_notes/2026-10-05_fresh-install-launch-blockers-decision.md).
                // Created in this same write so the client never find-or-creates it. Guarded by
                // `new_workspace_has_general_once` in tests/core.rs.
                // NOT inserted for an existing workspace (early return above): backfilling live
                // stores is a separate decision.
                tx.execute(
                    "INSERT INTO channel (id, workspace_id, kind, name, purpose, created_at)
                     VALUES (?1, ?2, 'public', 'general', 'Workspace-wide discussion', ?3)",
                    params![new_id("list"), id, now_iso()],
                )?;
                Ok(id.clone())
            })?;
            workspace_at(tx, &input.root_path)?.ok_or_else(|| CoreError::not_found("workspace", &id))
        })
    }

    pub fn create_buddy(&mut self, actor: &Actor, input: BuddyCreate) -> Result<Buddy> {
        self.write(|tx| {
            require(tx, actor, Op::Admin, &Subject::Owner)?;
            let m = Mutation {
                actor,
                workspace_id: &input.workspace_id,
                buddy_id: None,
                task_id: None,
                op: "buddy.create",
                payload: json!({"slug": input.slug, "name": input.name, "role": input.role, "manager": manager_id(&input.manager),
                    "provider": input.provider, "model": input.model, "effort": input.reasoning_effort}),
                key: Some(&input.key),
            };
            let id = idempotent(tx, &m, |tx| {
                if let ManagerRef::Buddy { id } = &input.manager {
                    get_buddy(tx, id)?;
                }
                let id = new_id("buddy");
                tx.execute(
                    "INSERT INTO buddy (id, workspace_id, slug, name, role, status, manager_id, provider, model, reasoning_effort,
                       created_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, 'active', ?6, ?7, ?8, ?9, ?10)",
                    params![
                        id,
                        input.workspace_id,
                        input.slug,
                        input.name,
                        input.role,
                        manager_id(&input.manager),
                        input.provider,
                        input.model,
                        input.reasoning_effort,
                        now_iso()
                    ],
                )?;
                Ok(id)
            })?;
            get_buddy(tx, &id)
        })
    }

    pub fn update_buddy(&mut self, actor: &Actor, input: BuddyUpdate) -> Result<Buddy> {
        self.write(|tx| {
            require(tx, actor, Op::Admin, &Subject::Owner)?;
            let buddy = get_buddy(tx, &input.buddy_id)?;
            let c = &input.changes;
            let m = Mutation {
                actor,
                workspace_id: &buddy.workspace_id,
                buddy_id: Some(&buddy.id),
                task_id: None,
                op: "buddy.update",
                payload: json!({"name": c.name, "role": c.role, "manager": c.manager.as_ref().map(manager_id),
                    "provider": setting_json(&c.provider), "model": setting_json(&c.model),
                    "effort": setting_json(&c.reasoning_effort), "model_exact": c.model_exact,
                    "max_active_runs": c.max_active_runs, "status": c.status.map(BuddyStatus::as_str)}),
                key: Some(&input.key),
            };
            let id = idempotent(tx, &m, |tx| {
                if let Some(ManagerRef::Buddy { id }) = &c.manager {
                    reject_cycle(tx, &buddy.id, id)?;
                }
                tx.execute(
                    "UPDATE buddy SET name = coalesce(?2, name), role = coalesce(?3, role),
                       manager_id = CASE ?4 WHEN 1 THEN ?5 ELSE manager_id END,
                       provider = CASE ?11 WHEN 1 THEN ?6 ELSE provider END, model = CASE ?12 WHEN 1 THEN ?7 ELSE model END,
                       reasoning_effort = CASE ?13 WHEN 1 THEN ?8 ELSE reasoning_effort END,
                       max_active_runs = coalesce(?9, max_active_runs), status = coalesce(?10, status),
                       model_exact = coalesce(?14, model_exact)
                     WHERE id = ?1",
                    params![
                        buddy.id,
                        c.name,
                        c.role,
                        c.manager.is_some(),
                        c.manager.as_ref().and_then(manager_id),
                        c.provider.as_ref().and_then(Setting::column),
                        c.model.as_ref().and_then(Setting::column),
                        c.reasoning_effort.as_ref().and_then(Setting::column),
                        c.max_active_runs,
                        c.status,
                        c.provider.is_some(),
                        c.model.is_some(),
                        c.reasoning_effort.is_some(),
                        c.model_exact
                    ],
                )?;
                archive_side_effects(tx, &buddy.id, c.status)?;
                Ok(buddy.id.clone())
            })?;
            get_buddy(tx, &id)
        })
    }
}

fn get_workspace(conn: &Connection, id: &str) -> Result<Workspace> {
    conn.prepare_cached("SELECT id, name, root_path, created_at, folders, repository_identity FROM workspace WHERE id = ?1")?
        .query_row([id], workspace_row)
        .optional()?
        .ok_or_else(|| CoreError::not_found("workspace", id))
}

fn workspace_at(conn: &Connection, root_path: &str) -> Result<Option<Workspace>> {
    Ok(conn
        .prepare_cached("SELECT id, name, root_path, created_at, folders, repository_identity FROM workspace WHERE id = (SELECT workspace_id FROM workspace_folder WHERE path = ?1)")?
        .query_row([root_path], workspace_row)
        .optional()?)
}

/// The event payload of a profile change: unchanged (null), cleared, or the new value. Distinct
/// payloads keep an idempotency key from matching a different change.
fn setting_json(setting: &Option<Setting>) -> serde_json::Value {
    match setting {
        None => serde_json::Value::Null,
        Some(Setting::Default) => json!({"default": true}),
        Some(Setting::Set { value }) => json!(value),
    }
}

fn manager_id(manager: &ManagerRef) -> Option<&str> {
    match manager {
        ManagerRef::Nobody => None,
        ManagerRef::Buddy { id } => Some(id),
    }
}

/// A buddy cannot report to itself or to anyone who (transitively) reports to it.
fn reject_cycle(conn: &Connection, buddy: &str, manager: &str) -> Result<()> {
    get_buddy(conn, manager)?;
    // A cycle: the manager is the buddy itself, or reports to it up the chain.
    match manager == buddy || manages(conn, buddy, manager)? {
        true => Err(CoreError::Invalid(format!("{buddy} cannot report to {manager}: that is a reporting cycle"))),
        false => Ok(()),
    }
}

/// Archiving a buddy cancels its queued runs: an archived buddy is never claimed again, so they
/// would otherwise stay queued forever. Running runs end when their runner settles them.
fn archive_side_effects(tx: &Transaction, buddy: &str, status: Option<BuddyStatus>) -> Result<()> {
    match status {
        Some(BuddyStatus::Archived) => {
            cancel_queued(tx, "archived", Some("the buddy was archived"), "buddy_id = ?2", params![now_iso(), buddy])?;
            Ok(())
        }
        Some(BuddyStatus::Active) | None => Ok(()),
    }
}
