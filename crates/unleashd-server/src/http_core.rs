//! Core REST routes and the static SPA client. Port of `server/src/http/{core,filesystem,
//! persisted-state,upload,search,usage,error-diagnostics}-routes.ts`, the palette, dependency,
//! mobile-access and upstream-status routes, and `lifecycle/static-client.ts`. Wire shapes follow
//! what `client/src` reads.

use crate::error::{ApiError, ApiResult};
use crate::state::{AppState, ErrorJournalEntry};
use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Multipart, Path as UrlPath, Query, Request, State};
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::path::{Component, Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tower::Service;
use tower_http::services::{ServeDir, ServeFile};
use unleashd_ingest::model::{Cwd, Provider, UsageGroup, UsageGroupBy, UsageKey, UsageQuery};
use unleashd_ingest::store::Reader as IngestReader;

const UPLOAD_MAX_BYTES: usize = 50 * 1024 * 1024;
const UPLOAD_MAX_FILES: usize = 20;
const HASHED_ASSET_CACHE: &str = "public, max-age=31536000, immutable";
const REVALIDATE_CACHE: &str = "no-cache";
/// Only these types preview inline; every other uploaded file downloads, so HTML/SVG never runs
/// with the app's origin (channel-media.ts).
const MEDIA_EXTENSIONS: [&str; 8] = ["png", "jpg", "jpeg", "gif", "webp", "mp4", "webm", "mov"];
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
/// `ProviderSchema.options` order.
const PROVIDERS: [&str; 7] = ["claude", "codex", "opencode", "gemini", "cursor", "muse", "pi"];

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
        .route("/api/custom-palettes", get(list_palettes))
        .route("/api/custom-palettes/{key}", delete(delete_palette))
        .route("/api/diagnostics/errors", get(list_errors))
        .route("/api/diagnostics/errors/client", post(client_error))
        .route("/api/diagnostics/errors/{fingerprint}/acknowledge", post(acknowledge_error))
        .route("/api/mobile-access", get(mobile_access))
        .route("/api/mobile-access/pairing", post(mobile_pairing))
        .route("/api/upstream/status", get(upstream_status))
        .fallback(move |req: Request| static_client(client_dist.clone(), req))
}

fn error_json(status: StatusCode, message: &str) -> Response {
    (status, Json(json!({ "error": message }))).into_response()
}

fn poisoned<T>(_: std::sync::PoisonError<T>) -> ApiError {
    ApiError::Internal("state lock poisoned".to_string())
}

fn iso_millis(epoch_ms: f64) -> String {
    chrono::DateTime::from_timestamp_millis(epoch_ms as i64)
        .unwrap_or_default()
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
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
    let joined = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir().unwrap_or_default().join(path)
    };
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

/// A stat walk of PATH plus ~/.cargo/bin and ~/.local/bin (where first-boot installs land), never
/// a `which` subprocess: it runs on every dependencies poll.
fn which(binary: &str) -> Option<PathBuf> {
    let home = home_dir();
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .chain([home.join(".cargo/bin"), home.join(".local/bin")])
        .filter(|dir| !dir.as_os_str().is_empty())
        .map(|dir| dir.join(binary))
        .find(|file| is_executable(file))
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

/// The generated catalog module is a JSON array literal; one type source for both servers.
static CATALOG_SOURCE: &str = include_str!("../../../shared/src/generated/catalog.ts");

fn build_catalog() -> Result<Value, String> {
    let start = CATALOG_SOURCE.find("= [").ok_or("catalog.ts: no array literal")? + 2;
    let end = CATALOG_SOURCE.rfind(']').ok_or("catalog.ts: unterminated array")? + 1;
    let providers: Vec<Value> =
        serde_json::from_str(&CATALOG_SOURCE[start..end]).map_err(|e| format!("catalog.ts: {e}"))?;
    let entries: Vec<Value> = PROVIDERS
        .iter()
        .filter_map(|id| providers.iter().find(|p| p["id"] == *id))
        .map(|provider| {
            let mut entry = provider.clone();
            if let Some(object) = entry.as_object_mut() {
                object.remove("aliases");
                // agent-cli `mcpCapability`: every harness enforces required MCP except OpenCode
                // (inject only). Keep in step with vendor/agent-cli-tool/src/harnesses/*.ts.
                let required_mcp = object.get("id").and_then(Value::as_str) != Some("opencode");
                object.insert("supportsRequiredMcp".to_string(), Value::Bool(required_mcp));
            }
            entry
        })
        .collect();
    let serialized = serde_json::to_string(&entries).map_err(|e| e.to_string())?;
    let digest = Sha256::digest(serialized.as_bytes());
    let revision: String = digest.iter().take(8).map(|b| format!("{b:02x}")).collect();
    Ok(json!({ "revision": revision, "providers": entries }))
}

async fn provider_catalog() -> ApiResult<Json<Value>> {
    static CATALOG: OnceLock<Result<Value, String>> = OnceLock::new();
    CATALOG.get_or_init(build_catalog).clone().map(Json).map_err(ApiError::Internal)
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
async fn write_json(path: &Path, value: &Value) -> ApiResult<()> {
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

static PALETTE_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

async fn read_palettes(path: &Path) -> ApiResult<Map<String, Value>> {
    match tokio::fs::read(path).await {
        Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Map::new()),
        Err(e) => Err(e.into()),
    }
}

async fn list_palettes(State(state): State<AppState>) -> ApiResult<Json<Value>> {
    Ok(Json(Value::Object(read_palettes(&state.config.palettes_path()).await?)))
}

async fn delete_palette(State(state): State<AppState>, UrlPath(key): UrlPath<String>) -> ApiResult<Json<Value>> {
    let _serial = PALETTE_LOCK.lock().await;
    let path = state.config.palettes_path();
    let mut palettes = read_palettes(&path).await?;
    if palettes.remove(&key).is_none() {
        return Err(ApiError::not_found("Palette not found"));
    }
    write_json(&path, &Value::Object(palettes)).await?;
    Ok(Json(json!({ "ok": true })))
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
async fn subdirectories(
    dir: &Path,
    accept: impl Fn(&str) -> bool,
    display: impl Fn(&Path) -> String,
) -> Option<Vec<Value>> {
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
    let extension = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    let pdf_preview = preview && extension == "pdf";
    let download = path.starts_with(&state.config.uploads_dir)
        && !MEDIA_EXTENSIONS.contains(&extension.as_str())
        && !pdf_preview;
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
async fn upload(State(state): State<AppState>, mut multipart: Multipart) -> ApiResult<Json<Value>> {
    let bad = |e: axum::extract::multipart::MultipartError| ApiError::bad_request(e.to_string());
    let mut dir: Option<PathBuf> = None;
    let mut saved = Vec::new();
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
        if saved.len() >= UPLOAD_MAX_FILES {
            return Err(ApiError::bad_request(format!("At most {UPLOAD_MAX_FILES} files per upload")));
        }
        let original = field.file_name().unwrap_or("file").to_string();
        let mime = field.content_type().unwrap_or("application/octet-stream").to_string();
        let sanitized: String = original
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '_' })
            .collect();
        tokio::fs::create_dir_all(dir).await?;
        let target = dir.join(format!("{}_{sanitized}", chrono::Utc::now().timestamp_millis()));
        let mut file = tokio::fs::File::create(&target).await?;
        let mut size: u64 = 0;
        while let Some(chunk) = field.chunk().await.map_err(bad)? {
            size += chunk.len() as u64;
            file.write_all(&chunk).await?;
        }
        file.flush().await?;
        saved.push(json!({
            "originalName": original,
            "absolutePath": target.display().to_string(),
            "mimeType": mime,
            "size": size,
        }));
    }
    if saved.is_empty() {
        return Err(ApiError::bad_request("No files provided"));
    }
    tracing::info!(count = saved.len(), "[upload] files saved");
    Ok(Json(json!({ "files": saved })))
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
    sessions.iter().fold((0, 0, 0.0, sessions.len()), |(i, o, c, n), s| {
        (i + s.input_tokens, o + s.output_tokens, c + s.cost_usd, n)
    })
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

    // One range query per UTC day that has usage (the `day` grouping names them).
    let mut daily = Vec::new();
    for group in reader.usage(&UsageQuery { since, until: None, group_by: UsageGroupBy::Day })?.groups {
        let UsageKey::Day { day } = group.key else { continue };
        let Some(start) = chrono::NaiveDate::parse_from_str(&day, "%Y-%m-%d")
            .ok()
            .and_then(|d| d.and_hms_opt(0, 0, 0))
            .map(|t| t.and_utc().timestamp_millis() as f64)
        else {
            continue;
        };
        let (in_day, _) = sessions_in(reader, start.max(since), Some(start + DAY_MS))?;
        let (input, output, cost, count) = totals(&in_day);
        daily.push(json!({ "date": day, "inputTokens": input, "outputTokens": output, "costUsd": cost, "sessions": count }));
    }
    daily.sort_by(|a, b| b["date"].as_str().cmp(&a["date"].as_str()));

    // Top 20 by cost, plus each provider's top session so every provider tab has a row.
    let mut by_cost = sessions.clone();
    by_cost.sort_by(|a, b| b.cost_usd.total_cmp(&a.cost_usd));
    let mut top: Vec<usize> = (0..by_cost.len().min(20)).collect();
    for provider in PROVIDERS {
        if let Some(index) = by_cost.iter().position(|s| s.provider == provider) {
            if !top.contains(&index) {
                top.push(index);
            }
        }
    }
    top.sort_unstable();
    let top_sessions: Vec<&SessionUsage> = top.iter().map(|&i| &by_cost[i]).collect();

    let mut rate_limits: Map<String, Value> = PROVIDERS.iter().map(|p| (p.to_string(), json!([]))).collect();
    rate_limits.insert("codex".to_string(), Value::Array(codex_limits(codex_raw)));
    let claude_5h = claude_tokens_since(reader, now - 5.0 * HOUR_MS)?;
    let claude_week = claude_tokens_since(reader, now - 7.0 * DAY_MS)?;
    if claude_5h + claude_week > 0 {
        let window = |label: &str, minutes: i64, tokens: u64| {
            json!({ "label": label, "usedPercent": 0, "windowMinutes": minutes, "resetsAt": null, "tokenCount": tokens })
        };
        rate_limits.insert(
            "claude".to_string(),
            json!([window("5h window", 300, claude_5h), window("Weekly", 10080, claude_week)]),
        );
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
    let reader = state.ingest_reader.clone();
    let report = tokio::task::spawn_blocking(move || -> ApiResult<Value> { usage_report(&*reader.lock().map_err(poisoned)?, days, now) }).await??;
    Ok(Json(report))
}

// ---------------------------------------------------------------------------------------------
// Error diagnostics
// ---------------------------------------------------------------------------------------------

fn server_boot_id() -> &'static str {
    static BOOT_ID: OnceLock<String> = OnceLock::new();
    BOOT_ID.get_or_init(|| uuid::Uuid::new_v4().to_string())
}

#[derive(Deserialize)]
struct ErrorsQuery {
    status: Option<String>,
    since: Option<String>,
    limit: Option<String>,
}

async fn list_errors(State(state): State<AppState>, Query(query): Query<ErrorsQuery>) -> ApiResult<Json<Value>> {
    let limit = query.limit.and_then(|l| l.parse::<usize>().ok()).filter(|&l| l > 0).map_or(100, |l| l.min(1000));
    let wanted = |entry: &ErrorJournalEntry| match query.status.as_deref() {
        Some("all") => true,
        Some("acknowledged") => entry.acknowledged,
        _ => !entry.acknowledged,
    };
    let groups: Vec<ErrorJournalEntry> = state
        .error_journal
        .lock()
        .map_err(poisoned)?
        .list()
        .into_iter()
        .filter(|entry| wanted(entry) && query.since.as_deref().is_none_or(|s| entry.last_seen_at.as_str() >= s))
        .take(limit)
        .collect();
    Ok(Json(json!({ "serverBootId": server_boot_id(), "groups": groups })))
}

const CLIENT_ERROR_SOURCES: [&str; 5] =
    ["browser-error", "unhandled-rejection", "react-boundary", "react-recoverable", "react-uncaught"];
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
    let details = json!({ "origin": "client", "stack": body.get("stack"), "route": body.get("route") });
    let group = state.error_journal.lock().map_err(poisoned)?.record(&format!("client.{source}"), message, Some(details));
    Ok((StatusCode::ACCEPTED, Json(json!({ "accepted": true, "fingerprint": group.fingerprint }))).into_response())
}

async fn acknowledge_error(State(state): State<AppState>, UrlPath(fingerprint): UrlPath<String>) -> ApiResult<Response> {
    let mut journal = state.error_journal.lock().map_err(poisoned)?;
    if !journal.acknowledge(&fingerprint) {
        return Ok(error_json(StatusCode::NOT_FOUND, &format!("Error group not found: {fingerprint}")));
    }
    let group = journal.entries.get(&fingerprint).cloned();
    Ok(Json(json!({ "group": group })).into_response())
}

// ---------------------------------------------------------------------------------------------
// Mobile access and upstream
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

async fn git(root: &Path, args: &[&str]) -> Result<String, String> {
    let output = tokio::process::Command::new("git")
        .arg("-C")
        .arg(root)
        .args(args)
        .kill_on_drop(true)
        .output()
        .await
        .map_err(|e| e.to_string())?;
    if output.status.success() {
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
    } else {
        Err(String::from_utf8_lossy(&output.stderr).trim().to_string())
    }
}

/// `UpstreamCheck` against the last-fetched `origin/main`. ❌ gap: the TS server fetches every
/// 6 hours and bootstraps the "unleashd" home workspace; this only compares and reports the home
/// as `pending`.
async fn upstream_check(root: &Path) -> Value {
    let checked_at = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
    let unavailable = |reason: &str, detail: String| {
        json!({ "kind": "unavailable", "reason": reason, "detail": detail, "checkedAt": checked_at })
    };
    if let Err(detail) = git(root, &["rev-parse", "--is-inside-work-tree"]).await {
        return unavailable("not_git_checkout", detail);
    }
    let sha = match git(root, &["rev-parse", "--verify", "origin/main"]).await {
        Ok(sha) => sha,
        Err(detail) => return unavailable("no_remote", detail),
    };
    let counts = match git(root, &["rev-list", "--left-right", "--count", "HEAD...origin/main"]).await {
        Ok(counts) => counts,
        Err(detail) => return unavailable("compare_failed", detail),
    };
    let mut numbers = counts.split_whitespace().map(|n| n.parse::<u64>().unwrap_or(0));
    let (ahead, behind) = (numbers.next().unwrap_or(0), numbers.next().unwrap_or(0));
    if behind == 0 {
        json!({ "kind": "current", "remote": "origin", "sha": sha, "checkedAt": checked_at })
    } else {
        json!({ "kind": "behind", "remote": "origin", "sha": sha, "behind": behind, "ahead": ahead, "checkedAt": checked_at })
    }
}

async fn upstream_status(State(state): State<AppState>) -> Json<Value> {
    let root = std::env::var_os("UNLEASHD_CHECKOUT_ROOT").map_or_else(|| state.config.default_cwd.clone(), PathBuf::from);
    Json(json!({ "check": upstream_check(&root).await, "home": { "kind": "pending" } }))
}

// ---------------------------------------------------------------------------------------------
// Static client
// ---------------------------------------------------------------------------------------------

/// Shown while the first boot is still building client/dist: 503 + Retry-After, never a 500.
const BUILDING_PAGE: &str = r#"<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Client building</title><meta http-equiv="refresh" content="5">
<body style="font:16px system-ui;margin:3rem 1rem;color:#333"><h1 style="font-size:1.2rem">Client building</h1>
<p>The app is still being built. Reload in a few seconds; this page retries on its own.</p>"#;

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
    let mut response = match ServeDir::new(&dist).call(req).await {
        Ok(response) => response.map(Body::new),
        Err(never) => match never {},
    };
    if response.status() != StatusCode::NOT_FOUND {
        let cache = if is_asset { HASHED_ASSET_CACHE } else { REVALIDATE_CACHE };
        response.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static(cache));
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
    let mut response = match ServeFile::new(&index).call(index_request).await {
        Ok(response) => response.map(Body::new),
        Err(never) => match never {},
    };
    response.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static(REVALIDATE_CACHE));
    response
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snippet_centres_on_the_match_and_respects_char_boundaries() {
        let content = format!("{}Needle{}", "é".repeat(80), "x".repeat(80));
        let cut = snippet(&content, "needle");
        assert!(cut.starts_with("...") && cut.ends_with("...") && cut.contains("Needle"));
        assert_eq!(snippet("short text", "absent"), "short text");
    }

    #[test]
    fn upload_dir_accepts_one_plain_segment() {
        let root = Path::new("/data/uploads");
        assert_eq!(upload_dir(root, "conv-1").unwrap(), root.join("conv-1"));
        for bad in ["", "..", "../x", "a/b", "/abs"] {
            assert!(upload_dir(root, bad).is_err(), "{bad} accepted");
        }
    }

    #[test]
    fn catalog_parses_with_required_mcp_flags() {
        let catalog = build_catalog().unwrap();
        let providers = catalog["providers"].as_array().unwrap();
        assert_eq!(providers.len(), PROVIDERS.len());
        assert_eq!(providers[0]["id"], "claude");
        assert!(providers.iter().all(|p| p.get("aliases").is_none()));
        let opencode = providers.iter().find(|p| p["id"] == "opencode").unwrap();
        assert_eq!(opencode["supportsRequiredMcp"], false);
        assert_eq!(catalog["revision"].as_str().unwrap().len(), 16);
    }

    #[test]
    fn rate_window_labels() {
        assert_eq!(rate_window_label(300), "5h");
        assert_eq!(rate_window_label(10080), "7d");
        assert_eq!(rate_window_label(90), "90m");
    }
}
