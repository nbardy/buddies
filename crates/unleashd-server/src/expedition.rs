//! Expeditions: the bridge to the standalone host `bin/expedition.mjs` (run folders under
//! `EXPEDITION_HOME` or `~/.expedition/runs`) and the owner's read-only REST over it. The Buddy
//! `expedition` tool (`buddies_mcp.rs`) uses the same bridge; there is one way to ask the host.
//! Owner routes live on the gated router, never on the MCP port.

use crate::buddies_mcp::{ERROR_CHARS, clip};
use crate::error::{ApiError, ApiResult};
use crate::state::AppState;
use axum::body::Bytes;
use axum::extract::{Path as Route, State};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, UNIX_EPOCH};

// A call that answers at once (list/status/abort/stop) gets this long; continue/rewrite host the
// run until it settles, so they are answered after a short grace and left running.
const CLI_TIMEOUT: Duration = Duration::from_secs(60);
const HOST_GRACE: Duration = Duration::from_secs(5);

pub fn router() -> Router<AppState> {
    Router::new()
        .route("/api/expeditions", get(list))
        .route("/api/expeditions/{id}", get(one))
        .route("/api/expeditions/{id}/answer", post(answer))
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

/// The CLI's run folder for `id` (its `runHome()`: `EXPEDITION_HOME` or `~/.expedition/runs`).
pub(crate) fn folder(id: &str) -> ApiResult<PathBuf> {
    let home = match std::env::var_os("EXPEDITION_HOME") {
        Some(home) => PathBuf::from(home),
        None => PathBuf::from(std::env::var_os("HOME").ok_or_else(|| unavailable("HOME is unset"))?).join(".expedition/runs"),
    };
    Ok(home.join(id))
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
pub(crate) async fn host(id: &str, args: &[&str]) -> ApiResult<Value> {
    let log = std::env::temp_dir().join(format!("expedition-{id}-{}-{}.log", args[0], uuid::Uuid::new_v4().simple()));
    let file = std::fs::File::create(&log)?;
    let mut child = tokio::process::Command::new("node")
        .arg(cli()?)
        .args(args)
        .arg("--json")
        .stdin(Stdio::null())
        .stdout(file.try_clone()?)
        .stderr(file)
        .spawn()?;
    let Ok(status) = tokio::time::timeout(HOST_GRACE, child.wait()).await else {
        return Ok(json!({ "id": id, "running": true, "pid": child.id(), "log": log }));
    };
    let output = std::fs::read_to_string(&log).unwrap_or_default();
    let _ = std::fs::remove_file(&log);
    Ok(if status?.success() { json_or_text(&output) } else { json!({ "issues": [clip(output.trim(), ERROR_CHARS)] }) })
}

/// Every run the host knows (`expedition status`), each view with when its state last changed and
/// the names of its workspace and manager Buddy when the store knows them. Newest change first.
/// Fix-guard: owners must see runs the Rust cutover left without any UI (2026-12-15); guard
/// `test/e2e/contract.mjs` (`GET /api/expeditions` against a seeded run folder).
pub(crate) async fn rows(state: &AppState) -> ApiResult<Vec<Value>> {
    let mut views = match call(&["status"]).await? {
        Ok(Value::Array(rows)) => rows,
        Ok(other) => return Err(ApiError::Internal(format!("expedition status returned {other}"))),
        Err(error) => return Err(ApiError::Internal(error)),
    };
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
        let id = view["id"].as_str().unwrap_or_default().to_string();
        let updated = folder(&id)
            .ok()
            .and_then(|f| std::fs::metadata(f.join("state.json")).and_then(|m| m.modified()).ok())
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as u64);
        let extra = [
            ("updatedAt", updated.map(Value::from)),
            ("workspaceName", view["workspaceId"].as_str().and_then(|w| workspaces.get(w)).map(|n| Value::from(n.as_str()))),
            ("managerName", view["managerId"].as_str().and_then(|m| buddies.get(m)).map(|n| Value::from(n.as_str()))),
        ];
        for (key, value) in extra {
            if let Some(value) = value {
                view[key] = value;
            }
        }
    }
    views.sort_by_key(|v| std::cmp::Reverse(v["updatedAt"].as_u64().unwrap_or(0)));
    Ok(views)
}

async fn list(State(s): State<AppState>) -> ApiResult<Json<Vec<Value>>> {
    Ok(Json(rows(&s).await?))
}

async fn one(State(s): State<AppState>, Route(id): Route<String>) -> ApiResult<Json<Value>> {
    let found = rows(&s).await?.into_iter().find(|v| v["id"] == id.as_str());
    found.map(Json).ok_or_else(|| ApiError::NotFound(format!("No expedition {id}")))
}

/// The owner answers a pending `x.ask`/`x.confirm`: the host's own `expedition answer`, which a
/// live host takes over its socket and an idle run boots to receive (`expedition answer` in
/// `server/src/expedition/cli.ts`). Text stays text, `confirm` takes a boolean.
async fn answer(State(s): State<AppState>, Route(id): Route<String>, body: Bytes) -> ApiResult<Json<Value>> {
    let body: Value = serde_json::from_slice(&body).map_err(|e| ApiError::bad_request(e.to_string()))?;
    let key = body["key"].as_str().ok_or_else(|| ApiError::bad_request("key must be a string"))?;
    let value = match &body["value"] {
        Value::String(text) => text.clone(),
        Value::Bool(flag) => flag.to_string(),
        _ => return Err(ApiError::bad_request("value must be a string or a boolean")),
    };
    let view =
        rows(&s).await?.into_iter().find(|v| v["id"] == id.as_str()).ok_or_else(|| ApiError::NotFound(format!("No expedition {id}")))?;
    if !view["questions"].as_array().is_some_and(|qs| qs.iter().any(|q| q["key"] == key)) {
        return Err(ApiError::bad_request(format!("{id} is not waiting on {key}")));
    }
    // The copied-store guard: a copy of the live stores never drives agent turns.
    if !s.config.execution_enabled {
        let why = s.config.execution_disabled_reason.clone().unwrap_or_default();
        return Err(ApiError::Forbidden(format!("expeditions are disabled on this backend: {why}")));
    }
    // `--` so an answer that starts with `-` is a value, not a flag.
    Ok(Json(host(&id, &["answer", "--", &id, key, &value]).await?))
}
