//! Loopback Buddy MCP endpoint + turn capability grants (port of `server/src/buddies/mcp.ts`,
//! `grants.ts` and `tool-views.ts`).
//!
//! The endpoint listens on its OWN loopback port: a turn's bearer is not the owner secret and never
//! reaches the owner routes, and the owner secret never reaches a turn. Each turn holds one grant,
//! revoked at settle (the token is readable by the agent's shell).
//!
//! Transport: MCP Streamable HTTP, stateless, JSON responses only (no SSE stream, no session id).
//! Tool visibility is presentation only: the crate's `authorize` decides every call.
//!
//! Not ported here (no Rust counterpart yet): the `expedition` tool, the memory-reviewer role,
//! catalog validation of a `worker` pick (passed through verbatim, the crate stores it), @Name
//! body rewriting (`buddies_mentions` owns mentions), the native-hook endpoints and an owner chat's
//! background branch (a non-`self` seat cannot `follow`, and its posts carry no return address).

// Pattern: capability-grants (docs/patterns.md#capability-grants)

use crate::error::{ApiError, ApiResult};
use crate::events::{BuddyEvent, ChannelThreads};
use crate::state::AppState;
use axum::Router;
use axum::body::Bytes;
use axum::extract::State;
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use serde::Deserialize;
use serde::de::{DeserializeOwned, Deserializer};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Mutex, MutexGuard};
use std::time::Duration;
use tokio::sync::broadcast::error::RecvError;
use unleashd_buddies::types::{
    Actor, AddressedMessage, AnswerInput, BuddyChanges, BuddyCreate, BuddyStatus, BuddyUpdate,
    ChannelInput, ChannelRef, Cursor, DocKind, DocRef, DocScope, DocWrite, ListScope, ManagerRef,
    Mention, ParentRef, Post, PostInput, PostKind, PostQuery, RequestEndpoint, Run, RunConfig,
    RunInput, RunStatus, ScheduleInput, SearchQuery, Setting, SteerBoundary, Steering, TaskChanges,
    TaskQuery, TaskStatus, TaskWrite, ThreadUnread, Workspace,
};
use unleashd_buddies::{CoreError, Store};

// ---- grants -----------------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub enum TurnGrantRole {
    Buddy {
        buddy_id: String,
        workspace_id: String,
        conversation_id: String,
        run_id: Option<String>,
        /// Later posts subscribe this conversation (`true`) or the owner chat's branch (`false`).
        subscribes_self: bool,
    },
    Builder {
        conversation_id: String,
    },
}

/// What one turn may do here. `actor` is both author and principal: an owner-authored Buddy turn
/// carries `Actor::Owner` (and is shown `team_admin`); a Buddy-authored one never does.
#[derive(Debug, Clone)]
pub struct TurnGrant {
    pub token: String,
    pub actor: Actor,
    pub role: TurnGrantRole,
}

#[derive(Default)]
pub struct GrantStore {
    grants: Mutex<HashMap<String, TurnGrant>>,
}

impl GrantStore {
    pub fn new() -> Self {
        Self::default()
    }

    // A poisoned lock only means a panic elsewhere mid-insert; the map itself stays valid.
    fn map(&self) -> MutexGuard<'_, HashMap<String, TurnGrant>> {
        self.grants.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn issue(&self, role: TurnGrantRole) -> TurnGrant {
        let token = format!("gr_{}{}", uuid::Uuid::new_v4().simple(), uuid::Uuid::new_v4().simple());
        let actor = match &role {
            TurnGrantRole::Buddy { buddy_id, .. } => Actor::Buddy { id: buddy_id.clone() },
            TurnGrantRole::Builder { .. } => Actor::Owner,
        };
        let grant = TurnGrant { token: token.clone(), actor, role };
        self.map().insert(token, grant.clone());
        grant
    }

    pub fn lookup(&self, token: &str) -> Option<TurnGrant> {
        self.map().get(token).cloned()
    }

    pub fn revoke(&self, token: &str) {
        self.map().remove(token);
    }

    pub fn active_count(&self) -> usize {
        self.map().len()
    }
}

// ---- server -----------------------------------------------------------------------------------

pub const MCP_SERVER_NAME: &str = "unleashd_buddy";
const PROTOCOL_VERSION: &str = "2025-03-26";

/// Bind `127.0.0.1:0` and serve `/mcp` there for the backend's life.
pub async fn spawn_mcp_server(state: AppState) -> ApiResult<SocketAddr> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let app = router(state);
    tokio::spawn(async move {
        if let Err(error) = axum::serve(listener, app).await {
            tracing::error!(%error, "buddies MCP server stopped");
        }
    });
    Ok(addr)
}

fn router(state: AppState) -> Router {
    let mcp = axum::routing::post(mcp_post)
        .get(|| async { StatusCode::METHOD_NOT_ALLOWED })
        .delete(|| async { StatusCode::NO_CONTENT });
    Router::new().route("/mcp", mcp).with_state(state)
}

fn bearer(headers: &HeaderMap) -> Option<&str> {
    headers.get(header::AUTHORIZATION)?.to_str().ok()?.strip_prefix("Bearer ")
}

async fn mcp_post(State(state): State<AppState>, headers: HeaderMap, body: Bytes) -> Response {
    let Some(grant) = bearer(&headers).and_then(|token| state.grants.lookup(token)) else {
        return (StatusCode::UNAUTHORIZED, "unknown, expired or revoked turn grant").into_response();
    };
    let message: Value = match serde_json::from_slice(&body) {
        Ok(message) => message,
        Err(e) => return axum::Json(rpc_error(Value::Null, PARSE_ERROR, &e.to_string())).into_response(),
    };
    let reply = match message {
        Value::Array(batch) => {
            let mut replies = Vec::new();
            for one in batch {
                replies.extend(handle_rpc(&state, &grant, one).await);
            }
            (!replies.is_empty()).then_some(Value::Array(replies))
        }
        one => handle_rpc(&state, &grant, one).await,
    };
    match reply {
        Some(reply) => axum::Json(reply).into_response(),
        None => StatusCode::ACCEPTED.into_response(), // notifications and responses only
    }
}

const PARSE_ERROR: i64 = -32700;
const INVALID_REQUEST: i64 = -32600;
const METHOD_NOT_FOUND: i64 = -32601;
const INVALID_PARAMS: i64 = -32602;

fn rpc_error(id: Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

/// One JSON-RPC message; `None` for a notification (no `id`), which gets no reply.
async fn handle_rpc(state: &AppState, grant: &TurnGrant, message: Value) -> Option<Value> {
    let id = message.get("id").cloned();
    let method = message.get("method").and_then(Value::as_str);
    let (Some(method), Some("2.0")) = (method, message.get("jsonrpc").and_then(Value::as_str)) else {
        return id.map(|id| rpc_error(id, INVALID_REQUEST, "not a JSON-RPC 2.0 request"));
    };
    let id = id?;
    let params = message.get("params").cloned().unwrap_or(Value::Null);
    let result = match method {
        "initialize" => Ok(json!({
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": { "tools": {} },
            "serverInfo": { "name": MCP_SERVER_NAME, "version": "1.0.0" },
        })),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": visible(grant).map(Tool::listing).collect::<Vec<_>>() })),
        "tools/call" => match params.get("name").and_then(Value::as_str) {
            Some(name) => {
                let args = params.get("arguments").cloned().unwrap_or(Value::Null);
                Ok(call_tool(state, grant, name, args).await)
            }
            None => Err((INVALID_PARAMS, "tools/call needs params.name".to_string())),
        },
        other => Err((METHOD_NOT_FOUND, format!("method not found: {other}"))),
    };
    Some(match result {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": id, "result": result }),
        Err((code, message)) => rpc_error(id, code, &message),
    })
}

// Fix-guard (2026-11-03): a retired tool says why (never reuse its name). Guard: retired-tools.test.ts.
const RETIRED_TOOLS: &[(&str, &str)] = &[(
    "oompa",
    "the Buddy Oompa host was retired on 2026-11-03; Buddies no longer launch, steer or accept \
     Oompa runs. Use the expedition tool for long-running goals, or ask the owner.",
)];

fn text(t: impl Into<String>) -> Value {
    json!({ "type": "text", "text": t.into() })
}

fn tool_error(message: String) -> Value {
    json!({ "isError": true, "content": [text(message)] })
}

// Pattern: idempotency-keys (docs/patterns.md#idempotency-keys) — a retried `key` replays.
async fn call_tool(state: &AppState, grant: &TurnGrant, name: &str, args: Value) -> Value {
    if let Some((_, why)) = RETIRED_TOOLS.iter().find(|(retired, _)| *retired == name) {
        return tool_error(format!("[retired] {name}: {why}"));
    }
    let Some(tool) = visible(grant).find(|tool| tool.name == name) else {
        return tool_error(format!("[denied] {name} is not available to this turn"));
    };
    let args = if args.is_null() { json!({}) } else { args };
    match dispatch(state, grant, name, args).await {
        Ok(result) => {
            if tool.writes {
                state.notify_buddies_changed();
            }
            let mut content = vec![text(result.to_string())];
            if let Some(seat) = Seat::of(grant) {
                match live_delivery(state, &seat).await {
                    Ok(Some(shown)) => content.push(text(shown)),
                    Ok(None) => {}
                    Err(error) => tracing::warn!(%error, "[buddies-mcp] live delivery deferred"),
                }
            }
            json!({ "content": content })
        }
        Err(error) => {
            let (_, code) = error.status_and_code();
            tool_error(format!("[{code}] {error}"))
        }
    }
}

// ---- tool table -------------------------------------------------------------------------------

const WORKER: u8 = 1; // a Buddy-authored seat
const OWNER: u8 = 2; // an owner-authored Buddy seat
const BUILDER: u8 = 4; // the Buddy Builder chat
const SEAT: u8 = WORKER | OWNER;

struct Tool {
    name: &'static str,
    audience: u8,
    writes: bool,
    description: &'static str,
    schema: fn() -> Value,
}

impl Tool {
    fn listing(&self) -> Value {
        json!({ "name": self.name, "description": self.description, "inputSchema": (self.schema)() })
    }
}

fn audience(grant: &TurnGrant) -> u8 {
    match (&grant.role, &grant.actor) {
        (TurnGrantRole::Builder { .. }, _) => BUILDER,
        (TurnGrantRole::Buddy { .. }, Actor::Owner) => OWNER,
        (TurnGrantRole::Buddy { .. }, Actor::Buddy { .. }) => WORKER,
    }
}

fn visible(grant: &TurnGrant) -> impl Iterator<Item = &'static Tool> {
    let who = audience(grant);
    TOOLS.iter().filter(move |tool| tool.audience & who != 0)
}

// Pattern: table-driven (docs/patterns.md#table-driven)
static TOOLS: &[Tool] = &[
    Tool {
        name: "post",
        audience: SEAT,
        writes: true,
        description: "Post to a channel, 1:1 DM ({direct:[id]}; groups go public) or task, or answer (`answers`). A DM request starts its recipient; a Buddy-DM inform is inert; public/task posts wake @mentions+followers. {request:id,to:'worker'|'parent'} messages a live request's peer. Thread: replyToId; mention [@Name](buddy:<id>); media ![alt](/absolute/path).",
        schema: post_schema,
    },
    Tool {
        name: "inbox",
        audience: SEAT,
        writes: false,
        description: "Requests you owe, your open requests (clipped), channels with unread posts (readChannels counts the rest).",
        schema: || obj(json!({}), &[]),
    },
    Tool {
        name: "channel",
        audience: SEAT,
        writes: true,
        description: "Create a public channel, or rename, archive or restore one.",
        schema: channel_schema,
    },
    Tool {
        name: "channel_read",
        audience: SEAT,
        writes: false,
        description: "Read a channel (newest first), a thread, or search every channel here; returns {posts, next} (page older: `next` as `before`). Search text: words (all match; stems and one typo count), \"phrase\", -excluded, OR, @Name (posts by that Buddy or @owner). Reading from the newest post marks it read.",
        schema: channel_read_schema,
    },
    Tool {
        name: "tasks",
        audience: SEAT | BUILDER,
        writes: false,
        description: "List tasks by {buddyId}, {taskId} (children) or {workspace}, or get one; include:'all' adds closed ones.",
        schema: tasks_schema,
    },
    Tool {
        name: "task_write",
        audience: SEAT,
        writes: true,
        description: "Create or compare-and-swap update a task; pausing, cancelling or reassigning cancels queued runs. changes.pin: N>0 pins a top-level task on Home (lower first, max + 1 appends), 0 unpins. Comment with post {channel:{task}}.",
        schema: task_write_schema,
    },
    Tool {
        name: "task_write",
        audience: BUILDER,
        writes: true,
        description: "Create a task (ownerId required), or compare-and-swap update one. Comments use post {channel:{task}}.",
        schema: task_write_schema,
    },
    Tool {
        name: "doc_read",
        audience: SEAT,
        writes: false,
        description: "Read soul, working or long-term memory, or a shared doc; returns the revision for doc_write. Notes are agent_notes/*.md files: use your own file tools.",
        schema: || doc_schema(false),
    },
    Tool {
        name: "doc_write",
        audience: SEAT,
        writes: true,
        description: "Replace a doc with its complete content (compare-and-swap on baseRevision). Never copy task status into memory.",
        schema: || doc_schema(true),
    },
    Tool {
        name: "runs",
        audience: SEAT,
        writes: true,
        description: "List runs by {buddyId}, {taskId} or {workspace} (live first, then ended in the last 12 h) as {runs, truncated}; rows give purpose, taskTitle, status, errorCode (lease_expired = the holder died mid-run), conversationId, waiting. get {tail:n} adds its last n assistant entries. Also cancel, or retry a failed or cancelled run (same input, optionally another `worker`; reopens the request it answers).",
        schema: runs_schema,
    },
    Tool {
        name: "schedule",
        audience: SEAT,
        writes: true,
        description: "List schedules, or create/update one (cron + IANA timezone + prompt). A due slot posts in its thread and wakes you there.",
        schema: schedule_schema,
    },
    Tool {
        name: "team",
        audience: SEAT | BUILDER,
        writes: false,
        description: "List workspace and Buddy rows, or get one full workspace or Buddy.",
        schema: team_schema,
    },
    Tool {
        name: "team_admin",
        audience: OWNER | BUILDER,
        writes: true,
        description: "Owner only: hire a buddy, or change one (profile, manager, model, limits, archive).",
        schema: team_admin_schema,
    },
];

/// The one dispatcher: `visible` already admitted `name` for this grant's audience.
async fn dispatch(state: &AppState, grant: &TurnGrant, name: &str, args: Value) -> ApiResult<Value> {
    let actor = grant.actor.clone();
    let Some(seat) = Seat::of(grant) else {
        return match name {
            "team" => team(state, parse(args)?).await,
            "team_admin" => team_admin(state, actor, parse(args)?).await,
            "tasks" => tasks(state, actor, None, parse(args)?).await,
            "task_write" => task_write(state, actor, None, parse(args)?).await,
            other => Err(ApiError::Forbidden(format!("{other} is not available to this turn"))),
        };
    };
    let home = Some(seat.workspace_id.clone());
    match name {
        "post" => post(state, &seat, parse(args)?).await,
        "inbox" => inbox(state, &seat).await,
        "channel" => channel(state, &seat, parse(args)?).await,
        "channel_read" => channel_read(state, &seat, parse(args)?).await,
        "tasks" => tasks(state, actor, home, parse(args)?).await,
        "task_write" => task_write(state, actor, Some(seat.buddy_id.clone()), parse(args)?).await,
        "doc_read" => doc_read(state, &seat, parse(args)?).await,
        "doc_write" => doc_write(state, &seat, parse(args)?).await,
        "runs" => runs(state, &seat, parse(args)?).await,
        "schedule" => schedule(state, &seat, parse(args)?).await,
        "team" => team(state, parse(args)?).await,
        "team_admin" => team_admin(state, actor, parse(args)?).await,
        other => Err(ApiError::Forbidden(format!("{other} is not available to this turn"))),
    }
}

/// A Buddy turn's seat, owned so it can move into blocking store closures.
#[derive(Clone)]
struct Seat {
    actor: Actor,
    buddy_id: String,
    workspace_id: String,
    conversation_id: String,
    run_id: Option<String>,
    subscribes_self: bool,
}

impl Seat {
    fn of(grant: &TurnGrant) -> Option<Seat> {
        match &grant.role {
            TurnGrantRole::Builder { .. } => None,
            TurnGrantRole::Buddy { buddy_id, workspace_id, conversation_id, run_id, subscribes_self } => {
                Some(Seat {
                    actor: grant.actor.clone(),
                    buddy_id: buddy_id.clone(),
                    workspace_id: workspace_id.clone(),
                    conversation_id: conversation_id.clone(),
                    run_id: run_id.clone(),
                    subscribes_self: *subscribes_self,
                })
            }
        }
    }

    // Pattern: route-at-send (docs/patterns.md#route-at-send) — later posts reach this conversation.
    fn subscriber(&self) -> ApiResult<String> {
        if self.subscribes_self {
            return Ok(self.conversation_id.clone());
        }
        Err(bad("this chat has no background branch on this backend to follow threads from"))
    }
}

// ---- input classification (once, at the boundary) ---------------------------------------------

fn bad(message: impl Into<String>) -> ApiError {
    ApiError::BadRequest(message.into())
}

fn parse<T: DeserializeOwned>(args: Value) -> ApiResult<T> {
    serde_json::from_value(args).map_err(|e| bad(format!("invalid arguments: {e}")))
}

fn len_in(field: &str, value: &str, min: usize, max: usize) -> ApiResult<()> {
    let n = value.chars().count();
    if n < min || n > max {
        return Err(bad(format!("{field} must be {min}..={max} characters, got {n}")));
    }
    Ok(())
}

fn idem_key(raw: String) -> ApiResult<String> {
    let key = raw.trim().to_string();
    len_in("key", &key, 1, 200)?;
    Ok(key)
}

/// Absent = `None` (unchanged), `null` = `Some(None)` (cleared), a value = `Some(Some(v))`.
fn patch<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Option<String>>, D::Error> {
    Option::<String>::deserialize(d).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ScopeArg {
    buddy_id: Option<String>,
    task_id: Option<String>,
    workspace: Option<String>,
}

/// `home`: a Buddy lists only its own workspace; the Builder (None) lists any.
fn list_scope(scope: ScopeArg, home: Option<&str>) -> ApiResult<ListScope> {
    match (scope.buddy_id, scope.task_id, scope.workspace) {
        (Some(buddy_id), None, None) => Ok(ListScope::Buddy { buddy_id }),
        (None, Some(task_id), None) => Ok(ListScope::Task { task_id }),
        (None, None, Some(w)) if home.is_some_and(|home| home != w) => {
            Err(ApiError::Forbidden(format!("workspace {w} is not this turn's workspace")))
        }
        (None, None, Some(workspace_id)) => Ok(ListScope::Workspace { workspace_id }),
        _ => Err(bad("scope takes exactly one of buddyId, taskId, workspace")),
    }
}

fn worker_config(worker: Option<RunConfig>) -> ApiResult<Option<RunConfig>> {
    match worker {
        Some(config) if config.provider.trim().is_empty() => Err(bad("worker provider is empty")),
        other => Ok(other),
    }
}

// ---- views (tool-views.ts) --------------------------------------------------------------------

// Fix-guard: slim tool views (`tasks get` was 60-95k chars). Guard: buddies-v2 "slim read surface".
const PREVIEW_CHARS: usize = 300;
const ERROR_CHARS: usize = 500;
const EVIDENCE_MAX_ENTRIES: usize = 32;
const EVIDENCE_MAX_CHARS: usize = 500;
const TAIL_MAX: usize = 20;
const TAIL_TEXT_CHARS: usize = 600;
const TAIL_ARGS_CHARS: usize = 200;
const TAIL_ROWS_PER_ENTRY: usize = 4; // an assistant turn is text then a row per tool call

fn clip(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        return s.to_string();
    }
    format!("{}…", s.chars().take(max).collect::<String>())
}

fn to_json<T: serde::Serialize>(value: &T) -> ApiResult<Value> {
    Ok(serde_json::to_value(value)?)
}

/// The named fields of a serialized row; absent and null fields are left out.
fn pick(row: &Value, keys: &str) -> Value {
    let picked: Map<String, Value> = keys
        .split(' ')
        .filter_map(|k| row.get(k).filter(|v| !v.is_null()).map(|v| (k.to_string(), v.clone())))
        .collect();
    Value::Object(picked)
}

fn post_preview(post: &Post, keys: &str) -> ApiResult<Value> {
    let mut view = pick(&to_json(post)?, keys);
    view["bodyChars"] = json!(post.body.chars().count());
    view["body"] = json!(clip(&post.body, PREVIEW_CHARS));
    Ok(view)
}

const PREVIEW_KEYS: &str = "id channelId author rootId replyToId taskId purpose request createdAt";

/// Evidence is capped where WRITTEN; the error names the entry, so the writer cites a file.
fn checked_evidence(evidence: &[String]) -> ApiResult<()> {
    if evidence.len() > EVIDENCE_MAX_ENTRIES {
        return Err(bad(format!(
            "task evidence takes at most {EVIDENCE_MAX_ENTRIES} entries, got {}. Keep the newest pointers; long content goes in a file",
            evidence.len()
        )));
    }
    if let Some((i, entry)) = evidence.iter().enumerate().find(|(_, e)| e.chars().count() > EVIDENCE_MAX_CHARS) {
        return Err(bad(format!(
            "task evidence entry {i} is {} chars (max {EVIDENCE_MAX_CHARS}). Put the content in a file and cite its path",
            entry.chars().count()
        )));
    }
    Ok(())
}

// ---- post / inbox / channel / channel_read ----------------------------------------------------

#[derive(Deserialize)]
#[serde(untagged)]
enum ChannelArg {
    Id { id: String },
    Direct { direct: Vec<String> },
    Task { task: String },
    Request { request: String, to: RequestEndpoint },
}

impl ChannelArg {
    fn into_ref(self, author: &Actor) -> ChannelRef {
        match self {
            ChannelArg::Id { id } => ChannelRef::Id { id },
            ChannelArg::Task { task } => ChannelRef::Task { task_id: task },
            ChannelArg::Request { request, to } => ChannelRef::Request { request_id: request, to },
            // You are always in a direct channel, so [] is you alone.
            ChannelArg::Direct { direct } => ChannelRef::Direct {
                members: std::iter::once(author.clone()).chain(direct.iter().map(|m| Actor::from_key(m))).collect(),
            },
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PostArgs {
    channel: Option<ChannelArg>,
    answers: Option<String>,
    body: String,
    #[serde(default = "inform")]
    kind: PostKind,
    reply_to_id: Option<String>,
    task_id: Option<String>,
    purpose: Option<String>,
    worker: Option<RunConfig>,
    #[serde(default)]
    evidence: Vec<String>,
    key: String,
}

fn inform() -> PostKind {
    PostKind::Inform
}

async fn post(state: &AppState, seat: &Seat, a: PostArgs) -> ApiResult<Value> {
    len_in("body", &a.body, 1, 32_000)?;
    if a.evidence.len() > 32 || a.evidence.iter().any(|e| e.is_empty() || e.chars().count() > 4000) {
        return Err(bad("evidence takes at most 32 entries of 1..=4000 characters"));
    }
    if let Some(purpose) = &a.purpose {
        len_in("purpose", purpose, 0, 200)?;
    }
    let key = idem_key(a.key)?;
    let actor = seat.actor.clone();
    let from = seat.subscribes_self.then(|| seat.conversation_id.clone());
    if let Some(request_id) = a.answers {
        // An answer lands in the request's thread: other post fields are refused, never dropped.
        let extra = [
            ("channel", a.channel.is_some()),
            ("worker", a.worker.is_some()),
            ("replyToId", a.reply_to_id.is_some()),
            ("taskId", a.task_id.is_some()),
            ("purpose", a.purpose.is_some()),
            ("kind request", a.kind == PostKind::Request),
        ];
        let drop: Vec<&str> = extra.iter().filter(|(_, set)| *set).map(|(name, _)| *name).collect();
        if !drop.is_empty() {
            return Err(bad(format!("post answers takes only body, evidence and key; drop {}", drop.join(", "))));
        }
        let input = AnswerInput { request_id, body: a.body, evidence: a.evidence, from_conversation_id: from, key };
        let (answer, channel) = state
            .buddies_write(move |s| {
                let answer = s.answer(&actor, input)?;
                let channel = s.open_channel(&actor, ChannelRef::Id { id: answer.channel_id.clone() })?;
                Ok((answer, channel))
            })
            .await?;
        let mut view = to_json(&answer)?;
        state.events.emit_buddy(BuddyEvent::Posted { post: answer, channel });
        view["mentioned"] = json!([]);
        return Ok(view);
    }
    let Some(target) = a.channel.map(|c| c.into_ref(&seat.actor)) else {
        return Err(bad("post needs channel or answers"));
    };
    let run_config = worker_config(a.worker)?;
    let parent_run = if a.kind == PostKind::Request { seat.run_id.clone() } else { None };
    let (kind, body) = (a.kind, a.body);
    let (sent, channel, receipt, mentioned) = state
        .buddies_write(move |s| {
            let channel = s.open_channel(&actor, target.clone())?;
            let (body, resolved_ids) =
                crate::buddies_mentions::resolve_post_mentions(s, &channel.workspace_id, &body)?;
            // A `{request, to}` message's receipt is its only delivery: it wakes no mention.
            let mentioned = match target {
                ChannelRef::Request { .. } => Vec::new(),
                ChannelRef::Id { .. } | ChannelRef::Direct { .. } | ChannelRef::Task { .. } => {
                    crate::buddies_mentions::compute_wakes(
                        &channel,
                        &actor,
                        kind,
                        &body,
                        &resolved_ids,
                    )
                }
            };
            let mentions = mentioned.iter().map(|id| Mention { buddy_id: id.clone(), config: None }).collect();
            let input = PostInput {
                kind,
                body,
                purpose: a.purpose,
                evidence: a.evidence,
                reply_to_id: a.reply_to_id,
                task_id: a.task_id,
                from_conversation_id: from,
                mentions,
                run_config,
                broadcast: false,
                key,
            };
            let sent = s.write_post_from_run(&actor, target, input, parent_run.as_deref())?;
            let receipt = match (&sent.receipt, sent.created) {
                (Some(receipt), true) => {
                    let at = s.open_channel(&actor, ChannelRef::Id { id: receipt.channel_id.clone() })?;
                    Some((receipt.clone(), at))
                }
                _ => None,
            };
            Ok((sent, channel, receipt, mentioned))
        })
        .await?;
    let mut view = to_json(&sent.post)?;
    view["mentioned"] = json!(mentioned);
    if let Some(parent_run_id) = &sent.launch_parent_id {
        let label = sent.post.purpose.clone().unwrap_or_else(|| "Worker".to_string());
        view["buddyWorkerThread"] = json!({ "parentRunId": parent_run_id, "requestId": sent.post.id, "label": label });
    }
    // A replayed key (a retried tool call) announces nothing: it would wake everyone again.
    if sent.created {
        state.events.emit_buddy(BuddyEvent::Posted { post: sent.post, channel });
    }
    if let Some((post, channel)) = receipt {
        state.events.emit_buddy(BuddyEvent::Posted { post, channel });
    }
    Ok(view)
}

/// Requests as previews (`channel_read` has the body); channels only if unread (F8: 17k inbox).
async fn inbox(state: &AppState, seat: &Seat) -> ApiResult<Value> {
    let (actor, workspace) = (seat.actor.clone(), seat.workspace_id.clone());
    let inbox = state.buddies_read(move |s| s.inbox(&actor, &workspace)).await?;
    let previews = |posts: &[Post]| posts.iter().map(|p| post_preview(p, PREVIEW_KEYS)).collect::<ApiResult<Vec<_>>>();
    let (unread, read): (Vec<_>, Vec<_>) = inbox.channels.iter().partition(|row| row.unread > 0);
    Ok(json!({
        "requests": previews(&inbox.requests)?,
        "waitingOn": previews(&inbox.waiting_on)?,
        "channels": unread,
        "readChannels": read.len(),
        "unreadThreads": inbox.unread_threads,
    }))
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum ChannelAction {
    Create { name: String, purpose: String },
    Rename { channel_id: String, name: String },
    Archive { channel_id: String },
    Restore { channel_id: String },
}

#[derive(Deserialize)]
struct ChannelArgs {
    action: ChannelAction,
    key: String,
}

// Fix-guard: 0fef9d4 dropped channel creation for ~10 days. Guard: "Buddy MCP creates a channel".
async fn channel(state: &AppState, seat: &Seat, a: ChannelArgs) -> ApiResult<Value> {
    let key = idem_key(a.key)?;
    let (actor, workspace_id) = (seat.actor.clone(), seat.workspace_id.clone());
    match &a.action {
        ChannelAction::Create { name, purpose } => {
            len_in("name", name.trim(), 1, 80)?;
            len_in("purpose", purpose.trim(), 1, 500)?;
        }
        ChannelAction::Rename { name, .. } => len_in("name", name.trim(), 1, 80)?,
        ChannelAction::Archive { .. } | ChannelAction::Restore { .. } => {}
    }
    let channel = state
        .buddies_write(move |s| match a.action {
            ChannelAction::Create { name, purpose } => {
                let input = ChannelInput { workspace_id, name: name.trim().into(), purpose: purpose.trim().into(), key };
                s.create_channel(&actor, input)
            }
            ChannelAction::Rename { channel_id, name } => s.rename_channel(&actor, &channel_id, name.trim(), &key),
            ChannelAction::Archive { channel_id } => s.set_channel_archived(&actor, &channel_id, true, &key),
            ChannelAction::Restore { channel_id } => s.set_channel_archived(&actor, &channel_id, false, &key),
        })
        .await?;
    to_json(&channel)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ChannelReadArgs {
    read: ReadArg,
    before: Option<Cursor>,
    #[serde(default = "page_size")]
    limit: i64,
}

fn page_size() -> i64 {
    30
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReadArg {
    channel_id: Option<String>,
    thread_id: Option<String>,
    follow: Option<Value>,
    search: Option<SearchArg>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SearchArg {
    text: String,
    #[serde(default)]
    channels: Vec<String>,
    #[serde(default)]
    from: Vec<String>,
    after: Option<String>,
    before: Option<String>,
    in_thread: Option<String>,
}

enum Read {
    Channel(String),
    Thread(String),
    Follow(String, Follow),
    Search(SearchQuery),
}

#[derive(Clone, Copy)]
enum Follow {
    Wait(f64),
    Off,
}

// Follow waits stay below the CLI's tool timeout.
const FOLLOW_WAIT_DEFAULT_S: f64 = 2.0;
const FOLLOW_WAIT_MAX_S: f64 = 30.0;

fn follow_of(raw: Value) -> ApiResult<Follow> {
    match raw {
        Value::Bool(false) => Ok(Follow::Off),
        Value::Object(o) => {
            let wait = match o.get("wait") {
                None => FOLLOW_WAIT_DEFAULT_S,
                Some(w) => w.as_f64().ok_or_else(|| bad("follow.wait must be a number of seconds"))?,
            };
            if !(0.0..=FOLLOW_WAIT_MAX_S).contains(&wait) {
                return Err(bad(format!("follow.wait must be 0..={FOLLOW_WAIT_MAX_S} seconds")));
            }
            Ok(Follow::Wait(wait))
        }
        _ => Err(bad("follow is {wait} or false")),
    }
}

fn classify_read(r: ReadArg) -> ApiResult<Read> {
    match (r.channel_id, r.thread_id, r.search) {
        (Some(channel_id), None, None) if r.follow.is_none() => Ok(Read::Channel(channel_id)),
        (None, Some(root), None) => match r.follow {
            None => Ok(Read::Thread(root)),
            Some(raw) => Ok(Read::Follow(root, follow_of(raw)?)),
        },
        (None, None, Some(q)) if r.follow.is_none() => {
            len_in("search.text", &q.text, 1, 200)?;
            if q.channels.len() > 20 || q.from.len() > 20 {
                return Err(bad("search.channels and search.from take at most 20 entries"));
            }
            Ok(Read::Search(SearchQuery {
                text: q.text,
                channels: q.channels,
                from: q.from,
                after: q.after,
                before: q.before,
                in_thread: q.in_thread,
            }))
        }
        _ => Err(bad("read takes exactly one of {channelId}, {threadId, follow?}, {search}")),
    }
}

async fn channel_read(state: &AppState, seat: &Seat, a: ChannelReadArgs) -> ApiResult<Value> {
    if !(1..=100).contains(&a.limit) {
        return Err(bad("limit must be 1..=100"));
    }
    let (actor, limit, before) = (seat.actor.clone(), a.limit, a.before);
    let query = match classify_read(a.read)? {
        Read::Search(q) => {
            let workspace = seat.workspace_id.clone();
            let page = state.buddies_read(move |s| s.search_posts(&actor, &workspace, &q, before, limit)).await?;
            return to_json(&page);
        }
        Read::Follow(..) if before.is_some() => return Err(bad("follow reads from the newest post: drop before")),
        Read::Follow(root, follow) => return follow_thread(state, seat, root, follow, limit).await,
        Read::Channel(channel_id) => PostQuery::Channel { channel_id },
        Read::Thread(root_id) => PostQuery::Thread { root_id },
    };
    let page = state
        .buddies_write(move |s| {
            let page = s.list_posts(&actor, query.clone(), before.clone(), limit)?;
            // A read from the newest post moves the read mark, settling the deliveries it covers.
            if let (None, Some(newest)) = (&before, page.posts.first()) {
                match &query {
                    PostQuery::Channel { channel_id } => s.mark_read(&actor, channel_id, &newest.id)?,
                    PostQuery::Thread { root_id } => s.mark_thread_read(&actor, root_id, &newest.id)?,
                }
            }
            Ok(page)
        })
        .await?;
    to_json(&page)
}

fn unread(kind: &str, read: ThreadUnread) -> ApiResult<Value> {
    Ok(json!({ "kind": kind, "posts": read.posts, "unshown": read.unshown }))
}

// Pattern: route-at-send (docs/patterns.md#route-at-send) — subscribe, then read unread posts; later
// ones start this conversation's next turn.
async fn follow_thread(state: &AppState, seat: &Seat, root: String, follow: Follow, limit: i64) -> ApiResult<Value> {
    let to = match follow {
        Follow::Off => None,
        Follow::Wait(_) => Some(seat.subscriber()?),
    };
    // Listen before reading: a post between the read and the wait still ends the wait.
    let mut events = state.events.subscribe_buddies();
    let actor = seat.actor.clone();
    let (root_id, read) = state
        .buddies_write(move |s| {
            let root_id = s.get_post(&actor, &root)?.id;
            let read = s.follow_thread(&actor, &root_id, to, limit)?;
            Ok((root_id, read))
        })
        .await?;
    let Follow::Wait(secs) = follow else { return unread("unsubscribed", read) };
    if !read.posts.is_empty() {
        return unread("unread", read);
    }
    let me = &seat.actor;
    let wait = async {
        loop {
            match events.recv().await {
                Ok(BuddyEvent::Posted { post, .. }) if post.root_id.as_deref() == Some(root_id.as_str()) && post.author != *me => break,
                Ok(_) => continue,
                // Lagged: the post may be among the dropped events, so re-read now.
                Err(RecvError::Lagged(_)) | Err(RecvError::Closed) => break,
            }
        }
    };
    let _ = tokio::time::timeout(Duration::from_secs_f64(secs), wait).await;
    let actor = seat.actor.clone();
    let late = state.buddies_write(move |s| s.catch_up_thread(&actor, &root_id, limit)).await?;
    if !late.posts.is_empty() {
        return unread("unread", late);
    }
    Ok(json!({ "kind": "subscribed", "posts": [] }))
}

// ---- tasks / task_write -----------------------------------------------------------------------

#[derive(Deserialize)]
struct TasksArgs {
    action: TasksAction,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum TasksAction {
    List {
        scope: ScopeArg,
        #[serde(default)]
        include: Include,
    },
    Get {
        task_id: String,
    },
}

#[derive(Deserialize, Default, PartialEq, Eq, Clone, Copy)]
#[serde(rename_all = "lowercase")]
enum Include {
    #[default]
    Open,
    All,
}

// Open tasks by default: all 109 (~206k chars) overflowed a tool result (2026-09-27).
async fn tasks(state: &AppState, actor: Actor, home: Option<String>, a: TasksArgs) -> ApiResult<Value> {
    match a.action {
        TasksAction::Get { task_id } => {
            let detail = state.buddies_write(move |s| s.task_detail(&actor, &task_id, 20)).await?;
            let mut task = detail.task;
            task.evidence = task.evidence.iter().map(|e| clip(e, EVIDENCE_MAX_CHARS)).collect();
            let children = detail
                .children
                .iter()
                .map(|c| Ok(pick(&to_json(c)?, "id ownerId title status paused updatedAt")))
                .collect::<ApiResult<Vec<_>>>()?;
            let comments = detail
                .comments
                .iter()
                .map(|p| {
                    let mut view = post_preview(p, "id author createdAt")?;
                    view["evidenceCount"] = json!(p.evidence.len());
                    Ok(view)
                })
                .collect::<ApiResult<Vec<_>>>()?;
            Ok(json!({ "task": task, "channel": detail.channel, "children": children, "comments": comments }))
        }
        TasksAction::List { scope, include } => {
            let query = match list_scope(scope, home.as_deref())? {
                ListScope::Buddy { buddy_id } => TaskQuery::Owner { buddy_id },
                ListScope::Task { task_id } => TaskQuery::Children { parent_id: task_id },
                ListScope::Workspace { workspace_id } => TaskQuery::Workspace { workspace_id },
            };
            let list = state.buddies_read(move |s| s.list_tasks(query)).await?;
            let open = |status: TaskStatus| include == Include::All || !matches!(status, TaskStatus::Done | TaskStatus::Cancelled);
            let rows = list
                .iter()
                .filter(|t| open(t.status))
                .map(|t| Ok(pick(&to_json(t)?, "id ownerId parentId title status paused pin updatedAt")))
                .collect::<ApiResult<Vec<_>>>()?;
            Ok(Value::Array(rows))
        }
    }
}

#[derive(Deserialize)]
struct TaskWriteArgs {
    write: TaskWriteArg,
    key: String,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum TaskWriteArg {
    Create { owner_id: Option<String>, parent_id: Option<String>, title: String, done_criteria: String },
    Update { task_id: String, base_revision: i64, changes: Map<String, Value> },
}

/// `me`: the default owner of a created task (a Buddy creates its own); the Builder has none.
async fn task_write(state: &AppState, actor: Actor, me: Option<String>, a: TaskWriteArgs) -> ApiResult<Value> {
    let key = idem_key(a.key)?;
    let write = match a.write {
        TaskWriteArg::Create { owner_id, parent_id, title, done_criteria } => {
            len_in("title", &title, 1, 300)?;
            len_in("doneCriteria", &done_criteria, 1, 4000)?;
            let owner_id = owner_id.or(me).ok_or_else(|| bad("a task needs an ownerId"))?;
            TaskWrite::Create { owner_id, parent_id, title, done_criteria, key }
        }
        TaskWriteArg::Update { task_id, base_revision, changes } => {
            if base_revision < 1 {
                return Err(bad("baseRevision must be positive"));
            }
            TaskWrite::Update { task_id, base_revision, changes: task_changes(changes)?, key }
        }
    };
    let task = state.buddies_write(move |s| s.upsert_task(&actor, write)).await?;
    to_json(&task)
}

/// κ for a task change: wire `parentId` (absent = no move, null = top level) becomes a `ParentRef`.
fn task_changes(mut wire: Map<String, Value>) -> ApiResult<TaskChanges> {
    wire.remove("parent");
    let parent = match wire.remove("parentId") {
        None => None,
        Some(Value::Null) => Some(ParentRef::Top),
        Some(Value::String(id)) if !id.is_empty() => Some(ParentRef::Task { id }),
        Some(_) => return Err(bad("changes.parentId must be a task id or null")),
    };
    let mut changes: TaskChanges = parse(Value::Object(wire))?;
    if let Some(evidence) = &changes.evidence {
        checked_evidence(evidence)?;
    }
    if changes.pin.is_some_and(|pin| pin < 0) {
        return Err(bad("changes.pin must be 0 (unpin) or positive"));
    }
    changes.parent = parent;
    Ok(changes)
}

// ---- docs -------------------------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DocArg {
    buddy_id: Option<String>,
    kind: DocKind,
    #[serde(default)]
    scope: DocAudience,
    name: Option<String>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "lowercase")]
enum DocAudience {
    #[default]
    Buddy,
    Workspace,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DocWriteArgs {
    #[serde(flatten)]
    doc: DocArg,
    content: String,
    base_revision: i64,
    reason: String,
    key: String,
}

fn doc_ref(seat: &Seat, doc: DocArg) -> DocRef {
    let scope = match doc.scope {
        DocAudience::Buddy => DocScope::Buddy,
        DocAudience::Workspace => DocScope::Workspace { workspace_id: seat.workspace_id.clone() },
    };
    DocRef {
        buddy_id: doc.buddy_id.unwrap_or_else(|| seat.buddy_id.clone()),
        scope,
        kind: doc.kind,
        name: doc.name.unwrap_or_default(),
    }
}

async fn doc_read(state: &AppState, seat: &Seat, a: DocArg) -> ApiResult<Value> {
    let (actor, doc) = (seat.actor.clone(), doc_ref(seat, a));
    to_json(&state.buddies_read(move |s| s.read_doc(&actor, doc)).await?)
}

async fn doc_write(state: &AppState, seat: &Seat, a: DocWriteArgs) -> ApiResult<Value> {
    len_in("content", &a.content, 0, 40_000)?;
    len_in("reason", &a.reason, 1, 2000)?;
    if a.base_revision < 0 {
        return Err(bad("baseRevision must be 0 (new) or the revision you read"));
    }
    let input = DocWrite {
        doc: doc_ref(seat, a.doc),
        content: a.content,
        base_revision: a.base_revision,
        reason: a.reason,
        key: idem_key(a.key)?,
    };
    let actor = seat.actor.clone();
    to_json(&state.buddies_write(move |s| s.write_doc(&actor, input)).await?)
}

// ---- runs / schedule --------------------------------------------------------------------------

#[derive(Deserialize)]
struct RunsArgs {
    action: RunsAction,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum RunsAction {
    List { scope: ScopeArg },
    Get { run_id: String, tail: Option<usize> },
    Cancel { run_id: String },
    Retry { run_id: String, worker: Option<RunConfig>, key: String },
}

async fn runs(state: &AppState, seat: &Seat, a: RunsArgs) -> ApiResult<Value> {
    let actor = seat.actor.clone();
    match a.action {
        RunsAction::List { scope } => {
            let scope = list_scope(scope, Some(seat.workspace_id.as_str()))?;
            let limit: usize = match scope {
                ListScope::Workspace { .. } => 100,
                ListScope::Buddy { .. } | ListScope::Task { .. } => 20,
            };
            let rows = state.buddies_read(move |s| s.list_run_rows(&actor, scope, limit as i64 + 1)).await?;
            let truncated = rows.len() > limit;
            let rows: Vec<_> = rows
                .into_iter()
                .take(limit)
                .map(|mut row| {
                    row.error = row.error.map(|e| clip(&e, ERROR_CHARS));
                    row
                })
                .collect();
            Ok(json!({ "runs": rows, "truncated": truncated }))
        }
        RunsAction::Get { run_id, tail } => {
            let run = state.buddies_read(move |s| s.get_run(&run_id)).await?;
            let Some(n) = tail else { return to_json(&run) };
            if !(1..=TAIL_MAX).contains(&n) {
                return Err(bad(format!("tail must be 1..={TAIL_MAX}")));
            }
            let mut view = to_json(&run)?;
            view["tail"] = Value::Array(run_tail(state, &run, n).await?);
            Ok(view)
        }
        RunsAction::Cancel { run_id } => {
            let run = state.buddies_write(move |s| s.cancel_run(&actor, &run_id)).await?;
            // A recorded cancel kills its running turn; settle records it cancelled (runner.ts).
            if let (RunStatus::CancelRequested, Some(conversation)) = (run.status, &run.conversation_id) {
                if let Err(error) = state.conversations.stop_conversation(conversation).await {
                    tracing::warn!(%error, run = %run.id, "[buddies-mcp] cancelled run's turn not stopped");
                }
            }
            to_json(&run)
        }
        // Attempts, the request re-open and authority live in the crate (runs.rs).
        RunsAction::Retry { run_id, worker, key } => {
            let (key, config) = (idem_key(key)?, worker_config(worker)?);
            to_json(&state.buddies_write(move |s| s.retry_run(&actor, &run_id, config, &key)).await?)
        }
    }
}

/// The last `n` assistant entries of a run (text, tool names, clipped args): audit-only.
async fn run_tail(state: &AppState, run: &Run, n: usize) -> ApiResult<Vec<Value>> {
    let Some(conversation) = &run.conversation_id else { return Ok(Vec::new()) };
    let messages = state.conversations.tail_messages(conversation, n * TAIL_ROWS_PER_ENTRY).await?;
    let entries: Vec<Value> = messages.iter().filter_map(tail_entry).collect();
    Ok(entries[entries.len().saturating_sub(n)..].to_vec())
}

/// One message as a tail entry; `None` for a non-assistant or empty one.
fn tail_entry(message: &Value) -> Option<Value> {
    if message.get("role")?.as_str()? != "assistant" {
        return None;
    }
    let body = message.get("body")?;
    let (text, tools) = match body.get("t")?.as_str()? {
        "text" => (body.get("text")?.as_str()?.to_string(), Vec::new()),
        "parts" => {
            let parts = body.get("parts")?.as_array()?;
            let text = parts.iter().filter(|p| p["t"] == "text").filter_map(|p| p["text"].as_str()).collect::<String>();
            let tools = parts
                .iter()
                .filter(|p| p["t"] == "tool")
                .map(|p| {
                    let args = p.get("input").cloned().unwrap_or(Value::Null).to_string();
                    json!({ "name": p.get("name"), "args": clip(&args, TAIL_ARGS_CHARS) })
                })
                .collect::<Vec<_>>();
            (text, tools)
        }
        _ => return None,
    };
    if text.is_empty() && tools.is_empty() {
        return None;
    }
    let text = (!text.is_empty()).then(|| clip(&text, TAIL_TEXT_CHARS));
    Some(json!({ "at": message.get("timestamp"), "text": text, "tools": tools }))
}

#[derive(Deserialize)]
struct ScheduleArgs {
    action: ScheduleAction,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum ScheduleAction {
    List {
        scope: ScopeArg,
    },
    Put {
        id: Option<String>,
        buddy_id: Option<String>,
        task_id: Option<String>,
        name: String,
        cron: String,
        timezone: String,
        prompt: String,
        enabled: bool,
        key: String,
    },
}

async fn schedule(state: &AppState, seat: &Seat, a: ScheduleArgs) -> ApiResult<Value> {
    match a.action {
        ScheduleAction::List { scope } => {
            let scope = list_scope(scope, Some(seat.workspace_id.as_str()))?;
            to_json(&state.buddies_read(move |s| s.list_schedules(scope)).await?)
        }
        ScheduleAction::Put { id, buddy_id, task_id, name, cron, timezone, prompt, enabled, key } => {
            len_in("name", &name, 1, 120)?;
            len_in("prompt", &prompt, 1, 16_000)?;
            let input = ScheduleInput {
                id,
                buddy_id: buddy_id.unwrap_or_else(|| seat.buddy_id.clone()),
                task_id,
                name,
                cron,
                timezone,
                prompt,
                enabled,
                key: idem_key(key)?,
            };
            let actor = seat.actor.clone();
            to_json(&state.buddies_write(move |s| s.put_schedule(&actor, input)).await?)
        }
    }
}

// ---- team / team_admin ------------------------------------------------------------------------

#[derive(Deserialize)]
struct TeamArgs {
    action: Option<TeamAction>,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum TeamAction {
    List { workspace: Option<String> },
    Get { target: TeamTarget },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TeamTarget {
    buddy_id: Option<String>,
    workspace: Option<String>,
}

async fn team(state: &AppState, a: TeamArgs) -> ApiResult<Value> {
    let (want, get) = match a.action.unwrap_or(TeamAction::List { workspace: None }) {
        TeamAction::List { workspace } => (workspace, false),
        TeamAction::Get { target: TeamTarget { buddy_id: Some(id), workspace: None } } => {
            return to_json(&state.buddies_read(move |s| s.get_buddy(&id)).await?);
        }
        TeamAction::Get { target: TeamTarget { buddy_id: None, workspace: Some(w) } } => (Some(w), true),
        TeamAction::Get { .. } => return Err(bad("target takes exactly one of buddyId, workspace")),
    };
    state
        .buddies_read(move |s| {
            let workspaces: Vec<Workspace> =
                s.list_workspaces()?.into_iter().filter(|w| want.as_ref().is_none_or(|want| *want == w.id)).collect();
            if get {
                let found = workspaces.into_iter().next();
                let missing = || CoreError::not_found("workspace", want.as_deref().unwrap_or_default());
                return Ok(serde_json::to_value(found.ok_or_else(missing)?)?);
            }
            let mut buddies = Vec::new();
            for w in &workspaces {
                for b in s.list_buddies(&w.id)? {
                    buddies.push(pick(&serde_json::to_value(&b)?, "id workspaceId name role status managerId"));
                }
            }
            let rows = workspaces.iter().map(|w| json!({ "id": w.id, "name": w.name })).collect::<Vec<_>>();
            Ok(json!({ "workspaces": rows, "buddies": buddies }))
        })
        .await
}

#[derive(Deserialize)]
struct TeamAdminArgs {
    change: Change,
    key: String,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum Change {
    Create {
        workspace_id: String,
        slug: String,
        name: String,
        role: String,
        manager_id: Option<String>,
        provider: Option<String>,
        model: Option<String>,
        reasoning_effort: Option<String>,
        soul: Option<String>,
    },
    Update {
        buddy_id: String,
        name: Option<String>,
        role: Option<String>,
        #[serde(default, deserialize_with = "patch")]
        manager_id: Option<Option<String>>,
        #[serde(default, deserialize_with = "patch")]
        provider: Option<Option<String>>,
        #[serde(default, deserialize_with = "patch")]
        model: Option<Option<String>>,
        #[serde(default, deserialize_with = "patch")]
        reasoning_effort: Option<Option<String>>,
        max_active_runs: Option<i64>,
        status: Option<BuddyStatus>,
    },
}

fn manager(id: Option<String>) -> ManagerRef {
    id.map_or(ManagerRef::Nobody, |id| ManagerRef::Buddy { id })
}

/// A profile field: `null` goes back to the server default.
fn setting(value: Option<String>) -> Setting {
    value.map_or(Setting::Default, |value| Setting::Set { value })
}

async fn team_admin(state: &AppState, actor: Actor, a: TeamAdminArgs) -> ApiResult<Value> {
    let key = idem_key(a.key)?;
    match a.change {
        Change::Update { buddy_id, name, role, manager_id, provider, model, reasoning_effort, max_active_runs, status } => {
            if max_active_runs.is_some_and(|n| n < 1) {
                return Err(bad("maxActiveRuns must be positive"));
            }
            let changes = BuddyChanges {
                name,
                role,
                manager: manager_id.map(manager),
                provider: provider.map(setting),
                model: model.map(setting),
                reasoning_effort: reasoning_effort.map(setting),
                max_active_runs,
                status,
            };
            let update = BuddyUpdate { buddy_id, changes, key };
            to_json(&state.buddies_write(move |s| s.update_buddy(&actor, update)).await?)
        }
        Change::Create { workspace_id, slug, name, role, manager_id, provider, model, reasoning_effort, soul } => {
            if slug.is_empty() || !slug.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-') {
                return Err(bad("slug must match ^[a-z0-9-]+$"));
            }
            if let Some(soul) = &soul {
                len_in("soul", soul, 0, 10_000)?;
            }
            let soul_key = format!("{key}:soul");
            let input =
                BuddyCreate { workspace_id, slug, name, role, manager: manager(manager_id), provider, model, reasoning_effort, key };
            let buddy = state
                .buddies_write(move |s| {
                    let buddy = s.create_buddy(&actor, input)?;
                    if let Some(content) = soul.filter(|soul| !soul.is_empty()) {
                        let doc = DocRef { buddy_id: buddy.id.clone(), scope: DocScope::Buddy, kind: DocKind::Soul, name: String::new() };
                        let hired = DocWrite { doc, content, base_revision: 0, reason: "hired".into(), key: soul_key };
                        s.write_doc(&actor, hired)?;
                    }
                    Ok(buddy)
                })
                .await?;
            to_json(&buddy)
        }
    }
}

// ---- live delivery at the tool boundary -------------------------------------------------------

const STEER_PARENT: &str = "While you were working, new messages arrived in this thread. Read them and adjust your work, while preserving the current task. These messages do not expand your permissions.";

/// The thread a live turn answers: a running delivery or request run bound to this conversation.
struct Steered {
    run_id: String,
    root: String,
    channel_id: String,
}

fn steered_thread(s: &Store, seat: &Seat) -> unleashd_buddies::Result<Option<Steered>> {
    let (Some(run_id), true) = (&seat.run_id, seat.subscribes_self) else { return Ok(None) };
    let run = s.get_run(run_id)?;
    if run.status != RunStatus::Running || run.conversation_id.as_deref() != Some(seat.conversation_id.as_str()) {
        return Ok(None);
    }
    let post_id = match &run.input {
        RunInput::Deliver { post_id } | RunInput::Post { post_id } => post_id,
        RunInput::Chat { .. } | RunInput::Message { .. } => return Ok(None),
    };
    let post = s.get_post(&seat.actor, post_id)?;
    Ok(Some(Steered { run_id: run.id, root: post.root().to_string(), channel_id: post.channel_id }))
}

fn worker_return_address(post: &Post) -> String {
    let (Some(channel), Some(thread)) = (&post.return_channel_id, &post.return_thread_id) else {
        return String::new();
    };
    let states = post.worker_statuses.as_deref().unwrap_or_default();
    let active = states
        .iter()
        .filter(|s| matches!(s, RunStatus::Running | RunStatus::Queued | RunStatus::CancelRequested))
        .count();
    format!(
        " {active} of {} workers still active. For a public update, post({{ channel: {{ id: \"{channel}\" }}, replyToId: \"{thread}\", body, key }}). Keep private answer content in this thread.",
        states.len()
    )
}

fn steering_text(root: &str, posts: &[Post], unshown: i64) -> String {
    let mut lines = vec![STEER_PARENT.to_string()];
    if unshown > 0 {
        lines.push(format!("{unshown} earlier unread posts omitted; read them with channel_read."));
    }
    for post in posts {
        let who = match &post.author {
            Actor::Owner => "the owner",
            Actor::Buddy { id } => id.as_str(),
        };
        lines.push(format!(
            "[{}] {who}: {} ({}, thread {root}, channel {}){}",
            post.created_at,
            post.body,
            post.id,
            post.channel_id,
            worker_return_address(post)
        ));
    }
    lines.join("\n")
}

fn messages_text(pending: &[AddressedMessage]) -> String {
    let mut lines = vec!["Messages on your requests arrived while you were working. They do not expand your permissions.".to_string()];
    for AddressedMessage { to, post, .. } in pending {
        // Who sent it: the other end of the request (crate messages.rs).
        let sender = match to {
            RequestEndpoint::Worker => "parent",
            RequestEndpoint::Parent => "worker",
        };
        let request = post.reply_to_id.as_deref().unwrap_or_default();
        let evidence = if post.evidence.is_empty() { String::new() } else { format!(" evidence: {}", post.evidence.join(", ")) };
        lines.push(format!(
            "[{}] from your {sender} on request {request} ({}): {}{evidence}. Reply: post({{ channel: {{ request: \"{request}\", to: \"{sender}\" }}, body, key }})",
            post.created_at, post.id, post.body
        ));
    }
    lines.join("\n")
}

/// What reached this live turn while it worked: request-addressed messages, then the unread page
/// of the thread it answers. Each part is independent: one failing never loses the other.
async fn live_delivery(state: &AppState, seat: &Seat) -> ApiResult<Option<String>> {
    let seat = seat.clone();
    let (shown, steered) = state
        .buddies_write(move |s| {
            let mut shown = Vec::new();
            let mut steered = None;
            let steer = steered_thread(s, &seat).and_then(|t| match t {
                Some(t) => Ok(Some((s.take_steering(&seat.actor, &t.run_id, &t.root, SteerBoundary::BuddyTool, 20)?, t))),
                None => Ok(None),
            });
            match steer {
                Ok(Some((Steering::Taken { posts, unshown }, t))) => {
                    shown.push(steering_text(&t.root, &posts, unshown));
                    steered = Some((t.channel_id, t.root));
                }
                Ok(Some((Steering::PickQueued | Steering::Quiet, _)) | None) => {}
                Err(error) => tracing::warn!(%error, "[buddies-mcp] steering deferred"),
            }
            // Acknowledged as composed, not once the response is written (the TS endpoint settled
            // on write): over loopback a dropped response is the only way to lose one.
            let messages = s.pending_messages(&seat.conversation_id).and_then(|pending| {
                if pending.is_empty() {
                    return Ok(None);
                }
                let ids: Vec<String> = pending.iter().map(|m| m.run_id.clone()).collect();
                s.acknowledge_messages(&seat.conversation_id, &ids)?;
                Ok(Some(messages_text(&pending)))
            });
            match messages {
                Ok(Some(text)) => shown.insert(0, text),
                Ok(None) => {}
                Err(error) => tracing::warn!(%error, "[buddies-mcp] request messages deferred"),
            }
            Ok(((!shown.is_empty()).then(|| shown.join("\n\n")), steered))
        })
        .await?;
    if let Some((channel_id, root)) = steered {
        state.notify_buddies_changed();
        state.events.emit_buddy(BuddyEvent::ChannelChanged { channel_id, threads: ChannelThreads::one(root) });
    }
    Ok(shown)
}

// ---- input schemas (JSON Schema, as advertised by tools/list) ---------------------------------

fn obj(props: Value, required: &[&str]) -> Value {
    json!({ "type": "object", "properties": props, "required": required })
}

fn strict(props: Value, required: &[&str]) -> Value {
    let mut schema = obj(props, required);
    schema["additionalProperties"] = json!(false);
    schema
}

fn act(kind: &str, mut props: Value, required: &[&str]) -> Value {
    props["kind"] = json!({ "const": kind });
    let mut all = vec!["kind"];
    all.extend_from_slice(required);
    obj(props, &all)
}

fn any_of(variants: Vec<Value>) -> Value {
    json!({ "anyOf": variants })
}

fn desc(mut schema: Value, description: &str) -> Value {
    schema["description"] = json!(description);
    schema
}

fn string() -> Value {
    json!({ "type": "string" })
}

fn id() -> Value {
    json!({ "type": "string", "minLength": 1 })
}

fn bounded(min: usize, max: usize) -> Value {
    json!({ "type": "string", "minLength": min, "maxLength": max })
}

fn nullable() -> Value {
    json!({ "type": ["string", "null"], "minLength": 1 })
}

fn key_schema() -> Value {
    desc(bounded(1, 200), "A retried key replays the first result")
}

fn scope_schema() -> Value {
    any_of(vec![
        strict(json!({ "buddyId": id() }), &["buddyId"]),
        strict(json!({ "taskId": id() }), &["taskId"]),
        strict(json!({ "workspace": id() }), &["workspace"]),
    ])
}

fn worker_schema() -> Value {
    let props = json!({
        "provider": desc(id(), "Harness id, e.g. codex"),
        "model": desc(id(), "Catalog model id; absent: the harness's default"),
        "reasoningEffort": desc(id(), "Absent: default"),
    });
    strict(props, &["provider"])
}

fn post_schema() -> Value {
    let channel = any_of(vec![
        obj(json!({ "id": id() }), &["id"]),
        desc(
            obj(json!({ "direct": { "type": "array", "items": id() } }), &["direct"]),
            "Buddy ids or 'owner'; you are always in it, so [] is you alone",
        ),
        obj(json!({ "task": id() }), &["task"]),
        obj(json!({ "request": id(), "to": { "enum": ["worker", "parent"] } }), &["request", "to"]),
    ]);
    let props = json!({
        "channel": channel,
        "answers": desc(id(), "A request id; not with channel"),
        "body": desc(bounded(1, 32_000), "Exact @Name mentions; see `mentioned`"),
        "kind": { "type": "string", "enum": ["inform", "request"], "default": "inform" },
        "replyToId": string(),
        "taskId": string(),
        "purpose": bounded(0, 200),
        "worker": desc(worker_schema(), "kind 'request' only: run on this model"),
        "evidence": { "type": "array", "items": bounded(1, 4000), "maxItems": 32, "default": [] },
        "key": key_schema(),
    });
    obj(props, &["body", "key"])
}

fn channel_schema() -> Value {
    let action = any_of(vec![
        act("create", json!({ "name": bounded(1, 80), "purpose": bounded(1, 500) }), &["name", "purpose"]),
        act("rename", json!({ "channelId": id(), "name": bounded(1, 80) }), &["channelId", "name"]),
        act("archive", json!({ "channelId": id() }), &["channelId"]),
        act("restore", json!({ "channelId": id() }), &["channelId"]),
    ]);
    obj(json!({ "action": action, "key": key_schema() }), &["action", "key"])
}

fn channel_read_schema() -> Value {
    let wait = json!({ "type": "number", "minimum": 0, "maximum": FOLLOW_WAIT_MAX_S, "default": FOLLOW_WAIT_DEFAULT_S });
    let follow = desc(
        any_of(vec![obj(json!({ "wait": wait }), &[]), json!({ "const": false })]),
        "Subscribe: later posts by others here start THIS conversation's next turn. Returns unread posts now or within `wait` s (≤30). false unsubscribes.",
    );
    let search = obj(
        json!({
            "text": bounded(1, 200),
            "channels": desc(json!({ "type": "array", "items": id(), "maxItems": 20 }), "ids or public names"),
            "from": desc(json!({ "type": "array", "items": id(), "maxItems": 20 }), "buddy ids or 'owner'"),
            "after": desc(string(), "YYYY-MM-DD or RFC 3339, inclusive"),
            "before": desc(string(), "YYYY-MM-DD or RFC 3339, exclusive"),
            "inThread": desc(string(), "root post id"),
        }),
        &["text"],
    );
    let read = any_of(vec![
        obj(json!({ "channelId": id() }), &["channelId"]),
        obj(json!({ "threadId": id(), "follow": follow }), &["threadId"]),
        obj(json!({ "search": search }), &["search"]),
    ]);
    let props = json!({
        "read": read,
        "before": obj(json!({ "ord": string() }), &["ord"]),
        "limit": { "type": "integer", "minimum": 1, "maximum": 100, "default": 30 },
    });
    obj(props, &["read"])
}

fn tasks_schema() -> Value {
    let include = json!({ "type": "string", "enum": ["open", "all"], "default": "open" });
    let action = any_of(vec![
        act("list", json!({ "scope": scope_schema(), "include": include }), &["scope"]),
        act("get", json!({ "taskId": id() }), &["taskId"]),
    ]);
    obj(json!({ "action": action }), &["action"])
}

fn task_write_schema() -> Value {
    let changes = obj(
        json!({
            "title": string(),
            "doneCriteria": string(),
            "status": { "type": "string", "enum": ["open", "in_progress", "blocked", "review", "done", "cancelled"] },
            "nextAction": string(),
            "blockedReason": string(),
            "evidence": { "type": "array", "items": string() },
            "paused": { "type": "boolean" },
            "position": { "type": "integer" },
            "pin": { "type": "integer", "minimum": 0 },
            "ownerId": string(),
            "parentId": nullable(),
        }),
        &[],
    );
    let write = any_of(vec![
        act(
            "create",
            json!({
                "ownerId": desc(string(), "Default: you"),
                "parentId": string(),
                "title": bounded(1, 300),
                "doneCriteria": bounded(1, 4000),
            }),
            &["title", "doneCriteria"],
        ),
        act(
            "update",
            json!({ "taskId": id(), "baseRevision": { "type": "integer", "minimum": 1 }, "changes": changes }),
            &["taskId", "baseRevision", "changes"],
        ),
    ]);
    obj(json!({ "write": write, "key": key_schema() }), &["write", "key"])
}

fn doc_schema(write: bool) -> Value {
    let mut props = json!({
        "buddyId": desc(string(), "Default: you"),
        "kind": { "type": "string", "enum": ["soul", "working", "long_term", "shared"] },
        "scope": desc(json!({ "type": "string", "enum": ["buddy", "workspace"], "default": "buddy" }), "'workspace' for a shared doc"),
        "name": string(),
    });
    if !write {
        return obj(props, &["kind"]);
    }
    props["content"] = bounded(0, 40_000);
    props["baseRevision"] = desc(
        json!({ "type": "integer", "minimum": 0 }),
        "The revision you read (0 = new); a stale write conflicts: re-read",
    );
    props["reason"] = bounded(1, 2000);
    props["key"] = key_schema();
    obj(props, &["kind", "content", "baseRevision", "reason", "key"])
}

fn runs_schema() -> Value {
    let action = any_of(vec![
        act("list", json!({ "scope": scope_schema() }), &["scope"]),
        act("get", json!({ "runId": id(), "tail": { "type": "integer", "minimum": 1, "maximum": TAIL_MAX } }), &["runId"]),
        act("cancel", json!({ "runId": id() }), &["runId"]),
        act(
            "retry",
            json!({ "runId": id(), "worker": desc(worker_schema(), "Absent: same as the failed run"), "key": key_schema() }),
            &["runId", "key"],
        ),
    ]);
    obj(json!({ "action": action }), &["action"])
}

fn schedule_schema() -> Value {
    let put = json!({
        "taskId": id(),
        "name": bounded(1, 120),
        "cron": id(),
        "timezone": id(),
        "prompt": bounded(1, 16_000),
        "enabled": { "type": "boolean" },
        "id": desc(string(), "Absent: create"),
        "buddyId": string(),
        "key": key_schema(),
    });
    let action = any_of(vec![
        act("list", json!({ "scope": scope_schema() }), &["scope"]),
        act("put", put, &["name", "cron", "timezone", "prompt", "enabled", "key"]),
    ]);
    obj(json!({ "action": action }), &["action"])
}

fn team_schema() -> Value {
    let target = any_of(vec![
        strict(json!({ "buddyId": id() }), &["buddyId"]),
        strict(json!({ "workspace": id() }), &["workspace"]),
    ]);
    let action = any_of(vec![
        act("list", json!({ "workspace": id() }), &[]),
        act("get", json!({ "target": target }), &["target"]),
    ]);
    obj(json!({ "action": desc(action, "Default: {kind:'list'}") }), &[])
}

fn team_admin_schema() -> Value {
    let profile = || desc(nullable(), "null: back to the default");
    let create = json!({
        "workspaceId": id(),
        "slug": { "type": "string", "pattern": "^[a-z0-9-]+$" },
        "name": id(),
        "role": id(),
        "managerId": nullable(),
        "provider": id(),
        "model": id(),
        "reasoningEffort": id(),
        "soul": desc(bounded(0, 10_000), "The new buddy's soul: its identity and role"),
    });
    let update = json!({
        "buddyId": id(),
        "name": id(),
        "role": id(),
        "managerId": desc(nullable(), "null: reports to nobody"),
        "provider": profile(),
        "model": profile(),
        "reasoningEffort": profile(),
        "maxActiveRuns": { "type": "integer", "minimum": 1 },
        "status": { "type": "string", "enum": ["active", "archived"] },
    });
    let change = any_of(vec![
        act("create", create, &["workspaceId", "slug", "name", "role"]),
        act("update", update, &["buddyId"]),
    ]);
    obj(json!({ "change": change, "key": key_schema() }), &["change", "key"])
}

// ---- tests ------------------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::ServerConfig;
    use axum::body::Body;
    use axum::http::Request;
    use http_body_util::BodyExt;
    use tower::ServiceExt;

    async fn test_state() -> (tempfile::TempDir, AppState) {
        let dir = tempfile::tempdir().expect("tempdir");
        let (data, buddies) = (dir.path().join("data"), dir.path().join("buddies"));
        let config = ServerConfig {
            host: "127.0.0.1".into(),
            port: 0,
            buddies_db: buddies.join("buddies-v3.sqlite"),
            records_db: data.join("records-v1.sqlite"),
            ingest_db: data.join("ingest-v1.sqlite"),
            attempts_db: data.join("attempts-v1.sqlite"),
            uploads_dir: data.join("uploads"),
            executions_dir: data.join("executions"),
            client_dist: None,
            default_cwd: dir.path().to_path_buf(),
            execution_enabled: false,
            execution_disabled_reason: Some("test".into()),
            data_dir: data,
            buddies_home: buddies,
        };
        let state = crate::init_state(config).await.expect("state");
        (dir, state)
    }

    fn worker_role() -> TurnGrantRole {
        TurnGrantRole::Buddy {
            buddy_id: "buddy_a".into(),
            workspace_id: "ws_a".into(),
            conversation_id: "conv_a".into(),
            run_id: None,
            subscribes_self: true,
        }
    }

    async fn send(state: &AppState, token: Option<&str>, body: &str) -> (StatusCode, Value) {
        let mut req = Request::builder().method("POST").uri("/mcp").header("content-type", "application/json");
        if let Some(token) = token {
            req = req.header("authorization", format!("Bearer {token}"));
        }
        let res = router(state.clone()).oneshot(req.body(Body::from(body.to_string())).unwrap()).await.unwrap();
        let status = res.status();
        let bytes = res.into_body().collect().await.unwrap().to_bytes();
        (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
    }

    async fn rpc(state: &AppState, token: &str, method: &str, params: Value) -> Value {
        let body = json!({ "jsonrpc": "2.0", "id": 7, "method": method, "params": params }).to_string();
        let (status, reply) = send(state, Some(token), &body).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(reply["id"], 7);
        reply
    }

    fn tool_names(reply: &Value) -> Vec<String> {
        let tools = reply["result"]["tools"].as_array().expect("tools");
        tools.iter().map(|t| t["name"].as_str().unwrap().to_string()).collect()
    }

    #[test]
    fn grants_issue_lookup_revoke() {
        let grants = GrantStore::new();
        let a = grants.issue(worker_role());
        let b = grants.issue(TurnGrantRole::Builder { conversation_id: "conv_b".into() });
        assert_ne!(a.token, b.token);
        assert_eq!(a.actor, Actor::Buddy { id: "buddy_a".into() });
        assert_eq!(b.actor, Actor::Owner);
        assert_eq!(grants.active_count(), 2);
        assert!(grants.lookup(&a.token).is_some());
        grants.revoke(&a.token);
        assert!(grants.lookup(&a.token).is_none());
        assert_eq!(grants.active_count(), 1);
    }

    #[tokio::test]
    async fn missing_unknown_or_revoked_bearer_is_401() {
        let (_dir, state) = test_state().await;
        let ping = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
        assert_eq!(send(&state, None, ping).await.0, StatusCode::UNAUTHORIZED);
        assert_eq!(send(&state, Some("gr_forged"), ping).await.0, StatusCode::UNAUTHORIZED);
        let grant = state.grants.issue(worker_role());
        assert_eq!(send(&state, Some(&grant.token), ping).await.0, StatusCode::OK);
        state.grants.revoke(&grant.token);
        assert_eq!(send(&state, Some(&grant.token), ping).await.0, StatusCode::UNAUTHORIZED);
    }

    #[tokio::test]
    async fn initialize_and_notifications() {
        let (_dir, state) = test_state().await;
        let grant = state.grants.issue(worker_role());
        let reply = rpc(&state, &grant.token, "initialize", json!({ "protocolVersion": PROTOCOL_VERSION })).await;
        assert_eq!(reply["result"]["protocolVersion"], PROTOCOL_VERSION);
        assert_eq!(reply["result"]["serverInfo"]["name"], MCP_SERVER_NAME);
        assert!(reply["result"]["capabilities"]["tools"].is_object());
        let note = r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#;
        assert_eq!(send(&state, Some(&grant.token), note).await.0, StatusCode::ACCEPTED);
    }

    #[tokio::test]
    async fn tools_list_follows_the_grant_role() {
        let (_dir, state) = test_state().await;
        let worker = state.grants.issue(worker_role());
        let names = tool_names(&rpc(&state, &worker.token, "tools/list", json!({})).await);
        for name in ["post", "inbox", "channel", "channel_read", "tasks", "task_write", "doc_read", "doc_write", "runs", "schedule", "team"] {
            assert!(names.iter().any(|n| n == name), "worker misses {name}");
        }
        assert!(!names.iter().any(|n| n == "team_admin"), "a Buddy-authored turn never sees team_admin");

        let builder = state.grants.issue(TurnGrantRole::Builder { conversation_id: "conv_b".into() });
        let reply = rpc(&state, &builder.token, "tools/list", json!({})).await;
        let mut names = tool_names(&reply);
        names.sort();
        assert_eq!(names, ["task_write", "tasks", "team", "team_admin"]);
        for tool in reply["result"]["tools"].as_array().unwrap() {
            assert_eq!(tool["inputSchema"]["type"], "object", "{}", tool["name"]);
            assert!(tool["description"].as_str().is_some_and(|d| !d.is_empty()));
        }
    }

    #[test]
    fn every_schema_is_an_object_and_names_are_unique_per_audience() {
        for who in [WORKER, OWNER, BUILDER] {
            let mut names: Vec<_> = TOOLS.iter().filter(|t| t.audience & who != 0).map(|t| t.name).collect();
            let all = names.len();
            names.sort();
            names.dedup();
            assert_eq!(names.len(), all, "duplicate tool name for audience {who}");
        }
        for tool in TOOLS {
            assert_eq!((tool.schema)()["type"], "object", "{}", tool.name);
        }
    }

    #[tokio::test]
    async fn json_rpc_errors_are_formatted() {
        let (_dir, state) = test_state().await;
        let grant = state.grants.issue(worker_role());
        let reply = rpc(&state, &grant.token, "resources/list", json!({})).await;
        assert_eq!(reply["error"]["code"], METHOD_NOT_FOUND);
        assert_eq!(reply["jsonrpc"], "2.0");

        let (status, reply) = send(&state, Some(&grant.token), "{not json").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(reply["error"]["code"], PARSE_ERROR);
        assert_eq!(reply["id"], Value::Null);

        let (_, reply) = send(&state, Some(&grant.token), r#"{"id":3,"method":"ping"}"#).await;
        assert_eq!(reply["error"]["code"], INVALID_REQUEST);

        let reply = rpc(&state, &grant.token, "tools/call", json!({})).await;
        assert_eq!(reply["error"]["code"], INVALID_PARAMS);
    }

    #[tokio::test]
    async fn tool_failures_are_results_not_rpc_errors() {
        let (_dir, state) = test_state().await;
        let builder = state.grants.issue(TurnGrantRole::Builder { conversation_id: "conv_b".into() });
        let call = |name: &str, args: Value| json!({ "name": name, "arguments": args });

        let denied = rpc(&state, &builder.token, "tools/call", call("post", json!({}))).await;
        assert_eq!(denied["result"]["isError"], true);
        let message = denied["result"]["content"][0]["text"].as_str().unwrap();
        assert!(message.starts_with("[denied] post"), "{message}");

        let retired = rpc(&state, &builder.token, "tools/call", call("oompa", json!({}))).await;
        assert!(retired["result"]["content"][0]["text"].as_str().unwrap().starts_with("[retired] oompa"));

        let invalid = rpc(&state, &builder.token, "tools/call", call("tasks", json!({ "action": { "kind": "nope" } }))).await;
        assert_eq!(invalid["result"]["isError"], true);
        assert!(invalid["result"]["content"][0]["text"].as_str().unwrap().starts_with("[invalid]"));

        let listed = rpc(&state, &builder.token, "tools/call", call("team", json!({}))).await;
        assert!(listed["result"]["isError"].is_null(), "{listed}");
        let body: Value = serde_json::from_str(listed["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
        assert!(body["workspaces"].is_array() && body["buddies"].is_array());
    }

    #[test]
    fn task_changes_classify_parent_id() {
        let top = task_changes(json!({ "parentId": null }).as_object().unwrap().clone()).unwrap();
        assert_eq!(top.parent, Some(ParentRef::Top));
        let under = task_changes(json!({ "parentId": "task_1", "title": "x" }).as_object().unwrap().clone()).unwrap();
        assert_eq!(under.parent, Some(ParentRef::Task { id: "task_1".into() }));
        assert_eq!(under.title.as_deref(), Some("x"));
        let unchanged = task_changes(Map::new()).unwrap();
        assert_eq!(unchanged.parent, None);
        let too_long = json!({ "evidence": ["x".repeat(EVIDENCE_MAX_CHARS + 1)] });
        assert!(task_changes(too_long.as_object().unwrap().clone()).is_err());
    }
}
