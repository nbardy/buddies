//! Expeditions: the standalone host `bin/expedition.mjs` (run folders under `EXPEDITION_HOME` or
//! `~/.expedition/runs`), read here without a process, and the owner's REST over it. The Buddy
//! `expedition` tool (`buddies_mcp.rs`) uses the same reader and the same bridge for what must
//! act; there is one way to ask the host. Owner routes live on the gated router, never on the MCP
//! port.
//!
//! Proposals: a Buddy PROPOSES (`propose`: the host checks and snapshots the plan, a card is posted
//! to the owner), only the owner STARTS (`approve`). A proposal lives beside the runs in
//! `<home>/.proposals/<id>/` (`proposal.json`, the `plan.expedition.ts` snapshot, `declined.json`
//! once declined) and its id becomes the run's id, so the chip that asked for approval is the chip
//! that shows the run.

use crate::buddies_mcp::{ERROR_CHARS, clip};
use crate::error::{ApiError, ApiResult};
use crate::state::AppState;
use axum::body::Bytes;
use axum::extract::{Path as Route, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use unleashd_buddies::CoreError;
use unleashd_buddies::types::{Actor, BuddyStatus, ChannelRef, PostInput, PostKind, RunInput};

// A call that answers at once (list/status/abort/stop) gets this long; continue/rewrite host the
// run until it settles, so they are answered after a short grace and left running.
const CLI_TIMEOUT: Duration = Duration::from_secs(60);
const HOST_GRACE: Duration = Duration::from_secs(5);

pub fn router() -> Router<AppState> {
    Router::new()
        .route("/api/expeditions", get(list))
        .route("/api/expeditions/{id}", get(one))
        .route("/api/expeditions/{id}/answer", post(answer))
        .route("/api/expeditions/{id}/pause", post(pause))
        .route("/api/expeditions/{id}/resume", post(resume))
        .route("/api/expeditions/{id}/approve", post(approve))
        .route("/api/expeditions/{id}/decline", post(decline))
        .route("/api/expeditions/{id}/chat", post(chat))
}

pub(crate) fn unavailable(message: impl Into<String>) -> ApiError {
    ApiError::Conflict { code: "unavailable".into(), message: message.into() }
}

/// `bin/expedition.mjs` of this install: `UNLEASHD_CHECKOUT_ROOT`, the crate's checkout, then the
/// working directory and its ancestors.
fn cli() -> ApiResult<PathBuf> {
    let mut roots: Vec<PathBuf> = std::env::var_os("UNLEASHD_CHECKOUT_ROOT").map(PathBuf::from).into_iter().collect();
    roots.push(Path::new(env!("CARGO_MANIFEST_DIR")).join("../.."));
    if let Ok(cwd) = std::env::current_dir() {
        roots.extend(cwd.ancestors().map(Path::to_path_buf));
    }
    roots
        .into_iter()
        .map(|root| root.join("bin/expedition.mjs"))
        .find(|cli| cli.is_file())
        .ok_or_else(|| unavailable("bin/expedition.mjs is absent: this install has no expedition host"))
}

/// The host's run home (`runHome()`: `EXPEDITION_HOME` or `~/.expedition/runs`).
fn home() -> ApiResult<PathBuf> {
    match std::env::var_os("EXPEDITION_HOME") {
        Some(home) => Ok(PathBuf::from(home)),
        None => Ok(PathBuf::from(std::env::var_os("HOME").ok_or_else(|| unavailable("HOME is unset"))?).join(".expedition/runs")),
    }
}

/// The run folder for `id`.
pub(crate) fn folder(id: &str) -> ApiResult<PathBuf> {
    Ok(home()?.join(id))
}

/// An id that names one folder: what the host and `propose` mint (`[A-Za-z0-9_-]`), never a path.
fn valid_id(id: &str) -> ApiResult<&str> {
    let plain = !id.is_empty() && id.len() <= 80 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if plain { Ok(id) } else { Err(ApiError::bad_request("not an expedition id")) }
}

fn json_or_text(output: &str) -> Value {
    serde_json::from_str(output.trim()).unwrap_or_else(|_| json!({ "output": clip(output.trim(), ERROR_CHARS) }))
}

/// One CLI call that answers at once. `Err(text)` is the CLI's failure, which the TS tool
/// returned as `{issues}`.
pub(crate) async fn call(args: &[&str]) -> ApiResult<Result<Value, String>> {
    let mut command = tokio::process::Command::new("node");
    command.arg(cli()?).args(args).arg("--json").stdin(Stdio::null()).kill_on_drop(true);
    let out = tokio::time::timeout(CLI_TIMEOUT, command.output())
        .await
        .map_err(|_| ApiError::Internal(format!("expedition {} timed out", args[0])))??;
    if out.status.success() {
        return Ok(Ok(json_or_text(&String::from_utf8_lossy(&out.stdout))));
    }
    Ok(Err(clip(String::from_utf8_lossy(&out.stderr).trim(), ERROR_CHARS)))
}

/// A CLI call that hosts the run (continue, rewrite, answer to an idle run): a fast failure is
/// reported; one still up after the grace keeps running as the run's host, its output in `log`.
pub(crate) async fn host(state: &AppState, id: &str, workspace_id: Option<&str>, args: &[&str]) -> ApiResult<Value> {
    let log = std::env::temp_dir().join(format!("expedition-{id}-{}-{}.log", args[0], uuid::Uuid::new_v4().simple()));
    let file = std::fs::File::create(&log)?;
    let mut command = tokio::process::Command::new("node");
    command
        .arg(cli()?)
        .args(args)
        .arg("--json")
        .stdin(Stdio::null())
        .stdout(file.try_clone()?)
        .stderr(file)
        // Its own group: a run lasts hours, and stopping the server's group (launchd, Ctrl-C on the
        // dev supervisor) must not take it along.
        .process_group(0);
    // When the loopback MCP endpoint is bound and the expedition belongs to a workspace, hand the
    // host a scoped board secret so each worker turn can lease an ephemeral `buddy-<uuid>` MCP
    // grant on its `expedition-<id>` shared channel.
    let board_secret = match (*state.mcp_addr.read().await, workspace_id.filter(|w| !w.is_empty())) {
        (Some(addr), Some(ws)) => {
            let secret = state.grants.issue_board(id.to_string(), ws.to_string());
            command
                .env("EXPEDITION_BOARD_URL", format!("http://127.0.0.1:{}", addr.port()))
                .env("EXPEDITION_BOARD_SECRET", &secret)
                .env("EXPEDITION_ID", id);
            Some(secret)
        }
        _ => None,
    };
    let mut child = command.spawn()?;
    let Ok(status) = tokio::time::timeout(HOST_GRACE, child.wait()).await else {
        return Ok(json!({ "id": id, "running": true, "pid": child.id(), "log": log }));
    };
    if let Some(secret) = &board_secret {
        state.grants.revoke_board(secret);
    }
    let output = std::fs::read_to_string(&log).unwrap_or_default();
    let _ = std::fs::remove_file(&log);
    Ok(if status?.success() { json_or_text(&output) } else { json!({ "issues": [clip(output.trim(), ERROR_CHARS)] }) })
}

// ---- reading the run folder (no process) -------------------------------------------------------
//
// Fix-guard: every Activity panel used to spawn `node` (twice: the launcher and tsx) every 10 s to
// list runs (2026-12-16). A poll is now one directory listing and one `stat` per run; a file is
// parsed only when its size or mtime moved, so concurrent polls need no single-flight. The host
// writes `state.json` by rename, so a reader never sees a torn file. The projection below is the
// Rust twin of `viewOfState` in `server/src/expedition/engine.ts` (which stays the CLI's own
// `status`); guard: `run_row_is_the_hosts_view` and the e2e contract's seeded run folders.

struct Seen {
    modified: SystemTime,
    len: u64,
    row: Value,
}

static SEEN: LazyLock<Mutex<HashMap<PathBuf, Seen>>> = LazyLock::new(Mutex::default);

fn millis(t: SystemTime) -> u64 {
    t.duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// `path`'s JSON projected by `project`, remembered until the file's size or mtime changes. The row
/// carries `updatedAt`, the file's mtime.
fn cached(path: &Path, project: fn(&Value) -> Option<Value>, touched: &mut HashSet<PathBuf>) -> Option<Value> {
    touched.insert(path.to_path_buf());
    let meta = std::fs::metadata(path).ok()?;
    let (modified, len) = (meta.modified().ok()?, meta.len());
    let mut seen = SEEN.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(hit) = seen.get(path).filter(|s| s.modified == modified && s.len == len) {
        return Some(hit.row.clone());
    }
    let parsed: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    let mut row = project(&parsed)?;
    row["updatedAt"] = json!(millis(modified));
    seen.insert(path.to_path_buf(), Seen { modified, len, row: row.clone() });
    Some(row)
}

/// Drop what the host did not send: a `null` is an absent field on the wire.
fn without_nulls(mut row: Value) -> Value {
    if let Some(map) = row.as_object_mut() {
        map.retain(|_, v| !v.is_null());
    }
    row
}

/// `state.json` → the host's `ExpeditionView` (`viewOfState`).
fn run_row(state: &Value) -> Option<Value> {
    let contract = &state["contract"];
    let status = state["status"].as_str()?;
    let steps: Vec<Value> = state["steps"]
        .as_object()?
        .values()
        .map(|step| {
            let mut view = json!({});
            for key in ["key", "hash", "who", "state", "cost", "why", "conversationId", "commit"] {
                view[key] = step[key].clone();
            }
            // The host reports an attempt only from the second on.
            if step["attempt"].as_u64().is_some_and(|n| n > 1) {
                view["attempt"] = step["attempt"].clone();
            }
            without_nulls(view)
        })
        .collect();
    let questions: Vec<Value> = if status == "stopped" {
        Vec::new()
    } else {
        state["questions"].as_object().map(|q| q.values().cloned().collect()).unwrap_or_default()
    };
    Some(without_nulls(json!({
        "id": state["id"],
        "workspaceId": state["workspaceId"],
        "at": state["at"],
        "repo": state["repo"],
        "managerId": contract["leader"].as_str().and_then(|l| l.strip_prefix("buddy:")).unwrap_or(""),
        "goal": contract["goal"],
        "budget": contract["budget"],
        "status": status,
        "reason": state["reason"],
        "spend": state["spend"],
        "reserved": 0,
        "steps": steps,
        "questions": questions,
        "versions": state["versions"],
    })))
}

/// `proposal.json` → the row a proposal shows until it is approved (then the run's row replaces it).
fn proposal_row(p: &Value) -> Option<Value> {
    let preview = &p["preview"];
    Some(without_nulls(json!({
        "id": p["id"].as_str()?,
        "workspaceId": p["workspaceId"],
        "at": p["at"],
        "repo": p["repo"],
        "managerId": p["buddyId"],
        "status": "proposed",
        "goal": preview["goal"].as_str()?,
        "budget": preview["budget"],
        "spend": 0,
        "reserved": 0,
        "steps": [],
        "questions": [],
        "proposal": { "hash": p["hash"].as_str()?, "preview": preview },
    })))
}

/// The main checkout of `repo` when `repo` is a linked git worktree (its `.git` is a file naming
/// `<main>/.git/worktrees/<name>`); `None` for a main checkout, a clone or a submodule.
fn main_repo(repo: &str) -> Option<String> {
    let pointer = std::fs::read_to_string(Path::new(repo).join(".git")).ok()?;
    let target = pointer.trim().strip_prefix("gitdir:")?.trim();
    let target = Path::new(repo).join(target); // an absolute `target` replaces the base
    let worktrees = target.parent()?;
    if worktrees.file_name()? != "worktrees" {
        return None;
    }
    Some(worktrees.parent()?.parent()?.to_string_lossy().into_owned())
}

fn path_contains(root: &str, candidate: Option<&str>) -> bool {
    let root = root.trim_end_matches('/');
    if root.is_empty() {
        return false;
    }
    let Some(candidate) = candidate.map(|c| c.trim_end_matches('/')).filter(|c| !c.is_empty()) else {
        return false;
    };
    candidate == root || candidate.strip_prefix(root).is_some_and(|rest| rest.starts_with('/'))
}

/// Resolve which workspace owns an expedition row: a workspace-bound run names its `workspaceId`
/// directly; a standalone CLI run (`workspaceId == "local"`) belongs to the workspace with the
/// most specific matching folder (`root_path` or registered `folders`) containing `repo` or
/// `mainRepo` (matching `resolveExpeditionWorkspace` in the client).
pub(crate) fn resolved_workspace_id<'a>(row: &'a Value, workspaces: &'a [unleashd_buddies::types::Workspace]) -> Option<&'a str> {
    if let Some(ws) = row["workspaceId"].as_str().filter(|w| !w.is_empty() && *w != "local") {
        return Some(ws);
    }
    let repo = row["repo"].as_str();
    let main_repo = row["mainRepo"].as_str();
    let mut best: Option<(&str, usize)> = None;
    for ws in workspaces {
        let candidates = ws.folders.as_deref().into_iter().flatten().map(String::as_str).chain(std::iter::once(ws.root_path.as_str()));
        for root in candidates {
            let trimmed = root.trim_end_matches('/');
            if (path_contains(trimmed, repo) || path_contains(trimmed, main_repo)) && best.is_none_or(|(_, len)| trimmed.len() > len) {
                best = Some((ws.id.as_str(), trimmed.len()));
            }
        }
    }
    best.map(|(id, _)| id)
}

/// Every run and open proposal under `home`, unordered. Blocking: callers use `views`.
fn scan(home: &Path) -> Vec<Value> {
    let dirs = |at: &Path| -> Vec<(String, PathBuf)> {
        let Ok(read) = std::fs::read_dir(at) else { return Vec::new() };
        read.flatten()
            .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
            .filter_map(|e| Some((e.file_name().into_string().ok()?, e.path())))
            .filter(|(name, _)| !name.starts_with('.'))
            .collect()
    };
    let mut touched = HashSet::new();
    let mut rows = Vec::new();
    let mut runs = HashSet::new();
    for (name, dir) in dirs(home) {
        if let Some(row) = cached(&dir.join("state.json"), run_row, &mut touched) {
            runs.insert(name);
            rows.push(row);
        }
    }
    for (name, dir) in dirs(&home.join(PROPOSALS)) {
        // An approved proposal is its run: one row per id.
        if runs.contains(&name) {
            continue;
        }
        if let Some(mut row) = cached(&dir.join("proposal.json"), proposal_row, &mut touched) {
            if dir.join("declined.json").exists() {
                row["status"] = json!("declined");
            }
            rows.push(row);
        }
    }
    for row in &mut rows {
        let worktree_of = row["repo"].as_str().and_then(main_repo);
        if let Some(main) = worktree_of {
            row["mainRepo"] = json!(main);
        }
        let chat = row["id"].as_str().and_then(|id| cached(&chat_file(home, id), chat_of, &mut touched));
        if let Some(mut chat) = chat {
            if let Some(fields) = chat.as_object_mut() {
                fields.remove("updatedAt");
            }
            row["chat"] = chat;
        }
    }
    SEEN.lock().unwrap_or_else(|e| e.into_inner()).retain(|path, _| touched.contains(path));
    rows
}

const PROPOSALS: &str = ".proposals";

/// The host's view of every run, and every open proposal, newest change first. No process.
pub(crate) async fn views() -> ApiResult<Vec<Value>> {
    let home = home()?;
    let mut rows = tokio::task::spawn_blocking(move || scan(&home)).await?;
    rows.sort_by_key(|v| std::cmp::Reverse(v["updatedAt"].as_u64().unwrap_or(0)));
    Ok(rows)
}

/// Every row with the names of its workspace and manager Buddy when the store knows them.
/// Fix-guard: owners must see runs the Rust cutover left without any UI (2026-12-15); guard
/// `test/e2e/contract.mjs` (`GET /api/expeditions` against a seeded run folder).
pub(crate) async fn rows(state: &AppState) -> ApiResult<Vec<Value>> {
    let mut views = views().await?;
    let managers: Vec<String> = views.iter().filter_map(|v| v["managerId"].as_str().filter(|m| !m.is_empty()).map(String::from)).collect();
    let (workspaces, buddies) = state
        .buddies_read(move |st| {
            let workspaces: HashMap<String, String> = st.list_workspaces()?.into_iter().map(|w| (w.id, w.name)).collect();
            // A manager the store no longer has simply has no name on the row.
            let buddies: HashMap<String, String> =
                managers.into_iter().filter_map(|id| st.get_buddy(&id).ok().map(|b| (id, b.name))).collect();
            Ok((workspaces, buddies))
        })
        .await?;
    for view in &mut views {
        let extra = [
            ("workspaceName", view["workspaceId"].as_str().and_then(|w| workspaces.get(w)).map(|n| Value::from(n.as_str()))),
            ("managerName", view["managerId"].as_str().and_then(|m| buddies.get(m)).map(|n| Value::from(n.as_str()))),
        ];
        for (key, value) in extra {
            if let Some(value) = value {
                view[key] = value;
            }
        }
    }
    Ok(views)
}

async fn row(state: &AppState, id: &str) -> ApiResult<Value> {
    rows(state).await?.into_iter().find(|v| v["id"] == id).ok_or_else(|| ApiError::NotFound(format!("No expedition {id}")))
}

async fn list(State(s): State<AppState>) -> ApiResult<Json<Vec<Value>>> {
    Ok(Json(rows(&s).await?))
}

async fn one(State(s): State<AppState>, Route(id): Route<String>) -> ApiResult<Json<Value>> {
    Ok(Json(row(&s, &id).await?))
}

/// The copied-store guard: a copy of the live stores never drives agent turns.
pub(crate) fn execution_allowed(s: &AppState) -> ApiResult<()> {
    if s.config.execution_enabled {
        return Ok(());
    }
    let why = s.config.execution_disabled_reason.clone().unwrap_or_default();
    Err(ApiError::Forbidden(format!("expeditions are disabled on this backend: {why}")))
}

/// The owner answers a pending `x.ask`/`x.confirm`: the host's own `expedition answer`, which a
/// live host takes over its socket and an idle run boots to receive (`expedition answer` in
/// `server/src/expedition/cli.ts`). The question's kind decides the type: `confirm` takes a
/// boolean, text takes text, so a text answer that spells `true` stays text.
async fn answer(State(s): State<AppState>, Route(id): Route<String>, body: Bytes) -> ApiResult<Json<Value>> {
    let body: Value = serde_json::from_slice(&body).map_err(|e| ApiError::bad_request(e.to_string()))?;
    let key = body["key"].as_str().ok_or_else(|| ApiError::bad_request("key must be a string"))?;
    let view = row(&s, &id).await?;
    let question = view["questions"]
        .as_array()
        .and_then(|qs| qs.iter().find(|q| q["key"] == key))
        .ok_or_else(|| ApiError::bad_request(format!("{id} is not waiting on {key}")))?;
    let value = match (question["kind"].as_str(), &body["value"]) {
        (Some("confirm"), Value::Bool(flag)) => flag.to_string(),
        (Some("confirm"), _) => return Err(ApiError::bad_request("this question takes a boolean")),
        (_, Value::String(text)) => text.clone(),
        (_, _) => return Err(ApiError::bad_request("this question takes text")),
    };
    execution_allowed(&s)?;
    // `--` so an answer that starts with `-` is a value, not a flag.
    let ws = view["workspaceId"].as_str();
    Ok(Json(host(&s, &id, ws, &["answer", "--", &id, key, &value]).await?))
}

/// Non-terminal pause: stops active turns and exits the host cleanly while preserving DAG state,
/// pending questions, and the `#expedition-<id>` message board for a later `resume`.
async fn pause(State(s): State<AppState>, Route(id): Route<String>, body: Bytes) -> ApiResult<Json<Value>> {
    let body: Value =
        if body.is_empty() { json!({}) } else { serde_json::from_slice(&body).map_err(|e| ApiError::bad_request(e.to_string()))? };
    let why = body["why"].as_str().unwrap_or("paused by owner");
    let view = row(&s, &id).await?;
    if !view["proposal"].is_null() {
        return Err(ApiError::conflict("not_started", "cannot pause a proposal before approval"));
    }
    execution_allowed(&s)?;
    match call(&["pause", &id, "--why", why]).await? {
        Ok(view) => Ok(Json(view)),
        Err(msg) => Err(ApiError::conflict("pause_failed", msg)),
    }
}

/// Resume a paused (or held) expedition, reusing its cached DAG state and preserved `#expedition-<id>` board.
async fn resume(State(s): State<AppState>, Route(id): Route<String>, body: Bytes) -> ApiResult<Json<Value>> {
    let body: Value =
        if body.is_empty() { json!({}) } else { serde_json::from_slice(&body).map_err(|e| ApiError::bad_request(e.to_string()))? };
    let why = body["why"].as_str().unwrap_or("resumed by owner");
    let view = row(&s, &id).await?;
    if !view["proposal"].is_null() {
        return Err(ApiError::conflict("not_started", "cannot resume a proposal before approval"));
    }
    execution_allowed(&s)?;
    let ws = view["workspaceId"].as_str();
    Ok(Json(host(&s, &id, ws, &["resume", &id, "--why", why]).await?))
}

// ---- the owner's chat about one expedition -----------------------------------------------------
//
// Fix-guard: this chat was built and lost twice. 4db6ddf restored it on 2026-11-18; 15d4041
// deleted it with the v1 expedition UI on 2026-12-10, and the Rust server never got its route.
// The owner had to ask for it a third time (2026-12-29). Guards:
// `a_buddy_proposes_and_only_the_owner_starts_it` (one thread, kept from proposal to run, wakes
// nobody) and the chat-pane tests in client/test/expeditions-view.test.tsx.

/// Which thread is an expedition's chat: `<home>/.chats/<id>.json`, written only here. It sits
/// beside the runs rather than in a run folder, so it never races the host's `state.json`, and
/// a proposal keeps its chat when it becomes its run (one id).
const CHATS: &str = ".chats";

fn chat_file(home: &Path, id: &str) -> PathBuf {
    home.join(CHATS).join(format!("{id}.json"))
}

fn chat_of(chat: &Value) -> Option<Value> {
    Some(json!({
        "channelId": chat["channelId"].as_str()?,
        "rootId": chat["rootId"].as_str()?,
        "buddyId": chat["buddyId"].as_str()?,
    }))
}

/// One chat is opened at a time: a double send finds the thread the first one made.
static CHATTING: LazyLock<tokio::sync::Mutex<()>> = LazyLock::new(Default::default);

/// What the Buddy reads first: the thread's root. The owner's messages are its replies.
fn chat_brief(id: &str, goal: &str, dir: &Path, manages: bool) -> String {
    let dir = dir.display();
    let read = format!(
        "Read it with the expedition tool {{do:\"status\",id:\"{id}\"}} and its folder {dir} (state.json, log.jsonl, plan.expedition.ts)."
    );
    let act = if manages {
        "You manage it: pause, resume, continue, stop, abort {key}, or edit plan.expedition.ts and rewrite (each with {id, why})."
    } else {
        "It was started from the CLI with no manager Buddy; the owner selected you for this chat, so you may act on it: pause, resume, continue, stop, abort {key}, or edit plan.expedition.ts and rewrite (each with {id, why})."
    };
    format!("Chat about expedition {id}: {goal}\nThe owner's messages arrive as replies in this thread; answer here. {read} {act}")
}

/// The owner's chat about one expedition: one thread in the owner's DM with the Buddy that answers
/// for it. The client asks for it on the owner's first message; it is the same thread ever after
/// (restarts, a finished run, a proposal that became its run). The Buddy is the run's manager. A
/// run started from the CLI has none, so the owner names one (`{buddyId}`), who may read and act
/// on the run. The root wakes nobody: the owner's first message, a reply in the DM, wakes the Buddy.
async fn chat(State(s): State<AppState>, Route(id): Route<String>, body: Bytes) -> ApiResult<Json<Value>> {
    let id = valid_id(&id)?.to_string();
    let body: Value =
        if body.is_empty() { json!({}) } else { serde_json::from_slice(&body).map_err(|e| ApiError::bad_request(e.to_string()))? };
    let named = body["buddyId"].as_str().filter(|b| !b.is_empty()).map(String::from);
    let _chatting = CHATTING.lock().await;
    let view = row(&s, &id).await?;
    let manager = view["managerId"].as_str().filter(|m| !m.is_empty()).map(String::from);
    if let (Some(manager), Some(named)) = (manager.as_deref(), named.as_deref())
        && named != manager
    {
        return Err(ApiError::bad_request(format!("{id}'s chat is with its manager {manager}")));
    }
    if view["chat"].is_object() {
        return Ok(Json(view["chat"].clone()));
    }
    let buddy_id = match (manager.as_deref(), named) {
        (Some(manager), _) => manager.to_string(),
        (None, Some(named)) => named,
        (None, None) => return Err(ApiError::bad_request("this run has no manager Buddy: name the Buddy to chat with (buddyId)")),
    };
    let home = home()?;
    let dir = if home.join(&id).join("state.json").exists() { home.join(&id) } else { proposal_dir(&id)? };
    let brief = chat_brief(&id, view["goal"].as_str().unwrap_or_default(), &dir, manager.is_some());
    let workspace = view["workspaceId"].as_str().filter(|w| !w.is_empty() && *w != "local").map(String::from);
    let (buddy, key) = (buddy_id.clone(), format!("expedition-chat:{id}:{buddy_id}"));
    let evidence = vec![format!("expedition:{id}")];
    let (sent, channel) = s
        .buddies_write(move |st| {
            let found = st.get_buddy(&buddy)?;
            if found.status == BuddyStatus::Archived {
                return Err(CoreError::Invalid(format!("{} is archived", found.name)));
            }
            if workspace.as_ref().is_some_and(|w| *w != found.workspace_id) {
                return Err(CoreError::Invalid(format!("{} is not in this expedition's workspace", found.name)));
            }
            let target = ChannelRef::Direct { members: vec![Actor::Owner, Actor::Buddy { id: buddy }] };
            let channel = st.open_channel(&Actor::Owner, target.clone())?;
            let input = PostInput {
                kind: PostKind::Inform,
                body: brief,
                purpose: Some("expedition_chat".into()),
                evidence,
                reply_to_id: None,
                task_id: None,
                from_conversation_id: None,
                // No mention, no wake: an owner inform in a DM wakes only through its mentions.
                mentions: Vec::new(),
                run_config: None,
                broadcast: false,
                key,
            };
            Ok((st.write_post(&Actor::Owner, target, input)?, channel))
        })
        .await?;
    let thread = json!({ "channelId": channel.id, "rootId": sent.post.id, "buddyId": buddy_id });
    let file = chat_file(&home, &id);
    std::fs::create_dir_all(home.join(CHATS))?;
    let next = file.with_extension("json.tmp");
    std::fs::write(&next, thread.to_string())?;
    std::fs::rename(&next, &file)?;
    if sent.created {
        s.notify_buddies_changed();
        s.events.emit_buddy(crate::events::BuddyEvent::Posted { post: sent.post, channel });
    }
    Ok(Json(thread))
}

// ---- proposals ---------------------------------------------------------------------------------

/// Approve and decline are one-at-a-time: a double click or a retry waits here, then finds the
/// run (approve) or the decline already made, and starts nothing twice.
static DECIDING: LazyLock<tokio::sync::Mutex<()>> = LazyLock::new(Default::default);

fn read_json(path: &Path) -> Option<Value> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

fn proposal_dir(id: &str) -> ApiResult<PathBuf> {
    Ok(home()?.join(PROPOSALS).join(valid_id(id)?))
}

/// Who proposes, and where the card goes.
pub(crate) struct Proposer {
    pub actor: Actor,
    pub buddy_id: String,
    pub workspace_id: String,
    /// The run whose input this proposal answers: its channel gets the card.
    pub run_id: Option<String>,
    /// The conversation later replies to the card are delivered to.
    pub conversation_id: String,
}

/// The Buddy tool's `propose {file, at?}`: the host checks the plan (`expedition check`: loads it,
/// resolves its start, lists its first wave, snapshots the file), the proposal is recorded, and the
/// owner gets a chip in the channel the Buddy was working in (a DM with the owner otherwise).
/// Nothing runs: only `approve` starts it. Proposing the same plan from the same start again is
/// the same proposal and the same card.
pub(crate) async fn propose(state: &AppState, who: Proposer, file: String, at: Option<String>) -> ApiResult<Value> {
    if at.as_deref().is_some_and(|at| at != "base") {
        return Err(ApiError::bad_request("at takes only \"base\""));
    }
    let workspace = who.workspace_id.clone();
    let repo = state
        .buddies_read(move |st| Ok(st.list_workspaces()?.into_iter().find(|w| w.id == workspace)))
        .await?
        .map(|w| w.folders.iter().flatten().rev().find(|f| Path::new(f).is_dir()).cloned().unwrap_or(w.root_path))
        .ok_or_else(|| ApiError::NotFound("No such workspace".into()))?;
    let proposals = home()?.join(PROPOSALS);
    let scratch = proposals.join(format!(".check-{}", uuid::Uuid::new_v4().simple()));
    std::fs::create_dir_all(&proposals)?;
    let scratch_arg = scratch.to_string_lossy().into_owned();
    let mut args = vec!["check", "--repo", &repo, "--out", &scratch_arg];
    if at.is_some() {
        args.extend(["--at", "base"]);
    }
    // `--` so a file name that starts with `-` is a file.
    args.extend(["--", &file]);
    let checked = call(&args).await;
    let checked = match checked {
        Ok(Ok(checked)) => checked,
        Ok(Err(issue)) => {
            let _ = std::fs::remove_dir_all(&scratch);
            return Ok(json!({ "issues": [issue] }));
        }
        Err(error) => {
            let _ = std::fs::remove_dir_all(&scratch);
            return Err(error);
        }
    };
    let (Some(hash), preview) = (checked["hash"].as_str(), checked["preview"].clone()) else {
        let _ = std::fs::remove_dir_all(&scratch);
        return Err(ApiError::Internal(format!("expedition check returned {checked}")));
    };
    let start = preview["start"]["commit"].as_str().unwrap_or_default();
    let id = format!("exp_{}", &format!("{:x}", Sha256::digest(format!("{hash}\n{}\n{start}", who.workspace_id)))[..12]);
    let dir = proposals.join(&id);
    let goal = preview["goal"].as_str().unwrap_or_default().to_string();
    let record = json!({
        "id": id, "file": checked["file"], "source": checked["source"], "hash": hash,
        "workspaceId": who.workspace_id, "repo": repo, "buddyId": who.buddy_id,
        "at": millis(SystemTime::now()), "preview": preview,
    });
    {
        let _deciding = DECIDING.lock().await;
        if home()?.join(&id).join("state.json").exists() {
            let _ = std::fs::remove_dir_all(&scratch);
            return Ok(json!({ "id": id, "issues": [
                format!("The owner already approved exactly this plan from this start: see status {id}. Change the plan to propose again.")
            ] }));
        }
        if dir.join("declined.json").exists() {
            let _ = std::fs::remove_dir_all(&scratch);
            return Ok(
                json!({ "id": id, "issues": ["The owner declined exactly this plan from this start. Change the plan to propose again."] }),
            );
        }
        if let Some(mut kept) = read_json(&dir.join("proposal.json")) {
            let _ = std::fs::remove_dir_all(&scratch);
            // The same plan may now come from another file; approval checks the file it came from.
            kept["file"] = checked["file"].clone();
            kept["source"] = checked["source"].clone();
            let next = dir.join("proposal.json.tmp");
            std::fs::write(&next, serde_json::to_vec_pretty(&without_nulls(kept))?)?;
            std::fs::rename(&next, dir.join("proposal.json"))?;
        } else {
            std::fs::write(scratch.join("proposal.json"), serde_json::to_vec_pretty(&without_nulls(record))?)?;
            std::fs::rename(&scratch, &dir)?;
        }
    }
    let budget = &preview["budget"];
    let budget_summary = match budget["usd"].as_f64() {
        Some(usd) => format!("${usd} over {} h", budget["hours"]),
        None => format!("time cap {} h (uncapped LLM)", budget["hours"]),
    };
    let note = format!(
        "Proposed expedition: {goal}\nBudget {budget_summary}. Nothing runs until you approve it from this card."
    );
    let evidence = vec![format!("expedition:{id}")];
    let (actor, run_id) = (who.actor.clone(), who.run_id.clone());
    let (from, proposal_id) = (who.conversation_id.clone(), id.clone());
    let (sent, channel) = state
        .buddies_write(move |s| {
            let (target, reply_to_id) = match run_id.map(|id| s.get_run(&id)).transpose()?.map(|run| run.input) {
                Some(RunInput::Post { post_id } | RunInput::Deliver { post_id }) => {
                    let post = s.get_post(&actor, &post_id)?;
                    (ChannelRef::Id { id: post.channel_id.clone() }, Some(post.root_id.unwrap_or(post.id)))
                }
                _ => (ChannelRef::Direct { members: vec![actor.clone(), Actor::Owner] }, None),
            };
            let channel = s.open_channel(&actor, target.clone())?;
            // One card per thread: the store refuses a key reused for another destination, so
            // proposing the same plan from a second channel failed with the proposal recorded.
            let key = format!("expedition:{proposal_id}:{}", reply_to_id.as_deref().unwrap_or(&channel.id));
            let broadcast = reply_to_id.is_some();
            let input = PostInput {
                kind: PostKind::Inform,
                body: note,
                purpose: Some("expedition".into()),
                evidence,
                reply_to_id,
                task_id: None,
                from_conversation_id: Some(from),
                mentions: Vec::new(),
                run_config: None,
                broadcast,
                key,
            };
            Ok((s.write_post(&actor, target, input)?, channel))
        })
        .await?;
    let card = sent.post.id.clone();
    // A replayed key (the same plan proposed again) announces nothing: it would wake everyone again.
    if sent.created {
        state.events.emit_buddy(crate::events::BuddyEvent::Posted { post: sent.post, channel });
    }
    Ok(without_nulls(json!({
        "id": id,
        "goal": goal,
        "budget": budget,
        "costUsd": preview["costUsd"],
        "start": preview["start"],
        "firstWave": preview["firstWave"],
        "card": card,
        "next": "Waiting for the owner to approve the card; nothing runs until then.",
        // The receipt the transcript turns into the owner's chip (content.rs `receipt_parts`).
        "buddyExpedition": { "id": id },
    })))
}

/// Start the run the owner approved. The body names the plan's hash the card showed; a proposal
/// whose plan is not that hash, or whose snapshot or plan file was edited since (the host refuses
/// it at launch), starts nothing. Idempotent: an approved proposal answers with its run.
async fn approve(State(s): State<AppState>, Route(id): Route<String>, body: Bytes) -> ApiResult<Json<Value>> {
    let body: Value = serde_json::from_slice(&body).map_err(|e| ApiError::bad_request(e.to_string()))?;
    let shown = body["hash"].as_str().ok_or_else(|| ApiError::bad_request("hash must name the plan the card showed"))?;
    execution_allowed(&s)?;
    let dir = proposal_dir(&id)?;
    let started = home()?.join(&id).join("state.json");
    let _deciding = DECIDING.lock().await;
    if started.exists() {
        return Ok(Json(row(&s, &id).await?));
    }
    let proposal = read_json(&dir.join("proposal.json")).ok_or_else(|| ApiError::NotFound(format!("No proposal {id}")))?;
    if dir.join("declined.json").exists() {
        return Err(ApiError::conflict("declined", "this proposal was declined"));
    }
    if proposal["hash"] != shown {
        return Err(ApiError::conflict("plan_changed", "the plan changed after it was proposed; ask for a new proposal"));
    }
    let ws = proposal["workspaceId"].as_str();
    let launched = host(&s, &id, ws, &["run", "--id", &id, "--proposal", &dir.to_string_lossy()]).await?;
    // The run exists once its state does, whatever the host printed (a short plan can finish
    // inside the grace). Otherwise the host refused it: a plan edited since is `plan_changed`.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while !started.exists() && launched["running"] == true && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    if !started.exists() && launched["running"] == true {
        // Its host holds the run's lock, so a retry cannot start a second one.
        return Err(unavailable("the expedition is still starting; look again in a moment"));
    }
    if !started.exists() {
        let why = launched["issues"][0].as_str().unwrap_or("the host did not start the run").to_string();
        return Err(if why.contains("Plan changed") { ApiError::conflict("plan_changed", why) } else { ApiError::Internal(why) });
    }
    Ok(Json(row(&s, &id).await?))
}

/// The owner says no. Idempotent; a proposal already approved cannot be declined (stop its run).
async fn decline(State(s): State<AppState>, Route(id): Route<String>) -> ApiResult<Json<Value>> {
    let dir = proposal_dir(&id)?;
    let _deciding = DECIDING.lock().await;
    if home()?.join(&id).join("state.json").exists() {
        return Err(ApiError::conflict("already_started", "this expedition was approved and is running; stop it instead"));
    }
    if !dir.join("proposal.json").exists() {
        return Err(ApiError::NotFound(format!("No proposal {id}")));
    }
    let declined = dir.join("declined.json");
    if !declined.exists() {
        std::fs::write(&declined, json!({ "at": millis(SystemTime::now()) }).to_string())?;
    }
    Ok(Json(row(&s, &id).await?))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(path: &Path, value: Value) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, value.to_string()).unwrap();
    }

    fn state(id: &str, repo: &str) -> Value {
        json!({
            "id": id, "workspaceId": "local", "at": 5, "repo": repo, "base": "b", "baseLine": "l", "versions": [1],
            "contract": { "goal": "ship it", "leader": "buddy:b1", "budget": { "usd": 3.0, "hours": 2 } },
            "status": "running", "spend": 0.5, "answers": {}, "reason": null,
            "steps": {
                "z-second": { "sid": "s2", "key": "z-second", "hash": "h2", "who": "codex:x", "state": "running", "cost": 0, "attempt": 2, "inputs": {}, "beat": {} },
                "a-first": { "sid": "s1", "key": "a-first", "hash": "h1", "who": "claude:y", "state": "passed", "cost": 0.25, "attempt": 1, "conversationId": "sess-1" },
            },
            "questions": { "go": { "key": "go", "question": "Go?", "kind": "confirm" } },
        })
    }

    /// Fix-guard: the Activity panel spawned node per poll; the reader must give the host's view
    /// from the file alone, in the host's step order, without the host's private fields.
    #[test]
    fn run_row_is_the_hosts_view() {
        let row = run_row(&state("r1", "/repo")).unwrap();
        assert_eq!(row["managerId"], "b1");
        assert_eq!(row["goal"], "ship it");
        assert_eq!(row["reserved"], 0);
        assert!(row.get("reason").is_none(), "a null is an absent field on the wire");
        let keys: Vec<&str> = row["steps"].as_array().unwrap().iter().map(|s| s["key"].as_str().unwrap()).collect();
        assert_eq!(keys, ["z-second", "a-first"], "execution order, not alphabetical");
        assert_eq!(row["steps"][0]["attempt"], 2);
        assert!(row["steps"][1].get("attempt").is_none(), "attempt shows from the second on");
        assert_eq!(row["steps"][1]["conversationId"], "sess-1");
        assert!(row["steps"][0].get("sid").is_none() && row["steps"][0].get("beat").is_none());
        assert_eq!(row["questions"][0]["kind"], "confirm");
        let mut paused = state("r1", "/repo");
        paused["status"] = json!("paused");
        let paused_row = run_row(&paused).unwrap();
        assert_eq!(paused_row["status"], "paused");
        assert_eq!(paused_row["questions"][0]["kind"], "confirm", "a paused run preserves open questions");
        let mut stopped = state("r1", "/repo");
        stopped["status"] = json!("stopped");
        assert_eq!(run_row(&stopped).unwrap()["questions"], json!([]), "a stopped run waits on nobody");
    }

    #[test]
    fn scan_lists_runs_and_open_proposals_and_follows_edits() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path();
        write(&home.join("r1/state.json"), state("r1", "/repo"));
        write(&home.join(".proposals/r1/proposal.json"), json!({ "id": "r1", "hash": "h", "preview": { "goal": "g", "budget": {} } }));
        write(
            &home.join(".proposals/p1/proposal.json"),
            json!({ "id": "p1", "hash": "h", "workspaceId": "w", "buddyId": "b1", "repo": "/repo", "preview": { "goal": "g", "budget": { "usd": 1, "hours": 1 } } }),
        );
        write(&home.join(".proposals/p2/proposal.json"), json!({ "id": "p2", "hash": "h", "preview": { "goal": "g2", "budget": {} } }));
        write(&home.join(".proposals/p2/declined.json"), json!({}));
        std::fs::create_dir_all(home.join(".proposals/.check-x")).unwrap();
        let mut rows = scan(home);
        rows.sort_by_key(|r| r["id"].as_str().unwrap().to_string());
        let seen: Vec<(&str, &str)> = rows.iter().map(|r| (r["id"].as_str().unwrap(), r["status"].as_str().unwrap())).collect();
        assert_eq!(seen, [("p1", "proposed"), ("p2", "declined"), ("r1", "running")], "an approved proposal is its run, once");
        assert_eq!(rows[0]["proposal"]["hash"], "h");
        assert_eq!(rows[0]["managerId"], "b1");
        // A changed file is re-read (size moves), an unchanged one is served from memory.
        let mut next = state("r1", "/repo");
        next["status"] = json!("met");
        write(&home.join("r1/state.json"), next);
        assert!(scan(home).iter().any(|r| r["id"] == "r1" && r["status"] == "met"));
    }

    /// Fix-guard: a run started from a git worktree of a workspace's repo never reached that
    /// workspace's Activity panel, because only the worktree's own path was compared.
    #[test]
    fn a_linked_worktree_names_its_main_checkout() {
        let dir = tempfile::tempdir().unwrap();
        let main = dir.path().join("main");
        let tree = dir.path().join("wt/feature");
        std::fs::create_dir_all(main.join(".git/worktrees/feature")).unwrap();
        std::fs::create_dir_all(&tree).unwrap();
        std::fs::write(tree.join(".git"), format!("gitdir: {}\n", main.join(".git/worktrees/feature").display())).unwrap();
        assert_eq!(main_repo(tree.to_str().unwrap()).as_deref(), main.to_str());
        assert_eq!(main_repo(main.to_str().unwrap()), None, "a main checkout has a .git directory");
        std::fs::create_dir_all(main.join(".git/modules/sub")).unwrap();
        let sub = dir.path().join("sub");
        std::fs::create_dir_all(&sub).unwrap();
        std::fs::write(sub.join(".git"), format!("gitdir: {}\n", main.join(".git/modules/sub").display())).unwrap();
        assert_eq!(main_repo(sub.to_str().unwrap()), None, "a submodule is not a worktree");
    }

    #[test]
    fn ids_name_one_folder() {
        assert!(valid_id("exp_0a1b2c").is_ok() && valid_id("3f9d-1").is_ok());
        for bad in ["", "..", "a/b", "a b", "../x", &"x".repeat(81)] {
            assert!(valid_id(bad).is_err(), "{bad:?}");
        }
    }

    // ---- the whole path: propose, approve, decline, against the real host ----------------------

    use crate::buddies_mcp::{TurnGrantRole, tests::rpc};
    use crate::test_support::{call as request, state_with};
    use unleashd_buddies::types::{BuddyCreate, ManagerRef, Workspace, WorkspaceInput};

    /// Serializes tests that override process-wide `EXPEDITION_HOME`.
    static ENV_LOCK: LazyLock<tokio::sync::Mutex<()>> = LazyLock::new(Default::default);

    #[test]
    fn resolved_workspace_picks_most_specific_folder_and_worktree_main_repo() {
        let ws = |id: &str, root: &str| Workspace {
            id: id.into(),
            name: id.into(),
            root_path: root.into(),
            folders: Some(vec![root.into()]),
            repository_identity: None,
            created_at: String::new(),
        };
        let workspaces = vec![ws("ws_parent", "/git"), ws("ws_repo", "/git/app"), ws("ws_other", "/git/other")];
        assert_eq!(resolved_workspace_id(&json!({ "workspaceId": "ws_other", "repo": "/git/app" }), &workspaces), Some("ws_other"));
        assert_eq!(resolved_workspace_id(&json!({ "workspaceId": "local", "repo": "/git/app" }), &workspaces), Some("ws_repo"));
        assert_eq!(
            resolved_workspace_id(&json!({ "workspaceId": "local", "repo": "/git/_wt/f", "mainRepo": "/git/app" }), &workspaces),
            Some("ws_repo")
        );
        assert_eq!(resolved_workspace_id(&json!({ "workspaceId": "local", "repo": "/git/loft" }), &workspaces), Some("ws_parent"));
        assert_eq!(resolved_workspace_id(&json!({ "workspaceId": "local", "repo": "/tmp/elsewhere" }), &workspaces), None);
    }

    fn git(repo: &Path, args: &[&str]) {
        let out = std::process::Command::new("git")
            .args(["-c", "user.name=T", "-c", "user.email=t@t"])
            .args(args)
            .current_dir(repo)
            .output()
            .unwrap();
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
    }

    fn plan(goal: &str) -> String {
        format!(
            "import {{ workflow, cmd }} from 'expedition';\nexport default workflow({{ goal: '{goal}', budget: {{ usd: 2, hours: 1 }}, run: async () => {{ await cmd('hello', 'echo hi'); }} }});\n"
        )
    }

    async fn tool(state: &AppState, token: &str, action: Value) -> Value {
        let call = json!({ "name": "expedition", "arguments": { "action": action } });
        let reply = rpc(state, token, "tools/call", call).await;
        assert!(reply["result"]["isError"].is_null(), "{reply}");
        serde_json::from_str(reply["result"]["content"][0]["text"].as_str().unwrap()).unwrap()
    }

    async fn post(state: &AppState, uri: &str, body: Value) -> (axum::http::StatusCode, Value) {
        request(router(), state, "POST", uri, &body.to_string()).await
    }

    /// A Buddy proposes through the tool: the host checks the plan, a chip is posted, nothing runs.
    /// Only the owner's approve starts it, once, and not if the plan changed after the proposal or
    /// was declined. Guards the 2026-12-16 `propose` that was refused outright.
    #[tokio::test]
    async fn a_buddy_proposes_and_only_the_owner_starts_it() {
        let _env = ENV_LOCK.lock().await;
        let dir = tempfile::tempdir().unwrap();
        let (home, repo) = (dir.path().join("runs"), dir.path().join("repo"));
        std::fs::create_dir_all(&repo).unwrap();
        unsafe { std::env::set_var("EXPEDITION_HOME", &home) };
        git(&repo, &["init", "-q", "-b", "main"]);
        let file = repo.join("plan.expedition.ts");
        std::fs::write(&file, plan("say hi")).unwrap();
        git(&repo, &["add", "."]);
        git(&repo, &["commit", "-qm", "init"]);

        let state = state_with(&dir, |c| c.execution_enabled = true).await;
        let root = repo.to_string_lossy().into_owned();
        let (workspace_id, buddy_id) = state
            .buddies_write(move |s| {
                let ws =
                    s.create_workspace(&Actor::Owner, WorkspaceInput { repository_identity: None, name: "w".into(), root_path: root })?;
                let buddy = s.create_buddy(
                    &Actor::Owner,
                    BuddyCreate {
                        workspace_id: ws.id.clone(),
                        slug: "a".into(),
                        name: "a".into(),
                        role: "r".into(),
                        manager: ManagerRef::Nobody,
                        provider: None,
                        model: None,
                        reasoning_effort: None,
                        key: "hire-a".into(),
                    },
                )?;
                Ok((ws.id, buddy.id))
            })
            .await
            .unwrap();
        let grant = state.grants.issue(TurnGrantRole::Buddy {
            buddy_id: buddy_id.clone(),
            workspace_id: workspace_id.clone(),
            conversation_id: "conv_a".into(),
            run_id: None,
            subscribes_self: true,
        });

        let proposed = tool(&state, &grant.token, json!({ "do": "propose", "file": file })).await;
        let id = proposed["id"].as_str().unwrap().to_string();
        assert_eq!(proposed["firstWave"][0]["key"], "hello");
        assert_eq!(proposed["buddyExpedition"]["id"], id.as_str(), "the transcript's chip receipt");
        assert!(!home.join(&id).exists(), "proposing starts nothing");
        let row = &rows(&state).await.unwrap()[0];
        assert_eq!((row["id"].as_str(), row["status"].as_str()), (Some(id.as_str()), Some("proposed")));
        assert_eq!(row["workspaceId"], workspace_id.as_str());
        let hash = row["proposal"]["hash"].as_str().unwrap().to_string();
        // The same plan from the same start is the same proposal and the same card.
        let again = tool(&state, &grant.token, json!({ "do": "propose", "file": file })).await;
        assert_eq!((again["id"].as_str(), &again["card"]), (Some(id.as_str()), &proposed["card"]));
        let card = state
            .buddies_read({
                let post_id = proposed["card"].as_str().unwrap().to_string();
                move |s| s.get_post(&Actor::Owner, &post_id)
            })
            .await
            .unwrap();
        assert_eq!(card.evidence, [format!("expedition:{id}")], "the chip the client renders");
        // Proposed again while working in another thread: the same proposal, a card there too.
        let (root, run_id) = state
            .buddies_write({
                let buddy = Actor::Buddy { id: buddy_id.clone() };
                let ask = PostInput {
                    kind: PostKind::Request,
                    body: "plan it".into(),
                    purpose: None,
                    evidence: Vec::new(),
                    reply_to_id: None,
                    task_id: None,
                    from_conversation_id: None,
                    mentions: Vec::new(),
                    run_config: None,
                    broadcast: false,
                    key: "ask".into(),
                };
                move |s| {
                    let root = s.post(&Actor::Owner, ChannelRef::Direct { members: vec![Actor::Owner, buddy] }, ask)?.id;
                    let runs = s.list_runs(unleashd_buddies::types::RunQuery::Buddy { buddy_id }, 5)?;
                    let run = runs.into_iter().find(|r| matches!(&r.input, RunInput::Post { post_id } if *post_id == root)).unwrap();
                    Ok((root, run.id))
                }
            })
            .await
            .unwrap();
        let in_thread = state.grants.issue(TurnGrantRole::Buddy {
            buddy_id: card.author.buddy_id().unwrap().to_string(),
            workspace_id: workspace_id.clone(),
            conversation_id: "conv_b".into(),
            run_id: Some(run_id),
            subscribes_self: true,
        });
        let there = tool(&state, &in_thread.token, json!({ "do": "propose", "file": file })).await;
        assert_eq!(there["id"], id.as_str(), "{there}");
        assert_ne!(there["card"], proposed["card"]);
        let card_id = there["card"].as_str().unwrap().to_string();
        let reply = state.buddies_read(move |s| s.get_post(&Actor::Owner, &card_id)).await.unwrap();
        assert_eq!(reply.root_id.as_deref(), Some(root.as_str()), "in the thread it was working in");
        // A plan that does not load is the Buddy's to fix, not a proposal.
        std::fs::write(repo.join("bad.ts"), "export default 1;\n").unwrap();
        let refused = tool(&state, &grant.token, json!({ "do": "propose", "file": repo.join("bad.ts") })).await;
        assert!(refused["issues"][0].as_str().unwrap().contains("must export default workflow"), "{refused}");
        assert_eq!(rows(&state).await.unwrap().len(), 1);

        // The owner's chat: one thread in the owner's DM with the manager, made once, waking nobody.
        let manager = card.author.buddy_id().unwrap().to_string();
        let runs_of = |state: AppState, buddy_id: String| async move {
            state.buddies_read(move |s| s.list_runs(unleashd_buddies::types::RunQuery::Buddy { buddy_id }, 50)).await.unwrap().len()
        };
        let before = runs_of(state.clone(), manager.clone()).await;
        let chat_uri = format!("/api/expeditions/{id}/chat");
        let (status, thread) = post(&state, &chat_uri, json!({})).await;
        assert_eq!(status.as_u16(), 200, "{thread}");
        assert_eq!(thread["buddyId"], manager.as_str(), "a proposal's chat is with the Buddy that proposed it");
        let (status, again) = post(&state, &chat_uri, json!({})).await;
        assert_eq!((status.as_u16(), &again), (200, &thread), "the same thread every time");
        let (status, body) = post(&state, &chat_uri, json!({ "buddyId": "buddy_someone_else" })).await;
        assert_eq!(status.as_u16(), 400, "a managed run's chat is with its manager: {body}");
        assert_eq!(rows(&state).await.unwrap()[0]["chat"], thread, "every surface reads it off the row");
        let root = state
            .buddies_read({
                let root_id = thread["rootId"].as_str().unwrap().to_string();
                move |s| s.get_post(&Actor::Owner, &root_id)
            })
            .await
            .unwrap();
        assert_eq!(root.evidence, [format!("expedition:{id}")], "the DM root carries the expedition chip");
        assert!(root.body.contains(&format!("{{do:\"status\",id:\"{id}\"}}")), "{}", root.body);
        assert_eq!(runs_of(state.clone(), manager.clone()).await, before, "opening the chat starts no turn");
        // A run started from the CLI has no manager: the owner names the Buddy to chat with.
        let cli_run = json!({
            "id": "cli-run", "workspaceId": "local", "at": 5, "repo": repo, "versions": [1], "status": "running", "spend": 0,
            "contract": { "goal": "by hand", "leader": "owner", "budget": { "usd": 1, "hours": 1 } }, "steps": {}, "questions": {},
        });
        write(&home.join("cli-run/state.json"), cli_run);
        let (status, body) = post(&state, "/api/expeditions/cli-run/chat", json!({})).await;
        assert_eq!(status.as_u16(), 400, "{body}");
        let (status, cli_thread) = post(&state, "/api/expeditions/cli-run/chat", json!({ "buddyId": manager })).await;
        assert_eq!((status.as_u16(), cli_thread["buddyId"].as_str()), (200, Some(manager.as_str())), "{cli_thread}");
        assert_ne!(cli_thread["rootId"], thread["rootId"], "one thread per expedition");
        std::fs::remove_dir_all(home.join("cli-run")).unwrap();

        // Approve: the hash the card showed, once.
        let uri = format!("/api/expeditions/{id}/approve");
        let (status, body) = post(&state, &uri, json!({ "hash": "not-the-plan" })).await;
        assert_eq!((status.as_u16(), body["code"].as_str()), (409, Some("plan_changed")), "{body}");
        let snapshot = home.join(PROPOSALS).join(&id).join("plan.expedition.ts");
        let original = std::fs::read_to_string(&snapshot).unwrap();
        std::fs::write(&snapshot, plan("something else")).unwrap();
        let (status, body) = post(&state, &uri, json!({ "hash": hash })).await;
        assert_eq!((status.as_u16(), body["code"].as_str()), (409, Some("plan_changed")), "an edited snapshot: {body}");
        assert!(!home.join(&id).join("state.json").exists());
        std::fs::write(&snapshot, &original).unwrap();
        std::fs::write(&file, plan("revised")).unwrap();
        let (status, body) = post(&state, &uri, json!({ "hash": hash })).await;
        assert_eq!((status.as_u16(), body["code"].as_str()), (409, Some("plan_changed")), "an edited plan file: {body}");
        std::fs::write(&file, original).unwrap();
        // The manager's own actions are for runs: none of them may start or touch a proposal.
        for act in ["continue", "pause", "resume", "rewrite", "stop"] {
            let reply = tool(&state, &grant.token, json!({ "do": act, "id": id, "why": "go" })).await;
            assert!(reply["issues"][0].as_str().unwrap().starts_with("Not started"), "{act}: {reply}");
            assert!(!home.join(&id).join("state.json").exists(), "{act} started the proposal");
        }
        // Owner REST pause/resume routes also refuse unapproved proposals.
        for route in ["pause", "resume"] {
            let (status, body) = post(&state, &format!("/api/expeditions/{id}/{route}"), json!({ "why": "early" })).await;
            assert_eq!((status.as_u16(), body["code"].as_str()), (409, Some("not_started")), "{route}: {body}");
        }
        let (first, second) = tokio::join!(post(&state, &uri, json!({ "hash": hash })), post(&state, &uri, json!({ "hash": hash })));
        assert_eq!((first.0.as_u16(), second.0.as_u16()), (200, 200), "{} {}", first.1, second.1);
        assert_eq!(first.1["id"], second.1["id"]);
        assert_eq!(first.1["proposal"], Value::Null, "the run replaced the proposal");
        assert_eq!(first.1["workspaceId"], workspace_id.as_str(), "the run is the workspace's");
        assert_eq!(first.1["chat"], thread, "the proposal's chat is its run's chat");
        let all = rows(&state).await.unwrap();
        assert_eq!(all.iter().filter(|r| r["id"] == id.as_str()).count(), 1, "one run for two clicks");
        let (status, _) = post(&state, &format!("/api/expeditions/{id}/decline"), json!({})).await;
        assert_eq!(status.as_u16(), 409, "a started run is stopped, not declined");
        // Let the host finish before its home goes away.
        for _ in 0..300 {
            if rows(&state).await.unwrap()[0]["status"] == "met" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert_eq!(rows(&state).await.unwrap()[0]["steps"][0]["state"], "passed");
        let again = tool(&state, &grant.token, json!({ "do": "propose", "file": file })).await;
        assert!(again["issues"][0].as_str().unwrap().contains("already approved"), "no promise of a second approval: {again}");

        // Decline is final for that plan and refuses a later approve; where Buddy execution is
        // disabled, approve is refused at the route.
        std::fs::write(&file, plan("declined one")).unwrap();
        let second = tool(&state, &grant.token, json!({ "do": "propose", "file": file })).await;
        let (second_id, second_hash) = (
            second["id"].as_str().unwrap(),
            rows(&state).await.unwrap().iter().find(|r| r["id"] == second["id"]).unwrap()["proposal"]["hash"].clone(),
        );
        let decline = format!("/api/expeditions/{second_id}/decline");
        for _ in 0..2 {
            let (status, body) = post(&state, &decline, json!({})).await;
            assert_eq!((status.as_u16(), body["status"].as_str()), (200, Some("declined")), "idempotent: {body}");
        }
        let (status, body) = post(&state, &format!("/api/expeditions/{second_id}/approve"), json!({ "hash": second_hash })).await;
        assert_eq!((status.as_u16(), body["code"].as_str()), (409, Some("declined")), "{body}");
        let off_dir = tempfile::tempdir().unwrap();
        let off = state_with(&off_dir, |_| {}).await;
        let (status, _) = post(&off, &uri, json!({ "hash": hash })).await;
        assert_eq!(status.as_u16(), 403);
    }

    fn seed_run(home: &Path, id: &str, workspace_id: &str, repo: &Path, leader: &str, status: &str, goal: &str) {
        let dir = home.join(id);
        std::fs::create_dir_all(dir.join("plans")).unwrap();
        let src = plan(goal);
        std::fs::write(dir.join("plan.expedition.ts"), &src).unwrap();
        std::fs::write(dir.join("plans/v1.expedition.ts"), &src).unwrap();
        let head = std::process::Command::new("git").args(["rev-parse", "HEAD"]).current_dir(repo).output().unwrap();
        assert!(head.status.success());
        let base = String::from_utf8_lossy(&head.stdout).trim().to_string();
        write(
            &dir.join("state.json"),
            json!({
                "id": id,
                "workspaceId": workspace_id,
                "at": millis(SystemTime::now()),
                "repo": repo,
                "base": base,
                "baseLine": "main",
                "versions": [1],
                "contract": {
                    "goal": goal,
                    "leader": leader,
                    "repo": repo,
                    "budget": { "usd": 2, "hours": 1 },
                    "rules": [],
                    "done": [],
                    "pools": { "claude": 2, "codex": 4, "gemini": 2, "build": 1, "gpu": 1 },
                    "call": { "usd": 1, "minutes": 20 },
                    "contextFiles": [],
                    "unkeyedContext": [],
                    "cleanupWorktrees": false,
                    "agents": false,
                },
                "status": status,
                "spend": 0,
                "steps": {},
                "questions": {},
                "answers": {},
            }),
        );
    }

    /// Owner-selected CLI expedition chat Buddy grant:
    /// - CLI-started run (`managerId == ""`, `workspaceId == "local"`): refused for every Buddy
    ///   before chat is opened; after the owner opens `/api/expeditions/:id/chat` with `buddyId = A`,
    ///   Buddy A can pause/continue/rewrite/stop the run, while Buddy B in the same workspace is
    ///   still refused.
    /// - Buddy-managed run (`managerId == A`): Buddy B is strictly refused (even if a chat file
    ///   pointed elsewhere), while manager Buddy A acts normally.
    #[tokio::test]
    async fn cli_expedition_chat_buddy_grant_and_isolation() {
        let _env = ENV_LOCK.lock().await;
        let dir = tempfile::tempdir().unwrap();
        let (home, repo, other_repo) = (dir.path().join("runs"), dir.path().join("repo"), dir.path().join("other"));
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&other_repo).unwrap();
        unsafe { std::env::set_var("EXPEDITION_HOME", &home) };
        git(&repo, &["init", "-q", "-b", "main"]);
        std::fs::write(repo.join("README.md"), "hi\n").unwrap();
        git(&repo, &["add", "."]);
        git(&repo, &["commit", "-qm", "init"]);

        let state = state_with(&dir, |c| c.execution_enabled = true).await;
        let (root_a, root_b) = (repo.to_string_lossy().into_owned(), other_repo.to_string_lossy().into_owned());
        let (ws_a, ws_b, buddy_a, buddy_b, buddy_c) = state
            .buddies_write(move |s| {
                let wa =
                    s.create_workspace(&Actor::Owner, WorkspaceInput { repository_identity: None, name: "wa".into(), root_path: root_a })?;
                let wb =
                    s.create_workspace(&Actor::Owner, WorkspaceInput { repository_identity: None, name: "wb".into(), root_path: root_b })?;
                let hire = |s: &mut unleashd_buddies::Store, ws: &str, slug: &str| {
                    s.create_buddy(
                        &Actor::Owner,
                        BuddyCreate {
                            workspace_id: ws.into(),
                            slug: slug.into(),
                            name: slug.into(),
                            role: "r".into(),
                            manager: ManagerRef::Nobody,
                            provider: None,
                            model: None,
                            reasoning_effort: None,
                            key: format!("hire-{slug}"),
                        },
                    )
                };
                let a = hire(s, &wa.id, "alpha")?;
                let b = hire(s, &wa.id, "beta")?;
                let c = hire(s, &wb.id, "gamma")?;
                Ok((wa.id, wb.id, a.id, b.id, c.id))
            })
            .await
            .unwrap();
        let grant_for = |buddy_id: &str, workspace_id: &str, conv: &str| {
            state.grants.issue(TurnGrantRole::Buddy {
                buddy_id: buddy_id.into(),
                workspace_id: workspace_id.into(),
                conversation_id: conv.into(),
                run_id: None,
                subscribes_self: true,
            })
        };
        let grant_a = grant_for(&buddy_a, &ws_a, "conv_a");
        let grant_b = grant_for(&buddy_b, &ws_a, "conv_b");
        let grant_c = grant_for(&buddy_c, &ws_b, "conv_c");

        // 1. CLI-started run before chat is opened: readable in workspace, actions refused for all Buddies.
        seed_run(&home, "cli-1", "local", &repo, "owner", "running", "cli goal");
        let listed = tool(&state, &grant_a.token, json!({ "do": "list" })).await;
        assert!(listed.as_array().unwrap().iter().any(|r| r["id"] == "cli-1"), "CLI run in workspace repo is listed: {listed}");
        let status_view = tool(&state, &grant_a.token, json!({ "do": "status", "id": "cli-1" })).await;
        assert_eq!(status_view["id"], "cli-1");
        // Another workspace's Buddy cannot see or act on this CLI run.
        let other_reply = rpc(
            &state,
            &grant_c.token,
            "tools/call",
            json!({ "name": "expedition", "arguments": { "action": { "do": "status", "id": "cli-1" } } }),
        )
        .await;
        assert_eq!(other_reply["result"]["isError"], true, "other workspace must not see cli-1: {other_reply}");

        for act in ["continue", "rewrite", "stop", "pause", "resume"] {
            let reply = tool(&state, &grant_a.token, json!({ "do": act, "id": "cli-1", "why": "try" })).await;
            assert_eq!(
                reply["issues"][0].as_str(),
                Some("Only the manager or owner-selected chat Buddy may act"),
                "before chat, {act} must be refused: {reply}"
            );
        }
        let abort_refused = tool(&state, &grant_a.token, json!({ "do": "abort", "id": "cli-1", "key": "hello", "why": "try" })).await;
        assert_eq!(abort_refused["issues"][0].as_str(), Some("Only the manager or owner-selected chat Buddy may act"));

        // 2. Owner opens chat with Buddy A: root brief advertises action authority; Buddy B stays refused;
        //    Buddy A can pause, rewrite, continue, and stop.
        let (code, thread) = post(&state, "/api/expeditions/cli-1/chat", json!({ "buddyId": buddy_a })).await;
        assert_eq!((code.as_u16(), thread["buddyId"].as_str()), (200, Some(buddy_a.as_str())), "{thread}");
        let root_post = state
            .buddies_read({
                let root_id = thread["rootId"].as_str().unwrap().to_string();
                move |s| s.get_post(&Actor::Owner, &root_id)
            })
            .await
            .unwrap();
        assert!(!root_post.body.contains("cannot act on it"), "{}", root_post.body);
        assert!(root_post.body.contains("you may act on it"), "{}", root_post.body);

        for act in ["continue", "rewrite", "stop", "pause", "resume"] {
            let reply = tool(&state, &grant_b.token, json!({ "do": act, "id": "cli-1", "why": "hijack" })).await;
            assert_eq!(
                reply["issues"][0].as_str(),
                Some("Only the manager or owner-selected chat Buddy may act"),
                "non-selected workspace Buddy must be refused {act}: {reply}"
            );
        }

        // Buddy A pauses cli-1 against the real expedition CLI.
        let paused = tool(&state, &grant_a.token, json!({ "do": "pause", "id": "cli-1", "why": "owner asked" })).await;
        assert!(paused.get("issues").is_none(), "selected chat Buddy pause failed: {paused}");
        assert_eq!(paused["status"], "paused");

        // Buddy A edits plan.expedition.ts and rewrites cli-1.
        std::fs::write(home.join("cli-1/plan.expedition.ts"), plan("cli goal v2")).unwrap();
        let rewritten = tool(&state, &grant_a.token, json!({ "do": "rewrite", "id": "cli-1", "why": "updated plan" })).await;
        assert!(rewritten.get("issues").is_none(), "selected chat Buddy rewrite failed: {rewritten}");
        let mut view = tool(&state, &grant_a.token, json!({ "do": "status", "id": "cli-1" })).await;
        for _ in 0..300 {
            if matches!(view["status"].as_str(), Some("met" | "held" | "stopped")) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
            view = tool(&state, &grant_a.token, json!({ "do": "status", "id": "cli-1" })).await;
        }
        assert_eq!(view["status"], "met", "cli-1 after rewrite: {view}");
        assert_eq!(view["versions"], json!([1, 2]));

        // Buddy A continues a held CLI run.
        seed_run(&home, "cli-2", "local", &repo, "owner", "held", "held cli goal");
        let (code, _) = post(&state, "/api/expeditions/cli-2/chat", json!({ "buddyId": buddy_a })).await;
        assert_eq!(code.as_u16(), 200);
        let continued = tool(&state, &grant_a.token, json!({ "do": "continue", "id": "cli-2", "why": "keep going" })).await;
        assert!(continued.get("issues").is_none(), "selected chat Buddy continue failed: {continued}");
        let mut view2 = tool(&state, &grant_a.token, json!({ "do": "status", "id": "cli-2" })).await;
        for _ in 0..300 {
            if view2["status"] == "met" || view2["status"] == "stopped" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
            view2 = tool(&state, &grant_a.token, json!({ "do": "status", "id": "cli-2" })).await;
        }
        assert_eq!(view2["status"], "met", "cli-2 after continue: {view2}");

        // Buddy A stops an active CLI run (while Buddy B is still refused).
        seed_run(&home, "cli-3", "local", &repo, "owner", "running", "stop cli goal");
        let (code, _) = post(&state, "/api/expeditions/cli-3/chat", json!({ "buddyId": buddy_a })).await;
        assert_eq!(code.as_u16(), 200);
        let b_stop = tool(&state, &grant_b.token, json!({ "do": "stop", "id": "cli-3", "why": "nope" })).await;
        assert_eq!(b_stop["issues"][0].as_str(), Some("Only the manager or owner-selected chat Buddy may act"));
        let a_stop = tool(&state, &grant_a.token, json!({ "do": "stop", "id": "cli-3", "why": "done" })).await;
        assert!(a_stop.get("issues").is_none(), "selected chat Buddy stop failed: {a_stop}");
        assert_eq!(a_stop["status"], "stopped");

        // 3. Buddy-managed run (`managerId = buddy_a`): Buddy B stays strictly refused even if a
        //    chat file were to name Buddy B; manager Buddy A can stop it.
        let leader_a = format!("buddy:{buddy_a}");
        seed_run(&home, "managed-1", &ws_a, &repo, &leader_a, "running", "managed goal");
        write(&chat_file(&home, "managed-1"), json!({ "channelId": "ch_x", "rootId": "post_x", "buddyId": buddy_b }));
        for act in ["continue", "rewrite", "stop", "pause", "resume"] {
            let reply = tool(&state, &grant_b.token, json!({ "do": act, "id": "managed-1", "why": "nope" })).await;
            assert_eq!(reply["issues"][0].as_str(), Some("Only the manager may act"), "managed run must refuse non-manager {act}: {reply}");
        }
        let managed_stop = tool(&state, &grant_a.token, json!({ "do": "stop", "id": "managed-1", "why": "manager stop" })).await;
        assert!(managed_stop.get("issues").is_none(), "manager stop failed: {managed_stop}");
        assert_eq!(managed_stop["status"], "stopped");
    }
}
