//! Core REST routes and the static SPA client. Port of `server/src/http/{core,filesystem,
//! persisted-state,upload,search,usage,error-diagnostics}-routes.ts`, the palette, dependency,
//! mobile-access routes, and `lifecycle/static-client.ts`. Wire shapes follow
//! what `client/src` reads.

use crate::error::{ApiError, ApiResult};
use crate::error_journal::{Context, Severity, StatusFilter};
use crate::state::AppState;
use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Multipart, Path as UrlPath, Query, Request, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tower::Service;
use tower_http::services::{ServeDir, ServeFile};
use unleashd_ingest::model::{Cwd, Provider, UsageGroup, UsageGroupBy, UsageKey, UsageQuery};
use unleashd_ingest::records::ConversationKind;
use unleashd_ingest::store::Reader as IngestReader;

const UPLOAD_MAX_BYTES: usize = 50 * 1024 * 1024;
const UPLOAD_MAX_FILES: usize = 20;
const HASHED_ASSET_CACHE: &str = "public, max-age=31536000, immutable";
const ICON_CACHE: &str = "public, max-age=86400";
const REVALIDATE_CACHE: &str = "no-cache";
/// Harness name → binary, as agent-cli's registry names them (gemini is Antigravity's `agy`).
const HARNESSES: [(&str, &str); 7] = [
    ("claude", "claude"),
    ("codex", "codex"),
    ("opencode", "opencode"),
    ("gemini", "agy"),
    ("cursor", "agent"),
    ("muse", "muse"),
    ("pi", "sol-pi"),
];

pub fn router(client_dist: Option<PathBuf>) -> Router<AppState> {
    Router::new()
        .route("/api/audit", get(audit))
        .route("/api/provider-catalog", get(provider_catalog))
        .route("/api/settings", get(get_settings).post(post_settings))
        .route("/api/paths", get(list_paths))
        .route("/api/validate-path", get(validate_path))
        .route("/api/mkdir", post(mkdir))
        .route("/api/files", get(files))
        .route("/api/serve/{*path}", get(serve_route))
        .route("/api/upload", post(upload).layer(DefaultBodyLimit::max(UPLOAD_MAX_BYTES)))
        .route("/api/search", get(search))
        .route("/api/usage", get(usage))
        .route("/api/dependencies", get(dependencies))
        .route("/api/dependencies/check", post(check_dependencies))
        .route("/api/diagnostics/errors", get(list_errors))
        .route("/api/diagnostics/errors/client", post(client_error))
        .route("/api/diagnostics/errors/{fingerprint}/acknowledge", post(acknowledge_error))
        .route("/api/mobile-access", get(mobile_access))
        .route("/api/mobile-access/pairing", post(mobile_pairing))
        .fallback(move |req: Request| static_client(client_dist.clone(), req))
}

fn error_json(status: StatusCode, message: &str) -> Response {
    (status, Json(json!({ "error": message }))).into_response()
}

fn poisoned<T>(_: std::sync::PoisonError<T>) -> ApiError {
    ApiError::Internal("state lock poisoned".to_string())
}

fn iso_millis(epoch_ms: f64) -> String {
    chrono::DateTime::from_timestamp_millis(epoch_ms as i64).unwrap_or_default().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

// ---------------------------------------------------------------------------------------------
// Paths and PATH
// ---------------------------------------------------------------------------------------------

fn home_dir() -> PathBuf {
    std::env::var_os("HOME").map_or_else(|| PathBuf::from("/"), PathBuf::from)
}

fn expand_home(input: &str) -> PathBuf {
    let home = home_dir();
    match input.strip_prefix('~') {
        Some("") => home,
        Some(rest) => match rest.strip_prefix('/') {
            Some(tail) => home.join(tail),
            None => PathBuf::from(format!("{}{rest}", home.display())),
        },
        None => PathBuf::from(input),
    }
}

/// `path.resolve`: absolute against the cwd, `.` and `..` folded lexically.
fn resolve(path: &Path) -> PathBuf {
    let joined = if path.is_absolute() { path.to_path_buf() } else { std::env::current_dir().unwrap_or_default().join(path) };
    let mut out = PathBuf::new();
    for component in joined.components() {
        match component {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            other => out.push(other),
        }
    }
    out
}

fn display_path(path: &Path, home_alias: bool) -> String {
    let full = path.display().to_string();
    if !home_alias {
        return full;
    }
    let home = home_dir().display().to_string();
    match full.strip_prefix(&home) {
        Some("") => "~".to_string(),
        Some(rest) if rest.starts_with('/') => format!("~{rest}"),
        _ => full,
    }
}

#[cfg(unix)]
fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}

#[cfg(not(unix))]
fn is_executable(path: &Path) -> bool {
    path.is_file()
}

/// PATH plus ~/.cargo/bin and ~/.local/bin, where first-boot installs land.
fn search_dirs() -> Vec<PathBuf> {
    let home = home_dir();
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .chain([home.join(".cargo/bin"), home.join(".local/bin")])
        .filter(|dir| !dir.as_os_str().is_empty())
        .collect()
}

fn which_in(binary: &str, dirs: &[PathBuf]) -> Option<PathBuf> {
    dirs.iter().map(|dir| dir.join(binary)).find(|file| is_executable(file))
}

/// A stat walk of the search dirs, never a `which` subprocess: it runs on every dependencies poll.
pub(crate) fn which(binary: &str) -> Option<PathBuf> {
    let dirs = search_dirs();
    // Cursor ships both names. Audit and launch must agree on a legacy-only installation.
    which_in(binary, &dirs).or_else(|| match binary {
        "agent" => which_in("cursor-agent", &dirs),
        _ => None,
    })
}

/// The program a turn spawns. Fix-guard (2026-12-14): the dependency check searched
/// ~/.local/bin and ~/.cargo/bin while the spawner used the bare name (PATH only), so a minimal
/// PATH showed `claude` "ready" and then every turn failed with ENOENT. One resolution for both;
/// a name found nowhere stays bare, so the spawn error names it. Guard: `which_in_finds_what_the_spawner_runs`.
pub(crate) fn resolve_program(binary: &str) -> std::ffi::OsString {
    which(binary).map_or_else(|| binary.into(), PathBuf::into_os_string)
}

// ---------------------------------------------------------------------------------------------
// Audit, catalog, dependencies
// ---------------------------------------------------------------------------------------------

async fn audit() -> Json<Value> {
    Json(Value::Array(
        HARNESSES
            .iter()
            .map(|(name, binary)| {
                let found = which(binary);
                json!({
                    "name": name,
                    "binary": binary,
                    "installed": found.is_some(),
                    "path": found.map(|p| p.display().to_string()),
                })
            })
            .collect(),
    ))
}

async fn provider_catalog() -> Json<Value> {
    Json(crate::catalog::catalog_json_response().clone())
}

/// `Dependencies` (shared/src/dependencies.ts). ❌ gap: TS probes each agent for a real answer
/// and installs missing ones; this reports PATH presence only, so `ready` means "installed".
fn dependency_status() -> Value {
    let probe = |id: &str, binary: &str, label: &str| {
        let (status, message) = match which(binary) {
            Some(_) => ("ready", format!("{label} is installed.")),
            None => ("missing", format!("{label} is not installed (`{binary}` is not on PATH).")),
        };
        json!({ "id": id, "status": status, "message": message })
    };
    let mut checks = Vec::new();
    // Rust is a source-build tool; a packaged app sets UNLEASHD_SOURCE_BUILDS=0 and never needs it.
    if std::env::var("UNLEASHD_SOURCE_BUILDS").ok().as_deref() != Some("0") {
        checks.push(probe("rust", "cargo", "Rust (Cargo)"));
    }
    checks.push(probe("claude", "claude", "Claude Code"));
    checks.push(probe("codex", "codex", "Codex"));
    // The agent an unpinned Buddy runs: the first of codex, claude on PATH (installed-agent.ts).
    let agent = ["codex", "claude"]
        .into_iter()
        .find(|binary| which(binary).is_some())
        .map_or_else(|| json!({ "kind": "none" }), |p| json!({ "kind": "agent", "provider": p }));
    json!({ "checks": checks, "agent": agent })
}

async fn dependencies() -> Json<Value> {
    Json(dependency_status())
}

async fn check_dependencies() -> (StatusCode, Json<Value>) {
    (StatusCode::ACCEPTED, Json(dependency_status()))
}

// ---------------------------------------------------------------------------------------------
// Settings and palettes
// ---------------------------------------------------------------------------------------------

fn settings_with_defaults(stored: &Value) -> Map<String, Value> {
    let mut settings = Map::new();
    settings.insert("colorPalette".to_string(), json!("solarized"));
    settings.insert("ignore".to_string(), json!([]));
    if let Some(object) = stored.as_object() {
        settings.extend(object.clone());
    }
    settings
}

/// Write-then-rename, so a crash never leaves a truncated JSON file behind.
pub(crate) async fn write_json(path: &Path, value: &Value) -> ApiResult<()> {
    if let Some(dir) = path.parent() {
        tokio::fs::create_dir_all(dir).await?;
    }
    let staged = path.with_extension("json.tmp");
    tokio::fs::write(&staged, serde_json::to_vec_pretty(value)?).await?;
    tokio::fs::rename(&staged, path).await?;
    Ok(())
}

async fn get_settings(State(state): State<AppState>) -> Json<Value> {
    Json(Value::Object(settings_with_defaults(&*state.settings.read().await)))
}

async fn post_settings(State(state): State<AppState>, Json(patch): Json<Value>) -> ApiResult<Json<Value>> {
    let Value::Object(patch) = patch else {
        return Err(ApiError::bad_request("settings must be a JSON object"));
    };
    // The write lock is held through the file write, so two saves land in order.
    let mut stored = state.settings.write().await;
    let mut next = settings_with_defaults(&stored);
    next.extend(patch);
    let next = Value::Object(next);
    write_json(&state.config.settings_path(), &next).await?;
    *stored = next.clone();
    Ok(Json(next))
}

// ---------------------------------------------------------------------------------------------
// Filesystem
// ---------------------------------------------------------------------------------------------

#[derive(Deserialize)]
struct PathQuery {
    path: Option<String>,
    preview: Option<String>,
}

/// Up to 20 subdirectories whose names pass `accept`; `None` when `dir` is no readable directory.
async fn subdirectories(dir: &Path, accept: impl Fn(&str) -> bool, display: impl Fn(&Path) -> String) -> Option<Vec<Value>> {
    if !tokio::fs::metadata(dir).await.ok()?.is_dir() {
        return None;
    }
    let mut entries = tokio::fs::read_dir(dir).await.ok()?;
    let mut out = Vec::new();
    while out.len() < 20 {
        let Ok(Some(entry)) = entries.next_entry().await else { break };
        let name = entry.file_name().to_string_lossy().into_owned();
        if accept(&name) && entry.file_type().await.is_ok_and(|t| t.is_dir()) {
            out.push(json!({ "name": name, "path": display(&dir.join(&name)), "isDirectory": true }));
        }
    }
    Some(out)
}

async fn list_paths(Query(query): Query<PathQuery>) -> Json<Value> {
    let input = query.path.unwrap_or_default();
    let trimmed = input.trim();
    let visible = |name: &str| !name.starts_with('.');
    if trimmed.is_empty() {
        let listed = subdirectories(&home_dir(), visible, |p| p.display().to_string()).await;
        return Json(Value::Array(listed.unwrap_or_default()));
    }
    let alias = trimmed.starts_with('~');
    let display = |p: &Path| display_path(p, alias);
    let normalized = resolve(&expand_home(trimmed));
    let partial = normalized.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let hidden_too = partial.starts_with('.');
    let shown = |name: &str| hidden_too || visible(name);
    // A directory lists its children; a partial path lists its parent's matching children.
    if let Some(listed) = subdirectories(&normalized, shown, display).await {
        return Json(Value::Array(listed));
    }
    let prefix = partial.to_lowercase();
    let parent = normalized.parent().map_or_else(|| normalized.clone(), Path::to_path_buf);
    let matching = |name: &str| shown(name) && name.to_lowercase().starts_with(&prefix);
    Json(Value::Array(subdirectories(&parent, matching, display).await.unwrap_or_default()))
}

async fn validate_path(Query(query): Query<PathQuery>) -> Json<Value> {
    let input = query.path.unwrap_or_default();
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Json(json!({ "valid": false, "error": "Empty path" }));
    }
    let resolved = resolve(&expand_home(trimmed));
    Json(match tokio::fs::metadata(&resolved).await {
        Ok(m) if m.is_dir() => json!({ "valid": true, "path": display_path(&resolved, trimmed.starts_with('~')) }),
        Ok(_) => json!({ "valid": false, "error": "Path is not a directory" }),
        Err(_) => json!({ "valid": false, "error": "No matching folder" }),
    })
}

#[derive(Deserialize)]
struct MkdirBody {
    path: Option<String>,
}

async fn mkdir(Json(body): Json<MkdirBody>) -> Response {
    let input = body.path.unwrap_or_default();
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return error_json(StatusCode::BAD_REQUEST, "Missing path");
    }
    let resolved = resolve(&expand_home(trimmed));
    match tokio::fs::create_dir_all(&resolved).await {
        Ok(()) => Json(json!({ "path": display_path(&resolved, trimmed.starts_with('~')) })).into_response(),
        Err(e) => error_json(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

fn cwd_path(cwd: &Cwd) -> Option<&str> {
    match cwd {
        Cwd::Transcript { path } | Cwd::ProjectDir { path } | Cwd::Decoded { path } => Some(path),
        Cwd::Unknown => None,
    }
}

/// Uploads, or a path under any listed conversation's directory (records and transcripts): the
/// roots are read per request because conversations come and go while the server runs.
async fn may_serve(state: &AppState, target: &Path) -> ApiResult<bool> {
    if target.starts_with(&state.config.uploads_dir) {
        return Ok(true);
    }
    let (records, reader, target) = (state.records.clone(), state.ingest_reader.clone(), target.to_path_buf());
    tokio::task::spawn_blocking(move || -> ApiResult<bool> {
        let within = |root: &str| !root.is_empty() && target.starts_with(root);
        let summaries = records.lock().map_err(poisoned)?.list_summaries()?;
        if summaries.iter().filter_map(|s| s.working_directory.as_deref()).any(within) {
            return Ok(true);
        }
        let (_, rows, _) = reader.lock().map_err(poisoned)?.list_sessions(0)?;
        Ok(rows.iter().filter_map(|row| cwd_path(&row.cwd)).any(within))
    })
    .await?
}

async fn serve_file(state: &AppState, raw: &str, preview: bool, req: Request) -> Response {
    let path = Path::new(raw);
    if !path.is_absolute() {
        return error_json(StatusCode::BAD_REQUEST, "Absolute path required");
    }
    if path.components().any(|c| c == Component::ParentDir) {
        return error_json(StatusCode::BAD_REQUEST, "Path traversal rejected");
    }
    match may_serve(state, path).await {
        Ok(true) => {}
        Ok(false) => return error_json(StatusCode::FORBIDDEN, "Path not under any known project"),
        Err(e) => return e.into_response(),
    }
    if !tokio::fs::metadata(path).await.is_ok_and(|m| m.is_file()) {
        return error_json(StatusCode::NOT_FOUND, "File not found");
    }
    let pdf_preview = preview && path.extension().is_some_and(|e| e.eq_ignore_ascii_case("pdf"));
    // Only preview types render inline; other uploads download so HTML/SVG never runs with the app's origin.
    let download = path.starts_with(&state.config.uploads_dir) && !crate::buddies_mentions::is_preview_file(path) && !pdf_preview;
    // ServeFile streams, answers Range requests (<video> seeks) and guesses the MIME type.
    let mut response = match ServeFile::new(path).call(req).await {
        Ok(response) => response.map(Body::new),
        Err(never) => match never {},
    };
    let headers = response.headers_mut();
    if pdf_preview || download {
        headers.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    }
    if download {
        let name: String = path
            .file_name()
            .map(|n| n.to_string_lossy().chars().map(|c| if c.is_ascii_graphic() && c != '"' || c == ' ' { c } else { '_' }).collect())
            .unwrap_or_default();
        if let Ok(value) = HeaderValue::from_str(&format!("attachment; filename=\"{name}\"")) {
            headers.insert(header::CONTENT_DISPOSITION, value);
        }
    }
    response
}

async fn files(State(state): State<AppState>, Query(query): Query<PathQuery>, req: Request) -> Response {
    let raw = query.path.unwrap_or_default();
    serve_file(&state, &raw, query.preview.as_deref() == Some("1"), req).await
}

async fn serve_route(State(state): State<AppState>, UrlPath(path): UrlPath<String>, req: Request) -> Response {
    serve_file(&state, &format!("/{path}"), false, req).await
}

/// The directory for one conversation's uploads: exactly one plain path segment under the root.
fn upload_dir(root: &Path, conversation_id: &str) -> ApiResult<PathBuf> {
    let mut components = Path::new(conversation_id).components();
    match (components.next(), components.next()) {
        (Some(Component::Normal(_)), None) => Ok(root.join(conversation_id)),
        (None, _) => Err(ApiError::bad_request("conversationId is required")),
        _ => Err(ApiError::bad_request("Invalid conversationId")),
    }
}

/// `{ files: [{ originalName, absolutePath, mimeType, size }] }` (usePendingAttachments.ts). The
/// client appends `conversationId` before the files, so each file streams straight to disk.
async fn upload(State(state): State<AppState>, mut multipart: Multipart) -> ApiResult<Json<crate::buddies_routes::BuddyMediaResult>> {
    let bad = |e: axum::extract::multipart::MultipartError| ApiError::bad_request(e.to_string());
    let mut dir: Option<PathBuf> = None;
    let mut saved = Vec::new();
    let mut files = Vec::new();
    let result: ApiResult<()> = async {
        while let Some(mut field) = multipart.next_field().await.map_err(bad)? {
            let name = field.name().unwrap_or_default().to_string();
            if name == "conversationId" {
                let id = field.text().await.map_err(bad)?;
                dir = Some(upload_dir(&state.config.uploads_dir, id.trim())?);
                continue;
            }
            if name != "files" {
                continue;
            }
            let Some(dir) = dir.as_ref() else {
                return Err(ApiError::bad_request("conversationId is required"));
            };
            if files.len() >= UPLOAD_MAX_FILES {
                return Err(ApiError::bad_request(format!("At most {UPLOAD_MAX_FILES} files per upload")));
            }
            tokio::fs::create_dir_all(dir).await?;
            files.push(crate::buddies_routes::save_multipart_file(&mut field, dir, None, &mut saved).await?);
        }
        Ok(())
    }
    .await;
    if result.is_err() {
        for path in &saved {
            let _ = tokio::fs::remove_file(path).await;
        }
        result?;
    }
    if files.is_empty() {
        return Err(ApiError::bad_request("No files provided"));
    }
    tracing::info!(count = files.len(), "[upload] files saved");
    Ok(Json(crate::buddies_routes::BuddyMediaResult { files }))
}

// ---------------------------------------------------------------------------------------------
// Search
// ---------------------------------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SearchParams {
    q: Option<String>,
    filter_directory: Option<String>,
    limit: Option<String>,
}

const SNIPPET_RADIUS: usize = 60;

fn snippet(content: &str, query: &str) -> String {
    // The store matches ASCII case-insensitively (LIKE); ASCII lowering keeps byte offsets.
    let Some(at) = content.to_ascii_lowercase().find(&query.to_ascii_lowercase()) else {
        return content.chars().take(120).collect();
    };
    let mut start = at.saturating_sub(SNIPPET_RADIUS);
    while !content.is_char_boundary(start) {
        start -= 1;
    }
    let mut end = (at + query.len() + SNIPPET_RADIUS).min(content.len());
    while !content.is_char_boundary(end) {
        end += 1;
    }
    let lead = if start > 0 { "..." } else { "" };
    let tail = if end < content.len() { "..." } else { "" };
    format!("{lead}{}{tail}", &content[start..end])
}

/// A Buddy conversation whose Buddy is archived is not searchable (the list hides it too).
fn hides_hits(kind: &ConversationKind, archived: &HashSet<String>) -> bool {
    matches!(kind, ConversationKind::Buddy { context, .. } if archived.contains(&context.buddy_id))
}

/// `{ query, results: [{ conversationId, messageIndex, role, snippet, workingDirectory, timestamp }] }`.
/// Conversation messages only: Buddy channel posts have their own search (buddies routes), and
/// the client renders every hit as a chat message.
async fn search(State(state): State<AppState>, Query(params): Query<SearchParams>) -> ApiResult<Response> {
    let Some(raw) = params.q else {
        return Ok(error_json(StatusCode::BAD_REQUEST, "q is required"));
    };
    let query = raw.trim().to_string();
    if query.chars().count() < 2 {
        return Ok(Json(json!({ "query": query, "results": [] })).into_response());
    }
    let limit = params.limit.and_then(|l| l.parse::<usize>().ok()).filter(|&l| l > 0).map_or(50, |l| l.min(200));
    let filter = params.filter_directory.map(|f| f.trim().to_string()).unwrap_or_default();
    // Fix-guard (2026-12-14): the port dropped the Node visibility predicate, so deep search listed
    // conversations of archived Buddies that the sidebar hides. Guard: `archived_buddies_hide_their_hits`.
    let archived: HashSet<String> = state.archived_buddy_ids().await?.into_iter().collect();
    let (reader, records, needle) = (state.ingest_reader.clone(), state.records.clone(), query.clone());
    let results = tokio::task::spawn_blocking(move || -> ApiResult<Vec<Value>> {
        // The store returns newest first; filters apply after, so over-read to fill `limit`.
        // Locks are taken one after the other, never nested.
        let (hits, rows) = {
            let reader = reader.lock().map_err(poisoned)?;
            let hits = reader.search(&needle, 1000)?;
            let mut rows = HashMap::new();
            for hit in &hits {
                if !rows.contains_key(&hit.session_id) {
                    rows.insert(hit.session_id.clone(), reader.session(&hit.session_id)?);
                }
            }
            (hits, rows)
        };
        let mut located: HashMap<String, (String, String)> = HashMap::new();
        {
            let records = records.lock().map_err(poisoned)?;
            for (session_id, row) in &rows {
                let Some(row) = row else { continue };
                let record = records.find_by_session(row.provider, session_id)?;
                if record.as_ref().is_some_and(|r| hides_hits(&r.kind, &archived)) {
                    continue;
                }
                let cwd = record
                    .as_ref()
                    .and_then(|r| r.working_directory.clone())
                    .or_else(|| cwd_path(&row.cwd).map(str::to_string))
                    .unwrap_or_default();
                // A transcript no record binds is listed under its own session id.
                let id = record.map_or_else(|| session_id.clone(), |r| r.conversation_id);
                located.insert(session_id.clone(), (id, cwd));
            }
        }
        Ok(hits
            .into_iter()
            .filter_map(|hit| {
                let (conversation_id, cwd) = located.get(&hit.session_id)?;
                if !filter.is_empty() && !cwd.starts_with(&filter) {
                    return None;
                }
                Some(json!({
                    "conversationId": conversation_id,
                    "messageIndex": hit.message.seq,
                    "role": hit.message.role.as_str(),
                    "snippet": snippet(&hit.message.content, &needle),
                    "workingDirectory": cwd,
                    "timestamp": iso_millis(hit.message.at.unwrap_or(0.0)),
                }))
            })
            .take(limit)
            .collect())
    })
    .await??;
    Ok(Json(json!({ "query": query, "results": results })).into_response())
}

// ---------------------------------------------------------------------------------------------
// Usage (usage-routes.ts; prices: providers/pricing.ts `estimateUsd`)
// ---------------------------------------------------------------------------------------------

const HOUR_MS: f64 = 3_600_000.0;
const DAY_MS: f64 = 24.0 * HOUR_MS;

#[derive(Serialize, Clone)]
#[serde(rename_all = "camelCase")]
struct SessionUsage {
    session_id: String,
    provider: &'static str,
    model: Option<String>,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    cost_usd: f64,
    date: String,
}

/// A provider-recorded cost wins; otherwise the panel's per-provider estimate (per 1M tokens).
fn estimate_usd(provider: Provider, g: &UsageGroup) -> f64 {
    if g.reported_cost_usd > 0.0 {
        return g.reported_cost_usd;
    }
    let (input, output, cache_read, cache_write) = match provider {
        Provider::Claude => (3.0, 15.0, 0.3, 3.75),
        _ => (2.5, 10.0, 0.25, 0.0),
    };
    (g.input * input + g.output * output + g.cache_read * cache_read + g.cache_write * cache_write) / 1e6
}

fn utc_day(epoch_ms: f64) -> String {
    iso_millis(epoch_ms)[..10].to_string()
}

fn sessions_in(reader: &IngestReader, since: f64, until: Option<f64>) -> ApiResult<(Vec<SessionUsage>, Option<String>)> {
    let report = reader.usage(&UsageQuery { since, until, group_by: UsageGroupBy::Session })?;
    let sessions = report
        .groups
        .iter()
        .filter_map(|g| {
            let UsageKey::Session { session_id, provider, model, .. } = &g.key else { return None };
            Some(SessionUsage {
                session_id: session_id.clone(),
                provider: provider.as_str(),
                model: model.clone(),
                input_tokens: g.input as u64,
                output_tokens: g.output as u64,
                cache_read_tokens: g.cache_read as u64,
                cache_write_tokens: g.cache_write as u64,
                cost_usd: estimate_usd(*provider, g),
                date: utc_day(g.last_at),
            })
        })
        .collect();
    Ok((sessions, report.codex_rate_limits))
}

fn totals(sessions: &[SessionUsage]) -> (u64, u64, f64, usize) {
    sessions.iter().fold((0, 0, 0.0, sessions.len()), |(i, o, c, n), s| (i + s.input_tokens, o + s.output_tokens, c + s.cost_usd, n))
}

/// A rate-limit window as a short label: 300 → "5h", 10080 → "7d", 90 → "90m".
fn rate_window_label(minutes: i64) -> String {
    if minutes % 1440 == 0 {
        format!("{}d", minutes / 1440)
    } else if minutes % 60 == 0 {
        format!("{}h", minutes / 60)
    } else {
        format!("{minutes}m")
    }
}

/// Codex's latest `rate_limits`, kept verbatim by the crate. The slot name says nothing about the
/// duration (weekly can be `primary`), so windows are labelled by minutes.
fn codex_limits(raw: Option<String>) -> Vec<Value> {
    let Some(payload) = raw.and_then(|r| serde_json::from_str::<Value>(&r).ok()) else { return Vec::new() };
    ["primary", "secondary"]
        .iter()
        .filter_map(|slot| {
            let window = payload.get(*slot)?;
            let minutes = window.get("window_minutes")?.as_i64()?;
            Some(json!({
                "label": format!("{} limit", rate_window_label(minutes)),
                "usedPercent": window.get("used_percent")?.as_f64()?,
                "windowMinutes": minutes,
                "resetsAt": window.get("resets_at").and_then(Value::as_i64),
            }))
        })
        .collect()
}

/// Claude publishes no limits; the panel shows the window's tokens (input + output).
fn claude_tokens_since(reader: &IngestReader, since: f64) -> ApiResult<u64> {
    let report = reader.usage(&UsageQuery { since, until: None, group_by: UsageGroupBy::Model })?;
    Ok(report
        .groups
        .iter()
        .filter(|g| matches!(g.key, UsageKey::Model { provider: Provider::Claude, .. }))
        .map(|g| (g.input + g.output) as u64)
        .sum())
}

fn usage_report(reader: &IngestReader, days: i64, now: f64) -> ApiResult<Value> {
    let since = now - days as f64 * DAY_MS;
    let (sessions, codex_raw) = sessions_in(reader, since, None)?;

    // Fix-guard: one DaySession scan buckets every (day, session) group; this was one Session
    // scan per day (~34 scans, 0.3-1.7 s, all under the shared reader mutex).
    let mut by_day: std::collections::BTreeMap<String, (u64, u64, f64, usize)> = std::collections::BTreeMap::new();
    for group in reader.usage(&UsageQuery { since, until: None, group_by: UsageGroupBy::DaySession })?.groups {
        let UsageKey::DaySession { day, provider } = group.key.clone() else { continue };
        let entry = by_day.entry(day).or_default();
        entry.0 += group.input as u64;
        entry.1 += group.output as u64;
        entry.2 += estimate_usd(provider, &group);
        entry.3 += 1;
    }
    let mut daily: Vec<Value> = by_day
        .into_iter()
        .map(|(day, (input, output, cost, count))| json!({ "date": day, "inputTokens": input, "outputTokens": output, "costUsd": cost, "sessions": count }))
        .collect();
    daily.sort_by(|a, b| b["date"].as_str().cmp(&a["date"].as_str()));

    // Top 20 by cost, plus each provider's top session so every provider tab has a row.
    let mut by_cost = sessions.clone();
    by_cost.sort_by(|a, b| b.cost_usd.total_cmp(&a.cost_usd));
    let mut top: Vec<usize> = (0..by_cost.len().min(20)).collect();
    for provider in crate::catalog::catalog() {
        if let Some(index) = by_cost.iter().position(|s| s.provider == provider.id) {
            if !top.contains(&index) {
                top.push(index);
            }
        }
    }
    top.sort_unstable();
    let top_sessions: Vec<&SessionUsage> = top.iter().map(|&i| &by_cost[i]).collect();

    let mut rate_limits: Map<String, Value> = crate::catalog::catalog().iter().map(|p| (p.id.clone(), json!([]))).collect();
    rate_limits.insert("codex".to_string(), Value::Array(codex_limits(codex_raw)));
    let claude_5h = claude_tokens_since(reader, now - 5.0 * HOUR_MS)?;
    let claude_week = claude_tokens_since(reader, now - 7.0 * DAY_MS)?;
    if claude_5h + claude_week > 0 {
        let window = |label: &str, minutes: i64, tokens: u64| json!({ "label": label, "usedPercent": 0, "windowMinutes": minutes, "resetsAt": null, "tokenCount": tokens });
        rate_limits.insert("claude".to_string(), json!([window("5h window", 300, claude_5h), window("Weekly", 10080, claude_week)]));
    }

    let (input, output, cost, count) = totals(&sessions);
    Ok(json!({
        "totalCostUsd": cost,
        "totalInputTokens": input,
        "totalOutputTokens": output,
        "totalSessions": count,
        "days": days,
        "daily": daily,
        "topSessions": top_sessions,
        "rateLimits": rate_limits,
    }))
}

#[derive(Deserialize)]
struct UsageParams {
    days: Option<String>,
}

async fn usage(State(state): State<AppState>, Query(params): Query<UsageParams>) -> ApiResult<Json<Value>> {
    let days = params.days.and_then(|d| d.parse::<i64>().ok()).filter(|&d| d != 0).unwrap_or(30).clamp(1, 365);
    let now = chrono::Utc::now().timestamp_millis() as f64;
    // Its own read-only connection (SQLite WAL readers run concurrently): the report no longer
    // holds `ingest_reader`, which every transcript page, search and file route shares.
    let db = state.config.ingest_db.clone();
    let report = tokio::task::spawn_blocking(move || -> ApiResult<Value> { usage_report(&IngestReader::open(&db)?, days, now) }).await??;
    Ok(Json(report))
}

// ---------------------------------------------------------------------------------------------
// Error diagnostics
// ---------------------------------------------------------------------------------------------

#[derive(Deserialize)]
struct ErrorsQuery {
    status: Option<String>,
    since: Option<String>,
    limit: Option<String>,
}

async fn list_errors(State(state): State<AppState>, Query(query): Query<ErrorsQuery>) -> ApiResult<Json<Value>> {
    let limit = query.limit.and_then(|l| l.parse::<usize>().ok()).filter(|&l| l > 0).map_or(100, |l| l.min(1000));
    let journal = state.error_journal.lock().map_err(poisoned)?;
    let groups = journal.query(StatusFilter::parse(query.status.as_deref()), query.since.as_deref(), limit);
    // `loading`: the journal files are still being folded in, so `groups` is this boot's only.
    Ok(Json(json!({ "serverBootId": journal.boot_id(), "groups": groups, "loading": journal.is_loading() })))
}

// `wire-parse`: a response failed its generated wire schema (client hooks/usePolledFetch.ts).
const CLIENT_ERROR_SOURCES: [&str; 6] =
    ["browser-error", "unhandled-rejection", "react-boundary", "react-recoverable", "react-uncaught", "wire-parse"];
const CLIENT_REPORTS_PER_MINUTE: u32 = 20;

/// A crashing page can report in a loop; one window for all clients bounds the journal's growth.
fn accept_client_report() -> bool {
    static WINDOW: Mutex<Option<(Instant, u32)>> = Mutex::new(None);
    let mut window = WINDOW.lock().unwrap_or_else(|e| e.into_inner());
    match window.as_mut() {
        Some((started, count)) if started.elapsed() < Duration::from_secs(60) => {
            *count += 1;
            *count <= CLIENT_REPORTS_PER_MINUTE
        }
        _ => {
            *window = Some((Instant::now(), 1));
            true
        }
    }
}

async fn client_error(State(state): State<AppState>, Json(body): Json<Value>) -> ApiResult<Response> {
    let text = |key: &str, max: usize| body.get(key).and_then(Value::as_str).filter(|s| s.len() <= max);
    let source = text("source", 64).filter(|s| CLIENT_ERROR_SOURCES.contains(s));
    let message = text("message", 8_000).filter(|m| !m.trim().is_empty());
    let optional_ok = |key: &str, max: usize| body.get(key).is_none_or(|v| v.as_str().is_some_and(|s| s.len() <= max));
    let (Some(source), Some(message)) = (source, message) else {
        return Ok(error_json(StatusCode::BAD_REQUEST, "Invalid client error report"));
    };
    if !optional_ok("stack", 16_000) || !optional_ok("route", 500) {
        return Ok(error_json(StatusCode::BAD_REQUEST, "Invalid client error report"));
    }
    if !accept_client_report() {
        return Ok(error_json(StatusCode::TOO_MANY_REQUESTS, "Client error report rate limit exceeded"));
    }
    let text_of = |key: &str| body.get(key).and_then(Value::as_str).filter(|s| !s.is_empty());
    let context = Context { origin: Some("client".into()), route: text_of("route").map(str::to_string), ..Context::default() };
    let component = format!("client.{source}");
    let group = state.error_journal.lock().map_err(poisoned)?.capture(
        Severity::Error,
        Some(&component),
        message,
        text_of("stack"),
        Some(context),
    )?;
    Ok((StatusCode::ACCEPTED, Json(json!({ "accepted": true, "fingerprint": group.fingerprint }))).into_response())
}

async fn acknowledge_error(
    State(state): State<AppState>,
    UrlPath(fingerprint): UrlPath<String>,
    body: Option<Json<Value>>,
) -> ApiResult<Response> {
    let note = body.as_ref().and_then(|b| b["note"].as_str()).unwrap_or("Reviewed by local operator").to_string();
    let group = state.error_journal.lock().map_err(poisoned)?.acknowledge(&fingerprint, &note)?;
    Ok(Json(json!({ "group": group })).into_response())
}

// ---------------------------------------------------------------------------------------------
// Mobile access
// ---------------------------------------------------------------------------------------------

async fn mobile_access(State(state): State<AppState>) -> Json<Value> {
    Json(state.auth.mobile_access(state.config.port).await)
}

/// POST: it mints a code (the GET surface stays read-only). Only a caller already past the gate
/// reaches it, so only the owner can pair a phone.
async fn mobile_pairing(State(state): State<AppState>) -> Response {
    let access = state.auth.mobile_access(state.config.port).await;
    let Some(url) = access["url"].as_str().filter(|_| access["kind"] == "ready") else {
        return (StatusCode::CONFLICT, Json(json!({ "error": "not_ready", "access": access }))).into_response();
    };
    match state.auth.pairing_for(url) {
        Ok(pairing) => Json(pairing).into_response(),
        Err(error) => {
            tracing::error!(%error, "[mobile-access] pairing failed");
            error_json(StatusCode::INTERNAL_SERVER_ERROR, "pairing_failed")
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Static client
// ---------------------------------------------------------------------------------------------

/// Shown while the first boot is still building client/dist: 503 + Retry-After, never a 500.
const BUILDING_PAGE: &str = r#"<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Client building</title><meta http-equiv="refresh" content="5">
<body style="font:16px system-ui;margin:3rem 1rem;color:#333"><h1 style="font-size:1.2rem">Client building</h1>
<p>The app is still being built. Reload in a few seconds; this page retries on its own.</p>"#;

fn ensure_vary_encoding(headers: &mut axum::http::HeaderMap) {
    if headers.contains_key(header::CONTENT_ENCODING) && !headers.contains_key(header::VARY) {
        headers.insert(header::VARY, HeaderValue::from_static("Accept-Encoding"));
    }
}

/// Missing API routes answer JSON 404, never the SPA's index.html. Hashed `assets/*` are
/// immutable; everything else revalidates, or a deploy leaves phones on chunks that no longer
/// exist. A missing hashed chunk is a clean 404 (index.html there fails with a MIME error).
async fn static_client(dist: Option<PathBuf>, req: Request) -> Response {
    let path = req.uri().path().to_string();
    if path == "/api" || path.starts_with("/api/") {
        return error_json(StatusCode::NOT_FOUND, "API endpoint unavailable on this server.");
    }
    let Some(dist) = dist else { return StatusCode::NOT_FOUND.into_response() };
    let method = req.method().clone();
    let is_asset = path.starts_with("/assets/");
    let is_icon = path == "/vite.svg" || path.strip_prefix("/icon-").and_then(|s| s.strip_suffix(".png")).is_some_and(|s| !s.contains('/'));
    let fallback_headers =
        [header::ACCEPT_ENCODING, header::IF_MODIFIED_SINCE].map(|name| (name.clone(), req.headers().get(&name).cloned()));
    // Perf (2026-12-14): `client/dist` ships `.br`/`.gz` beside each text asset (tools/precompress-dist.mjs),
    // so a launch costs no per-request compression and brotli is ~15% smaller than gzip. Without
    // them (a dev build) ServeDir serves the plain file and CompressionLayer gzips it as before.
    let mut response = match ServeDir::new(&dist).precompressed_br().precompressed_gzip().call(req).await {
        Ok(response) => response.map(Body::new),
        Err(never) => match never {},
    };
    if response.status() != StatusCode::NOT_FOUND {
        if response.status().is_success() || response.status() == StatusCode::NOT_MODIFIED {
            let cache = if is_asset {
                HASHED_ASSET_CACHE
            } else if is_icon {
                ICON_CACHE
            } else {
                REVALIDATE_CACHE
            };
            response.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static(cache));
        }
        ensure_vary_encoding(response.headers_mut());
        return response;
    }
    if is_asset {
        return StatusCode::NOT_FOUND.into_response();
    }
    let index = dist.join("index.html");
    if !tokio::fs::try_exists(&index).await.unwrap_or(false) {
        let headers = [(header::CACHE_CONTROL, "no-store"), (header::RETRY_AFTER, "5")];
        return (StatusCode::SERVICE_UNAVAILABLE, headers, Html(BUILDING_PAGE)).into_response();
    }
    let mut index_request = Request::new(Body::empty());
    *index_request.method_mut() = method;
    for (name, value) in fallback_headers {
        if let Some(value) = value {
            index_request.headers_mut().insert(name, value);
        }
    }
    let mut response = match ServeFile::new(&index).precompressed_br().precompressed_gzip().call(index_request).await {
        Ok(response) => response.map(Body::new),
        Err(never) => match never {},
    };
    if response.status().is_success() || response.status() == StatusCode::NOT_MODIFIED {
        response.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static(REVALIDATE_CACHE));
    }
    ensure_vary_encoding(response.headers_mut());
    response
}

#[cfg(test)]
mod tests {
    use super::*;
    use tower::ServiceExt;

    #[test]
    fn snippet_centres_on_the_match_and_respects_char_boundaries() {
        let content = format!("{}Needle{}", "é".repeat(80), "x".repeat(80));
        let cut = snippet(&content, "needle");
        assert!(cut.starts_with("...") && cut.ends_with("...") && cut.contains("Needle"));
        assert_eq!(snippet("short text", "absent"), "short text");
    }

    /// Fix-guard (perf, 2026-12-14): a precompressed sibling is served as-is with its encoding,
    /// brotli before gzip, and a client that accepts neither gets the plain file.
    #[tokio::test]
    async fn precompressed_assets_are_served_by_accepted_encoding() {
        let dir = tempfile::tempdir().unwrap();
        let assets = dir.path().join("assets");
        std::fs::create_dir_all(&assets).unwrap();
        std::fs::write(assets.join("app.js"), b"plain").unwrap();
        std::fs::write(assets.join("app.js.br"), b"brotli-bytes").unwrap();
        std::fs::write(assets.join("app.js.gz"), b"gzip-bytes").unwrap();
        let get = |accept: &'static str| {
            let dist = dir.path().to_path_buf();
            async move {
                let request = Request::builder().uri("/assets/app.js").header(header::ACCEPT_ENCODING, accept).body(Body::empty()).unwrap();
                let response = static_client(Some(dist), request).await;
                let encoding = response.headers().get(header::CONTENT_ENCODING).map(|v| v.to_str().unwrap().to_string());
                let body = axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap();
                (encoding, body.to_vec())
            }
        };
        assert_eq!(get("gzip, br").await, (Some("br".into()), b"brotli-bytes".to_vec()));
        assert_eq!(get("gzip").await, (Some("gzip".into()), b"gzip-bytes".to_vec()));
        assert_eq!(get("identity").await, (None, b"plain".to_vec()));
    }

    #[tokio::test]
    async fn spa_fallback_preserves_encoding_and_revalidation_and_icons_cache() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("index.html"), b"<html>plain</html>").unwrap();
        std::fs::write(dir.path().join("index.html.br"), b"index-br").unwrap();
        std::fs::write(dir.path().join("index.html.gz"), b"index-gz").unwrap();
        std::fs::write(dir.path().join("icon-192.png"), b"png").unwrap();
        std::fs::write(dir.path().join("vite.svg"), b"svg").unwrap();
        std::fs::write(dir.path().join("manifest.webmanifest"), b"{}").unwrap();
        let dist = dir.path().to_path_buf();

        let req = Request::builder().uri("/chats").header(header::ACCEPT_ENCODING, "gzip, br").body(Body::empty()).unwrap();
        let res = static_client(Some(dist.clone()), req).await;
        assert_eq!(res.status(), StatusCode::OK);
        assert_eq!(res.headers().get(header::CONTENT_ENCODING).and_then(|v| v.to_str().ok()), Some("br"));
        assert_eq!(res.headers().get(header::VARY).and_then(|v| v.to_str().ok()), Some("Accept-Encoding"));
        assert_eq!(res.headers().get(header::CACHE_CONTROL).and_then(|v| v.to_str().ok()), Some(REVALIDATE_CACHE));
        let last_modified = res.headers().get(header::LAST_MODIFIED).cloned().expect("Last-Modified header");
        assert_eq!(axum::body::to_bytes(res.into_body(), usize::MAX).await.unwrap().as_ref(), b"index-br");

        let reval =
            Request::builder().uri("/chats").header(header::ACCEPT_ENCODING, "gzip, br").header(header::IF_MODIFIED_SINCE, last_modified);
        let res = static_client(Some(dist.clone()), reval.body(Body::empty()).unwrap()).await;
        assert_eq!(res.status(), StatusCode::NOT_MODIFIED);

        for (uri, expected) in [("/icon-192.png", ICON_CACHE), ("/vite.svg", ICON_CACHE), ("/manifest.webmanifest", REVALIDATE_CACHE)] {
            let res = static_client(Some(dist.clone()), Request::builder().uri(uri).body(Body::empty()).unwrap()).await;
            assert_eq!(res.status(), StatusCode::OK, "{uri}");
            assert_eq!(res.headers().get(header::CACHE_CONTROL).and_then(|v| v.to_str().ok()), Some(expected), "{uri}");
        }
    }

    #[test]
    fn upload_dir_accepts_one_plain_segment() {
        let root = Path::new("/data/uploads");
        assert_eq!(upload_dir(root, "conv-1").unwrap(), root.join("conv-1"));
        for bad in ["", "..", "../x", "a/b", "/abs"] {
            assert!(upload_dir(root, bad).is_err(), "{bad} accepted");
        }
    }

    async fn call(state: &AppState, method: &str, uri: &str, body: &str) -> (StatusCode, Value) {
        crate::test_support::call(router(None), state, method, uri, body).await
    }

    #[tokio::test]
    async fn error_groups_persist_with_the_old_fields_and_acknowledge_through_the_routes() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let report = r#"{"source":"react-boundary","message":"render failed 12","stack":"Error\n    at f (a.js:1:2)","route":"/chat"}"#;
        let (status, accepted) = call(&state, "POST", "/api/diagnostics/errors/client", report).await;
        assert_eq!((status, accepted["accepted"].clone()), (StatusCode::ACCEPTED, json!(true)));
        let (_, listed) = call(&state, "GET", "/api/diagnostics/errors", "").await;
        let group = &listed["groups"][0];
        assert_eq!(
            (group["component"].clone(), group["status"].clone(), group["count"].clone()),
            (json!("client.react-boundary"), json!("unresolved"), json!(1))
        );
        assert_eq!((group["severity"].clone(), group["context"]["route"].clone()), (json!("error"), json!("/chat")));
        // Reopened from the file: the journal survives a restart.
        let reopened = crate::error_journal::ErrorJournal::open(&state.config.data_dir.join("observability"), "later");
        assert_eq!(reopened.query(StatusFilter::All, None, 10).len(), 1);
        let fingerprint = accepted["fingerprint"].as_str().unwrap();
        let ack = format!("/api/diagnostics/errors/{fingerprint}/acknowledge");
        let (status, acked) = call(&state, "POST", &ack, r#"{"note":"fixed"}"#).await;
        assert_eq!(
            (status, acked["group"]["status"].clone(), acked["group"]["acknowledgementNote"].clone()),
            (StatusCode::OK, json!("acknowledged"), json!("fixed"))
        );
        assert_eq!(call(&state, "GET", "/api/diagnostics/errors", "").await.1["groups"], json!([]));
        assert_eq!(call(&state, "GET", "/api/diagnostics/errors?status=all", "").await.1["groups"].as_array().unwrap().len(), 1);
        assert_eq!(call(&state, "POST", "/api/diagnostics/errors/nope/acknowledge", "{}").await.0, StatusCode::NOT_FOUND);
        assert_eq!(
            call(&state, "POST", "/api/diagnostics/errors/client", r#"{"source":"other","message":"m"}"#).await.0,
            StatusCode::BAD_REQUEST
        );
    }

    #[tokio::test]
    async fn files_serves_old_and_new_upload_layouts_and_404s_a_file_that_is_gone() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        // Node wrote channel images under uploads/channels/<channel>; Rust writes uploads/channel-media/<channel>.
        let (old, new) = (state.config.uploads_dir.join("channels/list_a"), state.config.channel_media_dir("list_b"));
        for folder in [&old, &new] {
            std::fs::create_dir_all(folder).unwrap();
            std::fs::write(folder.join("1_shot.png"), b"png").unwrap();
        }
        for folder in [&old, &new] {
            let uri = format!(
                "/api/files?path={}",
                url::form_urlencoded::byte_serialize(folder.join("1_shot.png").to_string_lossy().as_bytes()).collect::<String>()
            );
            let request = Request::builder().uri(&uri).body(Body::empty()).unwrap();
            let response = router(None).with_state(state.clone()).oneshot(request).await.unwrap();
            assert_eq!(response.status(), StatusCode::OK, "{uri}");
        }
        let gone = old.join("2_gone.png");
        let uri =
            format!("/api/files?path={}", url::form_urlencoded::byte_serialize(gone.to_string_lossy().as_bytes()).collect::<String>());
        assert_eq!(call(&state, "GET", &uri, "").await.0, StatusCode::NOT_FOUND);
    }

    #[test]
    fn archived_buddies_hide_their_hits() {
        let context = |id: &str| -> unleashd_ingest::records::BuddyContext {
            serde_json::from_value(json!({ "buddyId": id, "workspaceId": "w" })).unwrap()
        };
        let kind =
            |id: &str| ConversationKind::Buddy { context: context(id), visibility: unleashd_ingest::records::BuddyVisibility::Foreground };
        let archived: HashSet<String> = ["b_old".to_string()].into();
        assert!(hides_hits(&kind("b_old"), &archived));
        assert!(!hides_hits(&kind("b_live"), &archived));
        assert!(!hides_hits(&ConversationKind::Chat, &archived));
    }

    #[test]
    fn which_in_finds_what_the_spawner_runs() {
        let dir = tempfile::tempdir().unwrap();
        let tool = dir.path().join("fake-agent");
        std::fs::write(&tool, "#!/bin/sh\n").unwrap();
        let dirs = [PathBuf::from("/nonexistent"), dir.path().to_path_buf()];
        assert_eq!(which_in("fake-agent", &dirs), None, "a file without the exec bit is not installed");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        assert_eq!(which_in("fake-agent", &dirs), Some(tool));
        assert_eq!(which_in("absent-agent", &dirs), None);
        assert_eq!(resolve_program("absent-agent"), std::ffi::OsString::from("absent-agent"));
    }

    #[test]
    fn rate_window_labels() {
        assert_eq!(rate_window_label(300), "5h");
        assert_eq!(rate_window_label(10080), "7d");
        assert_eq!(rate_window_label(90), "90m");
    }
}
