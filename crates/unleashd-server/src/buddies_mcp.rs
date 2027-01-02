//! Loopback Buddy MCP endpoint + turn capability grants (port of `server/src/buddies/mcp.ts`,
//! `grants.ts`, `tool-views.ts` and the `expedition` tool of `server/src/expedition/buddies.ts`).
//!
//! The endpoint listens on its OWN loopback port: a turn's bearer is not the owner secret and never
//! reaches the owner routes, and the owner secret never reaches a turn. Each turn holds one grant,
//! revoked at settle (the token is readable by the agent's shell). The port is remembered per
//! install and a journaled turn's grant survives a restart by hash (`bind_endpoint`, `SealedRole`).
//!
//! Transport: MCP Streamable HTTP, stateless, JSON responses only (no SSE stream, no session id).
//! Tool visibility is presentation only: the crate's `authorize` decides every call.
//!
//! The memory reviewer holds its own narrow grant (`TurnGrantRole::Reviewer`), at most
//! `REVIEWER_CALL_CAP` calls: doc_read of its Buddy's memory and, by `ReviewMode`, doc_write of
//! working (the after-turn review appends) or of long_term (the refine replaces it).
//!
//! Not ported here: @Name body rewriting (`buddies_mentions` owns
//! mentions) and the native-hook endpoints.

// Pattern: capability-grants (docs/patterns.md#capability-grants)

use crate::buddies_policy as policy;
use crate::error::{ApiError, ApiResult};
use crate::events::{BuddyEvent, ChannelThreads};
use crate::expedition;
use crate::state::AppState;
use axum::Router;
use axum::body::Bytes;
use axum::extract::State;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::http::{HeaderMap, StatusCode, header};
use axum::response::{IntoResponse, Response};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use unleashd_buddies::docs::{entries, join_entries};
use unleashd_buddies::posts::POST_BODY_MAX_CHARS;
use unleashd_buddies::types::{
    Actor, AddressedMessage, AnswerInput, BuddyChanges, BuddyCreate, BuddyStatus, BuddyUpdate, ChannelInput, ChannelKind, ChannelRef,
    Cursor, DocKind, DocRef, DocScope, DocWrite, ListScope, ManagerRef, Mention, Post, PostInput, PostKind, PostQuery, PromptDelivery,
    RequestEndpoint, Run, RunConfig, RunInput, RunStatus, ScheduleInput, SearchQuery, Steering, SteeringBoundary, TaskQuery, TaskStatus,
    TaskWrite, Workspace,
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
    // Fix-guard (2026-12-15 memory audit, Rust port table): the reviewer ran on a full Buddy grant
    // and could post, write tasks and start workers. Node's `role: 'reviewer'` is back: its own
    // working and long-term memory only. Guard: `the_reviewer_grant_reads_and_writes_only_its_memory`.
    /// The memory reviewer of one Buddy: doc_read of its working and long-term memory and soul,
    /// doc_write of the one memory doc its `ReviewMode` owns, nothing else, at most
    /// `REVIEWER_CALL_CAP` calls.
    Reviewer {
        buddy_id: String,
        workspace_id: String,
        /// The review and rung this grant serves: it scopes the reviewer's idempotency keys.
        review: String,
        usage: Arc<ReviewerUsage>,
        mode: ReviewMode,
    },
    /// An ephemeral Buddy turn inside an expedition: `post` and `channel_read` on its expedition's
    /// `expedition-<id>` shared channel only, nothing else.
    ExpeditionWorker {
        buddy_id: String,
        workspace_id: String,
        channel_id: String,
        expedition_id: String,
    },
}

/// What a reviewer may write. Working memory is a FIFO nobody curates; long-term memory is the
/// half a model refines (docs/patterns.md#fifo-working-memory).
#[derive(Debug, Clone)]
pub enum ReviewMode {
    /// After a turn: append to working what the turn left out. long_term is not written. `since`
    /// is the working revision when the review began (`unseen_entries`).
    Turn { since: i64 },
    /// Refine: replace long_term. `owner_lines` are the open `OWNER:` questions of the current
    /// long_term and the evicted batch; a write that loses one is refused.
    Refine { owner_lines: Vec<String> },
}

/// A memory review's tool calls are capped (memory-review-tools.ts `MAX_TOOL_CALLS`).
pub const REVIEWER_CALL_CAP: u32 = 32;

/// What a reviewer's grant did: the evidence a review read memory (`buddies_memory` decides
/// completeness from it; the CLI's exit status proves nothing).
#[derive(Debug, Default)]
pub struct ReviewerUsage {
    pub calls: AtomicU32,
    pub read_working: AtomicBool,
    pub read_long_term: AtomicBool,
    pub writes: AtomicU32,
    /// Its last doc_write of the doc it owns was refused (over the cap, a placeholder, a conflict,
    /// a dropped owner question), so what it meant to save was not saved.
    pub write_refused: AtomicBool,
    /// Calls outside the grant: another tool, another Buddy's doc, soul or a shared doc.
    pub refused: AtomicU32,
    /// Tools the reviewer's read-only agy session asked for and the driver refused (written once,
    /// when the run ends): a refusal ends an agy turn silently, so the receipt must name it.
    pub denied: std::sync::Mutex<Vec<String>>,
}

impl ReviewerUsage {
    pub fn read_both(&self) -> bool {
        self.read_working.load(Ordering::SeqCst) && self.read_long_term.load(Ordering::SeqCst)
    }
}

/// The part of a grant a journaled turn carries across a backend restart (the reviewer's never:
/// it has no journal). Written next to the journal by `turns::run_turn`, read back by adoption.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum SealedRole {
    Buddy { buddy_id: String, workspace_id: String, conversation_id: String, run_id: Option<String>, subscribes_self: bool },
    Builder { conversation_id: String },
}

impl SealedRole {
    pub fn conversation_id(&self) -> &str {
        match self {
            Self::Buddy { conversation_id, .. } | Self::Builder { conversation_id } => conversation_id,
        }
    }

    pub fn role(self) -> TurnGrantRole {
        match self {
            Self::Buddy { buddy_id, workspace_id, conversation_id, run_id, subscribes_self } => {
                TurnGrantRole::Buddy { buddy_id, workspace_id, conversation_id, run_id, subscribes_self }
            }
            Self::Builder { conversation_id } => TurnGrantRole::Builder { conversation_id },
        }
    }
}

impl TurnGrantRole {
    /// `None` for the reviewer: its grant is never revived.
    pub fn sealed(&self) -> Option<SealedRole> {
        match self {
            Self::Buddy { buddy_id, workspace_id, conversation_id, run_id, subscribes_self } => Some(SealedRole::Buddy {
                buddy_id: buddy_id.clone(),
                workspace_id: workspace_id.clone(),
                conversation_id: conversation_id.clone(),
                run_id: run_id.clone(),
                subscribes_self: *subscribes_self,
            }),
            Self::Builder { conversation_id } => Some(SealedRole::Builder { conversation_id: conversation_id.clone() }),
            Self::Reviewer { .. } | Self::ExpeditionWorker { .. } => None,
        }
    }
}

/// What one turn may do here. `actor` is both author and principal: an owner-authored Buddy turn
/// carries `Actor::Owner` (and is shown `team_admin`); a Buddy-authored one never does.
#[derive(Debug, Clone)]
pub struct TurnGrant {
    pub token: String,
    pub actor: Actor,
    pub role: TurnGrantRole,
}

/// The store knows a bearer only by its SHA-256 (hex): the same form a journaled turn's grant file
/// keeps, so a restarted backend recognises a token it never saw (`revive`) without the token ever
/// touching disk. `TurnGrant.token` is set only on the value `issue` returns.
pub fn token_hash(token: &str) -> String {
    Sha256::digest(token.as_bytes()).iter().map(|byte| format!("{byte:02x}")).collect()
}

fn actor_of(role: &TurnGrantRole) -> Actor {
    match role {
        TurnGrantRole::Buddy { buddy_id, .. }
        | TurnGrantRole::Reviewer { buddy_id, .. }
        | TurnGrantRole::ExpeditionWorker { buddy_id, .. } => Actor::Buddy { id: buddy_id.clone() },
        TurnGrantRole::Builder { .. } => Actor::Owner,
    }
}

/// Loopback capability for one expedition host process (`bin/expedition.mjs`) to lease ephemeral
/// `buddy-<uuid>` turn grants on its `expedition-<id>` channel and archive the channel at settle.
#[derive(Debug, Clone)]
pub struct ExpeditionBoardAuth {
    pub expedition_id: String,
    pub workspace_id: String,
    pub channel_id: Option<String>,
}

#[derive(Default)]
pub struct GrantStore {
    /// token hash → grant.
    grants: Mutex<HashMap<String, TurnGrant>>,
    /// board secret hash → expedition board lease capability.
    boards: Mutex<HashMap<String, ExpeditionBoardAuth>>,
}

impl GrantStore {
    pub fn new() -> Self {
        Self::default()
    }

    // A poisoned lock only means a panic elsewhere mid-insert; the map itself stays valid.
    fn map(&self) -> MutexGuard<'_, HashMap<String, TurnGrant>> {
        self.grants.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn board_map(&self) -> MutexGuard<'_, HashMap<String, ExpeditionBoardAuth>> {
        self.boards.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn issue_board(&self, expedition_id: String, workspace_id: String) -> String {
        let secret = format!("eb_{}{}", uuid::Uuid::new_v4().simple(), uuid::Uuid::new_v4().simple());
        self.board_map().insert(token_hash(&secret), ExpeditionBoardAuth { expedition_id, workspace_id, channel_id: None });
        secret
    }

    pub fn lookup_board(&self, secret: &str) -> Option<ExpeditionBoardAuth> {
        self.board_map().get(&token_hash(secret)).cloned()
    }

    pub fn set_board_channel(&self, secret: &str, channel_id: String) {
        if let Some(entry) = self.board_map().get_mut(&token_hash(secret)) {
            entry.channel_id = Some(channel_id);
        }
    }

    pub fn revoke_board(&self, secret: &str) -> Option<ExpeditionBoardAuth> {
        self.board_map().remove(&token_hash(secret))
    }

    pub fn issue(&self, role: TurnGrantRole) -> TurnGrant {
        let token = format!("gr_{}{}", uuid::Uuid::new_v4().simple(), uuid::Uuid::new_v4().simple());
        let grant = TurnGrant { token: token.clone(), actor: actor_of(&role), role };
        self.map().insert(token_hash(&token), TurnGrant { token: String::new(), ..grant.clone() });
        grant
    }

    /// Give a LIVE journaled turn its grant back after a restart: the same role under the same
    /// bearer. The caller has checked the turn (journal, process, deadline, ids); nothing else calls this.
    pub fn revive(&self, hash: String, role: TurnGrantRole) {
        let grant = TurnGrant { token: String::new(), actor: actor_of(&role), role };
        self.map().insert(hash, grant);
    }

    pub fn lookup(&self, token: &str) -> Option<TurnGrant> {
        self.map().get(&token_hash(token)).cloned()
    }

    pub fn revoke(&self, token: &str) {
        self.revoke_hash(&token_hash(token));
    }

    pub fn revoke_hash(&self, hash: &str) {
        self.map().remove(hash);
    }

    /// A Buddy turn is live in this conversation (its grant is revoked at settle).
    pub fn is_live(&self, conversation_id: &str) -> bool {
        self.map().values().any(|g| matches!(&g.role, TurnGrantRole::Buddy { conversation_id: c, .. } if c == conversation_id))
    }

    pub fn active_count(&self) -> usize {
        self.map().len()
    }
}

// ---- server -----------------------------------------------------------------------------------

pub const MCP_SERVER_NAME: &str = "unleashd_buddy";
const PROTOCOL_VERSION: &str = "2025-03-26";

/// The endpoint's sockets, the first one the address new turns are given: this install's last port
/// (`<data dir>/buddy-mcp.json`), plus every port a grant file names, so each turn that outlived
/// its backend (its CLI configured with a URL at launch) finds the endpoint where it left it. A
/// taken port is skipped and said so. The grant files carry their own ports because the install's
/// port can move under them: a second backend on the same stores finds it taken and remembers its
/// own. A backend that may not execute (a copied store) adopts nothing, so it takes neither the
/// original's port nor its file.
/// Bound before adoption and served after it (`serve_endpoint`): a call that arrives while this
/// backend boots waits in the socket, where a 401 could make the CLI drop the server for good.
/// Incident 2026-12-15: a random port per boot left the owner's adopted codex turn calling a dead
/// URL ("Transport send error") for hours. Guard: tests/execution_adoption.rs.
pub async fn bind_endpoint(config: &crate::config::ServerConfig) -> ApiResult<Vec<tokio::net::TcpListener>> {
    let any = || tokio::net::TcpListener::bind("127.0.0.1:0");
    if !config.execution_enabled {
        return Ok(vec![any().await?]);
    }
    let file = config.data_dir.join("buddy-mcp.json");
    let remembered = std::fs::read(&file)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|v| v["port"].as_u64().and_then(|port| u16::try_from(port).ok()).filter(|port| *port > 0));
    let granted = crate::turns::granted_ports(&config.executions_dir).into_iter().filter(|port| Some(*port) != remembered);
    let mut listeners = Vec::new();
    for port in remembered.into_iter().chain(granted) {
        match tokio::net::TcpListener::bind(("127.0.0.1", port)).await {
            Ok(listener) => listeners.push(listener),
            Err(error) => tracing::warn!(port, %error, "[mcp] a previous endpoint port is taken"),
        }
    }
    if listeners.is_empty() {
        listeners.push(any().await?);
    }
    let port = listeners[0].local_addr()?.port();
    if remembered != Some(port)
        && let Err(error) = std::fs::write(&file, json!({ "port": port }).to_string())
    {
        tracing::warn!(%error, "[mcp] could not remember the endpoint port");
    }
    Ok(listeners)
}

/// Serve `/mcp` on the bound sockets for the backend's life.
pub fn serve_endpoint(listeners: Vec<tokio::net::TcpListener>, state: AppState) {
    let app = router(state);
    for listener in listeners {
        let app = app.clone();
        tokio::spawn(async move {
            if let Err(error) = axum::serve(listener, app).await {
                tracing::error!(%error, "buddies MCP server stopped");
            }
        });
    }
}

fn router(state: AppState) -> Router {
    let mcp = axum::routing::post(mcp_post).get(|| async { StatusCode::METHOD_NOT_ALLOWED }).delete(|| async { StatusCode::NO_CONTENT });
    Router::new()
        .route("/mcp", mcp)
        .route("/steer", axum::routing::get(steer))
        .route("/expedition/turn/open", axum::routing::post(expedition_turn_open))
        .route("/expedition/turn/close", axum::routing::post(expedition_turn_close))
        .route("/expedition/board/pause", axum::routing::post(expedition_board_pause))
        .route("/expedition/board/close", axum::routing::post(expedition_board_close))
        .with_state(state)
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
        "initialize" => {
            let mut info = json!({
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": { "tools": {} },
                "serverInfo": { "name": MCP_SERVER_NAME, "version": "1.0.0" },
            });
            // Direct chats send the owner's exact text, without a thread briefing.
            if matches!(grant.role, TurnGrantRole::Buddy { subscribes_self: false, .. }) {
                info["instructions"] = json!(policy::DELEGATION);
            }
            Ok(info)
        }
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": visible(grant).map(Tool::listing).collect::<Vec<_>>() })),
        "tools/call" => match params.get("name").and_then(Value::as_str) {
            Some(name) => Ok(call_tool(state, grant, name, params.get("arguments").cloned().unwrap_or(Value::Null)).await),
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
    let args = if args.is_null() { json!({}) } else { args };
    if let TurnGrantRole::Reviewer { buddy_id, workspace_id, review, usage, mode } = &grant.role {
        return reviewer_call(state, grant, (buddy_id, workspace_id, review), (usage, mode), name, args).await;
    }
    if let TurnGrantRole::ExpeditionWorker { buddy_id, workspace_id, channel_id, expedition_id } = &grant.role {
        return expedition_worker_call(state, grant, (buddy_id, workspace_id, channel_id, expedition_id), name, args).await;
    }
    let Some(tool) = visible(grant).find(|tool| tool.name == name) else {
        return tool_error(format!("[denied] {name} is not available to this turn"));
    };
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
        Err(error) => tool_error(format!("[{}] {error}", error.status_and_code().1)),
    }
}

// ---- tool table -------------------------------------------------------------------------------

const WORKER: u8 = 1; // a Buddy-authored seat
const OWNER: u8 = 2; // an owner-authored Buddy seat
const BUILDER: u8 = 4; // the Buddy Builder chat
const REVIEWER: u8 = 8; // the memory reviewer
const EXPEDITION_WORKER: u8 = 16; // an ephemeral expedition worker on its expedition-<id> board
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
        (TurnGrantRole::Reviewer { .. }, _) => REVIEWER,
        (TurnGrantRole::ExpeditionWorker { .. }, _) => EXPEDITION_WORKER,
        (TurnGrantRole::Buddy { .. }, Actor::Owner) => OWNER,
        (TurnGrantRole::Buddy { .. }, Actor::Buddy { .. }) => WORKER,
    }
}

fn visible(grant: &TurnGrant) -> impl Iterator<Item = &'static Tool> {
    let who = audience(grant);
    TOOLS.iter().filter(move |tool| tool.audience & who != 0)
}

/// The tool names and descriptions a Buddy turn (or the Builder chat) loads, as one JSON string:
/// what the context meter charges the turn for them (`toolManifest`).
pub fn tool_manifest(builder: bool) -> String {
    let who = if builder { BUILDER } else { WORKER };
    let tools: Vec<Value> = TOOLS
        .iter()
        .filter(|tool| tool.audience & who != 0)
        .map(|tool| json!({ "name": tool.name, "description": tool.description }))
        .collect();
    Value::Array(tools).to_string()
}

macro_rules! tool {
    ($name:literal, $audience:expr, $writes:literal, $schema:expr, $description:expr) => {
        Tool { name: $name, audience: $audience, writes: $writes, schema: $schema, description: $description }
    };
}

// Pattern: table-driven (docs/patterns.md#table-driven)
static TOOLS: &[Tool] = &[
    tool!(
        "post",
        SEAT | EXPEDITION_WORKER,
        true,
        post_schema,
        "Post to a channel, 1:1 DM ({direct:[id]}; groups go public) or task, or answer (`answers`). A DM request starts its recipient; a Buddy-DM inform is inert; public/task posts wake @mentions. {request:id,to:'worker'|'parent'} messages a live request's peer. Thread: replyToId; mention [@Name](buddy:<id>); media ![alt](/absolute/path)."
    ),
    tool!(
        "inbox",
        SEAT,
        false,
        || obj(json!({}), &[]),
        "Requests you owe, your open requests (clipped), channels with unread posts (readChannels counts the rest)."
    ),
    tool!("channel", SEAT, true, channel_schema, "Create a public channel, or rename, archive or restore one."),
    tool!(
        "channel_read",
        SEAT | EXPEDITION_WORKER,
        false,
        channel_read_schema,
        "Read a channel (newest first), a thread, or search every channel here; returns {posts, next} (page older: `next` as `before`). Search text: words (all match; stems and one typo count), \"phrase\", -excluded, OR, @Name (posts by that Buddy or @owner). Reading from the newest post marks it read."
    ),
    tool!(
        "tasks",
        SEAT | BUILDER,
        false,
        tasks_schema,
        "List tasks by {buddyId}, {taskId} (children) or {workspace}, or get one; include:'all' adds closed ones."
    ),
    tool!(
        "task_write",
        SEAT,
        true,
        task_write_schema,
        "Create or compare-and-swap update a task; pausing, cancelling or reassigning cancels queued runs. changes.pin: N>0 pins a top-level task on Home (lower first, max + 1 appends), 0 unpins. Comment with post {channel:{task}}."
    ),
    tool!(
        "task_write",
        BUILDER,
        true,
        task_write_schema,
        "Create a task (ownerId required), or compare-and-swap update one. Comments use post {channel:{task}}."
    ),
    tool!(
        "doc_read",
        SEAT | REVIEWER,
        false,
        || doc_schema(false),
        "Read soul, working or long-term memory, or a shared doc; returns the revision for doc_write. Notes are agent_notes/*.md files: use your own file tools."
    ),
    tool!(
        "doc_write",
        SEAT | REVIEWER,
        true,
        || doc_schema(true),
        "working (max 2,000 chars) is a FIFO: your content is APPENDED as its newest entries (top-level bullets with nested lines, or paragraphs; no baseRevision) and the oldest whole entries are evicted to fit. When two entries disagree the newest wins. soul, long_term (max 4,000: durable decisions, verified facts, pointers; the server refines it from what working evicts) and shared docs are replaced whole, compare-and-swap on baseRevision; text left out is gone, never \"preserved\". Long results, tables and derivations go in an agent_notes file; memory keeps a one-line pointer (path, commit SHA, task id). Check branch/commit/deploy claims with git first; give each number its source. Check-ins and task status go in posts and tasks, not memory. An open question for the owner is its own line `OWNER: ...`; the refine keeps it until answered (then write `OWNER (answered ...)`)."
    ),
    tool!(
        "runs",
        SEAT,
        true,
        runs_schema,
        "List runs by {buddyId}, {taskId} or {workspace} (live first, then ended in the last 12 h) as {runs, truncated}; rows give purpose, taskTitle, status, errorCode (lease_expired = the holder died mid-run), conversationId, waiting. get {tail:n} adds its last n assistant entries. Also cancel, or retry a failed or cancelled run (same input, optionally another `worker`; reopens the request it answers)."
    ),
    tool!(
        "schedule",
        SEAT,
        true,
        schedule_schema,
        "List schedules, or create/update one (cron + IANA timezone + prompt). A due slot posts in its thread and wakes you there."
    ),
    tool!("team", SEAT | BUILDER, false, team_schema, "List workspace and Buddy rows, or get one full workspace or Buddy."),
    tool!(
        "team_admin",
        OWNER | BUILDER,
        true,
        team_admin_schema,
        "Owner only: hire a buddy, or change one (profile, manager, model, limits, archive)."
    ),
    // Sent on every Buddy turn. `propose` is the only way a Buddy starts a run, and it only asks:
    // the owner approves from the chip it posts (a longer text must name what it buys).
    tool!(
        "expedition",
        SEAT,
        true,
        expedition_schema,
        "Expeditions: propose {file,at?:'base'} checks a plan (absolute file, or repo-relative with at:'base' to take the committed one) and asks the owner; nothing runs until they approve. list, status {id} read. Manager (or CLI chat) Buddy may pause|resume|continue|stop|rewrite|abort {id,key?,why}; edit plan.expedition.ts before rewrite.\nImport {workflow,agent,cmd,parallel,pipeline,file,ask,confirm} from 'expedition', zod for schemas. export default workflow({goal,leader?,repo?,base?,budget?,pools?,rules?,done?,contextFiles?,unkeyedContext?,cleanupWorktrees?,run:async()=>{...}}).\nagent(key,{by,brief,mode?:'read'|'write'|'code-only'|'verify',on?,reads?,locks?,contextFiles?,unkeyedContext?,returns?,web?,usd?,minutes?,retries?,judge?}); cmd(key,run,{on?,locks?,minutes?,retries?,returns?}); .try returns result union. Examples: docs/expeditions/examples/."
    ),
];

fn denied(name: &str) -> ApiError {
    ApiError::Forbidden(format!("{name} is not available to this turn"))
}

/// The one dispatcher: `visible` already admitted `name` for this grant's audience.
async fn dispatch(state: &AppState, grant: &TurnGrant, name: &str, args: Value) -> ApiResult<Value> {
    let actor = grant.actor.clone();
    let seat = Seat::of(grant);
    // The Builder (no seat) lists any workspace and names every task's owner.
    let (home, me) = (seat.as_ref().map(|s| s.workspace_id.clone()), seat.as_ref().map(|s| s.buddy_id.clone()));
    match name {
        "team" => return team(state, parse(args)?).await,
        "team_admin" => return team_admin(state, actor, parse(args)?).await,
        "tasks" => return tasks(state, actor, home, parse(args)?).await,
        "task_write" => return task_write(state, actor, me, parse(args)?).await,
        _ => {}
    }
    let Some(seat) = &seat else { return Err(denied(name)) };
    match name {
        "post" => post(state, seat, parse(args)?).await,
        "inbox" => inbox(state, seat).await,
        "channel" => channel(state, seat, parse(args)?).await,
        "channel_read" => channel_read(state, seat, parse(args)?).await,
        "doc_read" => doc_read(state, seat, parse(args)?).await,
        "doc_write" => doc_write(state, seat, parse(args)?, true).await,
        "runs" => runs(state, seat, parse(args)?).await,
        "schedule" => schedule(state, seat, parse(args)?).await,
        "expedition" => expedition(state, seat, parse(args)?).await,
        other => Err(denied(other)),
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
        let TurnGrantRole::Buddy { buddy_id, workspace_id, conversation_id, run_id, subscribes_self } = &grant.role else {
            return None;
        };
        Some(Seat {
            actor: grant.actor.clone(),
            buddy_id: buddy_id.clone(),
            workspace_id: workspace_id.clone(),
            conversation_id: conversation_id.clone(),
            run_id: run_id.clone(),
            subscribes_self: *subscribes_self,
        })
    }

    // Pattern: route-at-send (docs/patterns.md#route-at-send) — explicit return address for
    // requests (and expedition proposals): this conversation for thread seats/background turns, or
    // an owner chat's background branch so worker returns never interrupt the owner chat.
    async fn return_conversation(&self, state: &AppState) -> ApiResult<String> {
        if self.subscribes_self {
            return Ok(self.conversation_id.clone());
        }
        crate::buddies_channels::open_owner_branch(state, &self.buddy_id, &self.conversation_id).await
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

/// `{action}`: the argument shape of every multi-action tool.
#[derive(Deserialize)]
struct Act<T> {
    action: T,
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

/// A worker pick: an alias becomes its canonical catalog id, and a provider the catalog knows must
/// know the model. A provider outside the catalog passes through verbatim (the crate stores it).
fn worker_config(worker: Option<RunConfig>) -> ApiResult<Option<RunConfig>> {
    let Some(mut config) = worker else { return Ok(None) };
    if config.provider.trim().is_empty() {
        return Err(bad("worker provider is empty"));
    }
    if let (Some(model), Some(_)) = (config.model.as_deref(), crate::catalog::provider_entry(&config.provider)) {
        let canonical = crate::catalog::normalize_model_id(&config.provider, model);
        if !crate::catalog::is_model_valid(&config.provider, &canonical) {
            return Err(bad(format!("worker model {model} is not in the {} catalog", config.provider)));
        }
        config.model = Some(canonical);
    }
    Ok(Some(config))
}

// ---- views (tool-views.ts) --------------------------------------------------------------------

// Fix-guard: slim tool views (`tasks get` was 60-95k chars). Guard: buddies-v2 "slim read surface".
const PREVIEW_CHARS: usize = 300;
pub(crate) const ERROR_CHARS: usize = 500;
const TAIL_MAX: usize = 20;
const TAIL_TEXT_CHARS: usize = 600;
const TAIL_ARGS_CHARS: usize = 200;
const TAIL_ROWS_PER_ENTRY: usize = 4; // an assistant turn is text then a row per tool call
const PREVIEW_KEYS: &str = "id channelId author rootId replyToId taskId purpose request createdAt";

pub(crate) fn clip(s: &str, max: usize) -> String {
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
    Value::Object(keys.split(' ').filter_map(|k| row.get(k).filter(|v| !v.is_null()).map(|v| (k.to_string(), v.clone()))).collect())
}

/// `pick` over every row.
fn pick_all<T: serde::Serialize>(rows: &[T], keys: &str) -> ApiResult<Vec<Value>> {
    rows.iter().map(|row| Ok(pick(&to_json(row)?, keys))).collect()
}

fn post_preview(post: &Post, keys: &str) -> ApiResult<Value> {
    let mut view = pick(&to_json(post)?, keys);
    view["bodyChars"] = json!(post.body.chars().count());
    view["body"] = json!(clip(&post.body, PREVIEW_CHARS));
    Ok(view)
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
            ChannelArg::Direct { direct } => {
                ChannelRef::Direct { members: std::iter::once(author.clone()).chain(direct.iter().map(|m| Actor::from_key(m))).collect() }
            }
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
    len_in("body", &a.body, 1, POST_BODY_MAX_CHARS)?;
    if a.evidence.len() > 32 || a.evidence.iter().any(|e| e.is_empty() || e.chars().count() > 4000) {
        return Err(bad("evidence takes at most 32 entries of 1..=4000 characters"));
    }
    if let Some(purpose) = &a.purpose {
        len_in("purpose", purpose, 0, 200)?;
    }
    let key = idem_key(a.key)?;
    let actor = seat.actor.clone();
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
        let from = Some(seat.conversation_id.clone());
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
    // Only a Request (or messaging a request's worker from its parent) uses `return_conversation`
    // (opening an owner chat's background branch); plain posts keep `seat.conversation_id` as provenance.
    let needs_return = a.kind == PostKind::Request || matches!(target, ChannelRef::Request { to: RequestEndpoint::Worker, .. });
    let from = Some(match needs_return {
        true => seat.return_conversation(state).await?,
        false => seat.conversation_id.clone(),
    });
    let run_config = worker_config(a.worker)?;
    let parent_run = if a.kind == PostKind::Request { seat.run_id.clone() } else { None };
    let (kind, body) = (a.kind, a.body);
    let (sent, channel, receipt, mentioned) = state
        .buddies_write(move |s| {
            let channel = s.open_channel(&actor, target.clone())?;
            let (body, resolved_ids) = crate::buddies_mentions::resolve_post_mentions(s, &channel.workspace_id, &body)?;
            // A `{request, to}` message's receipt is its only delivery: it wakes no mention.
            let mentioned = match target {
                ChannelRef::Request { .. } => Vec::new(),
                ChannelRef::Id { .. } | ChannelRef::Direct { .. } | ChannelRef::Task { .. } => {
                    crate::buddies_mentions::compute_wakes(&channel, &actor, kind, &body, &resolved_ids)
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
                s.create_channel(&actor, ChannelInput { workspace_id, name: name.trim().into(), purpose: purpose.trim().into(), key })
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
    Search(SearchQuery),
}

fn classify_read(r: ReadArg) -> ApiResult<Read> {
    match (r.channel_id, r.thread_id, r.search) {
        (Some(channel_id), None, None) => Ok(Read::Channel(channel_id)),
        (None, Some(root), None) => Ok(Read::Thread(root)),
        (None, None, Some(q)) => {
            len_in("search.text", &q.text, 1, 200)?;
            if q.channels.len() > 20 || q.from.len() > 20 {
                return Err(bad("search.channels and search.from take at most 20 entries"));
            }
            let SearchArg { text, channels, from, after, before, in_thread } = q;
            Ok(Read::Search(SearchQuery { text, channels, from, after, before, in_thread }))
        }
        _ => Err(bad("read takes exactly one of {channelId}, {threadId}, {search}")),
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
            return to_json(&state.buddies_read(move |s| s.search_posts(&actor, &workspace, &q, before, limit)).await?);
        }
        Read::Channel(channel_id) => PostQuery::Channel { channel_id },
        Read::Thread(root_id) => PostQuery::Thread { root_id },
    };
    let seat = seat.clone();
    let page = state
        .buddies_write(move |s| {
            let page = s.list_posts(&actor, query.clone(), before.clone(), limit)?;
            // Move the read mark from the newest post; for a thread read, ONLY if this conversation
            // is that thread's own seat (peeking at a foreign thread must never fence its seat's
            // queued deliveries).
            if let (None, Some(newest)) = (&before, page.posts.first()) {
                match &query {
                    PostQuery::Channel { channel_id } => s.mark_read(&actor, channel_id, &newest.id)?,
                    PostQuery::Thread { root_id } => {
                        // A thread cursor belongs to the deterministic seat for that thread.
                        let own_thread = steered_thread(s, &seat)?.is_some_and(|t| t.root == *root_id);
                        if own_thread {
                            s.mark_thread_read(&actor, root_id, &newest.id)?;
                        }
                    }
                }
            }
            Ok(page)
        })
        .await?;
    to_json(&page)
}

// ---- tasks / task_write -----------------------------------------------------------------------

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
async fn tasks(state: &AppState, actor: Actor, home: Option<String>, a: Act<TasksAction>) -> ApiResult<Value> {
    match a.action {
        TasksAction::Get { task_id } => {
            let detail = state.buddies_write(move |s| s.task_detail(&actor, &task_id, 20)).await?;
            let mut task = detail.task;
            task.evidence = task.evidence.iter().map(|e| clip(e, crate::buddies_routes::EVIDENCE_MAX_CHARS)).collect();
            let children = pick_all(&detail.children, "id ownerId title status paused updatedAt")?;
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
            let mut list = state.buddies_read(move |s| s.list_tasks(query)).await?;
            list.retain(|t| include == Include::All || !matches!(t.status, TaskStatus::Done | TaskStatus::Cancelled));
            Ok(Value::Array(pick_all(&list, "id ownerId parentId title status paused pin updatedAt")?))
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
    Update { task_id: String, base_revision: i64, changes: crate::buddies_routes::TaskChangesBody },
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
            TaskWrite::Update { task_id, base_revision, changes: changes.into_changes()?, key }
        }
    };
    to_json(&state.buddies_write(move |s| s.upsert_task(&actor, write)).await?)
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
    /// Required except for working memory, which appends.
    base_revision: Option<i64>,
    reason: String,
    key: String,
}

fn doc_ref(seat: &Seat, doc: DocArg) -> DocRef {
    let scope = match doc.scope {
        DocAudience::Buddy => DocScope::Buddy,
        DocAudience::Workspace => DocScope::Workspace { workspace_id: seat.workspace_id.clone() },
    };
    DocRef { buddy_id: doc.buddy_id.unwrap_or_else(|| seat.buddy_id.clone()), scope, kind: doc.kind, name: doc.name.unwrap_or_default() }
}

async fn doc_read(state: &AppState, seat: &Seat, a: DocArg) -> ApiResult<Value> {
    let (actor, doc) = (seat.actor.clone(), doc_ref(seat, a));
    to_json(&state.buddies_read(move |s| s.read_doc(&actor, doc)).await?)
}

// Pattern: fifo-working-memory (docs/patterns.md#fifo-working-memory)
/// A doc_write. Working memory APPENDS (no base revision, the server evicts the oldest entries);
/// every other doc is replaced whole, compare-and-swap. A memory doc left past a refine trigger
/// wakes the refine (`buddies_memory::written`) unless `wake` is false (the refine's own write).
async fn doc_write(state: &AppState, seat: &Seat, a: DocWriteArgs, wake: bool) -> ApiResult<Value> {
    len_in("content", &a.content, 0, 40_000)?;
    len_in("reason", &a.reason, 1, 2000)?;
    let key = idem_key(a.key)?;
    let actor = seat.actor.clone();
    let appends =
        a.doc.kind == DocKind::Working && matches!(a.doc.scope, DocAudience::Buddy) && a.doc.name.as_deref().unwrap_or("").is_empty();
    let doc = doc_ref(seat, a.doc);
    let (written, evicted) = if appends {
        let (buddy_id, content, reason) = (doc.buddy_id.clone(), a.content, a.reason);
        let appended = state.buddies_write(move |s| s.append_working(&actor, &buddy_id, &content, &reason, &key)).await?;
        (appended.doc, Some(appended.evicted.len()))
    } else {
        let base_revision = match a.base_revision {
            Some(base) if base >= 0 => base,
            _ => return Err(bad("baseRevision must be 0 (new) or the revision you read")),
        };
        let input = DocWrite { doc, content: a.content, base_revision, reason: a.reason, key };
        (state.buddies_write(move |s| s.write_doc(&actor, input)).await?, None)
    };
    if wake {
        crate::buddies_memory::written(state, &written);
    }
    let mut view = to_json(&written)?;
    if let Some(evicted) = evicted {
        view["evictedEntries"] = json!(evicted);
    }
    Ok(view)
}

/// The entries of `content` that the Buddy's working memory has not held since revision `since`
/// (whitespace collapsed), joined; `None` when it held every one. What was evicted after `since`
/// counts: an earlier rung's append may already have been pushed out, and waits for the refine.
/// Content with no entry at all is returned as it is, for the append to refuse.
async fn unseen_entries(state: &AppState, seat: &Seat, content: &str, since: i64) -> ApiResult<Option<String>> {
    let added = entries(content.trim_start());
    if added.is_empty() {
        return Ok(Some(content.to_string()));
    }
    let actor = seat.actor.clone();
    let doc = DocRef { buddy_id: seat.buddy_id.clone(), scope: DocScope::Buddy, kind: DocKind::Working, name: String::new() };
    let (have, evicted) =
        state.buddies_read(move |s| Ok((s.read_doc(&actor, doc.clone())?, s.working_evictions(&actor, &doc.buddy_id, since)?))).await?;
    let collapse = |entry: &str| entry.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut seen: HashSet<String> =
        have.iter().flat_map(|d| entries(&d.content)).chain(evicted.into_iter().map(|e| e.entry)).map(|e| collapse(&e)).collect();
    let fresh: Vec<String> = added.into_iter().filter(|e| seen.insert(collapse(e))).collect();
    Ok((!fresh.is_empty()).then(|| join_entries(&fresh)))
}

/// One reviewer tool call: the call cap, then doc_read of its own Buddy's memory and doc_write of
/// the one doc its mode owns. Anything else is refused and counted (`ReviewerUsage::refused`).
async fn reviewer_call(
    state: &AppState,
    grant: &TurnGrant,
    (buddy_id, workspace_id, review): (&String, &String, &String),
    (usage, mode): (&ReviewerUsage, &ReviewMode),
    name: &str,
    args: Value,
) -> Value {
    if usage.calls.fetch_add(1, Ordering::SeqCst) >= REVIEWER_CALL_CAP {
        return tool_error(format!("[denied] this review's {REVIEWER_CALL_CAP}-call budget is spent: finish with your report"));
    }
    let seat = Seat {
        actor: grant.actor.clone(),
        buddy_id: buddy_id.clone(),
        workspace_id: workspace_id.clone(),
        conversation_id: String::new(),
        run_id: None,
        subscribes_self: true,
    };
    let refuse = |what: String| {
        usage.refused.fetch_add(1, Ordering::SeqCst);
        tool_error(format!("[denied] {what}: the memory reviewer reads and writes only its Buddy's working and long-term memory"))
    };
    // The Buddy's own doc of a kind (no other Buddy's, no shared or named doc).
    let own = |doc: &DocArg| {
        let mine = doc.buddy_id.as_ref().is_none_or(|id| id == buddy_id);
        let plain = matches!(doc.scope, DocAudience::Buddy) && doc.name.as_deref().unwrap_or("").is_empty();
        (mine && plain).then_some(doc.kind)
    };
    let memory = |kind: Option<DocKind>| kind.filter(|kind| matches!(kind, DocKind::Working | DocKind::LongTerm));
    let result = match name {
        // Fix-guard (2026-12-15 review): doc_read's description offers the soul, so a reviewer
        // reading its own Buddy's soul for context is in bounds; counting it as a refusal failed a
        // whole rung and re-ran the next model over memory the first had already rewritten.
        "doc_read" => match parse::<DocArg>(args) {
            Err(error) => Err(error),
            Ok(doc) => match own(&doc) {
                Some(DocKind::Soul) => doc_read(state, &seat, doc).await,
                Some(kind @ (DocKind::Working | DocKind::LongTerm)) => {
                    let read = doc_read(state, &seat, doc).await;
                    if read.is_ok() {
                        let flag = if kind == DocKind::Working { &usage.read_working } else { &usage.read_long_term };
                        flag.store(true, Ordering::SeqCst);
                    }
                    read
                }
                Some(DocKind::Shared) | None => return refuse(format!("doc_read of {}", doc.kind.as_str())),
            },
        },
        "doc_write" => match parse::<DocWriteArgs>(args) {
            Err(error) => {
                usage.write_refused.store(true, Ordering::SeqCst);
                Err(error)
            }
            Ok(mut write) => match memory(own(&write.doc)) {
                None => return refuse(format!("doc_write of {}", write.doc.kind.as_str())),
                // The other memory doc is the other half's: told why, not a breach of the grant.
                Some(kind)
                    if !matches!(
                        (mode, kind),
                        (ReviewMode::Turn { .. }, DocKind::Working) | (ReviewMode::Refine { .. }, DocKind::LongTerm)
                    ) =>
                {
                    return tool_error(match mode {
                        ReviewMode::Turn { .. } => "[long_term_is_refined] long_term is refined by the server from evicted working entries: append what the turn left out to working".into(),
                        ReviewMode::Refine { .. } => "[working_is_fifo] working is a FIFO the server trims: write long_term only".into(),
                    });
                }
                Some(kind) => {
                    usage.write_refused.store(true, Ordering::SeqCst); // until this write lands
                    // The refine's one server-checked rule: an open owner question survives it.
                    if let ReviewMode::Refine { owner_lines } = mode {
                        let lost = policy::lost_owner_lines(owner_lines, &write.content);
                        if !lost.is_empty() {
                            return tool_error(format!(
                                "[owner_line_dropped] this long_term loses recent unanswered owner question(s): {}. Keep each recent `OWNER:` line verbatim, or close it with `OWNER (answered ...)`, `OWNER (superseded ...)` or `OWNER (dismissed ...)` repeating the question",
                                lost.iter().map(|l| format!("{l:?}")).collect::<Vec<_>>().join(", ")
                            ));
                        }
                    }
                    // The revision ledger records the Buddy as author; the reason says who wrote it.
                    write.reason = format!("[memory review] {}", write.reason);
                    // Fix-guard (2026-12-15 review): the grant's actor is the Buddy, so a key a
                    // model reuses on every review ("memory-review-working") replayed or conflicted
                    // with an earlier review's write. Keys are scoped to this review and rung.
                    if !write.key.trim().is_empty() {
                        write.key = format!("{review}:{}", write.key.trim());
                    }
                    // Fix-guard (2026-12-16 follow-up): a rung that appended and then failed left the
                    // next rung (a fresh grant, so its keys differ) to append the same entries again.
                    // A turn review appends only entries working has not held since the review began.
                    // Guard: `a_turn_review_appends_only_entries_working_lacks`.
                    if let ReviewMode::Turn { since } = mode {
                        match unseen_entries(state, &seat, &write.content, *since).await {
                            Ok(Some(fresh)) => write.content = fresh,
                            Ok(None) => {
                                usage.write_refused.store(false, Ordering::SeqCst);
                                return json!({ "content": [text(json!({ "appended": 0, "note": "[already_present] working already holds, or held during this review, every entry: nothing to append" }).to_string())] });
                            }
                            Err(error) => return tool_error(format!("[{}] {error}", error.status_and_code().1)),
                        }
                    }
                    // The refine's own long_term write never wakes another refine.
                    let written = doc_write(state, &seat, write, kind == DocKind::Working).await;
                    if written.is_ok() {
                        usage.write_refused.store(false, Ordering::SeqCst);
                        usage.writes.fetch_add(1, Ordering::SeqCst);
                        state.notify_buddies_changed();
                    }
                    written
                }
            },
        },
        other => return refuse(other.to_string()),
    };
    match result {
        Ok(result) => json!({ "content": [text(result.to_string())] }),
        Err(error) => tool_error(format!("[{}] {error}", error.status_and_code().1)),
    }
}

// ---- runs / schedule --------------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
enum RunsAction {
    List { scope: ScopeArg },
    Get { run_id: String, tail: Option<usize> },
    Cancel { run_id: String },
    Retry { run_id: String, worker: Option<RunConfig>, key: String },
}

async fn runs(state: &AppState, seat: &Seat, a: Act<RunsAction>) -> ApiResult<Value> {
    let actor = seat.actor.clone();
    match a.action {
        RunsAction::List { scope } => {
            let scope = list_scope(scope, Some(seat.workspace_id.as_str()))?;
            let limit: usize = match scope {
                ListScope::Workspace { .. } => 100,
                ListScope::Buddy { .. } | ListScope::Task { .. } => 20,
            };
            let mut rows = state.buddies_read(move |s| s.list_run_rows(&actor, scope, limit as i64 + 1)).await?;
            let truncated = rows.len() > limit;
            rows.truncate(limit);
            for row in &mut rows {
                row.error = row.error.as_deref().map(|e| clip(e, ERROR_CHARS));
            }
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
            let tool = |p: &Value| {
                let args = p.get("input").cloned().unwrap_or(Value::Null).to_string();
                json!({ "name": p.get("name"), "args": clip(&args, TAIL_ARGS_CHARS) })
            };
            (text, parts.iter().filter(|p| p["t"] == "tool").map(tool).collect::<Vec<_>>())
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

async fn schedule(state: &AppState, seat: &Seat, a: Act<ScheduleAction>) -> ApiResult<Value> {
    match a.action {
        ScheduleAction::List { scope } => {
            let scope = list_scope(scope, Some(seat.workspace_id.as_str()))?;
            to_json(&state.buddies_read(move |s| s.list_schedules(scope)).await?)
        }
        ScheduleAction::Put { id, buddy_id, task_id, name, cron, timezone, prompt, enabled, key } => {
            len_in("name", &name, 1, 120)?;
            len_in("prompt", &prompt, 1, 16_000)?;
            let buddy_id = buddy_id.unwrap_or_else(|| seat.buddy_id.clone());
            let input = ScheduleInput { id, buddy_id, task_id, name, cron, timezone, prompt, enabled, key: idem_key(key)? };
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
                let missing = || CoreError::not_found("workspace", want.as_deref().unwrap_or_default());
                return Ok(serde_json::to_value(workspaces.into_iter().next().ok_or_else(missing)?)?);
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
        #[serde(default, deserialize_with = "crate::buddies_routes::nullable")]
        manager_id: Option<Option<String>>,
        #[serde(default, deserialize_with = "crate::buddies_routes::nullable")]
        provider: Option<Option<String>>,
        #[serde(default, deserialize_with = "crate::buddies_routes::nullable")]
        model: Option<Option<String>>,
        #[serde(default, deserialize_with = "crate::buddies_routes::nullable")]
        reasoning_effort: Option<Option<String>>,
        max_active_runs: Option<i64>,
        status: Option<BuddyStatus>,
    },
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
                manager: manager_id.map(crate::buddies_routes::manager_ref),
                provider: crate::buddies_routes::setting(provider),
                model: crate::buddies_routes::setting(model),
                reasoning_effort: crate::buddies_routes::setting(reasoning_effort),
                model_exact: None,
                max_active_runs,
                status,
            };
            let update = BuddyUpdate { buddy_id, changes, key };
            to_json(&state.buddies_write(move |s| s.update_buddy(&actor, update)).await?)
        }
        Change::Create { workspace_id, slug, name, role, manager_id, provider, model, reasoning_effort, soul } => {
            crate::buddies_routes::checked_slug(&slug)?;
            if let Some(soul) = &soul {
                len_in("soul", soul, 0, 10_000)?;
            }
            let soul_key = format!("{key}:soul");
            let input = BuddyCreate {
                workspace_id,
                slug,
                name,
                role,
                manager: crate::buddies_routes::manager_ref(manager_id),
                provider,
                model,
                reasoning_effort,
                key,
            };
            let buddy = state
                .buddies_write(move |s| {
                    let buddy = s.create_buddy(&actor, input)?;
                    if let Some(content) = soul.filter(|soul| !soul.is_empty()) {
                        let doc = DocRef { buddy_id: buddy.id.clone(), scope: DocScope::Buddy, kind: DocKind::Soul, name: String::new() };
                        s.write_doc(&actor, DocWrite { doc, content, base_revision: 0, reason: "hired".into(), key: soul_key })?;
                    }
                    Ok(buddy)
                })
                .await
                .map_err(crate::buddies_routes::slug_conflict)?;
            to_json(&buddy)
        }
    }
}

// ---- expedition (bridge to the standalone `bin/expedition.mjs` host) -------------------------

#[derive(Deserialize)]
#[serde(tag = "do", rename_all = "snake_case")]
enum ExpeditionAction {
    Propose {
        file: String,
        at: Option<String>,
    },
    List,
    Status {
        id: String,
    },
    Abort {
        id: String,
        key: String,
        why: String,
    },
    Continue {
        id: String,
        #[allow(dead_code)] // validated on input to match EXPEDITION_TOOL wire shape
        why: String,
    },
    Pause {
        id: String,
        why: String,
    },
    Resume {
        id: String,
        why: String,
    },
    Stop {
        id: String,
        why: String,
    },
    Rewrite {
        id: String,
        why: String,
    },
}

fn expedition_in_seat(row: &Value, seat: &Seat, workspaces: &[unleashd_buddies::types::Workspace]) -> bool {
    if expedition::resolved_workspace_id(row, workspaces) == Some(seat.workspace_id.as_str()) {
        return true;
    }
    // A CLI-started (`local`) run explicitly bound to this Buddy via owner chat stays visible even
    // if its repo sits outside every registered workspace folder.
    row["workspaceId"] == "local" && row["chat"]["buddyId"] == seat.buddy_id.as_str()
}

async fn find_workspace_expedition(state: &AppState, seat: &Seat, id: &str) -> ApiResult<Value> {
    let workspaces = state.buddies_read(|s| s.list_workspaces()).await?;
    expedition::views()
        .await?
        .into_iter()
        .find(|r| r["id"] == id && expedition_in_seat(r, seat, &workspaces))
        .ok_or_else(|| ApiError::NotFound("No expedition in this workspace".into()))
}

async fn authorize_expedition(state: &AppState, seat: &Seat, id: &str) -> ApiResult<Option<String>> {
    let view = find_workspace_expedition(state, seat, id).await?;
    if !view["proposal"].is_null() {
        return Ok(Some("Not started: only the owner decides on a proposal. To change the plan, propose it again.".into()));
    }
    // The CLI acts with the owner's authority, so the authority check is made here.
    // Managed runs belong strictly to their manager; CLI-started runs (no manager) grant action
    // authority to the owner-selected chat Buddy (`view["chat"]["buddyId"]`).
    let manager = view["managerId"].as_str().filter(|m| !m.is_empty());
    let allowed = match manager {
        Some(manager_id) => manager_id == seat.buddy_id.as_str(),
        None => view["chat"]["buddyId"].as_str() == Some(seat.buddy_id.as_str()),
    };
    if !allowed {
        let msg = if manager.is_some() { "Only the manager may act" } else { "Only the manager or owner-selected chat Buddy may act" };
        return Ok(Some(msg.into()));
    }
    expedition::execution_allowed(state)?;
    Ok(None)
}

async fn expedition(state: &AppState, seat: &Seat, a: Act<ExpeditionAction>) -> ApiResult<Value> {
    let issues = |message: String| Ok(json!({ "issues": [message] }));
    match a.action {
        // A Buddy only proposes: the plan is checked and the owner is asked; `run` is the owner's
        // route (`expedition::approve`), never a tool action.
        ExpeditionAction::Propose { file, at } => {
            let who = expedition::Proposer {
                actor: seat.actor.clone(),
                buddy_id: seat.buddy_id.clone(),
                workspace_id: seat.workspace_id.clone(),
                run_id: seat.run_id.clone(),
                conversation_id: seat.return_conversation(state).await?,
            };
            expedition::propose(state, who, file, at).await
        }
        ExpeditionAction::List => {
            let workspaces = state.buddies_read(|s| s.list_workspaces()).await?;
            let here = expedition::views().await?.into_iter().filter(|r| expedition_in_seat(r, seat, &workspaces)).collect();
            Ok(Value::Array(here))
        }
        ExpeditionAction::Status { id } => find_workspace_expedition(state, seat, &id).await,
        ExpeditionAction::Abort { id, key, why } => match authorize_expedition(state, seat, &id).await? {
            Some(msg) => issues(msg),
            None => expedition::call(&["abort", &id, &key, "--why", &why]).await?.or_else(issues),
        },
        ExpeditionAction::Pause { id, why } => match authorize_expedition(state, seat, &id).await? {
            Some(msg) => issues(msg),
            None => expedition::call(&["pause", &id, "--why", &why]).await?.or_else(issues),
        },
        ExpeditionAction::Resume { id, why } => match authorize_expedition(state, seat, &id).await? {
            Some(msg) => issues(msg),
            None => expedition::host(state, &id, Some(seat.workspace_id.as_str()), &["resume", &id, "--why", &why]).await,
        },
        ExpeditionAction::Stop { id, why } => match authorize_expedition(state, seat, &id).await? {
            Some(msg) => issues(msg),
            None => {
                let out = expedition::call(&["stop", &id, "--why", &why]).await?.or_else(issues)?;
                if out.get("issues").is_none() {
                    let _ = archive_expedition_board(state, &seat.workspace_id, &id).await;
                }
                Ok(out)
            }
        },
        // `run --id` with no plan boots the run and continues it when held.
        ExpeditionAction::Continue { id, .. } => match authorize_expedition(state, seat, &id).await? {
            Some(msg) => issues(msg),
            None => expedition::host(state, &id, Some(seat.workspace_id.as_str()), &["run", "--id", &id]).await,
        },
        ExpeditionAction::Rewrite { id, why } => match authorize_expedition(state, seat, &id).await? {
            Some(msg) => issues(msg),
            None => {
                // The CLI copies its argument over plan.expedition.ts: hand it a snapshot, never
                // the file itself (a copy onto itself can truncate it).
                let plan = expedition::folder(&id)?.join("plan.expedition.ts");
                let snapshot = std::env::temp_dir().join(format!("expedition-{id}-{}.ts", uuid::Uuid::new_v4().simple()));
                std::fs::copy(&plan, &snapshot).map_err(|e| bad(format!("cannot read {}: {e}", plan.display())))?;
                let snapshot = snapshot.to_string_lossy().into_owned();
                expedition::host(state, &id, Some(seat.workspace_id.as_str()), &["rewrite", &id, &snapshot, "--why", &why]).await
            }
        },
    }
}

// ---- expedition worker ephemeral board (MCP + loopback lease bridge) --------------------------

fn expedition_channel_name(expedition_id: &str) -> String {
    let suffix = expedition_id.strip_prefix("exp_").unwrap_or(expedition_id);
    let raw = format!("expedition-{suffix}");
    raw.chars().take(80).collect()
}

/// One ephemeral expedition worker MCP tool call: `post` and `channel_read` strictly scoped to its
/// own `expedition-<id>` channel, with zero Buddy wakes or cross-channel access.
async fn expedition_worker_call(
    state: &AppState,
    grant: &TurnGrant,
    (_buddy_id, workspace_id, channel_id, _expedition_id): (&String, &String, &String, &String),
    name: &str,
    args: Value,
) -> Value {
    let actor = grant.actor.clone();
    let result: ApiResult<Value> = match name {
        "post" => match parse::<PostArgs>(args) {
            Err(error) => Err(error),
            Ok(a) => {
                (async {
                    if a.answers.is_some() {
                        return Err(ApiError::Forbidden("expedition workers cannot answer Buddy requests".into()));
                    }
                    if a.kind != PostKind::Inform {
                        return Err(ApiError::Forbidden("expedition workers can only post inform messages".into()));
                    }
                    if a.worker.is_some() || a.task_id.is_some() {
                        return Err(ApiError::Forbidden("expedition workers cannot attach worker runs or taskIds".into()));
                    }
                    match a.channel {
                        None => {}
                        Some(ChannelArg::Id { ref id }) if id == channel_id => {}
                        Some(_) => {
                            return Err(ApiError::Forbidden(format!("expedition workers can only post to channel {channel_id}")));
                        }
                    }
                    len_in("body", &a.body, 1, POST_BODY_MAX_CHARS)?;
                    if a.evidence.len() > 32 || a.evidence.iter().any(|e| e.is_empty() || e.chars().count() > 4000) {
                        return Err(bad("evidence takes at most 32 entries of 1..=4000 characters"));
                    }
                    if let Some(purpose) = &a.purpose {
                        len_in("purpose", purpose, 0, 200)?;
                    }
                    let key = idem_key(a.key)?;
                    let target = ChannelRef::Id { id: channel_id.clone() };
                    let (sent, channel) = state
                        .buddies_write(move |s| {
                            let channel = s.open_channel(&actor, target.clone())?;
                            let input = PostInput {
                                kind: PostKind::Inform,
                                body: a.body,
                                purpose: a.purpose,
                                evidence: a.evidence,
                                reply_to_id: a.reply_to_id,
                                task_id: None,
                                from_conversation_id: None,
                                // Ephemeral expedition workers are driven by the expedition host; never wake Buddy runs.
                                mentions: Vec::new(),
                                run_config: None,
                                broadcast: false,
                                key,
                            };
                            let sent = s.write_post(&actor, target, input)?;
                            Ok((sent, channel))
                        })
                        .await?;
                    let mut view = to_json(&sent.post)?;
                    view["mentioned"] = json!([]);
                    if sent.created {
                        state.events.emit_buddy(BuddyEvent::Posted { post: sent.post, channel });
                        state.notify_buddies_changed();
                    }
                    Ok(view)
                })
                .await
            }
        },
        "channel_read" => match parse::<ChannelReadArgs>(args) {
            Err(error) => Err(error),
            Ok(a) => {
                (async {
                    if !(1..=100).contains(&a.limit) {
                        return Err(bad("limit must be 1..=100"));
                    }
                    let (limit, before) = (a.limit, a.before);
                    let allowed_channel = channel_id.clone();
                    match classify_read(a.read)? {
                        Read::Channel(id) if id == allowed_channel => {
                            let query = PostQuery::Channel { channel_id: id };
                            let page = state
                                .buddies_write(move |s| {
                                    let page = s.list_posts(&actor, query.clone(), before.clone(), limit)?;
                                    if let (None, Some(newest)) = (&before, page.posts.first()) {
                                        s.mark_read(&actor, &allowed_channel, &newest.id)?;
                                    }
                                    Ok(page)
                                })
                                .await?;
                            to_json(&page)
                        }
                        Read::Channel(_) => Err(ApiError::Forbidden(format!("expedition workers can only read channel {channel_id}"))),
                        Read::Thread(root_id) => {
                            let page = state
                                .buddies_write(move |s| {
                                    let root = s.get_post(&actor, &root_id)?;
                                    if root.channel_id != allowed_channel {
                                        return Err(CoreError::Denied(format!(
                                            "expedition workers can only read threads in channel {allowed_channel}"
                                        )));
                                    }
                                    s.list_posts(&actor, PostQuery::Thread { root_id }, before, limit)
                                })
                                .await?;
                            to_json(&page)
                        }
                        Read::Search(mut q) => {
                            if !q.channels.is_empty() && q.channels.iter().any(|c| c != &allowed_channel) {
                                return Err(ApiError::Forbidden(format!("expedition workers can only search channel {channel_id}")));
                            }
                            q.channels = vec![allowed_channel];
                            let workspace = workspace_id.clone();
                            to_json(&state.buddies_read(move |s| s.search_posts(&actor, &workspace, &q, before, limit)).await?)
                        }
                    }
                })
                .await
            }
        },
        other => Err(ApiError::Forbidden(format!("{other} is not available to an expedition worker"))),
    };
    match result {
        Ok(result) => json!({ "content": [text(result.to_string())] }),
        Err(error) => tool_error(format!("[{}] {error}", error.status_and_code().1)),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ExpeditionTurnOpenReq {
    step_key: String,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    provider: Option<String>,
    #[serde(default)]
    model: Option<String>,
}

async fn expedition_turn_open(State(state): State<AppState>, headers: HeaderMap, body: Bytes) -> Response {
    let Some(secret) = bearer(&headers) else {
        return (StatusCode::UNAUTHORIZED, "missing board bearer").into_response();
    };
    let Some(board) = state.grants.lookup_board(secret) else {
        return (StatusCode::UNAUTHORIZED, "unknown or revoked board bearer").into_response();
    };
    let req: ExpeditionTurnOpenReq = match serde_json::from_slice(&body) {
        Ok(r) => r,
        Err(e) => return (StatusCode::BAD_REQUEST, format!("invalid request: {e}")).into_response(),
    };
    let step_key = req.step_key.trim().to_string();
    if step_key.is_empty() || step_key.len() > 160 {
        return (StatusCode::BAD_REQUEST, "stepKey must be 1..=160 chars").into_response();
    }
    let channel_name = expedition_channel_name(&board.expedition_id);
    let short = uuid::Uuid::new_v4().simple().to_string()[..8].to_string();
    let buddy_slug = format!("buddy-{short}");
    let role_label = req.title.as_deref().map(str::trim).filter(|s| !s.is_empty()).unwrap_or(&step_key);
    let role = clip(&format!("Ephemeral expedition worker ({role_label})"), 200);
    let workspace_id = board.workspace_id.clone();
    let expedition_id = board.expedition_id.clone();
    let channel_name_w = channel_name.clone();
    let buddy_slug_w = buddy_slug.clone();
    let short_w = short.clone();
    let opened = state
        .buddies_write(move |s| {
            let mut ch = match s.create_channel(
                &Actor::Owner,
                ChannelInput {
                    workspace_id: workspace_id.clone(),
                    name: channel_name_w.clone(),
                    purpose: format!("Shared message board for expedition {expedition_id}"),
                    key: format!("expedition-board:{expedition_id}"),
                },
            ) {
                Ok(ch) => ch,
                Err(CoreError::ChannelNameTaken(_)) => {
                    let mut candidates: Vec<_> = s.inbox(&Actor::Owner, &workspace_id)?.channels.into_iter().map(|u| u.channel).collect();
                    candidates.extend(s.archived_channels(&Actor::Owner, &workspace_id)?);
                    candidates
                        .into_iter()
                        .find(|c| matches!(&c.kind, ChannelKind::Public { name, .. } if name == &channel_name_w))
                        .ok_or_else(|| CoreError::ChannelNameTaken(channel_name_w.clone()))?
                }
                Err(e) => return Err(e),
            };
            if ch.archived_at.is_some() {
                ch =
                    s.set_channel_archived(&Actor::Owner, &ch.id, false, &format!("expedition-board-restore:{expedition_id}:{short_w}"))?;
            }
            let buddy = s.create_buddy(
                &Actor::Owner,
                BuddyCreate {
                    workspace_id,
                    slug: buddy_slug_w.clone(),
                    name: buddy_slug_w,
                    role,
                    manager: ManagerRef::Nobody,
                    provider: req.provider,
                    model: req.model,
                    reasoning_effort: None,
                    key: format!("expedition-worker:{expedition_id}:{short_w}"),
                },
            )?;
            Ok((ch, buddy))
        })
        .await;
    let (channel, buddy) = match opened {
        Ok(pair) => pair,
        Err(error) => return error.into_response(),
    };
    state.grants.set_board_channel(secret, channel.id.clone());
    let grant = state.grants.issue(TurnGrantRole::ExpeditionWorker {
        buddy_id: buddy.id.clone(),
        workspace_id: board.workspace_id,
        channel_id: channel.id.clone(),
        expedition_id: board.expedition_id,
    });
    let port = state.mcp_addr.read().await.map(|a| a.port()).unwrap_or(0);
    let mcp_url = format!("http://127.0.0.1:{port}/mcp");
    state.notify_buddies_changed();
    axum::Json(json!({
        "mcpUrl": mcp_url,
        "bearer": grant.token,
        "buddyId": buddy.id,
        "buddyName": buddy_slug,
        "channelId": channel.id,
        "channelName": channel_name,
    }))
    .into_response()
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ExpeditionTurnCloseReq {
    bearer: String,
    buddy_id: String,
}

async fn expedition_turn_close(State(state): State<AppState>, headers: HeaderMap, body: Bytes) -> Response {
    let Some(secret) = bearer(&headers) else {
        return (StatusCode::UNAUTHORIZED, "missing board bearer").into_response();
    };
    let Some(board) = state.grants.lookup_board(secret) else {
        return (StatusCode::UNAUTHORIZED, "unknown or revoked board bearer").into_response();
    };
    let req: ExpeditionTurnCloseReq = match serde_json::from_slice(&body) {
        Ok(r) => r,
        Err(e) => return (StatusCode::BAD_REQUEST, format!("invalid request: {e}")).into_response(),
    };
    if let Some(grant) = state.grants.lookup(&req.bearer) {
        let owns = matches!(
            &grant.role,
            TurnGrantRole::ExpeditionWorker { expedition_id, buddy_id, .. }
            if expedition_id == &board.expedition_id && buddy_id == &req.buddy_id
        );
        if !owns {
            return (StatusCode::FORBIDDEN, "bearer does not belong to this expedition worker").into_response();
        }
        state.grants.revoke(&req.bearer);
    }
    let buddy_id = req.buddy_id.clone();
    let workspace_id = board.workspace_id.clone();
    let expedition_id = board.expedition_id.clone();
    let archived = state
        .buddies_write(move |s| {
            let buddy = s.get_buddy(&buddy_id)?;
            if buddy.workspace_id != workspace_id || !buddy.slug.starts_with("buddy-") {
                return Err(CoreError::Denied("not an ephemeral expedition buddy".into()));
            }
            if buddy.status != BuddyStatus::Archived {
                s.update_buddy(
                    &Actor::Owner,
                    BuddyUpdate {
                        buddy_id: buddy.id.clone(),
                        changes: BuddyChanges { status: Some(BuddyStatus::Archived), ..Default::default() },
                        key: format!("expedition-worker-close:{expedition_id}:{}", buddy.id),
                    },
                )?;
            }
            Ok(())
        })
        .await;
    if let Err(error) = archived {
        return error.into_response();
    }
    state.notify_buddies_changed();
    axum::Json(json!({ "ok": true })).into_response()
}

async fn archive_expedition_board(state: &AppState, workspace_id: &str, expedition_id: &str) -> ApiResult<Option<String>> {
    let channel_name = expedition_channel_name(expedition_id);
    let ws = workspace_id.to_string();
    let close_key = format!("expedition-board-close:{expedition_id}:{}", &uuid::Uuid::new_v4().simple().to_string()[..8]);
    let (channel_id, archived) = state
        .buddies_write(move |s| {
            let found = s
                .inbox(&Actor::Owner, &ws)?
                .channels
                .into_iter()
                .map(|u| u.channel)
                .find(|c| matches!(&c.kind, ChannelKind::Public { name, .. } if name == &channel_name));
            if let Some(ch) = found {
                if ch.archived_at.is_none() {
                    s.set_channel_archived(&Actor::Owner, &ch.id, true, &close_key)?;
                    return Ok((Some(ch.id), true));
                }
                return Ok((Some(ch.id), false));
            }
            Ok((None, false))
        })
        .await?;
    if archived {
        state.notify_buddies_changed();
    }
    Ok(channel_id)
}

/// Non-terminal pause: revoke the exiting host process's board secret without archiving the
/// `#expedition-<id>` channel so a later `resume` reattaches to the same board and message history.
async fn expedition_board_pause(State(state): State<AppState>, headers: HeaderMap) -> Response {
    let Some(secret) = bearer(&headers) else {
        return (StatusCode::UNAUTHORIZED, "missing board bearer").into_response();
    };
    let Some(board) = state.grants.revoke_board(secret) else {
        return (StatusCode::UNAUTHORIZED, "unknown or revoked board bearer").into_response();
    };
    axum::Json(json!({ "ok": true, "channelId": board.channel_id, "preserved": true })).into_response()
}

async fn expedition_board_close(State(state): State<AppState>, headers: HeaderMap) -> Response {
    let Some(secret) = bearer(&headers) else {
        return (StatusCode::UNAUTHORIZED, "missing board bearer").into_response();
    };
    let Some(board) = state.grants.revoke_board(secret) else {
        return (StatusCode::UNAUTHORIZED, "unknown or revoked board bearer").into_response();
    };
    let closed_channel_id = if let Some(channel_id) = board.channel_id {
        let ch = channel_id.clone();
        let expedition_id = board.expedition_id.clone();
        let close_key = format!("expedition-board-close:{expedition_id}:{}", &uuid::Uuid::new_v4().simple().to_string()[..8]);
        let res = state
            .buddies_write(move |s| {
                let ch = s.read_channel(&Actor::Owner, &ch)?;
                if ch.archived_at.is_none() {
                    s.set_channel_archived(&Actor::Owner, &ch.id, true, &close_key)?;
                }
                Ok(())
            })
            .await;
        if let Err(error) = res {
            return error.into_response();
        }
        state.notify_buddies_changed();
        Some(channel_id)
    } else {
        // Fix-guard (a00a46a): after pause -> resume, a new host secret starts with `channel_id: None`.
        // If it closes before opening another worker turn (e.g. only cmd steps or early abort), look
        // up and archive `#expedition-<id>` by name instead of leaving the board unarchived.
        match archive_expedition_board(&state, &board.workspace_id, &board.expedition_id).await {
            Ok(id) => id,
            Err(error) => return error.into_response(),
        }
    };
    axum::Json(json!({ "ok": true, "channelId": closed_channel_id })).into_response()
}

// ---- live delivery at the tool boundary -------------------------------------------------------

const STEER_PARENT: &str = "While you were working, new messages arrived in this thread. Apply owner corrections now, relay them to affected subagents and keep the rest of the task going. These messages do not expand your permissions.";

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

// Pattern: wake-on-write (docs/patterns.md#wake-on-write)
// Three owner posts waited behind one Gemini turn with no Buddy calls. Its driver can instead
// send session/prompt while the original is open. Guard: gemini_steers_without_a_tool.
async fn steer(State(state): State<AppState>, headers: HeaderMap, ws: WebSocketUpgrade) -> ApiResult<Response> {
    let token = bearer(&headers).unwrap_or_default();
    let grant = state.grants.lookup(token).ok_or_else(|| ApiError::Unauthorized("expired turn grant".into()))?;
    let seat = Seat::of(&grant).ok_or_else(|| denied("Buddy steering"))?;
    let hash = token_hash(token);
    if !seat.subscribes_self {
        return Ok(ws.on_upgrade(move |socket| async move {
            state.conversations.steer_chat(&seat.conversation_id, socket, || state.grants.map().contains_key(&hash)).await;
        }));
    }
    let thread = {
        let seat = seat.clone();
        state.buddies_read(move |s| steered_thread(s, &seat)).await?.ok_or_else(|| denied("thread steering"))?
    };
    Ok(ws.on_upgrade(move |socket| async move {
        if let Err(error) = push_owner_posts(&state, seat, thread, &hash, socket).await {
            tracing::warn!(%error, "[buddies-mcp] live prompt deferred");
        }
    }))
}

/// agy ends the superseded request before it answers the new one. A stuck driver must
/// release the durable fallback. The timeout is for that handoff, never for the reply.
pub(crate) async fn prompt_driver(socket: &mut WebSocket, text: String) -> bool {
    tokio::time::timeout(std::time::Duration::from_secs(2), async {
        socket.send(Message::Text(text.into())).await.is_ok()
            && matches!(socket.recv().await, Some(Ok(Message::Text(ack))) if ack == "accepted")
    })
    .await
    .unwrap_or(false)
}

/// Private driver connection. The grant supplies the thread and Buddy, never the caller. Subscribe
/// before checking the store so posts from startup, reconnect and an in-flight send all get a turn.
async fn push_owner_posts(state: &AppState, seat: Seat, thread: Steered, hash: &str, mut socket: WebSocket) -> ApiResult<()> {
    use tokio::sync::broadcast::error::RecvError;
    let mut events = state.events.subscribe_buddies();
    loop {
        if !state.grants.map().contains_key(hash) {
            return Ok(());
        }
        let (actor, run, root) = (seat.actor.clone(), thread.run_id.clone(), thread.root.clone());
        let boundary = SteeringBoundary::LivePrompt { mentioned_ids: policy::mentioned_ids };
        let taken = state.buddies_write(move |s| s.take_steering(&actor, &run, &root, boundary)).await?;
        if let Steering::Taken { posts, unshown } = taken {
            let through = posts.last().expect("nonempty steering page").ord.clone();
            let text = steering_text(&thread.root, &posts, unshown);
            // One outstanding page. A dropped connection cannot turn an earlier post into an answer.
            let result = if prompt_driver(&mut socket, text).await && state.grants.map().contains_key(hash) {
                PromptDelivery::Accepted
            } else {
                PromptDelivery::Disconnected
            };
            let (run, root) = (thread.run_id.clone(), thread.root.clone());
            state.buddies_write(move |s| s.finish_steering(&run, &root, &through, result)).await?;
            if result == PromptDelivery::Disconnected {
                return Ok(());
            }
            state.events.emit_buddy(BuddyEvent::ChannelChanged {
                channel_id: thread.channel_id.clone(),
                threads: ChannelThreads::one(thread.root.clone()),
            });
        }
        loop {
            tokio::select! {
                _ = socket.recv() => return Ok(()),
                event = events.recv() => match event {
                    Ok(BuddyEvent::Posted { post, .. }) if post.author == Actor::Owner && post.root() == thread.root => break,
                    Err(RecvError::Lagged(_)) => break,
                    Err(RecvError::Closed) => return Ok(()),
                    _ => {}
                }
            }
        }
    }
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
        let (at, body, id, channel) = (&post.created_at, &post.body, &post.id, &post.channel_id);
        lines.push(format!("[{at}] {who}: {body} ({id}, thread {root}, channel {channel}){}", policy::worker_return_address(post)));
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
                Some(t) => Ok(Some((s.take_steering(&seat.actor, &t.run_id, &t.root, SteeringBoundary::BuddyTool)?, t))),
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
            match s.take_pending_messages(&seat.conversation_id) {
                Ok(pending) if !pending.is_empty() => shown.insert(0, messages_text(&pending)),
                Ok(_) => {}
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

/// One variant of a sum type tagged by `tag` (`kind`, or `do` for expeditions).
fn tagged(tag: &str, name: &str, mut props: Value, required: &[&str]) -> Value {
    props[tag] = json!({ "const": name });
    let mut all = vec![tag];
    all.extend_from_slice(required);
    obj(props, &all)
}

fn act(kind: &str, props: Value, required: &[&str]) -> Value {
    tagged("kind", kind, props, required)
}

/// `{action: anyOf(variants)}`, the shape of every multi-action tool.
fn actions(variants: Vec<Value>) -> Value {
    obj(json!({ "action": any_of(variants) }), &["action"])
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

fn enum_of(values: &[&str]) -> Value {
    json!({ "type": "string", "enum": values })
}

fn int(min: i64) -> Value {
    json!({ "type": "integer", "minimum": min })
}

fn ids(max: usize) -> Value {
    json!({ "type": "array", "items": id(), "maxItems": max })
}

fn key_schema() -> Value {
    desc(bounded(1, 200), "A retried key replays the first result")
}

/// Exactly one of the named id fields.
fn one_of_ids(fields: &[&str]) -> Value {
    any_of(fields.iter().map(|&f| strict(json!({ f: id() }), &[f])).collect())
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
        "body": desc(bounded(1, POST_BODY_MAX_CHARS), "Exact @Name mentions; see `mentioned`"),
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
    let search = json!({
        "text": bounded(1, 200),
        "channels": desc(ids(20), "ids or public names"),
        "from": desc(ids(20), "buddy ids or 'owner'"),
        "after": desc(string(), "YYYY-MM-DD or RFC 3339, inclusive"),
        "before": desc(string(), "YYYY-MM-DD or RFC 3339, exclusive"),
        "inThread": desc(string(), "root post id"),
    });
    let read = any_of(vec![
        obj(json!({ "channelId": id() }), &["channelId"]),
        obj(json!({ "threadId": id() }), &["threadId"]),
        obj(json!({ "search": obj(search, &["text"]) }), &["search"]),
    ]);
    let limit = json!({ "type": "integer", "minimum": 1, "maximum": 100, "default": 30 });
    obj(json!({ "read": read, "before": obj(json!({ "ord": string() }), &["ord"]), "limit": limit }), &["read"])
}

fn tasks_schema() -> Value {
    let include = json!({ "type": "string", "enum": ["open", "all"], "default": "open" });
    actions(vec![
        act("list", json!({ "scope": one_of_ids(&["buddyId", "taskId", "workspace"]), "include": include }), &["scope"]),
        act("get", json!({ "taskId": id() }), &["taskId"]),
    ])
}

fn task_write_schema() -> Value {
    let changes = json!({
        "title": string(),
        "doneCriteria": string(),
        "status": enum_of(&["open", "in_progress", "blocked", "review", "done", "cancelled"]),
        "nextAction": string(),
        "blockedReason": string(),
        "evidence": { "type": "array", "items": string() },
        "paused": { "type": "boolean" },
        "position": { "type": "integer" },
        "pin": int(0),
        "ownerId": string(),
        "parentId": nullable(),
    });
    let create = json!({
        "ownerId": desc(string(), "Default: you"),
        "parentId": string(),
        "title": bounded(1, 300),
        "doneCriteria": bounded(1, 4000),
    });
    let write = any_of(vec![
        act("create", create, &["title", "doneCriteria"]),
        act(
            "update",
            json!({ "taskId": id(), "baseRevision": int(1), "changes": obj(changes, &[]) }),
            &["taskId", "baseRevision", "changes"],
        ),
    ]);
    obj(json!({ "write": write, "key": key_schema() }), &["write", "key"])
}

fn doc_schema(write: bool) -> Value {
    let mut props = json!({
        "buddyId": desc(string(), "Default: you"),
        "kind": enum_of(&["soul", "working", "long_term", "shared"]),
        "scope": desc(json!({ "type": "string", "enum": ["buddy", "workspace"], "default": "buddy" }), "'workspace' for a shared doc"),
        "name": string(),
    });
    if !write {
        return obj(props, &["kind"]);
    }
    props["content"] = bounded(0, 40_000);
    props["baseRevision"] =
        desc(int(0), "The revision you read (0 = new); a stale write conflicts: re-read. Not for working, which appends");
    props["reason"] = bounded(1, 2000);
    props["key"] = key_schema();
    obj(props, &["kind", "content", "reason", "key"])
}

fn runs_schema() -> Value {
    let tail = json!({ "type": "integer", "minimum": 1, "maximum": TAIL_MAX });
    let retry = json!({ "runId": id(), "worker": desc(worker_schema(), "Absent: same as the failed run"), "key": key_schema() });
    actions(vec![
        act("list", json!({ "scope": one_of_ids(&["buddyId", "taskId", "workspace"]) }), &["scope"]),
        act("get", json!({ "runId": id(), "tail": tail }), &["runId"]),
        act("cancel", json!({ "runId": id() }), &["runId"]),
        act("retry", retry, &["runId", "key"]),
    ])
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
    actions(vec![
        act("list", json!({ "scope": one_of_ids(&["buddyId", "taskId", "workspace"]) }), &["scope"]),
        act("put", put, &["name", "cron", "timezone", "prompt", "enabled", "key"]),
    ])
}

fn team_schema() -> Value {
    let action = any_of(vec![
        act("list", json!({ "workspace": id() }), &[]),
        act("get", json!({ "target": one_of_ids(&["buddyId", "workspace"]) }), &["target"]),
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
        "maxActiveRuns": int(1),
        "status": enum_of(&["active", "archived"]),
    });
    let change = any_of(vec![act("create", create, &["workspaceId", "slug", "name", "role"]), act("update", update, &["buddyId"])]);
    obj(json!({ "change": change, "key": key_schema() }), &["change", "key"])
}

fn expedition_schema() -> Value {
    let manage = |verb: &str| tagged("do", verb, json!({ "id": string(), "why": id() }), &["id", "why"]);
    actions(vec![
        tagged("do", "propose", json!({ "file": string(), "at": { "const": "base" } }), &["file"]),
        tagged("do", "list", json!({}), &[]),
        tagged("do", "status", json!({ "id": string() }), &["id"]),
        tagged("do", "abort", json!({ "id": string(), "key": id(), "why": id() }), &["id", "key", "why"]),
        manage("continue"),
        manage("pause"),
        manage("resume"),
        manage("stop"),
        manage("rewrite"),
    ])
}

// ---- tests ------------------------------------------------------------------------------------

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use axum::body::Body;
    use axum::http::Request;
    use http_body_util::BodyExt;
    use tower::ServiceExt;
    use unleashd_buddies::types::{ManagerRef, ParentRef, WorkspaceInput};

    pub(crate) async fn test_state() -> (tempfile::TempDir, AppState) {
        let dir = tempfile::tempdir().expect("tempdir");
        let state = crate::test_support::state_in(&dir).await;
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

    pub(crate) async fn rpc(state: &AppState, token: &str, method: &str, params: Value) -> Value {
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
        for name in [
            "post",
            "inbox",
            "channel",
            "channel_read",
            "tasks",
            "task_write",
            "doc_read",
            "doc_write",
            "runs",
            "schedule",
            "team",
            "expedition",
        ] {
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

    /// A workspace with two Buddies; returns their ids.
    async fn two_buddies(state: &AppState) -> (String, String, String) {
        state
            .buddies_write(|s| {
                let ws = s.create_workspace(
                    &Actor::Owner,
                    WorkspaceInput { repository_identity: None, name: "w".into(), root_path: "/tmp/w".into() },
                )?;
                let hire = |s: &mut Store, slug: &str| {
                    s.create_buddy(
                        &Actor::Owner,
                        BuddyCreate {
                            workspace_id: ws.id.clone(),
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
                let (a, b) = (hire(s, "a")?, hire(s, "b")?);
                Ok((ws.id, a.id, b.id))
            })
            .await
            .unwrap()
    }

    async fn call(state: &AppState, token: &str, name: &str, arguments: Value) -> Value {
        rpc(state, token, "tools/call", json!({ "name": name, "arguments": arguments })).await["result"].clone()
    }

    // 2026-12-16 follow-up: a rung that appended and then failed left the next rung to append the
    // same entries again (each rung is a fresh grant, so a reused key does not replay either).
    #[tokio::test]
    async fn a_turn_review_appends_only_entries_working_lacks() {
        let (_dir, state) = test_state().await;
        let (workspace_id, me, _other) = two_buddies(&state).await;
        let mut writes = Vec::new();
        for (rung, content) in ["- alpha\n- beta", "- beta\n- gamma\n- gamma", "- alpha  \n- gamma"].into_iter().enumerate() {
            let usage = Arc::new(ReviewerUsage::default());
            let grant = state.grants.issue(TurnGrantRole::Reviewer {
                buddy_id: me.clone(),
                workspace_id: workspace_id.clone(),
                review: format!("rv#{rung}"),
                usage: Arc::clone(&usage),
                mode: ReviewMode::Turn { since: 0 },
            });
            let reply =
                call(&state, &grant.token, "doc_write", json!({ "kind": "working", "content": content, "reason": "r", "key": "same" }))
                    .await;
            assert!(reply["isError"].is_null(), "{reply}");
            assert!(!usage.write_refused.load(Ordering::SeqCst), "nothing new is not a refusal");
            writes.push(usage.writes.load(Ordering::SeqCst));
        }
        assert_eq!(writes, [1, 1, 0], "the third rung had nothing to add");
        let my_id = me.clone();
        let doc = state.buddies_read(move |s| s.list_docs(&Actor::Owner, &my_id, DocKind::Working)).await.unwrap().remove(0);
        assert_eq!((doc.content.as_str(), doc.revision), ("- alpha\n- beta\n- gamma", 2));

        // An entry a rung appended stays appended once when later entries push it out of working.
        let my_id = me.clone();
        for i in 0..2 {
            let (id, filler) = (me.clone(), format!("- filler {i} {}", "x".repeat(1_500)));
            state.buddies_write(move |s| s.append_working(&Actor::Owner, &id, &filler, "r", &format!("f{i}"))).await.unwrap();
        }
        let append = |since: i64| {
            let grant = state.grants.issue(TurnGrantRole::Reviewer {
                buddy_id: me.clone(),
                workspace_id: workspace_id.clone(),
                review: format!("late-{since}"),
                usage: Arc::default(),
                mode: ReviewMode::Turn { since },
            });
            let state = &state;
            async move {
                call(state, &grant.token, "doc_write", json!({ "kind": "working", "content": "- alpha", "reason": "r", "key": "k" })).await
            }
        };
        assert!(append(0).await.to_string().contains("[already_present]"));
        let doc = state.buddies_read(move |s| s.list_docs(&Actor::Owner, &my_id, DocKind::Working)).await.unwrap().remove(0);
        assert!(!doc.content.contains("alpha"), "{}", doc.content);
        // A later review may note it again.
        assert!(!append(doc.revision).await.to_string().contains("[already_present]"));
    }

    // 2026-12-15 memory audit: the Rust reviewer held a full Buddy grant (post, tasks, workers).
    #[tokio::test]
    async fn the_reviewer_grant_reads_and_writes_only_its_memory() {
        let (_dir, state) = test_state().await;
        let (workspace_id, me, other) = two_buddies(&state).await;
        let workspace_id_again = workspace_id.clone();
        let usage = Arc::new(ReviewerUsage::default());
        let grant = state.grants.issue(TurnGrantRole::Reviewer {
            buddy_id: me.clone(),
            workspace_id,
            review: "rv#0".into(),
            usage: Arc::clone(&usage),
            mode: ReviewMode::Turn { since: 0 },
        });
        assert_eq!(grant.actor, Actor::Buddy { id: me.clone() });
        let mut names = tool_names(&rpc(&state, &grant.token, "tools/list", json!({})).await);
        names.sort();
        assert_eq!(names, ["doc_read", "doc_write"]);

        assert!(call(&state, &grant.token, "doc_read", json!({ "kind": "working" })).await["isError"].is_null());
        assert!(!usage.read_both(), "one doc read is not both");
        call(&state, &grant.token, "doc_read", json!({ "kind": "long_term" })).await;
        assert!(usage.read_both());
        let write = json!({ "kind": "working", "content": "- current state", "reason": "seed", "key": "k1" });
        // A turn review appends to working only: long_term is told why, and that is not a refusal.
        let long_term = json!({ "kind": "long_term", "content": "x", "baseRevision": 0, "reason": "r", "key": "kl" });
        assert!(call(&state, &grant.token, "doc_write", long_term).await.to_string().contains("[long_term_is_refined]"));
        assert!(call(&state, &grant.token, "doc_write", write).await["isError"].is_null());
        assert_eq!(usage.writes.load(Ordering::SeqCst), 1);
        let (my_id, read_me) = (me.clone(), Actor::Owner);
        let doc = state.buddies_read(move |s| s.list_docs(&read_me, &my_id, DocKind::Working)).await.unwrap().remove(0);
        let revisions = state.buddies_read(move |s| s.doc_revisions(&Actor::Owner, &doc.id)).await.unwrap();
        assert_eq!(revisions[0].reason, "[memory review] seed", "the ledger says the reviewer wrote it");
        // A key models reuse on every review ("k1") is scoped to this review: the same key in the
        // next review's grant is a fresh write, never a replay of or conflict with this one.
        let next = state.grants.issue(TurnGrantRole::Reviewer {
            buddy_id: me.clone(),
            workspace_id: workspace_id_again.clone(),
            review: "rv2#0".into(),
            usage: Arc::new(ReviewerUsage::default()),
            mode: ReviewMode::Turn { since: 0 },
        });
        let again = json!({ "kind": "working", "content": "- newer state", "baseRevision": 1, "reason": "seed", "key": "k1" });
        let reply = call(&state, &next.token, "doc_write", again).await;
        assert!(reply["isError"].is_null(), "{reply}");
        // Its own soul is context, not a refusal; writing it is.
        assert!(call(&state, &grant.token, "doc_read", json!({ "kind": "soul" })).await["isError"].is_null());

        assert_eq!(usage.refused.load(Ordering::SeqCst), 0);
        for (name, arguments) in [
            ("post", json!({ "channel": { "direct": [] }, "body": "hi", "key": "p" })),
            ("doc_write", json!({ "kind": "soul", "content": "x", "baseRevision": 0, "reason": "r", "key": "k3" })),
            ("doc_read", json!({ "kind": "working", "buddyId": other })),
            ("doc_write", json!({ "kind": "shared", "name": "x", "content": "x", "baseRevision": 0, "reason": "r", "key": "k2" })),
            ("tasks", json!({ "action": { "kind": "list", "scope": { "workspace": "w" } } })),
        ] {
            let reply = call(&state, &grant.token, name, arguments).await;
            assert_eq!(reply["isError"], true, "{name}: {reply}");
            assert!(reply.to_string().contains("[denied]"), "{name}: {reply}");
        }
        assert_eq!(usage.refused.load(Ordering::SeqCst), 5, "every call outside the grant is counted");

        // The cap: calls past REVIEWER_CALL_CAP are refused without running.
        while usage.calls.load(Ordering::SeqCst) < REVIEWER_CALL_CAP {
            call(&state, &grant.token, "doc_read", json!({ "kind": "working" })).await;
        }
        let over = call(&state, &grant.token, "doc_read", json!({ "kind": "working" })).await;
        assert!(over.to_string().contains("budget is spent"), "{over}");
    }

    // A memory write over its cap, or one claiming text it does not contain, comes back to the
    // writer as a typed tool error that says what to do.
    #[tokio::test]
    async fn doc_write_refuses_over_cap_and_placeholder_memory() {
        let (_dir, state) = test_state().await;
        let (workspace_id, me, _) = two_buddies(&state).await;
        let grant = state.grants.issue(TurnGrantRole::Buddy {
            buddy_id: me,
            workspace_id,
            conversation_id: "c".into(),
            run_id: None,
            subscribes_self: true,
        });
        let write = |content: String| json!({ "kind": "working", "content": content, "reason": "r", "key": "k" });
        let over = call(&state, &grant.token, "doc_write", write("x".repeat(2_001))).await;
        assert!(over.to_string().contains("[doc_too_large]") && over.to_string().contains("agent_notes"), "one entry over the cap: {over}");
        let long_term = json!({ "kind": "long_term", "content": "x".repeat(4_001), "reason": "r", "key": "k2" });
        assert!(
            call(&state, &grant.token, "doc_write", long_term).await.to_string().contains("baseRevision must be"),
            "replace needs a base"
        );
        let placeholder = call(&state, &grant.token, "doc_write", write("[all earlier working memory preserved verbatim]".into())).await;
        assert!(placeholder.to_string().contains("[doc_placeholder]"), "{placeholder}");
    }

    #[test]
    fn every_schema_is_an_object_and_names_are_unique_per_audience() {
        for who in [WORKER, OWNER, BUILDER, REVIEWER, EXPEDITION_WORKER] {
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
    fn worker_config_checks_the_pick() {
        assert!(worker_config(None).unwrap().is_none());
        let empty = RunConfig { provider: " ".into(), model: None, reasoning_effort: None };
        assert!(worker_config(Some(empty)).is_err());
        // A provider outside the catalog passes through verbatim.
        let unknown = RunConfig { provider: "no-such-harness".into(), model: Some("m1".into()), reasoning_effort: None };
        assert_eq!(worker_config(Some(unknown)).unwrap().unwrap().model.as_deref(), Some("m1"));
    }

    #[test]
    fn task_changes_classify_parent_id() {
        let parse_changes = |v: Value| serde_json::from_value::<crate::buddies_routes::TaskChangesBody>(v).unwrap().into_changes();
        let top = parse_changes(json!({ "parentId": null })).unwrap();
        assert_eq!(top.parent, Some(ParentRef::Top));
        let under = parse_changes(json!({ "parentId": "task_1", "title": "x" })).unwrap();
        assert_eq!(under.parent, Some(ParentRef::Task { id: "task_1".into() }));
        assert_eq!(under.title.as_deref(), Some("x"));
        let unchanged = parse_changes(json!({})).unwrap();
        assert_eq!(unchanged.parent, None);
        let too_long = json!({ "evidence": ["x".repeat(crate::buddies_routes::EVIDENCE_MAX_CHARS + 1)] });
        assert!(parse_changes(too_long).is_err());
        assert_eq!(post_schema()["properties"]["body"]["maxLength"], json!(POST_BODY_MAX_CHARS));
    }

    async fn board_post(state: &AppState, uri: &str, secret: Option<&str>, body: Value) -> (StatusCode, Value) {
        let mut req = Request::builder().method("POST").uri(uri).header("content-type", "application/json");
        if let Some(secret) = secret {
            req = req.header("authorization", format!("Bearer {secret}"));
        }
        let res = router(state.clone()).oneshot(req.body(Body::from(body.to_string())).unwrap()).await.unwrap();
        let status = res.status();
        let bytes = res.into_body().collect().await.unwrap().to_bytes();
        (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
    }

    #[tokio::test]
    async fn expedition_worker_board_lifecycle_and_scope() {
        let (_dir, state) = test_state().await;
        let (workspace_id, real_buddy, _other_buddy) = two_buddies(&state).await;
        let other_channel = state
            .buddies_write({
                let ws = workspace_id.clone();
                move |s| {
                    s.create_channel(
                        &Actor::Owner,
                        ChannelInput { workspace_id: ws, name: "other".into(), purpose: "other".into(), key: "ch-other".into() },
                    )
                }
            })
            .await
            .unwrap();

        // Unauthenticated board calls are refused.
        assert_eq!(board_post(&state, "/expedition/turn/open", None, json!({ "stepKey": "s1" })).await.0, StatusCode::UNAUTHORIZED);
        assert_eq!(
            board_post(&state, "/expedition/turn/open", Some("eb_forged"), json!({ "stepKey": "s1" })).await.0,
            StatusCode::UNAUTHORIZED
        );

        let secret = state.grants.issue_board("exp_deadbeef1234".into(), workspace_id.clone());
        let (s1, w1) = board_post(
            &state,
            "/expedition/turn/open",
            Some(&secret),
            json!({ "stepKey": "lane-a", "title": "Lane A", "provider": "codex", "model": "gpt-6.3-astra" }),
        )
        .await;
        assert_eq!(s1, StatusCode::OK, "{w1}");
        assert_eq!(w1["channelName"], "expedition-deadbeef1234");
        assert!(w1["buddyName"].as_str().unwrap().starts_with("buddy-"));
        let ch_id = w1["channelId"].as_str().unwrap().to_string();
        let b1_id = w1["buddyId"].as_str().unwrap().to_string();
        let b1_tok = w1["bearer"].as_str().unwrap().to_string();

        // Second worker reuses the same expedition-<id> channel and gets its own ephemeral buddy-<uuid>.
        let (s2, w2) = board_post(&state, "/expedition/turn/open", Some(&secret), json!({ "stepKey": "lane-b", "title": "Lane B" })).await;
        assert_eq!(s2, StatusCode::OK, "{w2}");
        assert_eq!(w2["channelId"], ch_id.as_str());
        assert_ne!(w2["buddyId"], b1_id.as_str());
        assert_ne!(w2["buddyName"], w1["buddyName"]);
        let b2_id = w2["buddyId"].as_str().unwrap().to_string();
        let b2_tok = w2["bearer"].as_str().unwrap().to_string();

        // Tool surface is strictly [channel_read, post].
        let mut names = tool_names(&rpc(&state, &b1_tok, "tools/list", json!({})).await);
        names.sort();
        assert_eq!(names, ["channel_read", "post"]);

        // Worker 1 posts (with explicit channel and with default omitted channel).
        let p1 = call(&state, &b1_tok, "post", json!({ "channel": { "id": ch_id }, "body": "hypothesis: alpha", "key": "k1" })).await;
        assert!(p1["isError"].is_null(), "{p1}");
        let p1_json: Value = serde_json::from_str(p1["content"][0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(p1_json["author"]["id"], b1_id.as_str());
        assert_eq!(p1_json["mentioned"], json!([]));

        let p2 = call(&state, &b1_tok, "post", json!({ "body": "default channel ok", "key": "k2" })).await;
        assert!(p2["isError"].is_null(), "{p2}");

        // Worker 2 reads the shared board and sees Worker 1's posts.
        let read = call(&state, &b2_tok, "channel_read", json!({ "read": { "channelId": ch_id } })).await;
        assert!(read["isError"].is_null(), "{read}");
        let read_json: Value = serde_json::from_str(read["content"][0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(read_json["posts"].as_array().unwrap().len(), 2);

        // Worker 2 can search within its expedition channel.
        let found = call(&state, &b2_tok, "channel_read", json!({ "read": { "search": { "text": "hypothesis" } } })).await;
        assert!(found["isError"].is_null(), "{found}");
        assert!(found["content"][0]["text"].as_str().unwrap().contains("hypothesis: alpha"));

        // Scope enforcement: cross-channel posts/reads, DMs, requests, and non-board tools are denied.
        for (name, args) in [
            ("post", json!({ "channel": { "id": other_channel.id }, "body": "escape", "key": "x1" })),
            ("post", json!({ "channel": { "direct": ["owner"] }, "body": "dm", "key": "x2" })),
            ("post", json!({ "channel": { "id": ch_id }, "kind": "request", "body": "wake", "key": "x3" })),
            ("channel_read", json!({ "read": { "channelId": other_channel.id } })),
            ("channel_read", json!({ "read": { "search": { "text": "x", "channels": [other_channel.id] } } })),
            ("tasks", json!({ "action": { "kind": "list", "scope": { "workspace": workspace_id } } })),
            ("doc_read", json!({ "kind": "working" })),
        ] {
            let reply = call(&state, &b1_tok, name, args).await;
            assert_eq!(reply["isError"], true, "{name}: {reply}");
            assert!(reply.to_string().contains("[denied]"), "{name}: {reply}");
        }

        // Cannot archive a real non-ephemeral buddy through turn/close.
        let (bad_close, _) =
            board_post(&state, "/expedition/turn/close", Some(&secret), json!({ "bearer": "none", "buddyId": real_buddy })).await;
        assert_eq!(bad_close, StatusCode::FORBIDDEN);

        // Closing worker 1 revokes its bearer and archives buddy1.
        let (c1, _) = board_post(&state, "/expedition/turn/close", Some(&secret), json!({ "bearer": b1_tok, "buddyId": b1_id })).await;
        assert_eq!(c1, StatusCode::OK);
        assert_eq!(send(&state, Some(&b1_tok), r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#).await.0, StatusCode::UNAUTHORIZED);
        let b1_row = state
            .buddies_read({
                let id = b1_id.clone();
                move |s| s.get_buddy(&id)
            })
            .await
            .unwrap();
        assert_eq!(b1_row.status, BuddyStatus::Archived);

        let (c2, _) = board_post(&state, "/expedition/turn/close", Some(&secret), json!({ "bearer": b2_tok, "buddyId": b2_id })).await;
        assert_eq!(c2, StatusCode::OK);

        // Closing the board archives the expedition-<id> channel and revokes the board secret.
        let (bc, bc_body) = board_post(&state, "/expedition/board/close", Some(&secret), json!({})).await;
        assert_eq!(bc, StatusCode::OK, "{bc_body}");
        assert_eq!(bc_body["channelId"], ch_id.as_str());
        let ch_row = state
            .buddies_read({
                let id = ch_id.clone();
                move |s| s.read_channel(&Actor::Owner, &id)
            })
            .await
            .unwrap();
        assert!(ch_row.archived_at.is_some());
        assert_eq!(
            board_post(&state, "/expedition/turn/open", Some(&secret), json!({ "stepKey": "late" })).await.0,
            StatusCode::UNAUTHORIZED
        );
    }

    #[tokio::test]
    async fn expedition_board_pause_preserves_channel_and_resumes_cleanly() {
        let (_dir, state) = test_state().await;
        let (workspace_id, _, _) = two_buddies(&state).await;

        let secret1 = state.grants.issue_board("exp_pause1234567".into(), workspace_id.clone());
        let (s1, w1) = board_post(&state, "/expedition/turn/open", Some(&secret1), json!({ "stepKey": "step-a", "title": "Step A" })).await;
        assert_eq!(s1, StatusCode::OK, "{w1}");
        let ch_id = w1["channelId"].as_str().unwrap().to_string();
        let b1_id = w1["buddyId"].as_str().unwrap().to_string();
        let b1_tok = w1["bearer"].as_str().unwrap().to_string();

        // Worker 1 posts before pause, then closes its turn cleanly.
        let p1 = call(&state, &b1_tok, "post", json!({ "channel": { "id": ch_id }, "body": "before pause checkpoint", "key": "p1" })).await;
        assert!(p1["isError"].is_null(), "{p1}");
        let (c1, _) = board_post(&state, "/expedition/turn/close", Some(&secret1), json!({ "bearer": b1_tok, "buddyId": b1_id })).await;
        assert_eq!(c1, StatusCode::OK);

        // Pausing the board revokes secret1 while keeping #expedition-pause1234567 unarchived.
        let (bp, bp_body) = board_post(&state, "/expedition/board/pause", Some(&secret1), json!({})).await;
        assert_eq!(bp, StatusCode::OK, "{bp_body}");
        assert_eq!(bp_body["channelId"], ch_id.as_str());
        assert_eq!(bp_body["preserved"], true);
        assert_eq!(
            board_post(&state, "/expedition/turn/open", Some(&secret1), json!({ "stepKey": "stale" })).await.0,
            StatusCode::UNAUTHORIZED
        );
        let ch_paused = state
            .buddies_read({
                let id = ch_id.clone();
                move |s| s.read_channel(&Actor::Owner, &id)
            })
            .await
            .unwrap();
        assert!(ch_paused.archived_at.is_none(), "paused expedition must keep its board channel open");

        // Resumed host issues a fresh board secret and reattaches to the exact same channel with history intact.
        let secret2 = state.grants.issue_board("exp_pause1234567".into(), workspace_id.clone());
        let (s2, w2) = board_post(&state, "/expedition/turn/open", Some(&secret2), json!({ "stepKey": "step-b", "title": "Step B" })).await;
        assert_eq!(s2, StatusCode::OK, "{w2}");
        assert_eq!(w2["channelId"], ch_id.as_str(), "resumed worker must reuse the preserved board channel");
        let b2_id = w2["buddyId"].as_str().unwrap().to_string();
        let b2_tok = w2["bearer"].as_str().unwrap().to_string();

        let read = call(&state, &b2_tok, "channel_read", json!({ "read": { "channelId": ch_id } })).await;
        assert!(read["isError"].is_null(), "{read}");
        assert!(read["content"][0]["text"].as_str().unwrap().contains("before pause checkpoint"));

        let (c2, _) = board_post(&state, "/expedition/turn/close", Some(&secret2), json!({ "bearer": b2_tok, "buddyId": b2_id })).await;
        assert_eq!(c2, StatusCode::OK);
        let (bc, _) = board_post(&state, "/expedition/board/close", Some(&secret2), json!({})).await;
        assert_eq!(bc, StatusCode::OK);
        let ch_closed = state
            .buddies_read({
                let id = ch_id.clone();
                move |s| s.read_channel(&Actor::Owner, &id)
            })
            .await
            .unwrap();
        assert!(ch_closed.archived_at.is_some());
    }

    #[tokio::test]
    async fn expedition_board_close_after_resume_without_new_turn_archives_channel() {
        let (_dir, state) = test_state().await;
        let (workspace_id, _, _) = two_buddies(&state).await;

        let secret1 = state.grants.issue_board("exp_resumenoop1".into(), workspace_id.clone());
        let (s1, w1) = board_post(&state, "/expedition/turn/open", Some(&secret1), json!({ "stepKey": "step-a" })).await;
        assert_eq!(s1, StatusCode::OK, "{w1}");
        let ch_id = w1["channelId"].as_str().unwrap().to_string();
        let b1_id = w1["buddyId"].as_str().unwrap().to_string();
        let b1_tok = w1["bearer"].as_str().unwrap().to_string();
        let (c1, _) = board_post(&state, "/expedition/turn/close", Some(&secret1), json!({ "bearer": b1_tok, "buddyId": b1_id })).await;
        assert_eq!(c1, StatusCode::OK);
        let (bp, _) = board_post(&state, "/expedition/board/pause", Some(&secret1), json!({})).await;
        assert_eq!(bp, StatusCode::OK);

        // Fresh secret for the resumed host has `channel_id: None`, closes with zero new worker turns.
        let secret2 = state.grants.issue_board("exp_resumenoop1".into(), workspace_id);
        let (bc, bc_body) = board_post(&state, "/expedition/board/close", Some(&secret2), json!({})).await;
        assert_eq!(bc, StatusCode::OK, "{bc_body}");
        assert_eq!(bc_body["channelId"], ch_id.as_str());
        let ch_closed = state
            .buddies_read({
                let id = ch_id.clone();
                move |s| s.read_channel(&Actor::Owner, &id)
            })
            .await
            .unwrap();
        assert!(ch_closed.archived_at.is_some(), "resumed board close with no new turn must archive channel");
    }
}
