//! Owner Buddy REST API `/api/buddies/*` (port of `server/src/buddies/routes.ts`), behind the auth
//! gate. Every call acts as the Owner straight on `unleashd_buddies::Store`; bodies are parsed and
//! bounded here (the zod schemas of `shared/src/buddy-api.ts`), the crate authorizes and writes.
//! A write wakes clients and the runner (`notify_buddies_changed`). DM, wake, thread seats and
//! reply retry choose WHERE work runs, which is `buddies_channels`.

use crate::buddies_channels as channels;
use crate::buddies_mentions::{
    CHANNEL_MEDIA_MAX_BYTES, checked_channel_id, compute_wakes, followed_threads_json, post_preview, require_canonical_post_media,
    resolve_post_mentions, sanitize_file_name, utf16_len,
};
use crate::error::{ApiError, ApiResult};
use crate::events::{BuddyEvent, ChannelThreads};
use crate::state::AppState;
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Multipart, Path, Query, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, patch, post, put};
use axum::{Json, Router};
use regex::Regex;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::{Path as FsPath, PathBuf};
use std::sync::LazyLock;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use unleashd_buddies::posts::POST_BODY_MAX_CHARS;
use unleashd_buddies::types::{
    Actor, AnswerInput, Buddy, BuddyChanges, BuddyCreate, BuddyStatus, BuddyUpdate, Channel, ChannelInput, ChannelKind, ChannelRef, Cursor,
    DocKind, DocRef, DocScope, DocWrite, ListScope, ManagerRef, Mention, ParentRef, Post, PostInput, PostKind, PostPage, PostQuery,
    Responding, Run, RunConfig, RunQuery, RunWaiting, Schedule, ScheduleInput, SearchQuery, Setting, TaskChanges, TaskCount, TaskDetail,
    TaskQuery, TaskStatus, TaskSummary, TaskWrite, ThreadStat, Workspace, WorkspaceInput,
};
use unleashd_buddies::{CoreError, Result as CoreResult, Store};
use unleashd_ingest::records::ConversationConfig;

type Q = Query<HashMap<String, String>>;
type Id = Path<String>;
type Ids = Path<(String, String)>;
const OWNER: Actor = Actor::Owner;

// Pattern: table-driven (docs/patterns.md#table-driven) — one row per route.
pub fn router() -> Router<AppState> {
    Router::new()
        .route("/api/buddies", post(buddy_create))
        .route("/api/buddies/unread", get(unread))
        .route("/api/buddies/responding", get(responding_all))
        .route("/api/buddies/overview", get(overview))
        .route("/api/buddies/builder", post(builder_open))
        .route("/api/buddies/read", post(read_mark))
        .route("/api/buddies/threads", get(threads_all))
        .route("/api/buddies/threads/seats", get(thread_seats))
        .route("/api/buddies/workspaces", post(workspace_create))
        .route("/api/buddies/workspaces/{workspaceId}/tasks", get(workspace_tasks))
        .route("/api/buddies/workspaces/{workspaceId}/inbox", get(inbox))
        .route("/api/buddies/workspaces/{workspaceId}/search", get(search))
        .route("/api/buddies/workspaces/{workspaceId}/channels", get(channels_list).post(channel_create))
        .route("/api/buddies/workspaces/{workspaceId}/threads", get(threads))
        .route("/api/buddies/channels/{channelId}", get(channel_get))
        .route("/api/buddies/channels/{channelId}/archive", post(channel_archive))
        .route("/api/buddies/channels/{channelId}/rename", post(channel_rename))
        .route("/api/buddies/channels/{channelId}/posts", get(channel_posts).post(post_create))
        .route("/api/buddies/channels/{channelId}/responding", get(responding))
        // Each file is capped while streaming; the app-wide request limit bounds the total.
        .route("/api/buddies/channels/{channelId}/media", post(media_upload).layer(DefaultBodyLimit::disable()))
        .route("/api/buddies/posts/{postId}", patch(post_edit))
        .route("/api/buddies/posts/{postId}/thread", get(thread))
        .route("/api/buddies/posts/{postId}/reaction", put(post_react))
        .route("/api/buddies/posts/{postId}/retry", post(reply_retry))
        .route("/api/buddies/tasks", get(tasks_list).post(task_create))
        .route("/api/buddies/tasks/{taskId}", get(task_get).patch(task_update))
        .route("/api/buddies/tasks/{taskId}/posts", get(task_posts))
        .route("/api/buddies/runs", get(runs_list))
        .route("/api/buddies/runs/{runId}", get(run_get))
        .route("/api/buddies/runs/{runId}/workers", get(run_workers))
        .route("/api/buddies/runs/{runId}/cancel", post(run_cancel))
        .route("/api/buddies/docs/{docId}/revisions", get(doc_revisions))
        .route("/api/buddies/memory/refine", post(memory_refine))
        // One buddy: static segments above win, so `/api/buddies/tasks` never reads as a buddy id.
        .route("/api/buddies/{buddyId}", get(buddy_get).patch(buddy_update).delete(buddy_archive))
        .route("/api/buddies/{buddyId}/direct", post(direct_open))
        .route("/api/buddies/{buddyId}/direct/chain", get(direct_chain))
        .route("/api/buddies/{buddyId}/direct/new-chat", post(direct_new))
        .route("/api/buddies/{buddyId}/wake", post(wake))
        .route("/api/buddies/{buddyId}/docs/{kind}", get(docs_get).put(doc_write))
        .route("/api/buddies/{buddyId}/memory-reviews", get(memory_reviews))
        .route("/api/buddies/{buddyId}/schedules", get(schedules_list).post(schedule_create))
        .route("/api/buddies/{buddyId}/schedules/{scheduleId}", put(schedule_update))
        .route("/api/buddies/{buddyId}/schedules/{scheduleId}/run", post(schedule_run))
}

// ---- read envelopes ---------------------------------------------------------------------------

// Pattern: one-type-source (docs/patterns.md#one-type-source)
// The owner API's read envelopes, typed here instead of `json!` so crates/unleashd-wire emits them
// into shared/src/generated/wire.ts: the client and the e2e contract read these definitions, not
// hand-written copies (client/src/components/buddies/types.ts declared them until 2026-12-14).

/// GET /api/buddies/overview: one entry per workspace, archived Buddies included. `taskCounts`
/// names only Buddies with unfinished top-level tasks.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceRoster {
    #[serde(flatten)]
    pub workspace: Workspace,
    pub buddies: Vec<Buddy>,
    pub task_counts: Vec<TaskCount>,
}

/// GET /api/buddies/:buddyId. Tasks are summaries and runs carry no `outcome`
/// (GET /api/buddies/runs/:id has it).
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct BuddyDetail {
    pub buddy: Buddy,
    pub tasks: Vec<TaskSummary>,
    pub schedules: Vec<Schedule>,
    pub runs: Vec<Run>,
}

/// GET /api/buddies/tasks/:taskId: the crate's `TaskDetail` (comments are the task channel's
/// posts, newest first) plus the task's runs.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct TaskDetailResponse {
    #[serde(flatten)]
    pub detail: TaskDetail,
    pub runs: Vec<Run>,
}

/// GET /api/buddies/channels/:channelId/posts: top-level posts, each root's reply stats beside.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ChannelPage {
    #[serde(flatten)]
    pub page: PostPage,
    pub threads: Vec<ThreadStat>,
}

/// GET /api/buddies/posts/:postId/thread: replies newest first.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ThreadPage {
    pub root: Post,
    #[serde(flatten)]
    pub page: PostPage,
}

/// GET /api/buddies/:buddyId/direct/chain: the DM's conversations, oldest first.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct DirectChain {
    pub buddy_id: String,
    pub generations: Vec<String>,
}

/// GET /api/buddies/channels/:channelId/responding: one channel delivery, with the same waiting
/// reason the claim gate reports.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ChannelResponse {
    pub channel_id: String,
    pub thread_root_id: String,
    pub buddy_id: String,
    pub started_at: String,
    pub state: ResponseState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waiting: Option<RunWaiting>,
    /// For a delivery queued behind its Buddy's live turn (`conversation_busy`): what reaches
    /// that turn. Absent otherwise.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reach: Option<LiveReach>,
    /// A running delivery whose provider has written nothing for the silence notice's length
    /// (`silence.rs`, the same sample as the conversation's "No output for N min"). Absent
    /// otherwise, and from backends before 2026-12-28.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub silence: Option<ResponseSilence>,
}

/// Why a "replying" row has gone quiet: how long, on what, and where to look.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ResponseSilence {
    pub minutes: u32,
    /// Command line of the newest live child of the provider, when it has one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waiting_on: Option<String>,
    /// The delivery's conversation, which the row links to.
    pub conversation_id: String,
}

/// The Node host also reported `background` (the model idle while its own jobs ran); this host has
/// no activity hooks, so that state was deleted from the wire (2026-12-14).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ResponseState {
    Replying,
    Queued,
}

// Pattern: sum-types (docs/patterns.md#sum-types)
/// What reaches the live turn a queued owner post waits behind. task_01a11af2 (owner,
/// 2026-10-08): "we should never see waiting unless it's at the 5 worker max." Each case is one
/// cause: `buddy_tool_only` (the harness has no per-turn hook; it lands at a Buddy tool call),
/// `model_pick` (the owner's pick needs its own turn), `turn_not_live` (no live turn here). The
/// Node-only `next_step` and `spawned_before_live_delivery` reaches were deleted (2026-12-14).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, schemars::JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum LiveReach {
    BuddyToolOnly { harness: String },
    ModelPick,
    TurnNotLive,
}

/// GET /api/buddies/workspaces/:workspaceId/search.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct SearchResults {
    pub channels: Vec<Channel>,
    pub posts: Vec<Post>,
}

/// A Buddy's latest seat in a thread: what its next reply runs on.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ThreadSeat {
    pub buddy_id: String,
    pub config: ConversationConfig,
}

/// GET /api/buddies/threads/seats?roots=a,b answers one of these per requested root. A root that
/// cannot be read (deleted, not a thread root) fails alone instead of failing the batch.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ThreadSeatsResult {
    Seats { seats: Vec<ThreadSeat> },
    Failed { message: String },
}

/// POST /api/buddies/posts/:postId/retry (202): started, or refused with the owner's reason.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(tag = "status", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum ReplyRetryResult {
    Started { buddy_id: String },
    Rejected { buddy_id: String, reason: String },
}

/// One file saved by the media upload.
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct MediaFile {
    pub original_name: String,
    pub absolute_path: String,
    pub mime_type: String,
    pub size: u64,
}

/// POST /api/buddies/channels/:channelId/media (201).
#[derive(Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct BuddyMediaResult {
    pub files: Vec<MediaFile>,
}

// ---- plumbing --------------------------------------------------------------------------------

fn reply<T: Serialize>(status: StatusCode, value: T) -> ApiResult<Response> {
    Ok((status, Json(value)).into_response())
}

fn ok<T: Serialize>(value: T) -> ApiResult<Response> {
    reply(StatusCode::OK, value)
}

fn bad(message: impl Into<String>) -> ApiError {
    ApiError::bad_request(message)
}

/// A JSON body; an empty one reads as `{}` (the TS `req.body ?? {}`). Bad input is a 400.
fn parse<T: DeserializeOwned>(body: &Bytes) -> ApiResult<T> {
    let raw: &[u8] = if body.iter().all(u8::is_ascii_whitespace) { b"{}" } else { body };
    serde_json::from_slice(raw).map_err(|e| bad(e.to_string()))
}

/// 1..=max UTF-16 units (zod's `.min(1).max(max)`), checked as given.
fn sized(field: &str, value: &str, max: usize) -> ApiResult<String> {
    match utf16_len(value) {
        0 => Err(bad(format!("{field} must not be empty"))),
        n if n > max => Err(bad(format!("{field} must be at most {max} characters (got {n})"))),
        _ => Ok(value.to_string()),
    }
}

/// zod's `.min(1)` with no maximum.
fn filled(field: &str, value: &str) -> ApiResult<String> {
    sized(field, value, usize::MAX)
}

/// zod's `.trim().min(1).max(max)`: the trimmed value is what is stored.
fn trimmed(field: &str, value: &str, max: usize) -> ApiResult<String> {
    sized(field, value.trim(), max)
}

fn key(value: &str) -> ApiResult<String> {
    trimmed("key", value, 200)
}

fn param(q: &HashMap<String, String>, name: &str) -> Option<String> {
    q.get(name).filter(|v| !v.is_empty()).cloned()
}

fn limit(q: &HashMap<String, String>, default: i64, max: i64) -> ApiResult<i64> {
    let Some(raw) = q.get("limit") else { return Ok(default) };
    let n = raw.trim().parse::<i64>().ok().filter(|n| (1..=max).contains(n));
    n.ok_or_else(|| bad(format!("limit must be an integer 1-{max}")))
}

/// Absent = unchanged, `null` = cleared, a value = set (a nullable optional field).
pub(crate) fn nullable<'de, D: Deserializer<'de>, T: Deserialize<'de>>(d: D) -> Result<Option<Option<T>>, D::Error> {
    Option::<T>::deserialize(d).map(Some)
}

pub(crate) fn setting(value: Option<Option<String>>) -> Option<Setting> {
    value.map(|v| v.map_or(Setting::Default, |value| Setting::Set { value }))
}

pub(crate) fn manager_ref(id: Option<String>) -> ManagerRef {
    id.map_or(ManagerRef::Nobody, |id| ManagerRef::Buddy { id })
}

pub(crate) fn checked_slug(slug: &str) -> ApiResult<()> {
    if slug.is_empty() || !slug.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-') {
        return Err(bad("slug must match [a-z0-9-]+"));
    }
    Ok(())
}

/// An owner write: clients refresh and the runner wakes.
async fn write<T, F>(s: &AppState, f: F) -> ApiResult<T>
where
    T: Send + 'static,
    F: FnOnce(&mut Store) -> CoreResult<T> + Send + 'static,
{
    let value = s.buddies_write(f).await?;
    s.notify_buddies_changed();
    Ok(value)
}

/// Local media copied into the channel's directory (file I/O, off the async workers).
async fn canonical_media(s: &AppState, channel_id: &str, body: String) -> ApiResult<String> {
    let directory = s.config.channel_media_dir(checked_channel_id(channel_id)?);
    Ok(tokio::task::spawn_blocking(move || require_canonical_post_media(&body, &directory)).await??)
}

/// The request bodies, one strict (`.strict()`, camelCase) struct per zod schema.
macro_rules! bodies {
    ($($name:ident { $($(#[$a:meta])* $f:ident: $t:ty),* $(,)? })*) => {$(
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase", deny_unknown_fields)]
        struct $name { $($(#[$a])* $f: $t),* }
    )*};
}

bodies! {
    WorkspaceBody { name: Option<String>, root_path: String }
    BuilderBody { workspace_id: Option<String> }
    BuddyCreateBody {
        workspace_id: String, slug: String, name: String, role: String, manager_id: Option<String>,
        provider: Option<String>, model: Option<String>, reasoning_effort: Option<String>, key: String,
    }
    BuddyPatchBody {
        name: Option<String>, role: Option<String>,
        #[serde(default, deserialize_with = "nullable")] manager_id: Option<Option<String>>,
        #[serde(default, deserialize_with = "nullable")] provider: Option<Option<String>>,
        #[serde(default, deserialize_with = "nullable")] model: Option<Option<String>>,
        #[serde(default, deserialize_with = "nullable")] reasoning_effort: Option<Option<String>>,
        model_exact: Option<bool>, max_active_runs: Option<i64>, status: Option<BuddyStatus>, key: String,
    }
    NewDirectBody { config: Option<ConversationConfig>, message: Option<String>, key: String }
    RefineBody { buddy_id: Option<String>, workspace_id: Option<String> }
    DocWriteBody {
        #[serde(default = "buddy_scope")] scope: String, scope_id: Option<String>,
        #[serde(default)] name: String,
        content: String, base_revision: i64, reason: String, key: String,
    }
    ScheduleBody {
        task_id: Option<String>, name: String, cron: String, timezone: String, prompt: String, enabled: bool,
        key: String,
    }
    TaskCreateBody { owner_id: String, parent_id: Option<String>, title: String, done_criteria: String, key: String }
    TaskUpdateBody { base_revision: i64, changes: TaskChangesBody, key: String }
    ChannelBody { name: String, purpose: String, key: String }
    ArchiveBody { archived: bool, key: String }
    RenameBody { name: String, key: String }
    PostBody {
        body: String, kind: Option<PostKind>, reply_to_id: Option<String>,
        // Fix-guard: the owner rejected channel broadcast replies (2026-09-29); old clients still send one.
        broadcast: Option<bool>, task_id: Option<String>, purpose: Option<String>,
        #[serde(default)] evidence: Vec<String>,
        #[serde(default)] mention_configs: Vec<MentionConfig>,
        // The owner writes as one of its Buddies (a standup, a handoff); its @mentions start as that Buddy's.
        as_buddy_id: Option<String>,
        // Answers one request: the post lands in that request's thread, so it takes only body, evidence, key.
        answers: Option<String>,
        key: String,
    }
    PostEditBody { body: String, base_revision: i64, key: String }
    ReactionBody { emoji: String, active: bool, key: String }
    RetryBody { config: ConversationConfig, key: String }
    ChannelMark { channel_id: String, post_id: String }
    ThreadMark { root_id: String, post_id: String }
    ThreadMarks { reads: Vec<ThreadMark> }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct TaskChangesBody {
    title: Option<String>,
    done_criteria: Option<String>,
    status: Option<TaskStatus>,
    next_action: Option<String>,
    blocked_reason: Option<String>,
    evidence: Option<Vec<String>>,
    paused: Option<bool>,
    position: Option<i64>,
    pin: Option<i64>,
    owner_id: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    parent_id: Option<Option<String>>,
}

impl TaskChangesBody {
    pub(crate) fn into_changes(self) -> ApiResult<TaskChanges> {
        if self.pin.is_some_and(|p| p < 0) {
            return Err(bad("pin must be >= 0"));
        }
        checked_evidence(self.evidence.as_deref().unwrap_or_default())?;
        let parent = match self.parent_id {
            None => None,
            Some(None) => Some(ParentRef::Top),
            Some(Some(id)) => Some(ParentRef::Task { id: filled("parentId", &id)? }),
        };
        Ok(TaskChanges {
            title: self.title,
            done_criteria: self.done_criteria,
            status: self.status,
            next_action: self.next_action,
            blocked_reason: self.blocked_reason,
            evidence: self.evidence,
            paused: self.paused,
            position: self.position,
            pin: self.pin,
            owner_id: self.owner_id,
            parent,
        })
    }
}

/// `OwnerPostMentionConfigSchema` (not strict).
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MentionConfig {
    buddy_id: String,
    config: ConversationConfig,
}

/// One read mark for both feeds: a channel's, a followed thread's, or a batch of threads.
#[derive(Deserialize)]
#[serde(untagged)]
enum ReadBody {
    Channel(ChannelMark),
    Thread(ThreadMark),
    Threads(ThreadMarks),
}

fn buddy_scope() -> String {
    "buddy".into()
}

/// GET handlers that are one read keyed by one path id.
macro_rules! reads {
    ($($name:ident: |$st:ident, $id:ident| $call:expr;)*) => {$(
        async fn $name(State(s): State<AppState>, Path($id): Id) -> ApiResult<Response> {
            ok(s.buddies_read(move |$st| $call).await?)
        }
    )*};
}

reads! {
    doc_revisions: |st, id| st.doc_revisions(&OWNER, &id);
    schedules_list: |st, buddy_id| st.list_schedules(ListScope::Buddy { buddy_id });
    // Fix-guard: the directory's polled Task list carries no free text (was 1.7 MB / 896 tasks).
    workspace_tasks: |st, id| known_workspace(st, &id).and_then(|()| st.list_task_summaries(&id));
    run_get: |st, id| st.get_run(&id);
    run_workers: |st, id| st.workers_started(&id);
}

// Keyset pages on `Post.ord`, never timestamps; `from` is a permalink's page (T22).
struct Page {
    from: Option<String>,
    before: Option<Cursor>,
    limit: i64,
}

fn page(q: &HashMap<String, String>) -> ApiResult<Page> {
    let from = q.get("from").cloned();
    if from.as_deref() == Some("") {
        return Err(bad("from must name a post"));
    }
    let before = q.get("before").cloned().map(|ord| Cursor { ord });
    if from.is_some() && before.is_some() {
        return Err(bad("a page is `before` a cursor or `from` a post, not both"));
    }
    Ok(Page { from, before, limit: limit(q, 50, 200)? })
}

fn feed(st: &Store, query: PostQuery, page: Page) -> CoreResult<PostPage> {
    match page.from {
        Some(from) => st.list_posts_from(&OWNER, query, &from, page.limit),
        None => st.list_posts(&OWNER, query, page.before, page.limit),
    }
}

// ---- workspaces ------------------------------------------------------------------------------

async fn unread(State(s): State<AppState>) -> ApiResult<Response> {
    ok(s.buddies_read(|st| st.owner_unread()).await?)
}

async fn overview(State(s): State<AppState>) -> ApiResult<Response> {
    let rows = s
        .buddies_read(|st| {
            let rows = st.list_workspaces()?.into_iter().map(|workspace| {
                Ok(WorkspaceRoster { buddies: st.list_buddies(&workspace.id)?, task_counts: st.task_counts(&workspace.id)?, workspace })
            });
            rows.collect::<CoreResult<Vec<_>>>()
        })
        .await?;
    ok(rows)
}

/// κ for "New workspace": the real path, so `~/x`, `/x/` and a symlink find the one workspace.
fn workspace_input(body: WorkspaceBody) -> ApiResult<(String, PathBuf)> {
    let typed = trimmed("rootPath", &body.root_path, usize::MAX)?;
    let name = body.name.map(|n| trimmed("name", &n, 120)).transpose()?;
    let expanded = match typed.strip_prefix('~') {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => {
            let home = std::env::var_os("HOME").ok_or_else(|| ApiError::Internal("HOME is not set".into()))?;
            PathBuf::from(home).join(rest.trim_start_matches('/'))
        }
        _ => PathBuf::from(&typed),
    };
    if !expanded.is_absolute() {
        return Err(bad(format!("not an absolute path: {typed}")));
    }
    if !expanded.is_dir() {
        return Err(bad(format!("not a directory: {typed}")));
    }
    let root = std::fs::canonicalize(&expanded)?;
    if root.parent().is_none() {
        return Err(bad("the filesystem root cannot be a workspace"));
    }
    let name = name.unwrap_or_else(|| root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
    Ok((name, root))
}

/// stdout of a git command; `None` when git or the history is absent (path identity then).
async fn git(root: &FsPath, args: &[&str]) -> ApiResult<Option<String>> {
    let run = tokio::process::Command::new("git").args(args).current_dir(root).kill_on_drop(true).output();
    let out = match tokio::time::timeout(Duration::from_secs(10), run).await {
        Err(_) => return Err(ApiError::Internal(format!("git {} timed out", args.join(" ")))),
        Ok(Err(e)) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Ok(Err(e)) => return Err(e.into()),
        Ok(Ok(out)) => out,
    };
    if out.status.success() {
        return Ok(Some(String::from_utf8_lossy(&out.stdout).into_owned()));
    }
    // Only absent history falls back; an operational failure must not turn a renamed checkout
    // into a second workspace.
    let stderr = String::from_utf8_lossy(&out.stderr);
    let absent = out.status.code() == Some(128)
        && ["not a git repository", "ambiguous argument 'HEAD'", "bad revision 'HEAD'"].iter().any(|m| stderr.contains(m));
    match absent {
        true => Ok(None),
        false => Err(ApiError::Internal(format!("git {}: {}", args.join(" "), stderr.trim()))),
    }
}

// Pattern: parse-dont-validate (docs/patterns.md#parse-dont-validate)
/// Git history plus repo-relative folder, as `workspace-registration.ts` writes it (the crate
/// compares the string, so it is the same compact JSON).
pub(crate) async fn repository_identity(root: &FsPath) -> ApiResult<Option<String>> {
    let (roots, prefix) = tokio::join!(git(root, &["rev-list", "--max-parents=0", "HEAD"]), git(root, &["rev-parse", "--show-prefix"]));
    let (Some(roots), Some(prefix)) = (roots?, prefix?) else { return Ok(None) };
    let mut roots: Vec<&str> = roots.trim().split('\n').collect();
    roots.sort_unstable();
    Ok(Some(serde_json::to_string(&json!([roots, prefix.trim()]))?))
}

async fn workspace_create(State(s): State<AppState>, body: Bytes) -> ApiResult<Response> {
    let (name, root) = workspace_input(parse(&body)?)?;
    let repository_identity = repository_identity(&root).await?;
    let input = WorkspaceInput { repository_identity, name, root_path: root.to_string_lossy().into_owned() };
    reply(StatusCode::CREATED, write(&s, move |st| st.create_workspace(&OWNER, input)).await?)
}

/// Fix-guard: the Builder opens in the named workspace's root, not the unleashd checkout.
async fn builder_open(State(s): State<AppState>, body: Bytes) -> ApiResult<Response> {
    let root = match parse::<BuilderBody>(&body)?.workspace_id {
        // Fix-guard: with no workspace the Builder used the process cwd, so it found no workspace
        // when the server ran outside a registered root. It opens on the install checkout, the
        // root upstream_status reads (Node: "stays on the install checkout"). Scoped here, not in
        // ServerConfig::default_cwd, which also seeds every new chat's cwd.
        None => s.config.checkout_root.as_ref().map(|root| root.to_string_lossy().into_owned()),
        Some(id) => {
            let found = s.buddies_read(|st| st.list_workspaces()).await?.into_iter().find(|w| w.id == id);
            Some(found.ok_or_else(|| ApiError::not_found(format!("workspace {id}")))?.root_path)
        }
    };
    let conversation_id = s.conversations.create_builder_conversation(root).await?;
    reply(StatusCode::CREATED, json!({ "conversationId": conversation_id }))
}

// ---- buddies, DMs, docs, schedules -----------------------------------------------------------

async fn buddy_create(State(s): State<AppState>, body: Bytes) -> ApiResult<Response> {
    let b: BuddyCreateBody = parse(&body)?;
    checked_slug(&b.slug)?;
    let input = BuddyCreate {
        workspace_id: filled("workspaceId", &b.workspace_id)?,
        slug: b.slug,
        name: filled("name", &b.name)?,
        role: filled("role", &b.role)?,
        manager: manager_ref(b.manager_id),
        provider: b.provider,
        model: b.model,
        reasoning_effort: b.reasoning_effort,
        key: key(&b.key)?,
    };
    // Fix-guard: a duplicate slug surfaced as HTTP 500 with a raw sqlite message; it is a typed 409.
    let made = write(&s, move |st| st.create_buddy(&OWNER, input)).await;
    reply(StatusCode::CREATED, made.map_err(slug_conflict)?)
}

/// The UNIQUE(workspace_id, slug) violation, said as the owner's mistake it is (the owner route
/// and the MCP `team_admin` create both map it).
pub(crate) fn slug_conflict(error: ApiError) -> ApiError {
    match &error {
        ApiError::Core(CoreError::Sqlite(e)) if e.to_string().contains("buddy.workspace_id, buddy.slug") => {
            ApiError::conflict("slug_taken", "slug already used in this workspace")
        }
        _ => error,
    }
}

async fn buddy_get(State(s): State<AppState>, Path(buddy_id): Id) -> ApiResult<Response> {
    let (buddy, tasks, schedules, runs) = s
        .buddies_read(move |st| {
            Ok((
                st.get_buddy(&buddy_id)?,
                st.list_owner_task_summaries(&buddy_id)?,
                st.list_schedules(ListScope::Buddy { buddy_id: buddy_id.clone() })?,
                st.list_runs(RunQuery::Buddy { buddy_id }, 30)?,
            ))
        })
        .await?;
    // Fix-guard: this page read 440 KB of full tasks + 40 KB of run outcomes it never shows
    // (132 KB gz, 1.7 s). Tasks are summaries; a run's outcome is GET /api/buddies/runs/:id.
    let runs: Vec<_> = runs.into_iter().map(|run| Run { outcome: None, ..run }).collect();
    ok(BuddyDetail { buddy, tasks, schedules, runs })
}

async fn update_buddy(s: &AppState, buddy_id: String, changes: BuddyChanges, key: String) -> ApiResult<Response> {
    let buddy = write(s, move |st| st.update_buddy(&OWNER, BuddyUpdate { buddy_id, changes, key })).await?;
    if buddy.status == BuddyStatus::Archived {
        s.events.emit_buddy(BuddyEvent::BuddyArchived { buddy_id: buddy.id.clone() });
    }
    ok(buddy)
}

async fn buddy_update(State(s): State<AppState>, Path(id): Id, body: Bytes) -> ApiResult<Response> {
    let b: BuddyPatchBody = parse(&body)?;
    let present = |field: &str, v: Option<String>| v.map(|v| filled(field, &v)).transpose();
    if b.max_active_runs.is_some_and(|n| n <= 0) {
        return Err(bad("maxActiveRuns must be positive"));
    }
    let changes = BuddyChanges {
        name: present("name", b.name)?,
        role: present("role", b.role)?,
        manager: b.manager_id.map(manager_ref),
        provider: setting(b.provider),
        model: setting(b.model),
        reasoning_effort: setting(b.reasoning_effort),
        model_exact: b.model_exact,
        max_active_runs: b.max_active_runs,
        status: b.status,
    };
    update_buddy(&s, id, changes, key(&b.key)?).await
}

async fn buddy_archive(State(s): State<AppState>, Path(id): Id) -> ApiResult<Response> {
    let changes = BuddyChanges { status: Some(BuddyStatus::Archived), ..Default::default() };
    let key = format!("archive:{id}");
    update_buddy(&s, id, changes, key).await
}

/// The owner's chat with the Buddy, plus the 1:1 DM channel itself: write to it with the channel
/// post route (there is no separate direct-post route).
async fn direct_open(State(s): State<AppState>, Path(buddy_id): Id) -> ApiResult<Response> {
    let members = vec![OWNER, Actor::Buddy { id: buddy_id.clone() }];
    let (chat, channel) =
        tokio::join!(channels::open_dm(&s, &buddy_id), s.buddies_write(move |st| st.open_channel(&OWNER, ChannelRef::Direct { members })));
    ok(json!({ "conversationId": chat?, "channelId": channel?.id }))
}

async fn direct_chain(State(s): State<AppState>, Path(buddy_id): Id) -> ApiResult<Response> {
    let generations = channels::dm_chain(&s, &buddy_id).await?;
    ok(DirectChain { buddy_id, generations })
}

/// `key` is accepted, not used: each call opens a chat (buddyWrite stamps every body with one).
async fn direct_new(State(s): State<AppState>, Path(buddy_id): Id, body: Bytes) -> ApiResult<Response> {
    let b: NewDirectBody = parse(&body)?;
    key(&b.key)?;
    let message = b.message.map(|m| trimmed("message", &m, 100_000)).transpose()?;
    ok(json!({ "conversationId": channels::new_dm(&s, &buddy_id, b.config, message).await? }))
}

async fn wake(State(s): State<AppState>, Path(buddy_id): Id) -> ApiResult<Response> {
    reply(StatusCode::ACCEPTED, json!({ "conversationId": channels::wake_buddy(&s, &buddy_id).await? }))
}

fn doc_kind(kind: &str) -> ApiResult<DocKind> {
    DocKind::parse(kind).map_err(|_| bad(format!("unknown doc kind {kind:?}")))
}

fn doc_scope(scope: &str, scope_id: Option<String>) -> ApiResult<DocScope> {
    match scope {
        "buddy" => Ok(DocScope::Buddy),
        "workspace" => {
            let workspace_id = scope_id.filter(|id| !id.is_empty()).ok_or_else(|| bad("scope workspace needs a scopeId"))?;
            Ok(DocScope::Workspace { workspace_id })
        }
        other => Err(bad(format!("unknown doc scope {other}"))),
    }
}

async fn docs_get(State(s): State<AppState>, Path((buddy_id, kind)): Ids, Query(q): Q) -> ApiResult<Response> {
    let kind = doc_kind(&kind)?;
    if q.get("all").map(String::as_str) == Some("1") {
        return ok(s.buddies_read(move |st| st.list_docs(&OWNER, &buddy_id, kind)).await?);
    }
    let scope = doc_scope(q.get("scope").map_or("buddy", String::as_str), q.get("scopeId").cloned())?;
    let doc = DocRef { buddy_id, scope, kind, name: q.get("name").cloned().unwrap_or_default() };
    ok(s.buddies_read(move |st| st.read_doc(&OWNER, doc)).await?)
}

async fn doc_write(State(s): State<AppState>, Path((buddy_id, kind)): Ids, body: Bytes) -> ApiResult<Response> {
    let b: DocWriteBody = parse(&body)?;
    if utf16_len(&b.content) > 40_000 {
        return Err(bad("content must be at most 40000 characters"));
    }
    if b.base_revision < 0 {
        return Err(bad("baseRevision must be >= 0"));
    }
    let doc = DocRef { buddy_id, scope: doc_scope(&b.scope, b.scope_id)?, kind: doc_kind(&kind)?, name: b.name };
    let (reason, key) = (filled("reason", &b.reason)?, key(&b.key)?);
    let input = DocWrite { doc, content: b.content, base_revision: b.base_revision, reason, key };
    let doc = write(&s, move |st| st.write_doc(&OWNER, input)).await?;
    // The owner's replace of a memory doc is a write like any other: a long_term it leaves over
    // 80% of its cap wakes a refine (`buddies_memory::written`).
    crate::buddies_memory::written(&s, &doc);
    ok(doc)
}

/// `POST /api/buddies/memory/refine`: `{buddyId}` or `{workspaceId}` (its active Buddies).
enum RefineTarget {
    Buddy(String),
    Workspace(String),
}

/// The owner's refine: the memory reviewer refines each Buddy's long-term memory from its pending
/// evicted entries (`buddies_memory::refine`); working memory is a FIFO and is left alone.
/// Earlier text stays in the doc's revision history. Refused where Buddies do not execute (a copied store must launch nothing).
async fn memory_refine(State(s): State<AppState>, body: Bytes) -> ApiResult<Response> {
    if !s.config.execution_enabled {
        let why = s.config.execution_disabled_reason.clone().unwrap_or_else(|| "Buddy execution is disabled".into());
        return Err(ApiError::conflict("execution_disabled", format!("memory refine runs a reviewer: {why}")));
    }
    let target = match parse::<RefineBody>(&body) {
        Ok(RefineBody { buddy_id: Some(id), workspace_id: None }) if !id.is_empty() => RefineTarget::Buddy(id),
        Ok(RefineBody { buddy_id: None, workspace_id: Some(id) }) if !id.is_empty() => RefineTarget::Workspace(id),
        _ => return Err(bad("refine takes exactly one of {buddyId} or {workspaceId}")),
    };
    let buddies = s
        .buddies_read(move |st| match target {
            RefineTarget::Buddy(buddy_id) => {
                let buddy = st.get_buddy(&buddy_id)?;
                match buddy.status {
                    BuddyStatus::Active => Ok(vec![(buddy.id, buddy.workspace_id)]),
                    BuddyStatus::Archived => Err(CoreError::Invalid(format!("Buddy {buddy_id} is archived"))),
                }
            }
            RefineTarget::Workspace(workspace_id) => {
                if !st.list_workspaces()?.iter().any(|w| w.id == workspace_id) {
                    return Err(CoreError::not_found("workspace", &workspace_id));
                }
                let buddies = st.list_buddies(&workspace_id)?;
                Ok(buddies.into_iter().filter(|b| b.status == BuddyStatus::Active).map(|b| (b.id, b.workspace_id)).collect())
            }
        })
        .await?;
    reply(StatusCode::ACCEPTED, json!({ "refines": crate::buddies_memory::refine(&s, buddies) }))
}

/// `GET /api/buddies/{buddyId}/memory-reviews?limit=`: the Buddy's review receipts, newest first,
/// and why a refine would be refused here (`refineRefused`, null where it can run).
async fn memory_reviews(State(s): State<AppState>, Path(buddy_id): Id, Query(q): Q) -> ApiResult<Response> {
    let limit = q.get("limit").and_then(|l| l.parse::<i64>().ok()).unwrap_or(20).clamp(1, 100);
    let events = s
        .buddies_read(move |st| {
            st.get_buddy(&buddy_id)?;
            st.list_buddy_events(&buddy_id, crate::buddies_memory::RECEIPT_OP, limit)
        })
        .await?;
    let reviews: Vec<Value> = events.iter().filter_map(|e| crate::buddies_memory::receipt_view(&e.at, &e.payload)).collect();
    // Where Buddies do not execute, the page says why it offers no refine (`memory_refine` refuses).
    let refine_refused = (!s.config.execution_enabled)
        .then(|| s.config.execution_disabled_reason.clone().unwrap_or_else(|| "Buddy execution is disabled".into()));
    ok(json!({ "reviews": reviews, "refineRefused": refine_refused }))
}

async fn put_schedule(s: &AppState, buddy_id: String, id: Option<String>, body: &Bytes) -> ApiResult<Schedule> {
    let b: ScheduleBody = parse(body)?;
    let input = ScheduleInput {
        id,
        buddy_id,
        task_id: b.task_id.map(|t| filled("taskId", &t)).transpose()?,
        name: sized("name", &b.name, 120)?,
        cron: filled("cron", &b.cron)?,
        timezone: filled("timezone", &b.timezone)?,
        prompt: sized("prompt", &b.prompt, 16_000)?,
        enabled: b.enabled,
        key: key(&b.key)?,
    };
    write(s, move |st| st.put_schedule(&OWNER, input)).await
}

async fn schedule_create(State(s): State<AppState>, Path(buddy_id): Id, body: Bytes) -> ApiResult<Response> {
    reply(StatusCode::CREATED, put_schedule(&s, buddy_id, None, &body).await?)
}

async fn schedule_update(State(s): State<AppState>, Path((buddy_id, id)): Ids, body: Bytes) -> ApiResult<Response> {
    ok(put_schedule(&s, buddy_id, Some(id), &body).await?)
}

async fn schedule_run(State(s): State<AppState>, Path((_buddy, id)): Ids) -> ApiResult<Response> {
    reply(StatusCode::ACCEPTED, write(&s, move |st| st.fire_schedule(&OWNER, &id)).await?)
}

// ---- tasks and runs --------------------------------------------------------------------------

async fn tasks_list(State(s): State<AppState>, Query(q): Q) -> ApiResult<Response> {
    let query = match (param(&q, "buddyId"), param(&q, "parentId"), param(&q, "workspaceId")) {
        (Some(buddy_id), _, _) => TaskQuery::Owner { buddy_id },
        (None, Some(parent_id), _) => TaskQuery::Children { parent_id },
        (None, None, Some(workspace_id)) => TaskQuery::Workspace { workspace_id },
        (None, None, None) => return Err(bad("tasks need buddyId, parentId or workspaceId")),
    };
    ok(s.buddies_read(move |st| st.list_tasks(query)).await?)
}

/// One transaction-backed read (`task_detail` opens the task channel on first use, so it writes).
async fn task_get(State(s): State<AppState>, Path(task_id): Id) -> ApiResult<Response> {
    let (detail, runs) = s
        .buddies_write(move |st| {
            let detail = st.task_detail(&OWNER, &task_id, 100)?;
            Ok((detail, st.list_runs(RunQuery::Task { task_id }, 20)?))
        })
        .await?;
    ok(TaskDetailResponse { detail, runs })
}

async fn task_posts(State(s): State<AppState>, Path(task_id): Id, Query(q): Q) -> ApiResult<Response> {
    let Page { before, limit, .. } = page(&q)?;
    ok(s.buddies_read(move |st| st.task_posts(&OWNER, &task_id, before, limit)).await?)
}

async fn task_create(State(s): State<AppState>, body: Bytes) -> ApiResult<Response> {
    let b: TaskCreateBody = parse(&body)?;
    let task = TaskWrite::Create {
        owner_id: filled("ownerId", &b.owner_id)?,
        parent_id: b.parent_id.map(|p| filled("parentId", &p)).transpose()?,
        title: filled("title", &b.title)?,
        done_criteria: filled("doneCriteria", &b.done_criteria)?,
        key: key(&b.key)?,
    };
    reply(StatusCode::CREATED, write(&s, move |st| st.upsert_task(&OWNER, task)).await?)
}

const EVIDENCE_MAX_ENTRIES: usize = 32;
pub(crate) const EVIDENCE_MAX_CHARS: usize = 500;

/// The task evidence cap holds on every write path (2026-10-06, `tool-views.ts checkedEvidence`).
pub(crate) fn checked_evidence(evidence: &[String]) -> ApiResult<()> {
    if evidence.len() > EVIDENCE_MAX_ENTRIES {
        return Err(bad(format!(
            "task evidence takes at most {EVIDENCE_MAX_ENTRIES} entries, got {}. Keep the newest pointers; long content goes in a file",
            evidence.len()
        )));
    }
    match evidence.iter().map(|e| utf16_len(e)).enumerate().find(|(_, n)| *n > EVIDENCE_MAX_CHARS) {
        Some((i, n)) => Err(bad(format!(
            "task evidence entry {i} is {n} chars (max {EVIDENCE_MAX_CHARS}). Put the content in a file and cite its path"
        ))),
        None => Ok(()),
    }
}

async fn task_update(State(s): State<AppState>, Path(task_id): Id, body: Bytes) -> ApiResult<Response> {
    let TaskUpdateBody { base_revision, changes, key: k } = parse(&body)?;
    if base_revision <= 0 {
        return Err(bad("baseRevision must be positive"));
    }
    let task = TaskWrite::Update { task_id, base_revision, changes: changes.into_changes()?, key: key(&k)? };
    ok(write(&s, move |st| st.upsert_task(&OWNER, task)).await?)
}

type RunQueryOf = fn(String) -> RunQuery;
const RUN_QUERIES: [(&str, RunQueryOf); 4] = [
    ("buddyId", |buddy_id| RunQuery::Buddy { buddy_id }),
    ("taskId", |task_id| RunQuery::Task { task_id }),
    ("conversationId", |conversation_id| RunQuery::Conversation { conversation_id }),
    ("liveInWorkspace", |workspace_id| RunQuery::Live { workspace_id }),
];

async fn runs_list(State(s): State<AppState>, Query(q): Q) -> ApiResult<Response> {
    let query = RUN_QUERIES.iter().find_map(|(name, of)| param(&q, name).map(of));
    let query = query.ok_or_else(|| bad("runs need buddyId, taskId, conversationId or liveInWorkspace"))?;
    ok(s.buddies_read(move |st| st.list_runs(query, 100)).await?)
}

/// Marks the run cancel-requested; the woken runner stops its live turn (it owns the process).
async fn run_cancel(State(s): State<AppState>, Path(id): Id) -> ApiResult<Response> {
    ok(write(&s, move |st| st.cancel_run(&OWNER, &id)).await?)
}

// ---- channels --------------------------------------------------------------------------------

/// `requests` show only as excerpts, so their bodies are previews; `waitingOn` stays whole.
async fn inbox(State(s): State<AppState>, Path(id): Id) -> ApiResult<Response> {
    let mut inbox = s.buddies_read(move |st| known_workspace(st, &id).and_then(|()| st.inbox(&OWNER, &id))).await?;
    inbox.requests = inbox.requests.into_iter().map(post_preview).collect();
    ok(inbox)
}

/// The plain words of a search text: no `@author`, `-exclusion`, `OR` or quotes.
fn search_words(text: &str) -> Vec<String> {
    text.split_whitespace()
        .filter(|w| *w != "OR" && !w.starts_with('@') && !w.starts_with('-'))
        .map(|w| w.replace('"', "").to_lowercase())
        .filter(|w| !w.is_empty())
        .collect()
}

/// Public channels whose name matches EVERY word (`market` → `marketing-website`): a channel row
/// above the posts, since channel names are not in the post index.
fn channels_named(channels: Vec<Channel>, text: &str) -> Vec<Channel> {
    let words = search_words(text);
    if words.is_empty() {
        return Vec::new();
    }
    let named = |c: &Channel| match &c.kind {
        ChannelKind::Public { name, .. } => {
            let lower = name.to_lowercase();
            let parts: Vec<&str> = lower.split(|ch: char| !ch.is_ascii_lowercase() && !ch.is_ascii_digit()).collect();
            words.iter().all(|w| parts.iter().any(|p| p.starts_with(w.as_str())))
        }
        ChannelKind::Direct { .. } | ChannelKind::Task { .. } => false,
    };
    channels.into_iter().filter(named).collect()
}

/// Fix-guard: the workspace reads answered 200 with empty data for an unknown id, so a stale URL
/// rendered a ghost workspace shell. Guard: unknown_ids_are_404.
fn known_workspace(st: &Store, workspace_id: &str) -> CoreResult<()> {
    if st.list_workspaces()?.iter().any(|w| w.id == workspace_id) {
        return Ok(());
    }
    Err(CoreError::not_found("workspace", workspace_id))
}

fn listed(st: &Store, workspace_id: &str) -> CoreResult<Vec<Channel>> {
    known_workspace(st, workspace_id)?;
    Ok(st.inbox(&OWNER, workspace_id)?.channels.into_iter().map(|row| row.channel).collect())
}

async fn search(State(s): State<AppState>, Path(id): Id, Query(q): Q) -> ApiResult<Response> {
    let text = trimmed("q", q.get("q").map_or("", String::as_str), usize::MAX)?;
    let words = text.clone();
    let (posts, channels) =
        s.buddies_read(move |st| Ok((st.search_posts(&OWNER, &id, &SearchQuery::text(&text), None, 50)?.posts, listed(st, &id)?))).await?;
    ok(SearchResults { channels: channels_named(channels, &words), posts })
}

async fn channels_list(State(s): State<AppState>, Path(id): Id, Query(q): Q) -> ApiResult<Response> {
    let archived = q.get("archived").map(String::as_str) == Some("1");
    ok(s.buddies_read(
        move |st| if archived { known_workspace(st, &id).and_then(|()| st.archived_channels(&OWNER, &id)) } else { listed(st, &id) },
    )
    .await?)
}

async fn channel_create(State(s): State<AppState>, Path(workspace_id): Id, body: Bytes) -> ApiResult<Response> {
    let b: ChannelBody = parse(&body)?;
    let (name, purpose, key) = (trimmed("name", &b.name, 80)?, trimmed("purpose", &b.purpose, 500)?, key(&b.key)?);
    let input = ChannelInput { workspace_id, name, purpose, key };
    reply(StatusCode::CREATED, write(&s, move |st| st.create_channel(&OWNER, input)).await?)
}

/// Archive and rename change what every view lists: all of the channel's threads are stale.
async fn channel_admin<F>(s: &AppState, channel_id: String, change: F) -> ApiResult<Response>
where
    F: FnOnce(&mut Store, &str) -> CoreResult<Channel> + Send + 'static,
{
    let id = channel_id.clone();
    let channel = write(s, move |st| change(st, &id)).await?;
    s.events.emit_buddy(BuddyEvent::ChannelChanged { channel_id, threads: ChannelThreads::all() });
    ok(channel)
}

async fn channel_archive(State(s): State<AppState>, Path(id): Id, body: Bytes) -> ApiResult<Response> {
    let b: ArchiveBody = parse(&body)?;
    let (archived, k) = (b.archived, key(&b.key)?);
    channel_admin(&s, id, move |st, id| st.set_channel_archived(&OWNER, id, archived, &k)).await
}

async fn channel_rename(State(s): State<AppState>, Path(id): Id, body: Bytes) -> ApiResult<Response> {
    let b: RenameBody = parse(&body)?;
    let (name, k) = (trimmed("name", &b.name, 80)?, key(&b.key)?);
    channel_admin(&s, id, move |st, id| st.rename_channel(&OWNER, id, &name, &k)).await
}

async fn channel_get(State(s): State<AppState>, Path(id): Id) -> ApiResult<Response> {
    ok(s.buddies_write(move |st| st.open_channel(&OWNER, ChannelRef::Id { id })).await?)
}

async fn channel_posts(State(s): State<AppState>, Path(channel_id): Id, Query(q): Q) -> ApiResult<Response> {
    let args = page(&q)?;
    let (page, threads) = s
        .buddies_read(move |st| {
            // Fix-guard: an unknown channel answered 200 with an empty page, so a stale link
            // rendered an empty channel; siblings 404. Guard: unknown_ids_are_404 (tests below).
            st.read_channel(&OWNER, &channel_id)?;
            let page = feed(st, PostQuery::Channel { channel_id: channel_id.clone() }, args)?;
            let roots: Vec<String> = page.posts.iter().map(|p| p.id.clone()).collect();
            let threads = st.thread_stats(&OWNER, &channel_id, &roots)?;
            Ok((page, threads))
        })
        .await?;
    ok(ChannelPage { page, threads })
}

// Fix-guard: no seats (request storm 2026-10-23). Guard: "thread route carries no seats".
async fn thread(State(s): State<AppState>, Path(post_id): Id, Query(q): Q) -> ApiResult<Response> {
    let args = page(&q)?;
    let (root, page) = s
        .buddies_read(move |st| {
            let root = st.get_post(&OWNER, &post_id)?;
            let page = feed(st, PostQuery::Thread { root_id: root.id.clone() }, args)?;
            Ok((root, page))
        })
        .await?;
    ok(ThreadPage { root, page })
}

/// `?roots=a,b`: the composers' model chips for up to 50 threads in one request.
async fn thread_seats(State(s): State<AppState>, Query(q): Q) -> ApiResult<Response> {
    let roots: Vec<String> = q.get("roots").map_or("", String::as_str).split(',').filter(|id| !id.is_empty()).map(String::from).collect();
    if !(1..=50).contains(&roots.len()) {
        return Err(bad("roots takes 1-50 thread root ids"));
    }
    ok(channels::thread_seats(&s, roots).await?)
}

async fn threads(State(s): State<AppState>, Path(id): Id, Query(q): Q) -> ApiResult<Response> {
    let limit = limit(&q, 30, 200)?;
    let followed = s.buddies_read(move |st| known_workspace(st, &id).and_then(|()| st.followed_threads(&OWNER, &id, limit))).await?;
    ok(followed_threads_json(&followed)?)
}

async fn threads_all(State(s): State<AppState>, Query(q): Q) -> ApiResult<Response> {
    let limit = limit(&q, 30, 200)?;
    let followed = s.buddies_read(move |st| st.followed_threads_all(&OWNER, limit)).await?;
    ok(followed_threads_json(&followed)?)
}

/// "X is replying…": a running delivery replies, a queued one says why it waits.
async fn responding(State(s): State<AppState>, Path(channel_id): Id) -> ApiResult<Response> {
    let id = channel_id.clone();
    let rows: Vec<Responding> = s.buddies_read(move |st| st.responding(&id)).await?;
    let pairs = rows.into_iter().map(|r| (channel_id.clone(), r)).collect();
    ok(build_channel_responses(&s, pairs).await)
}

async fn responding_all(State(s): State<AppState>) -> ApiResult<Response> {
    let pairs = s.buddies_read(move |st| st.responding_all()).await?;
    ok(build_channel_responses(&s, pairs).await)
}

async fn build_channel_responses(s: &AppState, pairs: Vec<(String, Responding)>) -> Vec<ChannelResponse> {
    let all_rows: Vec<Responding> = pairs.iter().map(|(_, r)| r.clone()).collect();
    let mut out = Vec::with_capacity(pairs.len());
    for (channel_id, r) in pairs {
        let reach =
            if !r.running && matches!(r.waiting, Some(RunWaiting::ConversationBusy)) { Some(reach_of(s, &r, &all_rows).await) } else { None };
        out.push(ChannelResponse {
            channel_id,
            thread_root_id: r.thread_root_id.clone(),
            buddy_id: r.buddy_id.clone(),
            started_at: r.started_at.clone(),
            state: if r.running { ResponseState::Replying } else { ResponseState::Queued },
            waiting: r.waiting.clone(),
            reach,
            // Fix-guard (task_01a2bcd8): a turn blocked on a macOS privacy prompt sat silent 2 h
            // while this row said only "replying". Guard: tests/silence.rs `a_silent_thread_reply_says_what_it_waits_on`.
            silence: r.running.then(|| silence_of(&r)).flatten(),
        });
    }
    out
}

fn silence_of(r: &Responding) -> Option<ResponseSilence> {
    let id = r.conversation_id.as_ref()?;
    let standing = crate::silence::standing_of(id)?;
    Some(ResponseSilence {
        minutes: (standing.silent.as_secs() / 60) as u32,
        waiting_on: standing.waiting_on,
        conversation_id: id.clone(),
    })
}

/// What reaches the live turn a post queued behind (`conversation_busy`) waits on (LiveReach).
/// The Rust host has one live-delivery path, the Buddy tool boundary (buddies_mcp
/// `live_delivery`): there are no Stop/PostToolUse hooks, so the Node `next_step` and
/// `spawned_before_live_delivery` reaches and the `background` state were deleted from the wire. Fix-guard: reach was never sent, so a
/// queued post lost its explanation (task_01a11af2).
/// As Node `reachOf` did, the queued delivery's own seat is asked first, then any running seat of
/// the same Buddy and thread (a second seat of one thread).
async fn reach_of(s: &AppState, queued: &Responding, rows: &[Responding]) -> LiveReach {
    if queued.picked {
        return LiveReach::ModelPick;
    }
    // Collected before any await: a borrowing iterator chain held across it is not Send (axum).
    let mut seats: Vec<String> = queued.conversation_id.iter().cloned().collect();
    for r in rows {
        if r.running && r.buddy_id == queued.buddy_id && r.thread_root_id == queued.thread_root_id {
            seats.extend(r.conversation_id.iter().cloned());
        }
    }
    for id in &seats {
        if s.grants.is_live(id) {
            if let Some(harness) = s.conversations.harness_of(id).await {
                return LiveReach::BuddyToolOnly { harness };
            }
        }
    }
    LiveReach::TurnNotLive
}

// ---- posts -----------------------------------------------------------------------------------

pub(crate) async fn post_create(State(s): State<AppState>, Path(channel_id): Id, body: Bytes) -> ApiResult<Response> {
    let p: PostBody = parse(&body)?;
    let text = trimmed("body", &p.body, POST_BODY_MAX_CHARS)?;
    let k = key(&p.key)?;
    if p.broadcast == Some(true) {
        return Err(bad("broadcast replies are not supported; replies stay in their thread"));
    }
    if p.evidence.len() > 32 || p.evidence.iter().any(|e| utf16_len(e) == 0 || utf16_len(e) > 4000) {
        return Err(bad("evidence takes at most 32 entries of 1-4000 characters"));
    }
    if p.mention_configs.len() > 32 {
        return Err(bad("mentionConfigs takes at most 32 entries"));
    }
    let purpose = p.purpose.map(|v| trimmed("purpose", &v, 200)).transpose()?;
    let kind = p.kind.unwrap_or(PostKind::Inform);
    if let Some(request_id) = p.answers {
        let dropped: Vec<&str> = [
            ("replyToId", p.reply_to_id.is_some()),
            ("taskId", p.task_id.is_some()),
            ("purpose", purpose.is_some()),
            ("asBuddyId", p.as_buddy_id.is_some()),
            ("kind request", kind == PostKind::Request),
            ("mentionConfigs", !p.mention_configs.is_empty()),
        ]
        .into_iter()
        .filter_map(|(name, set)| set.then_some(name))
        .collect();
        if !dropped.is_empty() {
            return Err(bad(format!("answers takes only body, evidence and key; drop {}", dropped.join(", "))));
        }
        return owner_answer(&s, channel_id, request_id, text, p.evidence, k).await;
    }

    // Pattern: one-write-path (docs/patterns.md#one-write-path) — every owner-side post.
    let author = p.as_buddy_id.map_or(Actor::Owner, |id| Actor::Buddy { id });
    let target = s.buddies_write(move |st| st.open_channel(&OWNER, ChannelRef::Id { id: channel_id })).await?;
    let text = canonical_media(&s, &target.id, text).await?;
    let picks: Vec<(String, RunConfig)> = p.mention_configs.into_iter().map(|m| (m.buddy_id, channels::run_config_of(&m.config))).collect();
    let (reply_to_id, task_id, evidence) = (p.reply_to_id, p.task_id, p.evidence);
    let (written, channel) = s
        .buddies_write(move |st| {
            let (body, mentioned) = resolve_post_mentions(st, &target.workspace_id, &text)?;
            let mut seen = HashSet::new();
            for (buddy_id, _) in &picks {
                if !mentioned.contains(buddy_id) || !seen.insert(buddy_id.as_str()) {
                    let message = format!("mentionConfigs must name each mentioned Buddy at most once ({buddy_id})");
                    return Err(CoreError::Invalid(message));
                }
            }
            let mentions = compute_wakes(&target, &author, kind, &body, &mentioned)
                .into_iter()
                .map(|buddy_id| {
                    let config = picks.iter().find(|(id, _)| *id == buddy_id).map(|(_, c)| c.clone());
                    Mention { buddy_id, config }
                })
                .collect();
            let input = PostInput {
                kind,
                body,
                purpose,
                evidence,
                reply_to_id,
                task_id,
                from_conversation_id: None,
                mentions,
                run_config: None,
                broadcast: false,
                key: k,
            };
            let written = st.write_post(&author, ChannelRef::Id { id: target.id.clone() }, input)?;
            Ok((written, target))
        })
        .await?;
    // A replayed key wrote nothing, so it wakes nobody and refreshes nothing.
    if written.created {
        s.notify_buddies_changed();
        s.events.emit_buddy(BuddyEvent::Posted { post: written.post.clone(), channel });
    }
    reply(StatusCode::CREATED, json!({ "post": written.post }))
}

/// `answers` lands in the request's own thread; a stale or forged channel id fails loudly.
async fn owner_answer(
    s: &AppState,
    channel_id: String,
    request_id: String,
    body: String,
    evidence: Vec<String>,
    key: String,
) -> ApiResult<Response> {
    let (answer, channel) = write(s, move |st| {
        let request = st.get_post(&OWNER, &request_id)?;
        if request.channel_id != channel_id {
            return Err(CoreError::Invalid(format!("request {} is not in channel {channel_id}", request.id)));
        }
        let channel = st.open_channel(&OWNER, ChannelRef::Id { id: channel_id })?;
        let (body, _) = resolve_post_mentions(st, &channel.workspace_id, &body)?;
        let input = AnswerInput { request_id: request.id, body, evidence, from_conversation_id: None, key };
        let answer = st.answer(&OWNER, input)?;
        let home = st.open_channel(&OWNER, ChannelRef::Id { id: answer.channel_id.clone() })?;
        Ok((answer, home))
    })
    .await?;
    s.events.emit_buddy(BuddyEvent::Posted { post: answer.clone(), channel });
    reply(StatusCode::CREATED, json!({ "post": answer }))
}

/// An edit emits no `posted`, so it starts no Buddy replies.
async fn post_edit(State(s): State<AppState>, Path(post_id): Id, body: Bytes) -> ApiResult<Response> {
    let b: PostEditBody = parse(&body)?;
    let (text, k) = (trimmed("body", &b.body, POST_BODY_MAX_CHARS)?, key(&b.key)?);
    if b.base_revision <= 0 {
        return Err(bad("baseRevision must be positive"));
    }
    let (id, channel) = s
        .buddies_write(move |st| {
            let original = st.get_post(&OWNER, &post_id)?;
            Ok((original.id, st.open_channel(&OWNER, ChannelRef::Id { id: original.channel_id })?))
        })
        .await?;
    let text = canonical_media(&s, &channel.id, text).await?;
    let base = b.base_revision;
    let post = write(&s, move |st| {
        let (body, _) = resolve_post_mentions(st, &channel.workspace_id, &text)?;
        st.edit_post(&OWNER, &id, &body, base, &k)
    })
    .await?;
    ok(post)
}

static EMOJI: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?:\p{Extended_Pictographic}|\p{Regional_Indicator}|[0-9#*]\x{FE0F}?\x{20E3})").unwrap());

async fn post_react(State(s): State<AppState>, Path(id): Id, body: Bytes) -> ApiResult<Response> {
    let b: ReactionBody = parse(&body)?;
    let emoji = sized("emoji", &b.emoji, 64)?;
    if !EMOJI.is_match(&emoji) {
        return Err(bad("emoji must contain an emoji"));
    }
    let (active, k) = (b.active, key(&b.key)?);
    ok(write(&s, move |st| st.react_post(&OWNER, &id, &emoji, active, &k)).await?)
}

/// A failed reply's retry on another harness (493c1c7); the new attempt is a later reply.
async fn reply_retry(State(s): State<AppState>, Path(post_id): Id, body: Bytes) -> ApiResult<Response> {
    let b: RetryBody = parse(&body)?;
    key(&b.key)?;
    reply(StatusCode::ACCEPTED, channels::retry_reply(&s, post_id, &b.config).await?)
}

/// Read through `postId`, the newest post rendered: a later post stays unread.
// Fix-guard: a read pushes `channel_changed` with NO threads (not `all`): an `all` made every open
// client refetch every thread on each mark, a request storm. Reads also emit no `changed`.
async fn read_mark(State(s): State<AppState>, body: Bytes) -> ApiResult<Response> {
    let marks = match parse::<ReadBody>(&body)? {
        ReadBody::Channel(ChannelMark { channel_id, post_id }) => {
            let (channel, post) = (filled("channelId", &channel_id)?, filled("postId", &post_id)?);
            let id = channel.clone();
            s.buddies_write(move |st| st.mark_read(&OWNER, &id, &post)).await?;
            s.events.emit_buddy(BuddyEvent::ChannelChanged { channel_id: channel, threads: ChannelThreads::none() });
            return ok(json!({ "ok": true }));
        }
        ReadBody::Thread(mark) => vec![mark],
        ReadBody::Threads(ThreadMarks { reads }) if (1..=200).contains(&reads.len()) => reads,
        ReadBody::Threads(_) => return Err(bad("reads takes 1-200 thread marks")),
    };
    if marks.iter().any(|m| m.root_id.is_empty() || m.post_id.is_empty()) {
        return Err(bad("a thread mark needs rootId and postId"));
    }
    let channels = s
        .buddies_write(move |st| {
            let mut channels: Vec<String> = Vec::new();
            for mark in &marks {
                let root = st.get_post(&OWNER, &mark.root_id)?;
                if st.mark_thread_read(&OWNER, &root.id, &mark.post_id)? && !channels.contains(&root.channel_id) {
                    channels.push(root.channel_id);
                }
            }
            Ok(channels)
        })
        .await?;
    for channel_id in channels {
        s.events.emit_buddy(BuddyEvent::ChannelChanged { channel_id, threads: ChannelThreads::none() });
    }
    ok(json!({ "ok": true }))
}

// ---- media -----------------------------------------------------------------------------------

const MEDIA_MAX_FILES: usize = 10;

/// Streams one multipart file field to disk, pushing its path to `saved` before writing so the
/// caller can delete partial files on error.
pub(crate) async fn save_multipart_file(
    field: &mut axum::extract::multipart::Field<'_>,
    dir: &FsPath,
    max_bytes: Option<u64>,
    saved: &mut Vec<PathBuf>,
) -> ApiResult<MediaFile> {
    let original = field.file_name().unwrap_or("file").to_string();
    let mime = field.content_type().unwrap_or("application/octet-stream").to_string();
    let stamp = chrono::Utc::now().timestamp_millis();
    let path = dir.join(format!("{stamp}_{}", sanitize_file_name(&original)));
    saved.push(path.clone());
    let mut out = tokio::fs::File::create(&path).await?;
    let mut size: u64 = 0;
    while let Some(chunk) = field.chunk().await.map_err(|e| bad(e.body_text()))? {
        size += chunk.len() as u64;
        if let Some(limit) = max_bytes.filter(|&limit| size > limit) {
            let mb = limit / (1024 * 1024);
            return Err(bad(format!("{original} is larger than {mb} MB")));
        }
        out.write_all(&chunk).await?;
    }
    out.flush().await?;
    let absolute = path.to_string_lossy().into_owned();
    Ok(MediaFile { original_name: original, absolute_path: absolute, mime_type: mime, size })
}

/// Streams each `files` part to disk under the cap. Every path written is pushed to `saved`
/// first, so the caller can remove a failed upload's files.
async fn receive_files(multipart: &mut Multipart, directory: &FsPath, saved: &mut Vec<PathBuf>) -> ApiResult<Vec<MediaFile>> {
    let mut files = Vec::new();
    while let Some(mut field) = multipart.next_field().await.map_err(|e| bad(e.body_text()))? {
        if field.name() != Some("files") {
            continue;
        }
        if files.len() == MEDIA_MAX_FILES {
            return Err(bad(format!("at most {MEDIA_MAX_FILES} files per upload")));
        }
        files.push(save_multipart_file(&mut field, directory, Some(CHANNEL_MEDIA_MAX_BYTES), saved).await?);
    }
    Ok(files)
}

/// Upload up to 10 files (50 MB each) into the channel's media directory; the composer then links
/// them as `[name](/absolute/path)`, the one canonical form (`BuddyMediaResult`).
async fn media_upload(State(s): State<AppState>, Path(channel_id): Id, mut multipart: Multipart) -> ApiResult<Response> {
    let directory = s.config.channel_media_dir(checked_channel_id(&channel_id)?);
    tokio::fs::create_dir_all(&directory).await?;
    let mut saved = Vec::new();
    let received = receive_files(&mut multipart, &directory, &mut saved).await;
    if received.is_err() {
        for path in &saved {
            let _ = tokio::fs::remove_file(path).await;
        }
    }
    let files = received?;
    if files.is_empty() {
        return Err(bad("No files provided (up to 50 MB each)"));
    }
    reply(StatusCode::CREATED, BuddyMediaResult { files })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reaction_emoji_pattern_accepts_emoji_and_keycaps_only() {
        for ok in ["👍", "🇺🇸", "1\u{FE0F}\u{20E3}", "❤️"] {
            assert!(EMOJI.is_match(ok), "{ok}");
        }
        for no in ["a", "+1", ":thumbsup:"] {
            assert!(!EMOJI.is_match(no), "{no}");
        }
    }

    #[test]
    fn read_body_classifies_each_shape() {
        let parse_read = |raw: &str| parse::<ReadBody>(&Bytes::from(raw.to_string()));
        assert!(matches!(parse_read(r#"{"channelId":"c","postId":"p"}"#), Ok(ReadBody::Channel(_))));
        assert!(matches!(parse_read(r#"{"rootId":"r","postId":"p"}"#), Ok(ReadBody::Thread(_))));
        assert!(matches!(parse_read(r#"{"reads":[{"rootId":"r","postId":"p"}]}"#), Ok(ReadBody::Threads(_))));
        assert!(parse_read(r#"{"channelId":"c","rootId":"r","postId":"p"}"#).is_err());
    }

    #[test]
    fn channel_search_matches_name_parts_by_prefix() {
        let public = |name: &str| Channel {
            archived_at: None,
            id: format!("list_{name}"),
            workspace_id: "ws".into(),
            kind: ChannelKind::Public { name: name.into(), purpose: "p".into() },
            created_by: Actor::Owner,
            created_at: "now".into(),
        };
        let found = channels_named(vec![public("marketing-website"), public("eng")], "market @lead");
        assert_eq!(found.iter().map(|c| c.id.as_str()).collect::<Vec<_>>(), ["list_marketing-website"]);
        assert!(channels_named(vec![public("eng")], "@lead -x OR").is_empty());
    }

    // Guards: unknown workspace/channel ids are 404 (a stale URL rendered a ghost shell), and a
    // duplicate Buddy slug is a typed 409 (was a raw-sqlite 500).
    #[tokio::test]
    async fn unknown_ids_are_404_and_duplicate_slug_is_409() {
        use axum::body::Body;
        use axum::http::Request;
        use http_body_util::BodyExt;
        use tower::ServiceExt;
        let (dir, state) = crate::buddies_mcp::tests::test_state().await;
        let call = |method: &'static str, uri: String, body: Value| {
            let app = router().with_state(state.clone());
            async move {
                let req = Request::builder().method(method).uri(uri).header("content-type", "application/json");
                let res = app.oneshot(req.body(Body::from(body.to_string())).unwrap()).await.unwrap();
                let status = res.status();
                let bytes = res.into_body().collect().await.unwrap().to_bytes();
                (status, serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null))
            }
        };
        for uri in [
            "/api/buddies/workspaces/project_nope/channels",
            "/api/buddies/workspaces/project_nope/inbox",
            "/api/buddies/workspaces/project_nope/threads",
            "/api/buddies/workspaces/project_nope/tasks",
            "/api/buddies/workspaces/project_nope/search?q=x",
            "/api/buddies/workspaces/project_nope/channels?archived=1",
            "/api/buddies/channels/nope/posts",
        ] {
            assert_eq!(call("GET", uri.into(), Value::Null).await.0, StatusCode::NOT_FOUND, "{uri}");
        }
        let root = dir.path().to_string_lossy().into_owned();
        let (status, ws) = call("POST", "/api/buddies/workspaces".into(), json!({ "rootPath": root })).await;
        assert!(status.is_success(), "{ws}");
        let id = ws["workspace"]["id"].as_str().or(ws["id"].as_str()).expect("workspace id").to_string();
        let buddy = |key: &str| json!({ "workspaceId": id, "slug": "dup", "name": "Dup", "role": "r", "key": key });
        assert_eq!(call("POST", "/api/buddies".into(), buddy("k1")).await.0, StatusCode::CREATED);
        let (status, body) = call("POST", "/api/buddies".into(), buddy("k2")).await;
        assert_eq!((status, body["code"].as_str()), (StatusCode::CONFLICT, Some("slug_taken")), "{body}");
        let channel = |key: &str| json!({ "name": "Ops", "purpose": "p", "key": key });
        let uri = format!("/api/buddies/workspaces/{id}/channels");
        assert_eq!(call("POST", uri.clone(), channel("c1")).await.0, StatusCode::CREATED);
        let (status, body) = call("POST", uri, channel("c2")).await;
        assert_eq!((status, body["code"].as_str()), (StatusCode::CONFLICT, Some("name_taken")), "{body}");
        assert!(body["error"].as_str().is_some_and(|m| m.contains("already exists")), "{body}");
        // Renaming onto #general, which every new workspace has, is the same conflict.
        let (_, channels) = call("GET", format!("/api/buddies/workspaces/{id}/channels"), Value::Null).await;
        let ops = channels.as_array().unwrap().iter().find(|c| c["kind"]["name"] == "Ops").unwrap()["id"].as_str().unwrap().to_string();
        let rename = json!({ "name": "General", "key": "r1" });
        let (status, body) = call("POST", format!("/api/buddies/channels/{ops}/rename"), rename).await;
        assert_eq!((status, body["code"].as_str()), (StatusCode::CONFLICT, Some("name_taken")), "{body}");
        let (status, _) = call("GET", format!("/api/buddies/workspaces/{id}/channels"), Value::Null).await;
        assert_eq!(status, StatusCode::OK);
    }

    // Guard: a delivery queued behind a live turn says what reaches it (task_01a11af2); reach was
    // never sent after the Rust cutover, so every queued post read the generic fallback.
    #[tokio::test]
    async fn reach_names_the_live_seat_harness_or_model_pick() {
        use crate::buddies_mcp::TurnGrantRole;
        let (_dir, state) = crate::buddies_mcp::tests::test_state().await;
        let live = state.conversations.create_builder_conversation(None).await.unwrap();
        let row = |conversation: Option<&str>, running: bool, picked: bool| Responding {
            waiting: (!running).then_some(RunWaiting::ConversationBusy),
            buddy_id: "b".into(),
            thread_root_id: "t".into(),
            started_at: String::new(),
            running,
            conversation_id: conversation.map(String::from),
            picked,
        };
        let queued = row(None, false, false);
        let seat = row(Some(&live), true, false);
        assert_eq!(reach_of(&state, &queued, &[seat.clone()]).await, LiveReach::TurnNotLive);
        state.grants.issue(TurnGrantRole::Buddy {
            buddy_id: "b".into(),
            workspace_id: "w".into(),
            conversation_id: live.clone(),
            run_id: None,
            subscribes_self: true,
        });
        // The queued row is unbound; the running seat of the same thread holds the live turn.
        let rows = [queued.clone(), seat];
        assert_eq!(reach_of(&state, &queued, &rows).await, LiveReach::BuddyToolOnly { harness: "claude".into() });
        assert_eq!(reach_of(&state, &row(Some(&live), false, true), &rows).await, LiveReach::ModelPick);
    }

    // Guard: the Builder with no workspace opens on the install checkout (UNLEASHD_CHECKOUT_ROOT),
    // injected through ServerConfig so the test never mutates process env; unset, it falls back to
    // the server's default cwd.
    #[tokio::test]
    async fn builder_without_a_workspace_opens_on_the_checkout_root() {
        let dir = tempfile::tempdir().unwrap();
        let checkout = dir.path().join("checkout");
        let cwd_of = |state: AppState| async move {
            let (status, out) = crate::test_support::call(router(), &state, "POST", "/api/buddies/builder", "{}").await;
            assert_eq!(status, StatusCode::CREATED, "{out}");
            let id = out["conversationId"].as_str().unwrap().to_string();
            state.conversations.record(&id).await.unwrap().unwrap().working_directory
        };
        let with = crate::test_support::state_with(&dir, |c| c.checkout_root = Some(checkout.clone())).await;
        assert_eq!(cwd_of(with).await.as_deref(), Some(checkout.to_str().unwrap()));
        let other = tempfile::tempdir().unwrap();
        let without = crate::test_support::state_in(&other).await;
        assert_eq!(cwd_of(without).await.as_deref(), Some(other.path().to_str().unwrap()));
    }

    // Guard: owner hit the old 32,000-character cap pasting into a channel (post_01a2bd81).
    #[tokio::test]
    async fn posts_accept_large_bodies_up_to_cap() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let workspace = state
            .buddies_write(|s| {
                s.create_workspace(&OWNER, WorkspaceInput { repository_identity: None, name: "ws".into(), root_path: "/tmp".into() })
            })
            .await
            .unwrap();
        let channel = state
            .buddies_write({
                let ws = workspace.id.clone();
                move |s| {
                    s.create_channel(
                        &OWNER,
                        ChannelInput { workspace_id: ws, name: "large-posts".into(), purpose: "test".into(), key: "ch".into() },
                    )
                }
            })
            .await
            .unwrap();

        let body_40k = "x".repeat(40_000);
        let create_body = json!({ "body": body_40k, "key": "post-40k" }).to_string();
        let (status, out) =
            crate::test_support::call(router(), &state, "POST", &format!("/api/buddies/channels/{}/posts", channel.id), &create_body).await;
        assert_eq!(status, StatusCode::CREATED, "{out}");
        let post_id = out["post"]["id"].as_str().unwrap().to_string();

        let body_at_cap = "y".repeat(POST_BODY_MAX_CHARS);
        let edit_body = json!({ "body": body_at_cap, "baseRevision": 1, "key": "edit-cap" }).to_string();
        let (status, out) =
            crate::test_support::call(router(), &state, "PATCH", &format!("/api/buddies/posts/{post_id}"), &edit_body).await;
        assert_eq!(status, StatusCode::OK, "{out}");

        let over_cap = "z".repeat(POST_BODY_MAX_CHARS + 1);
        let too_big = json!({ "body": over_cap, "key": "post-over" }).to_string();
        let (status, out) =
            crate::test_support::call(router(), &state, "POST", &format!("/api/buddies/channels/{}/posts", channel.id), &too_big).await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "{out}");
    }
}
