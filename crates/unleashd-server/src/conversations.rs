//! Conversations: the list (records ⋈ ingest sessions), each conversation's turn queue, the
//! ingest watcher bridge and `/api/conversations/*`. Port of `conversations/runtime.ts`,
//! `ingest/conversation-list.ts`, `http/conversation-routes.ts` and
//! `http/turn-diagnostics-routes.ts`.
//!
//! Authority: the records store owns identity, config and queued inputs; the ingest store owns
//! history. In memory there are only caches (the list rows, the session → conversation index)
//! and live turn state (`Live`), which a restart loses by design.

use crate::buddies_mcp::TurnGrantRole;
use crate::catalog;
use crate::config::{ServerConfig, TURN_MAX_RUNTIME_MS};
use crate::context_meter;
use crate::error::{ApiError, ApiResult};
use crate::events::{EventBus, RowCursor, ServerFrame};
use crate::state::AppState;
use crate::turns::{
    self, ADOPT_POLL, Access, Adopted, Found, Harness, Journal, McpAccess, RunSeat, Seal, Termination, TurnContext, TurnOutcome, TurnSpec,
    now_iso,
};
use axum::extract::{Path, Query, State};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};
use std::ops::Deref;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::Duration;
use tokio::sync::oneshot;
use unleashd_ingest::model::{Cwd, Format, Identity, Message, Provider, Role, Root, SessionRow, WorkerRole};
use unleashd_ingest::parsers::agy::{QUOTA_NOTE, quota_reset};
use unleashd_ingest::records::store::Records;
use unleashd_ingest::records::validate::parse_ms;
use unleashd_ingest::records::{
    BuddyContext, BuddyVisibility, ConversationConfig, ConversationCreation, ConversationKind, ConversationNote, ConversationRecord,
    CreateOutcome, ModelSelection, NewRecord, Provenance, ProviderTurnUsage, ReasoningSelection, RecordStatus, RecordSummary,
    ResolvedExecutionConfig, SessionBinding, SessionKey, SetConfig, SetConfigOutcome,
};
use unleashd_ingest::store::{Committed, MergePrefix, Reader as IngestReader};
use unleashd_ingest::watch::{self, IngestEvent};

const NEW_CONVERSATION: &str = "New conversation";
const PAGE_DEFAULT_LIMIT: i64 = 500;
const PAGE_MAX_LIMIT: i64 = 2000;
pub const HELLO_ROW_LIMIT: usize = 500;
pub const HELLO_ROW_LIMIT_MAX: usize = 50_000;
const HELLO_CHAT_RESERVE: usize = 50;
const SUBAGENT_LIMIT: usize = 10;
/// A `Default` model the catalog cannot name (an unknown provider, an unloaded catalog) resolves
/// to this id, and a turn with it passes no model flag, so the CLI picks its own default.
const DEFAULT_MODEL_ID: &str = "default";
const CATALOG_REVISION: &str = "unleashd-server";

// ── Wire model ───────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum RunState {
    #[default]
    Idle,
    Queued,
    Running,
    Streaming,
}

impl RunState {
    fn is_idle(&self) -> bool {
        *self == Self::Idle
    }
}

/// `RowKindSchema`: the list projection of `ConversationKind`.
#[derive(Debug, Clone, PartialEq)]
pub enum RowKind {
    Chat,
    Buddy { buddy_id: String, workspace_id: String, background: bool },
    Builder,
    Worker { swarm_id: Option<String>, worker_id: Option<String>, role: Option<WorkerRole> },
}

impl RowKind {
    fn of(kind: &ConversationKind) -> Self {
        match kind {
            ConversationKind::Chat => Self::Chat,
            ConversationKind::Buddy { context, visibility } => Self::Buddy {
                buddy_id: context.buddy_id.clone(),
                workspace_id: context.workspace_id.clone(),
                background: *visibility == BuddyVisibility::Background,
            },
            ConversationKind::Builder => Self::Builder,
            ConversationKind::Worker { swarm_id, worker_id, role } => {
                Self::Worker { swarm_id: swarm_id.clone(), worker_id: worker_id.clone(), role: *role }
            }
        }
    }
}

/// `ConversationRowSchema`.
#[derive(Debug, Clone, PartialEq)]
pub struct Row {
    pub id: String,
    pub kind: RowKind,
    pub parent: Option<String>,
    pub resumed_from: Option<String>,
    pub provider: Provider,
    pub cwd: String,
    pub label: String,
    pub created_at: f64,
    pub activity_at: f64,
    pub message_count: u32,
    pub run: RunState,
    pub done: bool,
}

#[derive(Serialize)]
#[serde(tag = "t", rename_all = "lowercase")]
enum WireRowKind<'a> {
    Chat,
    Buddy {
        b: usize,
        bg: bool,
    },
    Builder,
    #[serde(rename_all = "camelCase")]
    Worker {
        swarm_id: Option<&'a str>,
        worker_id: Option<&'a str>,
        role: Option<&'static str>,
    },
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireRow<'a> {
    id: &'a str,
    kind: WireRowKind<'a>,
    #[serde(skip_serializing_if = "Option::is_none")]
    parent: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    resumed_from: Option<&'a str>,
    provider: &'static str,
    cwd: usize,
    label: &'a str,
    created_at: f64,
    activity_at: f64,
    message_count: u32,
    #[serde(skip_serializing_if = "RunState::is_idle")]
    run: RunState,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    done: bool,
}

/// Borrowed wire encoding matching `EncodedRowsSchema` (shared/src/conversation.ts).
#[derive(Serialize)]
pub struct WireEncodedRows<'a> {
    cwds: Vec<&'a str>,
    buddies: Vec<[&'a str; 2]>,
    rows: Vec<WireRow<'a>>,
}

#[derive(Serialize)]
struct RowsFrame<'a> {
    r#type: &'static str,
    #[serde(flatten)]
    encoded: WireEncodedRows<'a>,
}

#[derive(Serialize)]
struct PatchFrame<'a, P> {
    r#type: &'static str,
    id: &'a str,
    patch: P,
}

/// Borrowed response matching `ConversationListPageSchema` (shared/src/conversation.ts).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ConversationListPage<'a> {
    total_rows: usize,
    has_more: bool,
    // No skip_serializing_if: ConversationListPageSchema expects `nextCursor: RowCursor | null`.
    next_cursor: Option<RowCursor>,
    #[serde(flatten)]
    encoded: WireEncodedRows<'a>,
}

/// Borrowed full row matching `ConversationRowSchema` (shared/src/conversation.ts).
#[derive(Serialize)]
#[serde(tag = "t", rename_all = "lowercase")]
enum FullWireRowKind<'a> {
    Chat,
    #[serde(rename_all = "camelCase")]
    Buddy {
        buddy_id: &'a str,
        workspace_id: &'a str,
        visibility: &'static str,
    },
    Builder,
    #[serde(rename_all = "camelCase")]
    Worker {
        swarm_id: Option<&'a str>,
        worker_id: Option<&'a str>,
        role: Option<&'static str>,
    },
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct FullWireRow<'a> {
    id: &'a str,
    kind: FullWireRowKind<'a>,
    parent: Option<&'a str>,
    resumed_from: Option<&'a str>,
    provider: &'static str,
    cwd: &'a str,
    label: &'a str,
    created_at: f64,
    activity_at: f64,
    message_count: u32,
    run: RunState,
    done: bool,
}

fn full_wire_row(row: &Row, run: RunState) -> FullWireRow<'_> {
    let kind = match &row.kind {
        RowKind::Chat => FullWireRowKind::Chat,
        RowKind::Builder => FullWireRowKind::Builder,
        RowKind::Buddy { buddy_id, workspace_id, background } => {
            FullWireRowKind::Buddy { buddy_id, workspace_id, visibility: if *background { "background" } else { "foreground" } }
        }
        RowKind::Worker { swarm_id, worker_id, role } => FullWireRowKind::Worker {
            swarm_id: swarm_id.as_deref(),
            worker_id: worker_id.as_deref(),
            role: role.as_ref().map(WorkerRole::as_str),
        },
    };
    FullWireRow {
        id: &row.id,
        kind,
        parent: row.parent.as_deref(),
        resumed_from: row.resumed_from.as_deref(),
        provider: row.provider.as_str(),
        cwd: &row.cwd,
        label: &row.label,
        created_at: row.created_at,
        activity_at: row.activity_at,
        message_count: row.message_count,
        run,
        done: row.done,
    }
}

fn build_encoded_rows<'a>(rows: impl IntoIterator<Item = (&'a Row, RunState)>) -> WireEncodedRows<'a> {
    let mut cwds = Vec::new();
    let mut cwd_index: HashMap<&'a str, usize> = HashMap::new();
    let mut buddies = Vec::new();
    let mut buddy_index: HashMap<(&'a str, &'a str), usize> = HashMap::new();
    let mut wire = Vec::new();
    for (row, run) in rows {
        let kind = match &row.kind {
            RowKind::Chat => WireRowKind::Chat,
            RowKind::Builder => WireRowKind::Builder,
            RowKind::Worker { swarm_id, worker_id, role } => WireRowKind::Worker {
                swarm_id: swarm_id.as_deref(),
                worker_id: worker_id.as_deref(),
                role: role.as_ref().map(WorkerRole::as_str),
            },
            RowKind::Buddy { buddy_id, workspace_id, background } => {
                let key = (buddy_id.as_str(), workspace_id.as_str());
                let b = *buddy_index.entry(key).or_insert_with(|| {
                    buddies.push([key.0, key.1]);
                    buddies.len() - 1
                });
                WireRowKind::Buddy { b, bg: *background }
            }
        };
        let cwd = *cwd_index.entry(row.cwd.as_str()).or_insert_with(|| {
            cwds.push(row.cwd.as_str());
            cwds.len() - 1
        });
        wire.push(WireRow {
            id: &row.id,
            kind,
            parent: row.parent.as_deref(),
            resumed_from: row.resumed_from.as_deref(),
            provider: row.provider.as_str(),
            cwd,
            label: &row.label,
            created_at: row.created_at,
            activity_at: row.activity_at,
            message_count: row.message_count,
            run,
            done: row.done,
        });
    }
    WireEncodedRows { cwds, buddies, rows: wire }
}

/// `encodeRows` (shared/src/conversation.ts): each distinct cwd and Buddy once, rows by index,
/// default values omitted.
pub fn encode_rows(rows: &[Row]) -> Value {
    serde_json::to_value(build_encoded_rows(rows.iter().map(|r| (r, r.run)))).expect("WireEncodedRows serializes")
}

/// Bounded `hello` row limit (`UNLEASHD_HELLO_ROW_LIMIT` overrides).
pub fn hello_row_limit() -> usize {
    std::env::var("UNLEASHD_HELLO_ROW_LIMIT")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|&n| n > 0)
        .map_or(HELLO_ROW_LIMIT, |n| n.min(HELLO_ROW_LIMIT_MAX))
}

fn cmp_row_newest(a: &Row, b: &Row) -> std::cmp::Ordering {
    b.activity_at.total_cmp(&a.activity_at).then_with(|| b.id.cmp(&a.id))
}

fn is_archived_row(row: &Row, archived: &HashSet<String>) -> bool {
    matches!(&row.kind, RowKind::Buddy { buddy_id, .. } if archived.contains(buddy_id))
}

fn is_open_chat_or_builder(row: &Row) -> bool {
    row.parent.is_none() && !row.done && matches!(row.kind, RowKind::Chat | RowKind::Builder)
}

fn foreground_buddy_key(row: &Row) -> Option<(&str, &str)> {
    match &row.kind {
        RowKind::Buddy { buddy_id, workspace_id, background: false } if row.parent.is_none() => {
            Some((workspace_id.as_str(), buddy_id.as_str()))
        }
        _ => None,
    }
}

/// Gap-free `hello` slice over non-archived rows already sorted by `cmp_row_newest`.
/// Takes the contiguous prefix `sorted[..limit]` (`next_cursor = sorted[limit - 1]`), then unions
/// in older active rows (+ direct children), up to 50 open top-level chats/builders total, and the
/// newest unseen top-level foreground thread per Buddy.
fn select_hello_slice(sorted: &[Row], limit: usize, active_runs: &HashSet<&str>) -> (Vec<Row>, bool, Option<RowCursor>) {
    let limit = limit.max(1);
    if sorted.len() <= limit {
        return (sorted.to_vec(), false, None);
    }
    let prefix = &sorted[..limit];
    let mut selected: Vec<Row> = prefix.to_vec();
    let mut open_chats = prefix.iter().filter(|r| is_open_chat_or_builder(r)).count();
    let mut seen_buddies: HashSet<(&str, &str)> = prefix.iter().filter_map(foreground_buddy_key).collect();
    for row in &sorted[limit..] {
        let is_active = active_runs.contains(row.id.as_str());
        let child_of_active = row.parent.as_deref().is_some_and(|p| active_runs.contains(p));
        let keep_chat = open_chats < HELLO_CHAT_RESERVE && is_open_chat_or_builder(row);
        let buddy_key = foreground_buddy_key(row).filter(|k| !seen_buddies.contains(k));
        if is_active || child_of_active || keep_chat || buddy_key.is_some() {
            if is_open_chat_or_builder(row) {
                open_chats += 1;
            }
            if let Some(key) = buddy_key {
                seen_buddies.insert(key);
            }
            selected.push(row.clone());
        }
    }
    // Fix-guard: if reserves already pulled in every row past `limit`, `hasMore` must be false.
    let has_more = selected.len() < sorted.len();
    let next_cursor = has_more.then(|| RowCursor { activity_at: sorted[limit - 1].activity_at, id: sorted[limit - 1].id.clone() });
    (selected, has_more, next_cursor)
}

pub struct HelloSlice {
    pub rows: Vec<Row>,
    pub loading: bool,
    pub total_rows: usize,
    pub has_more: bool,
    pub next_cursor: Option<RowCursor>,
}

impl HelloSlice {
    /// Borrowed wire encoding (zero `serde_json::Value` DOM allocation).
    pub fn encoded_rows(&self) -> WireEncodedRows<'_> {
        build_encoded_rows(self.rows.iter().map(|r| (r, r.run)))
    }
}

fn iso(ms: f64) -> String {
    chrono::DateTime::from_timestamp_millis(ms as i64).unwrap_or_default().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// `MessageSchema` on the wire.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct WireMessage {
    role: String,
    body: Value,
    timestamp: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    completed_at: Option<String>,
}

/// `MessagePageSchema` on the wire.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct MessagesPage {
    epoch: u32,
    total: u32,
    after_seq: i64,
    messages: Vec<WireMessage>,
}

fn wire_message(message: &Message) -> WireMessage {
    WireMessage {
        role: message.role.as_str().to_string(),
        body: crate::content::body_of(message),
        timestamp: iso(message.at.unwrap_or(0.0)),
        completed_at: message.completed_at.map(iso),
    }
}

/// Characters a message body adds to the provider's context (typed tool payloads included).
fn body_chars(body: &Value) -> usize {
    match body["t"].as_str() {
        Some("text") => body["text"].as_str().map_or(0, |t| t.chars().count()),
        _ => body["parts"].as_array().map_or(0, |parts| {
            parts
                .iter()
                .map(|p| match (p["t"].as_str(), p["text"].as_str()) {
                    (Some("text"), Some(text)) => text.chars().count(),
                    _ => p.to_string().chars().count(),
                })
                .sum()
        }),
    }
}

/// `SubAgentSchema` on the wire.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
struct WireSubAgent {
    id: String,
    description: String,
    status: &'static str,
    tool_uses: u32,
    tokens: u32,
    started_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    current_action: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    completed_at: Option<String>,
}

/// `SubAgentSchema` for the newest `SUBAGENT_LIMIT` sub-agents of a session.
fn sub_agents_of(row: &SessionRow) -> Vec<WireSubAgent> {
    let skip = row.sub_agents.len().saturating_sub(SUBAGENT_LIMIT);
    row.sub_agents
        .iter()
        .skip(skip)
        .map(|agent| WireSubAgent {
            id: agent.id.clone(),
            description: agent.description.clone(),
            status: if agent.completed_at.is_some() { "completed" } else { "running" },
            tool_uses: agent.tool_uses,
            tokens: 0,
            started_at: iso(agent.started_at.unwrap_or(row.created_at)),
            current_action: agent.current_action.clone(),
            completed_at: agent.completed_at.map(iso),
        })
        .collect()
}

/// `TurnObservationSchema`: the current session's model and the usage recorded on its binding.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TurnObservation<'a> {
    observed_model: Option<&'a str>,
    usage: Option<&'a ProviderTurnUsage>,
}

fn latest_turn<'a>(record: &'a ConversationRecord, current: Option<&'a SessionRow>) -> TurnObservation<'a> {
    TurnObservation {
        observed_model: current.and_then(|row| row.observed_model.as_deref()),
        usage: record.current_session.as_ref().and_then(|s| s.latest_usage.as_ref()),
    }
}

/// The ingest row of a record's current session, among its bound sessions.
fn current_row<'a>(record: &ConversationRecord, sessions: &'a [SessionRow]) -> Option<&'a SessionRow> {
    let current = record.current_session.as_ref()?;
    sessions.iter().find(|s| s.session_id == current.session_id)
}

// ── The list join ────────────────────────────────────────────────────────────

fn first_text<'a>(options: impl IntoIterator<Item = Option<&'a str>>) -> Option<&'a str> {
    options.into_iter().flatten().map(str::trim).find(|t| !t.is_empty())
}

fn prefixes<'a>(sessions: impl IntoIterator<Item = &'a SessionRow>) -> Vec<MergePrefix> {
    sessions
        .into_iter()
        .map(|s| MergePrefix { session_id: s.session_id.clone(), created_at: s.created_at, count: s.message_count })
        .collect()
}

fn record_prefixes(record: &ConversationRecord, reader: &IngestReader) -> ApiResult<(Vec<SessionRow>, Vec<MergePrefix>)> {
    let sessions = bound_sessions(&summary_of(record), reader)?;
    let merge_prefixes = prefixes(&sessions);
    Ok((sessions, merge_prefixes))
}

/// `listingFor` / `bareRowOf`: one record and its bound sessions (oldest first). `None` = not
/// listed (deleted, or no cwd anywhere: never guessed).
fn listing(
    rec: &RecordSummary,
    sessions: &[&SessionRow],
    reader: &IngestReader,
    conversation_of: &dyn Fn(&str) -> Option<String>,
) -> Option<Row> {
    if rec.status == RecordStatus::Deleted {
        return None;
    }
    let cwd = rec.working_directory.clone().or_else(|| sessions.iter().find_map(|s| s.cwd.path().map(str::to_owned)))?;
    let mut row = bare_row(rec, cwd);
    if sessions.is_empty() {
        return Some(row);
    }
    let created = row.created_at;
    let current = rec.current_session.as_ref().and_then(|key| sessions.iter().find(|s| s.session_id == key.session_id)).or(sessions.last());
    let titles = [rec.title.as_deref(), current.and_then(|s| s.title.as_deref())];
    row.label =
        first_text(titles.into_iter().chain(sessions.iter().map(|s| Some(s.label.as_str())))).unwrap_or(NEW_CONVERSATION).to_string();
    // A discovered record was stamped at import; the transcript's own birth is the truth.
    if rec.provenance == Provenance::ExternalDiscovered {
        row.created_at = sessions.iter().map(|s| s.created_at).fold(created, f64::min);
    }
    row.activity_at = sessions.iter().map(|s| s.activity_at).fold(row.created_at, f64::max);
    row.message_count = match sessions {
        [only] => only.message_count,
        _ => reader.merged_count(&prefixes(sessions.iter().copied())).unwrap_or_else(|_| sessions.iter().map(|s| s.message_count).sum()),
    };
    row.parent = sessions.iter().find_map(|s| s.parent_session_id.as_deref()).map(|p| conversation_of(p).unwrap_or_else(|| p.to_string()));
    // The record's own lineage wins; a bound transcript's (Muse) is the fallback.
    row.resumed_from =
        rec.resumed_from_conversation_id.clone().or_else(|| sessions.iter().find_map(|s| s.resumed_from_conversation_id.clone()));
    Some(row)
}

/// A record with no transcript yet, listed from the record alone (`bareRowOf`).
fn bare_row(rec: &RecordSummary, cwd: String) -> Row {
    let created = parse_ms(&rec.created_at).unwrap_or(0) as f64;
    Row {
        id: rec.conversation_id.clone(),
        kind: RowKind::of(&rec.kind),
        parent: None,
        // A fork has its lineage from creation, before any transcript exists (bareRowOf).
        resumed_from: rec.resumed_from_conversation_id.clone(),
        provider: rec.provider,
        cwd,
        label: first_text([rec.title.as_deref()]).unwrap_or(NEW_CONVERSATION).to_string(),
        created_at: created,
        activity_at: created,
        message_count: 0,
        run: RunState::Idle,
        done: rec.done,
    }
}

/// `summaryOf`: the list's view of a full record.
fn summary_of(record: &ConversationRecord) -> RecordSummary {
    let key = |b: &SessionBinding| SessionKey { provider: b.provider, session_id: b.session_id.clone() };
    RecordSummary {
        title: record.creation.as_ref().and_then(|c| c.title.clone()),
        resumed_from_conversation_id: record.creation.as_ref().and_then(|c| c.resumed_from_conversation_id.clone()),
        conversation_id: record.conversation_id.clone(),
        status: record.status,
        done: record.done,
        kind: record.kind.clone(),
        provenance: record.provenance,
        working_directory: record.working_directory.clone(),
        provider: record.config.provider,
        current_session: record.current_session.as_ref().map(key),
        sessions: record.all_bindings().into_iter().map(key).collect(),
        config_revision: record.config_revision,
        created_at: record.created_at.clone(),
        updated_at: record.updated_at.clone(),
    }
}

fn bound_sessions(summary: &RecordSummary, reader: &IngestReader) -> ApiResult<Vec<SessionRow>> {
    let mut out = Vec::new();
    for key in &summary.sessions {
        if let Some(row) = reader.session(&key.session_id)? {
            out.push(row);
        }
    }
    Ok(out)
}

fn binding(provider: Provider, session_id: &str) -> SessionBinding {
    SessionBinding { provider, session_id: session_id.to_string(), buddy_audience_key: None, latest_usage: None }
}

fn default_visibility(context: &BuddyContext) -> BuddyVisibility {
    let set = |v: &Option<Option<String>>| matches!(v, Some(Some(s)) if !s.is_empty());
    if set(&context.automation_run_id) || set(&context.coordination_run_id) || set(&context.delegated_by_buddy_id) {
        BuddyVisibility::Background
    } else {
        BuddyVisibility::Foreground
    }
}

fn kind_of_identity(identity: &Identity) -> ConversationKind {
    match identity {
        Identity::General => ConversationKind::Chat,
        Identity::Builder => ConversationKind::Builder,
        Identity::Worker { swarm_id, worker_id, role } => {
            ConversationKind::Worker { swarm_id: swarm_id.clone(), worker_id: worker_id.clone(), role: Some(*role) }
        }
        Identity::Buddy { context, .. } => match serde_json::from_str::<BuddyContext>(context) {
            Ok(context) => ConversationKind::Buddy { visibility: default_visibility(&context), context },
            // The crate checks only the two ids; a context the strict schema rejects is a chat.
            Err(_) => ConversationKind::Chat,
        },
    }
}

/// A user-made record with no session yet; callers adjust the rest.
fn new_record(conversation_id: String, kind: ConversationKind, working_directory: Option<String>, config: ConversationConfig) -> NewRecord {
    NewRecord {
        conversation_id,
        kind,
        session_bindings: Vec::new(),
        current_session: None,
        working_directory,
        creation: None,
        config,
        last_resolved_config: None,
        provenance: Provenance::User,
    }
}

/// A transcript no record claims gets one (`external_discovered`, config-service.ts).
fn discover(records: &mut Records, session: &SessionRow) -> Option<ConversationRecord> {
    let working_directory = match &session.cwd {
        // Only a verified directory is recorded; `Decoded` is a guess (CLAUDE.md).
        Cwd::Transcript { path } | Cwd::ProjectDir { path } => Some(path.clone()),
        Cwd::Decoded { .. } | Cwd::Unknown => None,
    };
    let model = match &session.observed_model {
        Some(model_id) => ModelSelection::Explicit { model_id: model_id.clone(), exact: false },
        None => ModelSelection::Default,
    };
    // Unknown effort is disabled: today's default would change a historical resume command.
    let config = ConversationConfig { provider: session.provider, model, reasoning: ReasoningSelection::Disabled };
    let input = NewRecord {
        current_session: Some(binding(session.provider, &session.session_id)),
        provenance: Provenance::ExternalDiscovered,
        ..new_record(session.session_id.clone(), kind_of_identity(&session.identity), working_directory, config)
    };
    match records.create(input, now_ms()) {
        Ok(CreateOutcome::Created { record }) => Some(record),
        Ok(CreateOutcome::Exists { .. }) => None,
        Err(error) => {
            tracing::warn!(%error, session = %session.session_id, "discovered session has no valid record");
            None
        }
    }
}

/// The standard provider roots under `$HOME`.
fn default_roots() -> Vec<Root> {
    let home = PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
    let at = |format: Format, rel: &str| Root { format, path: home.join(rel).to_string_lossy().into_owned() };
    let mut roots = vec![
        at(Format::Claude, ".claude/projects"),
        at(Format::Codex, ".codex/sessions"),
        at(Format::Cursor, ".cursor/projects"),
        at(Format::Gemini, ".gemini/tmp"),
        at(Format::Agy, ".gemini/antigravity-cli/conversations"),
        at(Format::Opencode, ".local/share/opencode/storage"),
        at(Format::Pi, ".pi/agent/sessions"),
        at(Format::Muse, ".local/share/muse/sessions"),
    ];
    if let Ok(sandboxes) = std::fs::read_dir(home.join(".gemini-sandbox")) {
        for entry in sandboxes.flatten().filter(|e| e.file_type().is_ok_and(|t| t.is_dir())) {
            let path = entry.path().join(".gemini/tmp").to_string_lossy().into_owned();
            roots.push(Root { format: Format::Gemini, path });
        }
    }
    roots
}

// ── Config ───────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ConfigPatch {
    Replace { config: ConversationConfig },
    SetProvider { provider: Provider },
    SetModel { model: ModelSelection },
    SetReasoning { reasoning: ReasoningSelection },
}

fn apply_patch(current: &ConversationConfig, patch: ConfigPatch) -> ConversationConfig {
    match patch {
        ConfigPatch::Replace { config } => config,
        ConfigPatch::SetProvider { provider } => {
            ConversationConfig { provider, model: ModelSelection::Default, reasoning: ReasoningSelection::Default }
        }
        ConfigPatch::SetModel { model } => ConversationConfig { model, ..current.clone() },
        ConfigPatch::SetReasoning { reasoning } => ConversationConfig { reasoning, ..current.clone() },
    }
}

/// Explicit models through the catalog's aliases; a `Default` model is the catalog's default,
/// else the last resolution of the same provider, else `DEFAULT_MODEL_ID`. Effort values pass
/// through verbatim (CLAUDE.md).
fn resolve(config: &ConversationConfig, last: Option<&ResolvedExecutionConfig>) -> ResolvedExecutionConfig {
    let last = last.filter(|l| l.provider == config.provider);
    let provider = config.provider.as_str();
    let model_id = match &config.model {
        ModelSelection::Explicit { model_id, .. } => catalog::normalize_model_id(provider, model_id),
        ModelSelection::Default => catalog::default_model(provider)
            .map(str::to_owned)
            .or_else(|| last.map(|l| l.model_id.clone()))
            .unwrap_or_else(|| DEFAULT_MODEL_ID.to_string()),
    };
    let reasoning_effort = match &config.reasoning {
        ReasoningSelection::Explicit { effort } => Some(effort.clone()),
        ReasoningSelection::Disabled => None,
        ReasoningSelection::Default => last.and_then(|l| l.reasoning_effort.clone()),
    };
    ResolvedExecutionConfig { provider: config.provider, model_id, reasoning_effort }
}

// Pattern: model-family (docs/patterns.md#model-family)
/// What a conversation runs. A Buddy's conversation (DM, thread seat, run, worker, branch) runs the
/// newest model of its explicit model's family unless the selection is `exact`, with the effort
/// carried over, or moved to the nearest level the newer model offers (the second value says so;
/// the turn logs it). A chat runs its selection as stored. Resolved here, at use, never written
/// back: a catalog bump moves every Buddy on its next turn with no migration.
/// Fix-guard: Buddies pinned gpt-6.2-astra kept running it after gpt-6.3-astra shipped, and the
/// owner re-pinned 36 by hand (2026-12-15). Guards: tests::a_buddy_runs_the_newest_family_member,
/// tests/model_family.rs.
pub(crate) fn effective_config(kind: &ConversationKind, config: &ConversationConfig) -> (ConversationConfig, Option<String>) {
    let ConversationKind::Buddy { .. } = kind else { return (config.clone(), None) };
    let ModelSelection::Explicit { model_id, exact: false } = &config.model else { return (config.clone(), None) };
    let provider = config.provider.as_str();
    let named = catalog::normalize_model_id(provider, model_id);
    let Some(latest) = catalog::superseded_by(provider, &named) else { return (config.clone(), None) };
    let mut note = None;
    let reasoning = match &config.reasoning {
        ReasoningSelection::Explicit { effort } => match catalog::nearest_effort(catalog::model_entry(provider, &named), latest, effort) {
            Some(level) if level == *effort => config.reasoning.clone(),
            Some(level) => {
                note = Some(format!("{} does not offer effort {effort}; running {level}", latest.id));
                ReasoningSelection::Explicit { effort: level }
            }
            None => {
                note = Some(format!("{} does not offer effort {effort}; running its default", latest.id));
                ReasoningSelection::Default
            }
        },
        other => other.clone(),
    };
    let model = ModelSelection::Explicit { model_id: latest.id.clone(), exact: false };
    (ConversationConfig { provider: config.provider, model, reasoning }, note)
}

/// `resolve` of what the record runs (`effective_config`).
fn resolve_record(record: &ConversationRecord) -> ResolvedExecutionConfig {
    resolve(&effective_config(&record.kind, &record.config).0, record.last_resolved_config.as_ref())
}

/// `ConfigErrorSchema`.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ConfigError {
    pub(crate) code: &'static str,
    pub(crate) message: String,
    provider: Provider,
    #[serde(skip_serializing_if = "Option::is_none")]
    model_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    valid_values: Option<Vec<String>>,
}

/// Why the catalog cannot run a selection (`resolveConfigAgainstProviderCatalog`: aliases
/// normalized, a well-formed dynamic model id accepted); `None` = it can.
pub(crate) fn catalog_error(config: &ConversationConfig) -> Option<ConfigError> {
    let provider = config.provider;
    let id = provider.as_str();
    let error = |code, message: String| ConfigError { code, message, provider, model_id: None, valid_values: None };
    let Some(entry) = catalog::provider_entry(id) else {
        return Some(error("provider_unavailable", format!("Provider is unavailable: {id}")));
    };
    let (model_id, explicit) = match &config.model {
        ModelSelection::Explicit { model_id, .. } => (catalog::normalize_model_id(id, model_id), true),
        ModelSelection::Default => (entry.default_model_id.clone(), false),
    };
    let model = entry.models.iter().find(|m| m.id == model_id);
    let dynamic = explicit && entry.supports_dynamic_models && catalog::is_model_valid(id, &model_id);
    if model.is_none() && !dynamic {
        return Some(ConfigError {
            model_id: Some(model_id.clone()),
            valid_values: Some(entry.models.iter().map(|m| m.id.clone()).collect()),
            ..error("model_unavailable", format!("Model is unavailable for {id}: {model_id}"))
        });
    }
    let ReasoningSelection::Explicit { effort } = &config.reasoning else { return None };
    match model.and_then(|m| m.reasoning.as_ref()) {
        None => Some(ConfigError {
            model_id: Some(model_id.clone()),
            ..error("reasoning_unsupported", format!("Reasoning is not supported by {id}/{model_id}"))
        }),
        Some(reasoning) if !reasoning.levels.contains(effort) => Some(ConfigError {
            model_id: Some(model_id.clone()),
            valid_values: Some(reasoning.levels.clone()),
            ..error("reasoning_unavailable", format!("Reasoning effort is unavailable for {id}/{model_id}: {effort}"))
        }),
        Some(_) => None,
    }
}

/// For a selection nobody picked in this request (a Buddy's profile, a remembered seat): `None`
/// when the catalog runs it, else the nearest runnable one on the same provider (its effort
/// dropped, then its model too) and why. `None` too when not even the provider's defaults run:
/// creating then reports the typed error. Fix-guard: create rejects an unrunnable selection, and a
/// Buddy whose profile still named a retired model could no longer open its DM at all. Guard:
/// buddies_channels::tests::a_retired_profile_model_still_opens_the_dm.
pub fn runnable_fallback(config: &ConversationConfig) -> Option<(ConversationConfig, String)> {
    let error = catalog_error(config)?;
    let keep_model = ConversationConfig { reasoning: ReasoningSelection::Default, ..config.clone() };
    let defaults = ConversationConfig { model: ModelSelection::Default, ..keep_model.clone() };
    [keep_model, defaults].into_iter().find(|c| catalog_error(c).is_none()).map(|c| (c, error.message))
}

#[derive(Serialize)]
#[serde(tag = "status", rename_all = "lowercase")]
enum ConfigResolution<'a> {
    #[serde(rename_all = "camelCase")]
    Resolved { catalog_revision: &'static str, value: ResolvedExecutionConfig },
    #[serde(rename_all = "camelCase")]
    Unavailable {
        catalog_revision: &'static str,
        error: ConfigError,
        #[serde(skip_serializing_if = "Option::is_none")]
        last_resolved: Option<&'a ResolvedExecutionConfig>,
    },
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ConfigState<'a> {
    config: &'a ConversationConfig,
    revision: i64,
    resolution: ConfigResolution<'a>,
}

/// `ConversationDetailSchema` (plus `row` so deep links hydrate in one round trip).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ConversationDetail<'a> {
    id: &'a str,
    session_id: &'a str,
    config: ConfigState<'a>,
    queue: &'a [Queued],
    sub_agents: Vec<WireSubAgent>,
    latest_turn: TurnObservation<'a>,
    latest_attempt: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    row: Option<FullWireRow<'a>>,
}

/// `ConversationConfigStateSchema`. A selection the catalog cannot run is `unavailable` with its
/// last resolution; a runnable one shows what a turn will execute.
fn config_state(record: &ConversationRecord) -> ConfigState<'_> {
    // Fix-guard: the port always answered `resolved`, so a retired model never showed as
    // unavailable. Guard: tests::config_state_reports_an_unavailable_model.
    // A Buddy's retired family member is runnable: it runs the family's newest model.
    let resolution = match catalog_error(&effective_config(&record.kind, &record.config).0) {
        None => ConfigResolution::Resolved { catalog_revision: CATALOG_REVISION, value: resolve_record(record) },
        Some(error) => {
            ConfigResolution::Unavailable { catalog_revision: CATALOG_REVISION, error, last_resolved: record.last_resolved_config.as_ref() }
        }
    };
    ConfigState { config: &record.config, revision: record.config_revision, resolution }
}

// ── Commands ─────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "t", rename_all = "lowercase")]
pub enum CreateKind {
    Chat,
    Buddy { context: BuddyContext },
    Fork { from: String },
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateConversation {
    pub command_id: String,
    pub conversation_id: String,
    pub working_directory: String,
    pub config: ConversationConfig,
    #[serde(default)]
    pub initial_message: Option<String>,
    pub kind: CreateKind,
}

/// What a handled command answers. `Silent`: no ack (a command without a commandId, or one
/// whose broadcast patch carries the commandId).
#[derive(Debug, Clone)]
pub enum CommandReply {
    Created(Value),
    Accepted,
    Silent,
}

/// `GeneralCommandErrorSchema` / `ConfigErrorSchema`.
#[derive(Debug, Clone, Serialize)]
pub struct CommandError {
    pub code: String,
    pub message: String,
}

impl CommandError {
    pub fn new(code: &str, message: impl Into<String>) -> Self {
        Self { code: code.to_string(), message: message.into() }
    }

    fn not_found(id: &str) -> Self {
        Self::new("conversation_not_found", format!("Conversation {id} is not open on this server"))
    }
}

impl From<ApiError> for CommandError {
    fn from(error: ApiError) -> Self {
        Self::new("command_failed", error.to_string())
    }
}

type CommandResult = Result<CommandReply, CommandError>;

// ── Runtime ──────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
enum QueueStatus {
    Pending,
    Sending,
}

/// `QueuedMessageSchema`.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct Queued {
    id: String,
    content: String,
    queued_at: String,
    status: QueueStatus,
}

/// A conversation's live turn state. `busy` holds from launch until settle; `stop` is taken by
/// the first Stop, so a stopping turn stays busy until its process is gone.
#[derive(Default)]
struct Live {
    run: RunState,
    queue: VecDeque<Queued>,
    busy: bool,
    stop: Option<oneshot::Sender<()>>,
    /// Sole sender, present only while this chat's driver can accept interrupts in-session.
    interrupts: Option<tokio::sync::mpsc::UnboundedSender<Queued>>,
    /// `MessagePage.epoch`: moves when ingest REPLACED history instead of appending.
    epoch: u32,
}

impl Live {
    /// Where a promoted or interrupting message goes: after a message already being sent.
    fn front_slot(&self) -> usize {
        self.queue.iter().take_while(|q| q.status == QueueStatus::Sending).count()
    }
}

#[derive(Clone, Copy)]
enum PageAt {
    After(i64),
    /// The newest `limit` messages.
    Tail,
    /// The `limit` messages that end just before this seq (older pages, scrolling up).
    Before(i64),
}

/// The history a conversation shows: its transcript with the notes (a failed turn's error text,
/// the owner message of a spawn that failed) spliced in at their anchors. Notes are append-only and
/// anchored at the transcript length when written, so a message's merged seq never changes once
/// shown: transcript message k sits at `k + #{notes anchored at or before k}`, note j at
/// `anchor_j + j`. Returns `(afterSeq, total, messages)` for the window after `at`.
/// Fix-guard: a failed turn's text was only ever broadcast, so a reload lost it. Guard:
/// tests::notes_splice_into_pages_at_stable_seqs.
fn merged_window(
    notes: &[ConversationNote],
    transcript_total: u32,
    at: PageAt,
    limit: u32,
    fetch: impl Fn(i64, u32) -> ApiResult<Vec<WireMessage>>,
) -> ApiResult<(i64, u32, Vec<WireMessage>)> {
    // An anchor past the transcript (it was truncated or rewritten) clamps to its end; anchors never
    // decrease, so the merged order is total.
    let mut anchors = Vec::with_capacity(notes.len());
    let mut previous = 0;
    for note in notes {
        previous = previous.max(note.anchor.min(transcript_total));
        anchors.push(previous);
    }
    let total = transcript_total + notes.len() as u32;
    let after = match at {
        PageAt::After(after) => after,
        PageAt::Before(before) => (before - i64::from(limit) - 1).max(-1),
        PageAt::Tail => (i64::from(total) - i64::from(limit) - 1).max(-1),
    };
    // `Before` ends just before its seq even when fewer than `limit` messages precede it. Both
    // paging modes count in merged seqs (transcript + notes), the seqs the client holds.
    let limit = match at {
        PageAt::Before(before) => (before - 1 - after).clamp(0, i64::from(limit)) as u32,
        PageAt::After(_) | PageAt::Tail => limit,
    };
    let note_seq = |j: usize| i64::from(anchors[j]) + j as i64;
    // Transcript messages at or before `after`: every merged position up to it is a note or one of them.
    let notes_before = (0..notes.len()).filter(|&j| note_seq(j) <= after).count() as i64;
    let skipped = (after + 1 - notes_before).max(0);
    let mut window: Vec<(i64, WireMessage)> = fetch(skipped - 1, limit)?
        .into_iter()
        .enumerate()
        .map(|(i, message)| {
            let k = skipped as u32 + i as u32;
            (i64::from(k) + anchors.iter().filter(|&&a| a <= k).count() as i64, message)
        })
        .collect();
    for (j, note) in notes.iter().enumerate().filter(|(j, _)| note_seq(*j) > after) {
        let message = WireMessage {
            role: note.role.clone(),
            body: json!({ "t": "text", "text": note.text }),
            timestamp: iso(note.at_ms as f64),
            completed_at: None,
        };
        window.push((note_seq(j), message));
    }
    window.sort_by_key(|(seq, _)| *seq);
    Ok((after, total, window.into_iter().take(limit as usize).map(|(_, message)| message).collect()))
}

/// How many transcript lines `catch_up` looks past a note's anchor for ones stamped before it.
const NOTE_CATCH_UP: u32 = 32;

/// Move each note past transcript messages stamped no later than it. A note is written at settle,
/// when the watcher may not yet have ingested the failed turn's last lines (or committed a new
/// session's binding), so its stored anchor can fall short and a reload showed the error above the
/// turn it ended. Lines written after the note (the next turn) are stamped later, so they never
/// move it: a seq once shown stays. `from(start)` also includes the immediately preceding
/// message for a Gemini failure that might already be in the provider's transcript.
/// Fix-guard: tests::a_note_follows_lines_of_its_turn_ingested_after_it.
fn catch_up(notes: Vec<ConversationNote>, total: u32, from: impl Fn(u32) -> ApiResult<Vec<Message>>) -> ApiResult<Vec<ConversationNote>> {
    let mut visible = Vec::with_capacity(notes.len());
    for mut note in notes {
        let text = note.text.strip_prefix("error: ").unwrap_or(&note.text);
        let gemini = note.role == "system"
            && (text.starts_with(QUOTA_NOTE) || text == "Gemini ended the turn without a reply." || quota_reset(text).is_some());
        let start = note.anchor.saturating_sub(u32::from(gemini));
        if start < total {
            let page = from(start)?;
            let skip = (note.anchor - start) as usize;
            let earlier =
                page.iter().skip(skip).take(NOTE_CATCH_UP as usize).take_while(|m| m.at.is_some_and(|at| at <= note.at_ms as f64));
            let end = skip + earlier.count();
            note.anchor = start + end as u32;
            // agy 1.6.5 records the same 429 as the live system note. Deduplicate before
            // pagination to keep totals and cursors consistent. Guard: quota_note_only_once.
            if gemini
                && page.get(..end).and_then(|rows| rows.last()).is_some_and(|m| m.role == Role::System && m.content.starts_with(QUOTA_NOTE))
            {
                continue;
            }
        }
        visible.push(note);
    }
    Ok(visible)
}

/// Recover a poisoned lock: every guarded value here is a cache or a connection whose open
/// transaction rolled back when the panicking holder unwound.
fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

pub struct Core {
    pub config: ServerConfig,
    pub events: Arc<EventBus>,
    pub records: Arc<Mutex<Records>>,
    pub ingest_reader: Arc<Mutex<IngestReader>>,
    pub attempts: Arc<Mutex<rusqlite::Connection>>,
    live: tokio::sync::Mutex<HashMap<String, Live>>,
    rows: Mutex<HashMap<String, Row>>,
    /// The sub-agents last sent per conversation, so ingest commits patch only what changed.
    sub_agents: Mutex<HashMap<String, Vec<WireSubAgent>>>,
    by_session: Arc<Mutex<HashMap<String, String>>>,
    loaded: AtomicBool,
    /// Set by `adopt_executions` at boot: grants and the MCP address. A process-lifetime cycle
    /// (AppState → manager → AppState), which is fine for the one manager a server has.
    app: OnceLock<AppState>,
    /// Runs whose live turns this backend adopted at boot; the Buddy runner takes them over.
    adopted: Mutex<Vec<AdoptedRun>>,
    watcher: Mutex<Option<watch::Handle>>,
}

/// The conversation is already running a turn.
#[derive(Debug)]
pub struct SeatBusy;

/// A run whose turn outlived the backend that claimed it (see `adopt_executions`). `outcome` is sent
/// once the conversation is free again, the moment `run_buddy_turn` would have returned.
pub struct AdoptedRun {
    pub conversation_id: String,
    pub seat: RunSeat,
    pub outcome: oneshot::Receiver<Adopted>,
}

pub struct ConversationManager(Arc<Core>);

/// Methods live on `Core` with an `Arc<Self>` receiver (a turn task outlives the call).
impl Deref for ConversationManager {
    type Target = Arc<Core>;
    fn deref(&self) -> &Arc<Core> {
        &self.0
    }
}

impl ConversationManager {
    pub fn new(
        config: ServerConfig,
        events: Arc<EventBus>,
        records: Arc<Mutex<Records>>,
        ingest_reader: Arc<Mutex<IngestReader>>,
        attempts: Arc<Mutex<rusqlite::Connection>>,
    ) -> Self {
        Self(Arc::new(Core {
            config,
            events,
            records,
            ingest_reader,
            attempts,
            live: tokio::sync::Mutex::new(HashMap::new()),
            rows: Mutex::new(HashMap::new()),
            sub_agents: Mutex::new(HashMap::new()),
            by_session: Arc::new(Mutex::new(HashMap::new())),
            loaded: AtomicBool::new(false),
            app: OnceLock::new(),
            adopted: Mutex::new(Vec::new()),
            watcher: Mutex::new(None),
        }))
    }
}

/// Leads a Buddy turn started over on a new provider session (`Core::start_over`).
const LOST_SESSION_NOTE: &str = "NOTE: the provider lost this conversation's earlier session, so you do not remember its earlier turns, and anything below that says you do is wrong. Before acting, read back what you need: the thread (channel_read), the task, and your notes.";

impl Core {
    /// Both stores on a blocking thread, always locked records-then-ingest.
    async fn db<T, F>(&self, f: F) -> ApiResult<T>
    where
        T: Send + 'static,
        F: FnOnce(&mut Records, &IngestReader) -> ApiResult<T> + Send + 'static,
    {
        let (records, reader) = (self.records.clone(), self.ingest_reader.clone());
        tokio::task::spawn_blocking(move || f(&mut locked(&records), &locked(&reader))).await?
    }

    pub(crate) async fn record(&self, id: &str) -> ApiResult<Option<ConversationRecord>> {
        let id = id.to_string();
        self.db(move |records, _| Ok(records.get(&id)?)).await
    }

    /// The harness (provider name) of a conversation, if it exists.
    pub async fn harness_of(&self, id: &str) -> Option<String> {
        let record = self.record(id).await.ok().flatten()?;
        Some(record.config.provider.as_str().to_string())
    }

    fn patch(&self, id: &str, patch: Value) {
        self.events.broadcast_frame(&ServerFrame::Patch { id: id.to_string(), patch });
    }

    fn patch_typed(&self, id: &str, patch: impl Serialize) {
        self.events.broadcast_frame(&PatchFrame { r#type: "patch", id, patch });
    }

    fn patch_queue(&self, id: &str, live: &Live) {
        self.patch(id, json!({ "t": "queue", "queue": live.queue }));
    }

    fn patch_run(&self, id: &str, run: RunState) {
        self.patch(id, json!({ "t": "run", "run": run }));
    }

    /// `{ t: 'subagent' }` for each sub-agent that is new or changed since the last commit.
    /// Fix-guard: the port never sent this patch, so an open chat's sub-agent list froze until a
    /// reload. Guard: tests::sub_agent_patches_carry_only_changes.
    fn patch_sub_agents(&self, observed: Vec<(String, Vec<WireSubAgent>)>) {
        let mut patches = Vec::new();
        {
            let mut sent = locked(&self.sub_agents);
            for (id, agents) in observed {
                let before = sent.get(&id);
                let changed = agents.iter().filter(|agent| before.is_none_or(|b| !b.contains(agent)));
                patches.extend(changed.map(|agent| (id.clone(), agent.clone())));
                match agents.is_empty() {
                    true => sent.remove(&id),
                    false => sent.insert(id, agents),
                };
            }
        }
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct SubAgentPatch<'a> {
            t: &'static str,
            sub_agent: &'a WireSubAgent,
        }
        for (id, agent) in patches {
            self.patch_typed(&id, SubAgentPatch { t: "subagent", sub_agent: &agent });
        }
    }

    /// Store rows in the cache and broadcast them with their live run state (zero `Value` DOM).
    async fn publish_rows(&self, rows: Vec<Row>) {
        if rows.is_empty() {
            return;
        }
        {
            let mut cache = locked(&self.rows);
            for row in &rows {
                cache.insert(row.id.clone(), row.clone());
            }
        }
        let live = self.live.lock().await;
        let encoded = build_encoded_rows(rows.iter().map(|r| (r, live.get(&r.id).map_or(RunState::Idle, |l| l.run))));
        self.events.broadcast_frame(&RowsFrame { r#type: "rows", encoded });
    }

    /// Non-archived cached rows sorted newest-first with live `run` states stamped.
    async fn visible_sorted_rows(&self, archived: &HashSet<String>) -> Vec<Row> {
        let mut sorted: Vec<Row> = locked(&self.rows).values().filter(|r| !is_archived_row(r, archived)).cloned().collect();
        sorted.sort_by(cmp_row_newest);
        let live = self.live.lock().await;
        for row in &mut sorted {
            row.run = live.get(&row.id).map_or(RunState::Idle, |l| l.run);
        }
        sorted
    }

    /// Bounded recent-first rows for `hello`, excluding archived Buddies, plus hydration status.
    pub async fn hello_rows(&self, limit: Option<usize>, archived: &HashSet<String>) -> HelloSlice {
        let limit = limit.filter(|&n| n > 0).map_or_else(hello_row_limit, |n| n.min(HELLO_ROW_LIMIT_MAX));
        // Read `loaded` BEFORE locking `self.rows` (first statement of `visible_sorted_rows`) so a
        // concurrent `load_all` that populates rows then sets `loaded = true` (Release) never yields
        // an empty slice with `loading = false`.
        let loading = !self.loaded.load(Ordering::Acquire);
        let sorted = self.visible_sorted_rows(archived).await;
        let total_rows = sorted.len();
        let active_ids: HashSet<&str> = sorted.iter().filter(|r| r.run != RunState::Idle).map(|r| r.id.as_str()).collect();
        let (rows, has_more, next_cursor) = select_hello_slice(&sorted, limit, &active_ids);
        HelloSlice { rows, loading, total_rows, has_more, next_cursor }
    }

    /// Cursor-paginated newest-first rows (`GET /api/conversations`), serialized directly from the
    /// borrowed page without building an intermediate `Value` DOM.
    async fn list_page(&self, limit: usize, before: Option<&RowCursor>, archived: &HashSet<String>) -> String {
        let limit = limit.max(1);
        let sorted = self.visible_sorted_rows(archived).await;
        let total_rows = sorted.len();
        let start = match before {
            Some(c) => sorted
                .iter()
                .position(|r| r.activity_at.total_cmp(&c.activity_at).then_with(|| r.id.cmp(&c.id)).is_lt())
                .unwrap_or(sorted.len()),
            None => 0,
        };
        let tail = &sorted[start..];
        let has_more = tail.len() > limit;
        let page = &tail[..tail.len().min(limit)];
        let next_cursor = has_more.then(|| page.last().map(|r| RowCursor { activity_at: r.activity_at, id: r.id.clone() })).flatten();
        let response =
            ConversationListPage { total_rows, has_more, next_cursor, encoded: build_encoded_rows(page.iter().map(|r| (r, r.run))) };
        serde_json::to_string(&response).expect("ConversationListPage serializes")
    }

    // ── ingest bridge ──

    /// Startup hydration: discover unclaimed transcripts, cache everything (so live unarchive
    /// works), broadcast only non-archived rows, and restore queues.
    async fn load_all(self: &Arc<Self>, archived: &HashSet<String>) -> ApiResult<()> {
        let index = self.by_session.clone();
        let rows = self
            .db(move |records, reader| {
                let (_, sessions, _) = reader.list_sessions(0)?;
                let mut summaries = records.list_summaries()?;
                let claimed: HashSet<&str> = summaries.iter().flat_map(|s| s.sessions.iter().map(|k| k.session_id.as_str())).collect();
                let unclaimed: Vec<&SessionRow> = sessions.iter().filter(|s| !claimed.contains(s.session_id.as_str())).collect();
                let discovered: Vec<RecordSummary> =
                    unclaimed.into_iter().filter_map(|s| discover(records, s)).map(|r| summary_of(&r)).collect();
                summaries.extend(discovered);
                let by_id: HashMap<&str, &SessionRow> = sessions.iter().map(|s| (s.session_id.as_str(), s)).collect();
                let mut map = locked(&index);
                map.clear();
                for summary in summaries.iter().filter(|s| s.status == RecordStatus::Active) {
                    for key in &summary.sessions {
                        map.insert(key.session_id.clone(), summary.conversation_id.clone());
                    }
                }
                let conversation_of = |sid: &str| map.get(sid).cloned();
                Ok(summaries
                    .iter()
                    .filter_map(|summary| {
                        let bound: Vec<&SessionRow> =
                            summary.sessions.iter().filter_map(|k| by_id.get(k.session_id.as_str()).copied()).collect();
                        listing(summary, &bound, reader, &conversation_of)
                    })
                    .collect::<Vec<Row>>())
            })
            .await?;
        {
            let mut cache = locked(&self.rows);
            cache.clear();
            for row in rows {
                cache.insert(row.id.clone(), row);
            }
        }
        self.loaded.store(true, Ordering::Release);
        let visible = self.visible_sorted_rows(archived).await;
        let ids: Vec<String> = visible.iter().map(|r| r.id.clone()).collect();
        let active_ids: HashSet<&str> = visible.iter().filter(|r| r.run != RunState::Idle).map(|r| r.id.as_str()).collect();
        let (slice, has_more, next_cursor) = select_hello_slice(&visible, hello_row_limit(), &active_ids);
        if !slice.is_empty() {
            self.events.broadcast_frame(&RowsFrame { r#type: "rows", encoded: build_encoded_rows(slice.iter().map(|r| (r, r.run))) });
        }
        self.events.broadcast_frame(&ServerFrame::Ready { conversation_ids: ids, total_rows: Some(visible.len()), has_more, next_cursor });
        self.restore_queues().await
    }

    /// Queued inputs survive a restart; one already executing is dropped, never replayed
    /// (records/store.rs: the August rule).
    async fn restore_queues(self: &Arc<Self>) -> ApiResult<()> {
        let inputs = self
            .db(|records, _| {
                let mut pending = Vec::new();
                for id in records.conversations_with_inputs()? {
                    for input in records.list_inputs(&id)? {
                        if input.executing_at.is_some() {
                            records.settle_input(&input.id)?;
                        } else {
                            pending.push(input);
                        }
                    }
                }
                Ok(pending)
            })
            .await?;
        let mut ids = BTreeSet::new();
        {
            let mut live = self.live.lock().await;
            for input in inputs {
                let content = serde_json::from_str::<Value>(&input.body)
                    .ok()
                    .and_then(|b| b["content"].as_str().map(str::to_owned))
                    .unwrap_or_default();
                let queued = Queued { id: input.id, content, queued_at: input.queued_at, status: QueueStatus::Pending };
                live.entry(input.conversation_id.clone()).or_default().queue.push_back(queued);
                ids.insert(input.conversation_id);
            }
        }
        for id in ids {
            self.pump(&id).await;
        }
        Ok(())
    }

    async fn on_changes(&self, committed: Committed) -> ApiResult<()> {
        if !self.loaded.load(Ordering::Acquire) {
            return Ok(());
        }
        let index = self.by_session.clone();
        let (rows, mut gone, rewritten, agents) = self
            .db(move |records, reader| {
                let mut touched = BTreeSet::new();
                let mut rewritten = BTreeSet::new();
                for sid in &committed.session_ids {
                    let known = locked(&index).get(sid).cloned();
                    let id = match known {
                        Some(id) => Some(id),
                        None => match reader.session(sid)? {
                            None => None,
                            Some(row) => match records.find_by_session(row.provider, sid)? {
                                Some(record) => (record.status == RecordStatus::Active).then_some(record.conversation_id),
                                None => discover(records, &row).map(|r| r.conversation_id),
                            },
                        },
                    };
                    if let Some(id) = id {
                        if committed.rewritten.contains(sid) {
                            rewritten.insert(id.clone());
                        }
                        locked(&index).insert(sid.clone(), id.clone());
                        touched.insert(id);
                    }
                }
                for sid in &committed.removed {
                    if let Some(id) = locked(&index).get(sid).cloned() {
                        touched.insert(id);
                    }
                }
                let (mut rows, mut gone, mut agents) = (Vec::new(), Vec::new(), Vec::new());
                for id in touched {
                    let row = match records.get(&id)? {
                        Some(record) => {
                            let summary = summary_of(&record);
                            let sessions = bound_sessions(&summary, reader)?;
                            agents.push((id.clone(), current_row(&record, &sessions).map(sub_agents_of).unwrap_or_default()));
                            let refs: Vec<&SessionRow> = sessions.iter().collect();
                            let map = locked(&index);
                            listing(&summary, &refs, reader, &|sid: &str| map.get(sid).cloned())
                        }
                        None => None,
                    };
                    match row {
                        Some(row) => rows.push(row),
                        None => gone.push(id),
                    }
                }
                Ok((rows, gone, rewritten, agents))
            })
            .await?;
        self.publish_rows(rows).await;
        self.patch_sub_agents(agents);
        if !gone.is_empty() {
            // Fix-guard: sub_agents kept an entry for every conversation that left the list, for the
            // life of the process. Guard: tests::sub_agent_cache_forgets_deleted_conversations.
            let mut sent = locked(&self.sub_agents);
            gone.iter().for_each(|id| drop(sent.remove(id)));
        }
        if !gone.is_empty() {
            let mut cache = locked(&self.rows);
            gone.retain(|id| cache.remove(id).is_some());
        }
        if !gone.is_empty() {
            self.events.broadcast_frame(&ServerFrame::Removed { ids: gone });
        }
        if !rewritten.is_empty() {
            let mut live = self.live.lock().await;
            for id in &rewritten {
                live.entry(id.clone()).or_default().epoch += 1;
            }
            drop(live);
            for id in &rewritten {
                self.patch(id, json!({ "t": "rewritten" }));
            }
        }
        Ok(())
    }

    // ── reads ──

    async fn page(&self, id: &str, at: PageAt, limit: u32) -> ApiResult<Option<MessagesPage>> {
        let epoch = self.live.lock().await.get(id).map_or(0, |l| l.epoch);
        let id = id.to_string();
        self.db(move |records, reader| {
            let Some(record) = records.get(&id)? else { return Ok(None) };
            let (_, prefixes) = record_prefixes(&record, reader)?;
            let transcript = |after: i64, limit: u32| -> ApiResult<(u32, Vec<WireMessage>)> {
                match prefixes.is_empty() {
                    true => Ok((0, Vec::new())),
                    false => {
                        let page = reader.merged_page(&prefixes, after, limit)?;
                        Ok((page.total, page.messages.iter().map(wire_message).collect()))
                    }
                }
            };
            let total = transcript(-1, 0)?.0;
            let notes = catch_up(records.list_notes(&id)?, total, |start| {
                Ok(reader.merged_page(&prefixes, i64::from(start) - 1, NOTE_CATCH_UP + 1)?.messages)
            })?;
            let (after_seq, total, messages) = merged_window(&notes, total, at, limit, |after, n| Ok(transcript(after, n)?.1))?;
            Ok(Some(MessagesPage { epoch, total, after_seq, messages }))
        })
        .await
    }

    /// `ConversationDetailSchema` (plus `row` so deep links hydrate in one round trip), serialized
    /// directly from borrowed fields without an intermediate `Value` DOM.
    async fn detail(&self, id: &str) -> ApiResult<Option<String>> {
        let (queue, run) =
            self.live.lock().await.get(id).map(|l| (l.queue.iter().cloned().collect::<Vec<Queued>>(), l.run)).unwrap_or_default();
        let cached_row = locked(&self.rows).get(id).cloned();
        let owned = id.to_string();
        let index = self.by_session.clone();
        let Some((record, current, row)) = self
            .db(move |records, reader| {
                let Some(record) = records.get(&owned)? else { return Ok(None) };
                let current = match &record.current_session {
                    Some(binding) => reader.session(&binding.session_id)?,
                    None => None,
                };
                let row = match cached_row {
                    Some(row) => Some(row),
                    None => {
                        let summary = summary_of(&record);
                        let sessions = bound_sessions(&summary, reader)?;
                        let refs: Vec<&SessionRow> = sessions.iter().collect();
                        let map = locked(&index);
                        listing(&summary, &refs, reader, &|sid| map.get(sid).cloned())
                    }
                };
                Ok(Some((record, current, row)))
            })
            .await?
        else {
            return Ok(None);
        };
        let attempts = self.attempts.clone();
        let owned = id.to_string();
        let latest_attempt = tokio::task::spawn_blocking(move || {
            let rows = unleashd_ingest::attempts::query(&locked(&attempts), Some(&owned), None, None, None, None, 1);
            rows.ok().and_then(|rows| rows.into_iter().next()).and_then(|row| serde_json::from_str::<Value>(&row).ok())
        })
        .await?;
        let detail = ConversationDetail {
            id: &record.conversation_id,
            session_id: record.current_session.as_ref().map_or("", |s| s.session_id.as_str()),
            config: config_state(&record),
            queue: &queue,
            sub_agents: current.as_ref().map(sub_agents_of).unwrap_or_default(),
            latest_turn: latest_turn(&record, current.as_ref()),
            latest_attempt,
            row: row.as_ref().map(|r| full_wire_row(r, run)),
        };
        Ok(Some(serde_json::to_string(&detail).expect("ConversationDetail serializes")))
    }

    /// What the context meter reads about one conversation (`None`: no such record).
    async fn context_subject(&self, id: &str) -> ApiResult<Option<(context_meter::Subject, Option<(String, String)>)>> {
        let owned = id.to_string();
        self.db(move |records, reader| {
            let Some(record) = records.get(&owned)? else { return Ok(None) };
            let (sessions, prefixes) = record_prefixes(&record, reader)?;
            let history_chars = match prefixes.is_empty() {
                true => 0,
                false => {
                    reader.merged_page(&prefixes, -1, u32::MAX)?.messages.iter().map(|m| body_chars(&crate::content::body_of(m))).sum()
                }
            };
            let session_id = record.current_session.as_ref().map(|s| s.session_id.clone()).unwrap_or_default();
            let current = sessions.iter().find(|s| s.session_id == session_id);
            // The harness's session log: retroactive, so an idle thread still shows a real number.
            let context = match session_id.is_empty() {
                true => None,
                false => reader.latest_context(&session_id)?,
            };
            let resolved = resolve_record(&record);
            let live = record.current_session.as_ref().and_then(|s| s.latest_usage.as_ref());
            let buddy = match &record.kind {
                ConversationKind::Buddy { context, .. } => Some((context.buddy_id.clone(), context.workspace_id.clone())),
                _ => None,
            };
            let mcp_chars = match &record.kind {
                ConversationKind::Buddy { .. } => crate::buddies_mcp::tool_manifest(false).chars().count(),
                ConversationKind::Builder => crate::buddies_mcp::tool_manifest(true).chars().count(),
                ConversationKind::Chat | ConversationKind::Worker { .. } => 0,
            };
            let subject = context_meter::Subject {
                id: record.conversation_id.clone(),
                session_id,
                provider: record.config.provider,
                observed_model: current.and_then(|s| s.observed_model.clone()),
                model_id: Some(resolved.model_id).filter(|m| m != DEFAULT_MODEL_ID),
                live: live.map(|u| (u.context_tokens as f64, u.context_window.map(|w| w as f64))),
                resumed_from: record.creation.as_ref().and_then(|c| c.resumed_from_conversation_id.clone()),
                history_chars,
                branch_handoff: record.creation.as_ref().and_then(|c| c.branch.as_ref()).map(|b| b.handoff.clone()),
                briefing: None,
                mcp_chars,
                usage: current.and_then(|s| s.usage.clone()),
                context,
            };
            Ok(Some((subject, buddy)))
        })
        .await
    }

    pub async fn tail_messages(&self, conversation_id: &str, limit: usize) -> ApiResult<Vec<Value>> {
        let limit = u32::try_from(limit).unwrap_or(u32::MAX);
        let page = self.page(conversation_id, PageAt::Tail, limit).await?;
        let page = page.ok_or_else(|| ApiError::not_found(format!("conversation {conversation_id} not found")))?;
        Ok(page.messages.into_iter().map(|m| serde_json::to_value(m).expect("WireMessage serializes")).collect())
    }

    // ── turns ──

    /// Start the next queued message if the conversation is idle.
    async fn pump(self: &Arc<Self>, id: &str) {
        let (item, stop) = {
            let mut live = self.live.lock().await;
            let Some(l) = live.get_mut(id) else { return };
            if l.busy {
                return;
            }
            let Some(front) = l.queue.front_mut() else { return };
            front.status = QueueStatus::Sending;
            let item = front.clone();
            let (tx, rx) = oneshot::channel();
            (l.busy, l.stop, l.run) = (true, Some(tx), RunState::Running);
            self.patch_queue(id, l);
            (item, rx)
        };
        self.patch_run(id, RunState::Running);
        self.launch(id.to_string(), item, stop);
    }

    /// A plain fn, so the spawned task's type does not contain `pump`'s (which calls this).
    fn launch(self: &Arc<Self>, id: String, item: Queued, stop: oneshot::Receiver<()>) {
        let core = self.clone();
        tokio::spawn(async move {
            let (input, at) = (item.id.clone(), now_iso());
            if let Err(error) = core.db(move |records, _| Ok(records.mark_input_executing(&input, &at)?)).await {
                tracing::warn!(%error, "mark input executing failed");
            }
            core.echo_input(&id, &item);
            let outcome =
                core.execute(&id, item.content.clone(), TURN_MAX_RUNTIME_MS, Access::default(), Some(item.id.clone()), stop).await;
            tracing::info!(conversation = %id, reason = %outcome.reason, "owner turn settled");
            core.settle_input(item.id.clone()).await;
            core.finish(&id, Some(&item.id)).await;
            core.pump(&id).await;
        });
    }

    fn echo_input(&self, id: &str, item: &Queued) {
        self.events.broadcast_frame(&ServerFrame::Message {
            conversation_id: id.to_string(),
            role: "user".into(),
            body: json!({ "t": "text", "text": item.content }),
        });
    }

    async fn settle_input(&self, input: String) {
        if let Err(error) = self.db(move |records, _| Ok(records.settle_input(&input)?)).await {
            tracing::warn!(%error, "settle input failed");
        }
    }

    // Pattern: durable-intake (docs/patterns.md#durable-intake)
    // Direct chats bypass channel delivery. Interrupt used to kill Gemini and its helpers even
    // when it could accept the correction directly. Guard: a_chat_interrupt_keeps_the_queue.
    pub(crate) async fn steer_chat(&self, id: &str, mut socket: axum::extract::ws::WebSocket, granted: impl Fn() -> bool) {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        {
            let mut live = self.live.lock().await;
            let Some(l) = live.get_mut(id) else { return };
            if !granted() || l.stop.is_none() || l.interrupts.is_some() {
                return;
            }
            l.interrupts = Some(tx);
        }
        let refused = loop {
            let item = tokio::select! {
                _ = socket.recv() => break false,
                item = rx.recv() => match item {
                    Some(item) if !rx.is_closed() && granted() => item,
                    _ => return,
                }
            };
            if !crate::buddies_mcp::prompt_driver(&mut socket, item.content.clone()).await {
                break true;
            }
            {
                let mut live = self.live.lock().await;
                let Some(l) = live.get_mut(id) else { return };
                // The old driver must never retire the new turn's input after a handoff.
                if rx.is_closed() || !granted() {
                    return;
                }
                l.queue.retain(|q| q.id != item.id);
                self.echo_input(id, &item);
                self.patch_queue(id, l);
            }
            self.settle_input(item.id).await;
        };
        let mut live = self.live.lock().await;
        if let Some(l) = live.get_mut(id)
            && !rx.is_closed()
        {
            l.interrupts = None;
            // Only an explicit interrupt awaiting handoff can fall back to stop-and-send.
            if (refused || !rx.is_empty())
                && let Some(stop) = l.stop.take()
            {
                let _ = stop.send(());
            }
        }
    }

    async fn finish(&self, id: &str, settled: Option<&str>) {
        let mut live = self.live.lock().await;
        if let Some(l) = live.get_mut(id) {
            (l.busy, l.stop, l.run) = (false, None, RunState::Idle);
            l.interrupts = None;
            if let Some(settled) = settled {
                l.queue.retain(|q| q.id != settled);
            }
            // A disconnect or end-of-turn race leaves unaccepted interrupts first in line.
            let retry = l.front_slot();
            for item in l.queue.iter_mut().take(retry) {
                item.status = QueueStatus::Pending;
            }
            if settled.is_some() || retry > 0 {
                self.patch_queue(id, l);
            }
        }
        drop(live);
        self.patch_run(id, RunState::Idle);
    }

    async fn execute(
        self: &Arc<Self>,
        id: &str,
        prompt: String,
        max_runtime_ms: u64,
        access: Access,
        queue_message_id: Option<String>,
        stop: oneshot::Receiver<()>,
    ) -> TurnOutcome {
        // An owner turn (it has a queue message) shows its prompt as typed; a Buddy turn's prompt is a briefing.
        let echo = queue_message_id.is_some().then(|| prompt.clone());
        let fresh = access.fresh_prompt.clone();
        let mut outcome = self.run_prepared(id, prompt.clone(), max_runtime_ms, access.clone(), queue_message_id.clone(), stop).await;
        if outcome.reason == Termination::SessionGone.as_str() {
            outcome = self.start_over(id, outcome, fresh.unwrap_or(prompt), max_runtime_ms, access, queue_message_id).await;
        }
        self.note_failure(id, echo, &outcome).await;
        outcome
    }

    /// The CLI rejected the stored provider session (expired or unknown: the one error each harness
    /// names, `Termination::SessionGone`; a network or auth error never reaches here), and the turn
    /// did nothing before that. Clear it (its transcript stays in the history), say so in the
    /// transcript, and run the same turn once on a new session. A second rejection is the turn's failure.
    async fn start_over(
        self: &Arc<Self>,
        id: &str,
        rejected: TurnOutcome,
        prompt: String,
        max_runtime_ms: u64,
        access: Access,
        queue_message_id: Option<String>,
    ) -> TurnOutcome {
        let Some(old) = rejected.resumed.clone() else { return rejected };
        // The first attempt's Stop went with it: arm a new one before anything else. A missing sender
        // means the owner stopped (or deleted) it while the rejection settled, so nothing starts over.
        let (tx, stop) = oneshot::channel();
        match self.live.lock().await.get_mut(id) {
            Some(l) if l.stop.is_some() => l.stop = Some(tx),
            _ => return TurnOutcome { reason: Termination::UserStop.as_str().into(), error: None, ..rejected },
        }
        let (owned, session) = (id.to_string(), old.clone());
        if let Err(error) = self.db(move |records, _| Ok(records.invalidate_current_session(&owned, &session, now_ms())?)).await {
            tracing::warn!(%error, conversation = %id, "could not clear a rejected provider session");
            return rejected;
        }
        let notice = format!(
            "The provider no longer has this conversation's saved session ({}). Started a new session; earlier messages stay in the history, but the provider does not remember them.",
            old.chars().take(8).collect::<String>()
        );
        self.events.broadcast_frame(&ServerFrame::Message {
            conversation_id: id.to_string(),
            role: "system".into(),
            body: json!({ "t": "text", "text": notice }),
        });
        self.note_history(id, Vec::new(), &notice).await;
        // A Buddy turn's prompt holds only the posts it had not read, and may say "this conversation
        // still holds what you did": on a new session neither is true unless it is told.
        let prompt = match access.run.is_some() {
            true => format!("{LOST_SESSION_NOTE}\n\n{prompt}"),
            false => prompt,
        };
        let access = Access { fresh_prompt: None, ..access };
        self.run_prepared(id, prompt, max_runtime_ms, access, queue_message_id, stop).await
    }

    /// Persist a failed turn's text so a reload shows it (the live frame is not history). When the
    /// process never started, no transcript holds the owner's message either: echo it first.
    /// Fix-guard: both lived only in the live view. Guard: tests::a_failed_spawn_is_history_after_a_reload.
    async fn note_failure(&self, id: &str, echo: Option<String>, outcome: &TurnOutcome) {
        let Some(error) = outcome.error.clone() else { return };
        // `settle` left a rejected session unsaid in case the turn started over. It did not (an
        // adopted turn, a second rejection, a failed clear), so an open chat hears it here.
        if outcome.reason == Termination::SessionGone.as_str() {
            self.events.broadcast_frame(&ServerFrame::Message {
                conversation_id: id.to_string(),
                role: "system".into(),
                body: json!({ "t": "text", "text": error }),
            });
        }
        let echo = echo.filter(|_| outcome.reason == "spawn_failed");
        self.note_history(id, echo.into_iter().collect(), &error).await;
    }

    /// Notes at the end of the conversation's transcript: `echoed` user lines, then one system line.
    async fn note_history(&self, id: &str, echoed: Vec<String>, system: &str) {
        let (owned, system) = (id.to_string(), system.to_string());
        let written = self
            .db(move |records, reader| {
                let Some(record) = records.get(&owned)? else { return Ok(()) };
                let (_, prefixes) = record_prefixes(&record, reader)?;
                let anchor = if prefixes.is_empty() { 0 } else { reader.merged_page(&prefixes, -1, 0)?.total };
                let mut notes: Vec<(&str, &str)> = echoed.iter().map(|text| ("user", text.as_str())).collect();
                notes.push(("system", &system));
                Ok(records.add_notes(&owned, anchor, &notes, now_ms())?)
            })
            .await;
        if let Err(error) = written {
            tracing::warn!(%error, conversation = %id, "a system note could not be recorded as history");
        }
    }

    async fn run_prepared(
        self: &Arc<Self>,
        id: &str,
        prompt: String,
        max_runtime_ms: u64,
        access: Access,
        queue_message_id: Option<String>,
        stop: oneshot::Receiver<()>,
    ) -> TurnOutcome {
        let ctx = TurnContext {
            events: self.events.clone(),
            attempts: self.attempts.clone(),
            executions_dir: self.config.executions_dir.clone(),
        };
        let queued = queue_message_id.clone();
        let (spec, grant) = match self.prepare(id, prompt, max_runtime_ms, access, queue_message_id).await {
            Ok(prepared) => prepared,
            // Scoped to this conversation (attempt + system message), never a broadcast `error`.
            Err(error) => return turns::fail_unstarted(&ctx, id, queued.as_deref(), error.to_string()),
        };
        let provider = spec.harness.provider();
        let (core, owner) = (self.clone(), id.to_string());
        let on_session = move |session_id: &str| core.bind_session(&owner, provider, session_id);
        let resumed = spec.resume_session_id.clone();
        let mut outcome = turns::run_turn(&ctx, spec, stop, &on_session).await;
        outcome.resumed = resumed;
        // The grant's token is readable by the agent's shell: revoke it at settle.
        if let (Some(token), Some(app)) = (grant, self.app.get()) {
            app.grants.revoke(&token);
        }
        // Not a rejected session: `start_over` clears it, and binding it first would race that write.
        if let (Some(session_id), false) = (&outcome.session_id, outcome.reason == Termination::SessionGone.as_str()) {
            self.bind_session(id, provider, session_id);
        }
        self.observe_turn(id, provider, &outcome).await;
        outcome
    }

    /// Turn end: file the turn's usage under its session and send `{ t: 'turn', latestTurn }`.
    /// Fix-guard: the port never wrote `latest_usage` nor sent this patch, so the context meter
    /// stayed empty or stale. Guard: tests::a_settled_turn_files_usage_and_patches_latest_turn.
    async fn observe_turn(&self, id: &str, provider: Provider, outcome: &TurnOutcome) {
        let (owned, usage, session) = (id.to_string(), outcome.usage.clone(), outcome.session_id.clone());
        let observed = self
            .db(move |records, reader| {
                if let (Some(usage), Some(session_id)) = (usage, session) {
                    // bind_session's durable write is spawned: commit the binding here first, so
                    // the usage never lands on (or is dropped for) the previous session.
                    records.set_current_session(&owned, binding(provider, &session_id), now_ms())?;
                    records.set_current_session_usage(&owned, &session_id, usage, now_ms())?;
                }
                let Some(record) = records.get(&owned)? else { return Ok(None) };
                let current = match &record.current_session {
                    Some(binding) => reader.session(&binding.session_id)?,
                    None => None,
                };
                let usage = record.current_session.and_then(|s| s.latest_usage);
                let model = current.and_then(|row| row.observed_model);
                Ok(Some((model, usage)))
            })
            .await;
        match observed {
            Ok(Some((observed_model, usage))) => {
                #[derive(Serialize)]
                #[serde(rename_all = "camelCase")]
                struct TurnPatch<'a> {
                    t: &'static str,
                    latest_turn: TurnObservation<'a>,
                }
                let latest_turn = TurnObservation {
                    observed_model: outcome.observed_model.as_deref().or(observed_model.as_deref()),
                    usage: usage.as_ref(),
                };
                self.patch_typed(id, TurnPatch { t: "turn", latest_turn });
            }
            Ok(None) => {}
            Err(error) => tracing::warn!(%error, conversation = %id, "turn usage could not be recorded"),
        }
    }

    async fn prepare(
        self: &Arc<Self>,
        id: &str,
        prompt: String,
        max_runtime_ms: u64,
        access: Access,
        queue_message_id: Option<String>,
    ) -> ApiResult<(TurnSpec, Option<String>)> {
        let record = self
            .record(id)
            .await?
            .filter(|r| r.status == RecordStatus::Active)
            .ok_or_else(|| ApiError::not_found(format!("conversation {id} not found")))?;
        let provider = record.config.provider;
        let harness = Harness::for_provider(provider)
            .ok_or_else(|| ApiError::bad_request(format!("{} turns cannot run on this server", provider.as_str())))?;
        // Pattern: fix-guards (docs/patterns.md#fix-guards)
        // A reopened DM kept the vanished checkout from its creation record and failed every spawn.
        // Resolve the registered workspace at launch, including retries. Guard: dm_follows_a_renamed_checkout.
        let cwd = match &record.kind {
            ConversationKind::Buddy { context, .. } => {
                let app = self.app.get().ok_or_else(|| ApiError::Internal("Buddy workspace store unavailable".into()))?;
                let workspace = context.workspace_id.clone();
                app.buddies_read(move |st| Ok(PathBuf::from(st.get_workspace(&workspace)?.root_path))).await?
            }
            ConversationKind::Chat | ConversationKind::Builder | ConversationKind::Worker { .. } => {
                record.working_directory.as_ref().map_or_else(|| self.config.default_cwd.clone(), PathBuf::from)
            }
        };
        let (effective, note) = effective_config(&record.kind, &record.config);
        if effective != record.config {
            tracing::info!(conversation = %id, from = ?record.config.model, to = ?effective.model, "turn runs its family's newest model");
        }
        if let Some(note) = note {
            tracing::warn!(conversation = %id, "{note}");
        }
        let resolved = resolve(&effective, record.last_resolved_config.as_ref());
        let resume_session_id = record.current_session.as_ref().filter(|s| s.provider == provider).map(|s| s.session_id.clone());
        // Claude and Pi take a caller-chosen id for a new session: bind it before the process
        // writes a transcript, so the ingest watcher never discovers it as a stranger's.
        let new_session_id = match (harness, &resume_session_id) {
            (Harness::Claude | Harness::Pi, None) => {
                let session_id = uuid::Uuid::new_v4().to_string();
                self.bind_session(id, provider, &session_id);
                Some(session_id)
            }
            _ => None,
        };
        let (mcp, grant, role) = self.mcp_access(&record, access.bearer).await;
        // Sealed only with its tools: the grant file is what lets a successor backend give the
        // turn its tools and its run back (turns.rs `Seal`).
        let seal = role.filter(|_| mcp.is_some()).map(|role| Seal { role, run: access.run });
        let spec = TurnSpec {
            execution_id: uuid::Uuid::new_v4().to_string(),
            conversation_id: id.to_string(),
            queue_message_id,
            harness,
            prompt,
            cwd,
            model: Some(resolved.model_id).filter(|m| m != DEFAULT_MODEL_ID),
            effort: resolved.reasoning_effort,
            resume_session_id,
            new_session_id,
            mcp,
            seal,
            max_runtime: Duration::from_millis(max_runtime_ms),
        };
        Ok((spec, grant))
    }

    /// The loopback MCP endpoint for this turn: the caller's bearer, or a fresh grant for a
    /// Builder or Buddy conversation (revoked at settle; returned as the second value).
    async fn mcp_access(
        &self,
        record: &ConversationRecord,
        bearer: Option<String>,
    ) -> (Option<McpAccess>, Option<String>, Option<crate::buddies_mcp::SealedRole>) {
        let Some(app) = self.app.get() else { return (None, None, None) };
        let Some(addr) = *app.mcp_addr.read().await else { return (None, None, None) };
        let url = format!("http://127.0.0.1:{}/mcp", addr.port());
        if let Some(bearer) = bearer {
            let role = app.grants.lookup(&bearer).and_then(|grant| grant.role.sealed());
            return (Some(McpAccess { url, bearer }), None, role);
        }
        let conversation_id = record.conversation_id.clone();
        let role = match &record.kind {
            ConversationKind::Builder => TurnGrantRole::Builder { conversation_id },
            ConversationKind::Buddy { context, .. } => TurnGrantRole::Buddy {
                buddy_id: context.buddy_id.clone(),
                workspace_id: context.workspace_id.clone(),
                conversation_id,
                run_id: context.automation_run_id.clone().flatten(),
                subscribes_self: false,
            },
            ConversationKind::Chat | ConversationKind::Worker { .. } => return (None, None, None),
        };
        let sealed = role.sealed();
        let grant = app.grants.issue(role);
        (Some(McpAccess { url, bearer: grant.token.clone() }), Some(grant.token), sealed)
    }

    /// Claim a session for a conversation: the index at once (the watcher reads it before
    /// discovering), the durable binding behind it.
    fn bind_session(self: &Arc<Self>, id: &str, provider: Provider, session_id: &str) {
        let previous = locked(&self.by_session).insert(session_id.to_string(), id.to_string());
        if previous.as_deref() == Some(id) {
            return;
        }
        let binding = binding(provider, session_id);
        let (core, id) = (self.clone(), id.to_string());
        tokio::spawn(async move {
            let written = core.db(move |records, _| Ok(records.set_current_session(&id, binding, now_ms())?)).await;
            if let Err(error) = written {
                tracing::warn!(%error, "binding a turn's session failed");
            }
        });
    }

    // ── execution adoption (lifecycle/adopt-executions.ts) ──

    /// The runs whose turns survived the last backend and are still held by this one's conversations
    /// (taken once, by the Buddy runner, before its first claim).
    pub fn take_adopted_runs(&self) -> Vec<AdoptedRun> {
        std::mem::take(&mut *locked(&self.adopted))
    }

    /// Boot, before any turn can start (restored queues and the Buddy runner come later): every
    /// turn a previous backend left running holds its conversation busy until its process exits,
    /// so no second writer resumes the session (2026-09-30 "already has an active writer").
    ///
    /// Pattern: execution-adoption (docs/patterns.md#execution-adoption)
    /// A turn started by a build that SEALS its turns (a `<id>.grant` file beside the journal, made
    /// only for a turn with Buddy tools) is adopted whole, as a Buddy turn keeps working:
    /// - its grant is revived under the same bearer, role and scope (never for a dead process, a
    ///   passed deadline or a grant file that is not this journal's), so its tools work again at the
    ///   address it was given; before this returns, so the endpoint never answers it 401;
    /// - its run is handed to the runner (`take_adopted_runs`), which renews the run's lease from
    ///   its first claim and settles the run from the turn's real outcome (a turn that died with its
    ///   backend has none: its run goes back to the claim gate, `Adopted::Lost`);
    /// - Stop works, and the turn ends as what it did (its output replayed through the live fold),
    ///   not as `interrupted`.
    /// Replaces the 2026-09 decision to leave an adopted turn's grant and lease to die with the old
    /// backend, "both visibly": on 2026-12-15 that cost the owner's persistent Astra turn its tools
    /// (dead URL), its run (`lease_expired` while the turn lived) and, through the freed seat, four
    /// replies as "Couldn't reply: ... is running a turn". A turn from before sealing has neither
    /// file and is held busy, then retired as interrupted, exactly as before.
    /// Returns how many conversations hold an adopted turn.
    async fn adopt_executions(self: &Arc<Self>) -> usize {
        let mut by_conversation: HashMap<String, Vec<(Journal, Found)>> = HashMap::new();
        let journals = turns::scan_journals(&self.config.executions_dir);
        let found = futures_util::future::join_all(journals.iter().map(turns::find_process)).await;
        for (journal, found) in journals.into_iter().zip(found) {
            by_conversation.entry(journal.conversation_id.clone()).or_default().push((journal, found));
        }
        let count = by_conversation.len();
        let mut live = self.live.lock().await;
        for (id, mut journals) in by_conversation {
            let (tx, rx) = oneshot::channel();
            let l = live.entry(id.clone()).or_default();
            (l.busy, l.stop, l.run) = (true, Some(tx), RunState::Running);
            // One writer per session, so at most one journal of a conversation is a live turn; the
            // first sealed one (a live one before a dead one) is adopted whole and any other is
            // retired as before.
            journals.sort_by_key(|(_, found)| *found == Found::Gone);
            let sealed = journals.iter().position(|(j, _)| j.sealed.is_some() && j.harness.is_some()).map(|at| journals.remove(at));
            let sealed = sealed.map(|(journal, found)| {
                let (report, outcome) = oneshot::channel();
                if let Some(seat) = journal.sealed.as_ref().and_then(|s| s.seal.run.clone()) {
                    locked(&self.adopted).push(AdoptedRun { conversation_id: id.clone(), seat, outcome });
                }
                self.revive_grant(&journal, found);
                (journal, found, report)
            });
            tokio::spawn(self.clone().watch_adopted(id, journals, sealed, rx));
        }
        count
    }

    async fn watch_adopted(
        self: Arc<Self>,
        id: String,
        journals: Vec<(Journal, Found)>,
        sealed: Option<(Journal, Found, oneshot::Sender<Adopted>)>,
        mut stop: oneshot::Receiver<()>,
    ) {
        let outcome = match sealed {
            None => {
                self.adopt_legacy(&id, journals, &mut stop).await;
                None
            }
            Some((journal, found, report)) => {
                // Stop belongs to the sealed turn; a leftover journal beside it is never stopped.
                let (_, mut never) = oneshot::channel::<()>();
                let (outcome, ()) =
                    tokio::join!(self.adopt_sealed(&id, journal, found, stop), self.adopt_legacy(&id, journals, &mut never));
                Some((outcome, report))
            }
        };
        self.finish(&id, None).await;
        self.pump(&id).await;
        // After the seat is free, as `run_buddy_turn` does: the runner settles the run next.
        if let Some((outcome, report)) = outcome {
            let _ = report.send(outcome);
        }
    }

    /// Only for a live process inside its deadline: a dead turn's tools stay dead.
    fn revive_grant(&self, journal: &Journal, found: Found) {
        let live = found != Found::Gone && journal.deadline.is_none_or(|d| chrono::Utc::now() < d);
        if let (true, Some(sealed), Some(app)) = (live, &journal.sealed, self.app.get()) {
            app.grants.revive(sealed.token_hash.clone(), sealed.seal.role.clone().role());
            tracing::info!(conversation = %journal.conversation_id, execution = %journal.execution_id, "[adopt] a previous backend's turn keeps its tools");
        }
    }

    /// A sealed turn to its end: its output followed, its (revived) grant gone when it is over.
    async fn adopt_sealed(self: &Arc<Self>, id: &str, journal: Journal, found: Found, stop: oneshot::Receiver<()>) -> Adopted {
        let (Some(sealed), Some(harness)) = (&journal.sealed, journal.harness) else {
            unreachable!("adopt_executions sends only sealed journals with a harness here")
        };
        let provider = harness.provider();
        let (app, hash) = (self.app.get().cloned(), sealed.token_hash.clone());
        let revoke = move || {
            if let Some(app) = &app {
                app.grants.revoke_hash(&hash);
            }
        };
        tracing::info!(conversation = %id, ?found, "[adopt] following a previous backend's turn");
        let ctx = TurnContext {
            events: self.events.clone(),
            attempts: self.attempts.clone(),
            executions_dir: self.config.executions_dir.clone(),
        };
        let (core, owner) = (self.clone(), id.to_string());
        let on_session = move |session_id: &str| core.bind_session(&owner, provider, session_id);
        let adopted = turns::follow_adopted(&ctx, &journal, found, harness, stop, &revoke, &on_session).await;
        // Settle: the grant dies with the turn (the token is readable by the agent's shell).
        revoke();
        match &adopted {
            Adopted::Ended(outcome) => {
                if let Some(session_id) = &outcome.session_id {
                    self.bind_session(id, provider, session_id);
                }
                self.observe_turn(id, provider, outcome).await;
                self.note_failure(id, None, outcome).await;
                tracing::info!(conversation = %id, reason = %outcome.reason, "[adopt] an adopted turn settled");
            }
            Adopted::Lost => tracing::warn!(conversation = %id, "[adopt] a previous backend's turn died with it"),
        }
        adopted
    }

    /// Turns from before sealing: held busy until their processes exit, then retired as interrupted.
    async fn adopt_legacy(&self, id: &str, journals: Vec<(Journal, Found)>, stop: &mut oneshot::Receiver<()>) {
        let mut running = Vec::new();
        for (journal, found) in journals {
            match journal.pid.filter(|_| found != Found::Gone) {
                Some(pid) => running.push((pid, journal)),
                _ => self.retire(journal).await,
            }
        }
        if !running.is_empty() {
            tracing::info!(conversation = %id, count = running.len(), "[adopt] a previous backend's turn is still running");
        }
        let mut stopped = false;
        while !running.is_empty() {
            tokio::select! {
                asked = &mut *stop, if !stopped => {
                    stopped = true;
                    // A dropped sender is not a Stop; a deleted conversation sends one.
                    if asked.is_ok() {
                        for (pid, _) in &running {
                            turns::signal_process(*pid, "TERM").await;
                        }
                    }
                }
                () = tokio::time::sleep(ADOPT_POLL) => {}
            }
            let now = chrono::Utc::now();
            let mut still = Vec::new();
            for (pid, journal) in running {
                // Past the turn's deadline a pid may have been recycled: released, never signalled.
                let alive = journal.deadline.is_none_or(|d| now < d) && !turns::process_gone(pid).await;
                if alive {
                    still.push((pid, journal));
                } else {
                    self.retire(journal).await;
                }
            }
            running = still;
        }
    }

    /// An adopted turn is over: its attempt ends interrupted (unless it recorded its own end) and
    /// its journal goes.
    async fn retire(&self, journal: Journal) {
        let attempts = self.attempts.clone();
        let path = journal.path.clone();
        let (executions_dir, execution_id) = (self.config.executions_dir.clone(), journal.execution_id.clone());
        let conversation_id = journal.conversation_id.clone();
        let retired = tokio::task::spawn_blocking(move || {
            let snapshot = turns::interrupt_attempt(&attempts, &journal.execution_id, &journal.conversation_id);
            (snapshot, std::fs::remove_file(&journal.path))
        })
        .await;
        let (snapshot, removed) = match retired {
            Ok((snapshot, removed)) => (snapshot, removed.is_ok()),
            Err(_) => (None, false),
        };
        if let Some(snapshot) = snapshot {
            self.events.broadcast_frame(&turns::attempt_patch(&conversation_id, snapshot));
        }
        if !removed {
            tracing::warn!(path = %path.display(), "[adopt] could not remove an execution journal");
        }
        // The turn's output files (turns.rs `run_turn`) go with its journal.
        turns::remove_execution_files(&executions_dir, &execution_id).await;
    }

    // ── the public surface (lib.rs, buddies_*) ──

    pub async fn create_builder_conversation(&self, working_directory: Option<String>) -> ApiResult<String> {
        let id = uuid::Uuid::new_v4().to_string();
        let cwd = working_directory.unwrap_or_else(|| self.config.default_cwd.to_string_lossy().into_owned());
        let config =
            ConversationConfig { provider: Provider::Claude, model: ModelSelection::Default, reasoning: ReasoningSelection::Default };
        let input = new_record(id.clone(), ConversationKind::Builder, Some(cwd), config);
        let record = self.create_record(input).await?.0;
        self.publish_record(&record).await;
        Ok(id)
    }

    /// Take a conversation's seat for one Buddy turn, or `conversation_busy`. The seat is taken
    /// BEFORE the run is marked executing: a busy seat sends the run back to its queue
    /// (`defer_run`), where after `mark_executing` it could only fail (2026-12-15: four replies
    /// failed "Couldn't reply: ... is running a turn"). The caller must follow with
    /// `run_buddy_turn` or `release_buddy_seat`.
    pub async fn reserve_buddy_seat(&self, conversation_id: &str) -> Result<oneshot::Receiver<()>, SeatBusy> {
        let stop = {
            let mut live = self.live.lock().await;
            let l = live.entry(conversation_id.to_string()).or_default();
            if l.busy {
                return Err(SeatBusy);
            }
            let (tx, rx) = oneshot::channel();
            (l.busy, l.stop, l.run) = (true, Some(tx), RunState::Running);
            rx
        };
        self.patch_run(conversation_id, RunState::Running);
        Ok(stop)
    }

    /// Give back a seat that never ran a turn.
    pub async fn release_buddy_seat(self: &Arc<Self>, conversation_id: &str) {
        self.finish(conversation_id, None).await;
        self.pump(conversation_id).await;
    }

    /// Run one Buddy turn in a reserved seat and wait for it. The runner holds the run's lease and
    /// must learn at once.
    pub async fn run_buddy_turn(
        self: &Arc<Self>,
        conversation_id: &str,
        prompt: &str,
        max_runtime_ms: u64,
        access: Access,
        stop: oneshot::Receiver<()>,
    ) -> ApiResult<Value> {
        let outcome = self.execute(conversation_id, prompt.to_string(), max_runtime_ms, access, None, stop).await;
        self.release_buddy_seat(conversation_id).await;
        Ok(serde_json::to_value(&outcome)?)
    }

    /// The model and effort the conversation's next turn runs, after the family roll-forward
    /// (`effective_config`, resolved exactly as `prepare` resolves them): what a run records as
    /// having run, separate from the pick. `None`: the conversation is gone.
    pub async fn ran_config(&self, conversation_id: &str) -> Option<unleashd_buddies::types::RanConfig> {
        let record = self.record(conversation_id).await.ok().flatten()?;
        let resolved = resolve(&effective_config(&record.kind, &record.config).0, record.last_resolved_config.as_ref());
        Some(unleashd_buddies::types::RanConfig { model: resolved.model_id, reasoning_effort: resolved.reasoning_effort })
    }

    /// A turn is running in this conversation.
    pub async fn is_busy(&self, conversation_id: &str) -> bool {
        self.live.lock().await.get(conversation_id).is_some_and(|l| l.busy)
    }

    /// Explicit Stop (`user_stop`). false = nothing was running.
    pub async fn stop_conversation(&self, conversation_id: &str) -> ApiResult<bool> {
        let mut live = self.live.lock().await;
        let stop = live.get_mut(conversation_id).and_then(|l| l.stop.take());
        Ok(stop.is_some_and(|tx| tx.send(()).is_ok()))
    }

    async fn create_record(&self, input: NewRecord) -> ApiResult<(ConversationRecord, bool)> {
        self.db(move |records, _| {
            Ok(match records.create(input, now_ms())? {
                CreateOutcome::Created { record } => (record, true),
                CreateOutcome::Exists { current } => (current, false),
            })
        })
        .await
    }

    /// A just-created record has no transcript: its row is the bare row.
    async fn publish_record(&self, record: &ConversationRecord) -> Value {
        let mut rows: Vec<Row> = match (record.status, &record.working_directory) {
            (RecordStatus::Active, Some(cwd)) => vec![bare_row(&summary_of(record), cwd.clone())],
            _ => Vec::new(),
        };
        let live = self.live.lock().await;
        for row in &mut rows {
            row.run = live.get(&row.id).map_or(RunState::Idle, |l| l.run);
        }
        drop(live);
        let encoded = encode_rows(&rows);
        self.publish_rows(rows).await;
        encoded
    }

    pub async fn create_conversation(self: &Arc<Self>, cmd: CreateConversation) -> CommandResult {
        let existing = self.record(&cmd.conversation_id).await?;
        if existing.is_none() && !std::path::Path::new(&cmd.working_directory).is_dir() {
            let message = format!("Working directory does not exist: {}", cmd.working_directory);
            return Err(CommandError::new("invalid_working_directory", message));
        }
        // As config-service.ts `createOrReplay`: a new conversation's selection must resolve.
        if let (None, Some(error)) = (&existing, catalog_error(&cmd.config)) {
            return Err(CommandError::new(error.code, error.message));
        }
        let resumed_from = match &cmd.kind {
            CreateKind::Fork { from } => Some(from.clone()),
            CreateKind::Chat | CreateKind::Buddy { .. } => None,
        };
        let kind = match cmd.kind {
            CreateKind::Chat => ConversationKind::Chat,
            CreateKind::Buddy { context } => ConversationKind::Buddy { visibility: default_visibility(&context), context },
            // A fork inherits its source's kind; a fork of an unknown conversation is a chat.
            CreateKind::Fork { from } => self.record(&from).await?.map_or(ConversationKind::Chat, |r| r.kind),
        };
        let input = NewRecord {
            creation: Some(ConversationCreation {
                command_id: Some(cmd.command_id.clone()),
                initial_message: cmd.initial_message.clone(),
                resumed_from_conversation_id: resumed_from,
                ..ConversationCreation::default()
            }),
            ..new_record(cmd.conversation_id.clone(), kind, Some(cmd.working_directory.clone()), cmd.config)
        };
        let (record, created) = self.create_record(input).await?;
        let replay = record.creation.as_ref().and_then(|c| c.command_id.as_deref()) == Some(cmd.command_id.as_str());
        if !created && !replay {
            let message = format!("Conversation {} already exists", cmd.conversation_id);
            return Err(CommandError::new("conversation_exists", message));
        }
        // Other sockets learn of it from this `rows`; the creator's upsert of it is idempotent.
        let rows = self.publish_record(&record).await;
        if let (true, Some(message)) = (created, cmd.initial_message) {
            self.enqueue(&record.conversation_id, message, cmd.command_id, false).await?;
        }
        Ok(CommandReply::Created(rows))
    }

    pub async fn set_conversation_config(&self, command_id: &str, id: &str, expected_revision: i64, patch: ConfigPatch) -> CommandResult {
        let record = self.record(id).await?.ok_or_else(|| CommandError::not_found(id))?;
        let next = apply_patch(&record.config, patch);
        // As config-service.ts `update`: a selection the catalog cannot run is never stored.
        if let Some(error) = catalog_error(&next) {
            return Err(CommandError::new(error.code, error.message));
        }
        if next.provider != record.config.provider {
            if self.live.lock().await.get(id).is_some_and(|l| l.busy) {
                return Err(CommandError::new("conversation_busy", "Wait for the running turn to finish"));
            }
            if record.current_session.is_some() {
                return Err(CommandError::new("provider_locked", "A started conversation keeps its provider"));
            }
        }
        let input = SetConfig {
            conversation_id: id.to_string(),
            expected_config_revision: expected_revision,
            last_resolved_config: resolve(&effective_config(&record.kind, &next).0, record.last_resolved_config.as_ref()),
            config: next,
            provenance: None,
        };
        let outcome = self.db(move |records, _| Ok(records.set_config(input, now_ms())?)).await?;
        #[derive(Serialize)]
        #[serde(rename_all = "camelCase")]
        struct ConfigPatchPayload<'a> {
            t: &'static str,
            state: ConfigState<'a>,
            command_id: Option<&'a str>,
        }
        match outcome {
            SetConfigOutcome::Committed { record } => {
                if let Some(row) = locked(&self.rows).get_mut(id) {
                    row.provider = record.config.provider;
                }
                // The patch carrying this commandId is the requester's acknowledgement.
                self.patch_typed(id, ConfigPatchPayload { t: "config", state: config_state(&record), command_id: Some(command_id) });
                Ok(CommandReply::Silent)
            }
            SetConfigOutcome::RevisionConflict { current } => {
                // The authoritative state first, then the rejection.
                self.patch_typed(id, ConfigPatchPayload { t: "config", state: config_state(&current), command_id: None });
                Err(CommandError::new("revision_conflict", "The configuration changed; review it and retry"))
            }
            SetConfigOutcome::Tombstoned { .. } | SetConfigOutcome::Missing => Err(CommandError::not_found(id)),
        }
    }

    pub async fn set_conversation_done(&self, id: &str, done: bool) -> CommandResult {
        let owned = id.to_string();
        let record = self.db(move |records, _| Ok(records.set_done(&owned, done, now_ms())?)).await?;
        let record = record.ok_or_else(|| CommandError::not_found(id))?;
        if let Some(row) = locked(&self.rows).get_mut(id) {
            row.done = record.done;
        }
        self.patch(id, json!({ "t": "done", "done": record.done }));
        Ok(CommandReply::Silent)
    }

    pub async fn delete_conversation(&self, id: &str) -> CommandResult {
        if let Some(mut live) = self.live.lock().await.remove(id)
            && let Some(stop) = live.stop.take()
        {
            let _ = stop.send(());
        }
        let owned = id.to_string();
        let deleted = self
            .db(move |records, _| {
                for input in records.list_inputs(&owned)? {
                    records.settle_input(&input.id)?;
                }
                Ok(records.mark_deleted(&owned, now_ms())?)
            })
            .await?;
        let listed = locked(&self.rows).remove(id).is_some();
        // Fix-guard: same eviction as the ingest commit path (sub_agents outlived deleted chats).
        locked(&self.sub_agents).remove(id);
        locked(&self.by_session).retain(|_, conversation| conversation != id);
        if deleted || listed {
            self.events.broadcast_frame(&ServerFrame::Removed { ids: vec![id.to_string()] });
        }
        Ok(CommandReply::Silent)
    }

    /// `queue_message` / `interrupt_and_send`. The input is durable before it is acknowledged.
    pub async fn queue_message(self: &Arc<Self>, id: &str, content: String, interrupt: bool) -> CommandResult {
        self.enqueue(id, content, uuid::Uuid::new_v4().to_string(), interrupt).await?;
        Ok(CommandReply::Accepted)
    }

    async fn enqueue(self: &Arc<Self>, id: &str, content: String, input_id: String, interrupt: bool) -> Result<(), CommandError> {
        let mut queued = Queued { id: input_id, content, queued_at: now_iso(), status: QueueStatus::Pending };
        let (cid, qid, at) = (id.to_string(), queued.id.clone(), queued.queued_at.clone());
        let body = json!({ "content": queued.content }).to_string();
        let stored = self
            .db(move |records, _| {
                let stored = records.put_input(&cid, &qid, &body, &at)?;
                if stored && interrupt {
                    records.promote_input(&qid)?;
                }
                Ok(stored)
            })
            .await?;
        if !stored {
            // A missing conversation is a rejection, never an acceptance: the composer emptied.
            return Err(CommandError::not_found(id));
        }
        {
            let mut live = self.live.lock().await;
            let l = live.entry(id.to_string()).or_default();
            if interrupt {
                let slot = l.front_slot();
                if l.stop.is_some() && l.interrupts.as_ref().is_some_and(|tx| tx.send(queued.clone()).is_ok()) {
                    queued.status = QueueStatus::Sending;
                } else if let Some(stop) = l.stop.take() {
                    let _ = stop.send(());
                }
                l.queue.insert(slot, queued);
            } else {
                l.queue.push_back(queued);
            }
            self.patch_queue(id, l);
        }
        self.pump(id).await;
        Ok(())
    }

    /// Edit the not-yet-sending part of the queue; returns the settled input ids.
    async fn edit_queue(&self, id: &str, edit: impl FnOnce(&mut Live) -> Vec<String>) -> CommandResult {
        let settled = {
            let mut live = self.live.lock().await;
            let Some(l) = live.get_mut(id) else { return Ok(CommandReply::Silent) };
            let settled = edit(l);
            self.patch_queue(id, l);
            settled
        };
        self.db(move |records, _| {
            for input in settled {
                records.settle_input(&input)?;
            }
            Ok(())
        })
        .await?;
        Ok(CommandReply::Silent)
    }

    pub async fn cancel_queued_message(&self, id: &str, message_id: &str) -> CommandResult {
        self.edit_queue(id, |l| {
            let before = l.queue.len();
            l.queue.retain(|q| q.id != message_id || q.status == QueueStatus::Sending);
            if l.queue.len() < before { vec![message_id.to_string()] } else { Vec::new() }
        })
        .await
    }

    pub async fn clear_queue(&self, id: &str) -> CommandResult {
        self.edit_queue(id, |l| {
            let (pending, kept): (Vec<Queued>, Vec<Queued>) = l.queue.drain(..).partition(|q| q.status == QueueStatus::Pending);
            l.queue = kept.into();
            pending.into_iter().map(|q| q.id).collect()
        })
        .await
    }

    pub async fn promote_queued_message(&self, id: &str, message_id: &str) -> CommandResult {
        {
            let mut live = self.live.lock().await;
            let Some(l) = live.get_mut(id) else { return Ok(CommandReply::Silent) };
            let found = l.queue.iter().position(|q| q.id == message_id && q.status == QueueStatus::Pending);
            if let Some(item) = found.and_then(|index| l.queue.remove(index)) {
                let slot = l.front_slot();
                l.queue.insert(slot, item);
                self.patch_queue(id, l);
            }
        }
        let owned = message_id.to_string();
        self.db(move |records, _| Ok(records.promote_input(&owned)?)).await?;
        Ok(CommandReply::Silent)
    }
}

/// Boot: give the conversations their grants and endpoint address, then adopt every turn the last
/// backend left running (`Core::adopt_executions`). Returns how many conversations hold one.
pub async fn adopt_executions(state: &AppState) -> usize {
    let core: Arc<Core> = state.conversations.0.clone();
    let _ = core.app.set(state.clone());
    // The copied-store guard: a copy never signals or deletes the processes its journals name.
    match core.config.execution_enabled {
        true => core.adopt_executions().await,
        false => 0,
    }
}

/// Start ingesting on a background thread and bridge its commits onto the WebSocket.
pub fn spawn_ingest_watcher(state: AppState) {
    let core: Arc<Core> = state.conversations.0.clone();
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<IngestEvent>();
    let (ready_tx, ready_rx) = oneshot::channel::<Result<(), String>>();
    let (holder, db_path) = (core.clone(), core.config.ingest_db.clone());
    let spawned = std::thread::Builder::new().name("ingest-start".into()).spawn(move || {
        // `start` blocks until the initial scan is committed (15–40 s on a first run).
        let started = watch::start(default_roots(), db_path, move |event| {
            let _ = tx.send(event);
        });
        let result = started.map(|(handle, started)| {
            tracing::info!(rev = started.rev, missing = ?started.missing_roots, "ingest started");
            *locked(&holder.watcher) = Some(handle);
        });
        let _ = ready_tx.send(result);
    });
    if let Err(error) = spawned {
        tracing::error!(%error, "ingest thread did not start");
    }
    tokio::spawn(async move {
        match ready_rx.await {
            Ok(Ok(())) => {}
            Ok(Err(error)) => tracing::error!(%error, "ingest watcher failed to start"),
            Err(_) => tracing::error!("ingest start thread exited"),
        }
        // Initial-scan commits are covered by the full load below, which reads the store after them.
        while rx.try_recv().is_ok() {}
        // Load even without a watcher: records alone list the app's own conversations.
        let archived: HashSet<String> = state
            .archived_buddy_ids()
            .await
            .unwrap_or_else(|error| {
                tracing::warn!(%error, "archived Buddy ids unavailable for initial load");
                Vec::new()
            })
            .into_iter()
            .collect();
        if let Err(error) = core.load_all(&archived).await {
            tracing::error!(%error, "conversation list hydration failed");
        }
        while let Some(event) = rx.recv().await {
            match event {
                IngestEvent::Changes(committed) => {
                    if let Err(error) = core.on_changes(committed).await {
                        tracing::warn!(%error, "ingest change could not be listed");
                    }
                }
                IngestEvent::Failed(error) => tracing::warn!(%error, "ingest batch failed"),
            }
        }
    });
}

// ── HTTP ─────────────────────────────────────────────────────────────────────

/// An absent param takes the default; anything but an integer is `None` (a 400).
fn int_param(query: &HashMap<String, String>, key: &str, default: i64) -> Option<i64> {
    query.get(key).map_or(Some(default), |v| v.parse().ok())
}

fn json_body(body: String) -> Response {
    ([(axum::http::header::CONTENT_TYPE, "application/json")], body).into_response()
}

async fn list(State(state): State<AppState>, Query(query): Query<HashMap<String, String>>) -> ApiResult<Response> {
    const BAD: &str = "limit must be an integer >= 1; beforeActivityAt and beforeId must both be provided and valid";
    let Some(limit) = int_param(&query, "limit", PAGE_DEFAULT_LIMIT).filter(|&n| n >= 1) else {
        return Err(ApiError::bad_request(BAD));
    };
    let before = match (query.get("beforeActivityAt"), query.get("beforeId")) {
        (None, None) => None,
        (Some(at), Some(id)) => {
            let Ok(activity_at) = at.parse::<f64>() else { return Err(ApiError::bad_request(BAD)) };
            if !activity_at.is_finite() || id.is_empty() {
                return Err(ApiError::bad_request(BAD));
            }
            Some(RowCursor { activity_at, id: id.clone() })
        }
        _ => return Err(ApiError::bad_request(BAD)),
    };
    let archived: HashSet<String> = state.archived_buddy_ids().await?.into_iter().collect();
    Ok(json_body(state.conversations.list_page(limit.min(PAGE_MAX_LIMIT) as usize, before.as_ref(), &archived).await))
}

async fn detail(State(state): State<AppState>, Path(id): Path<String>) -> ApiResult<Response> {
    let detail = state.conversations.detail(&id).await?;
    detail.map(json_body).ok_or_else(|| ApiError::not_found("Conversation not found"))
}

async fn messages(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<HashMap<String, String>>,
) -> ApiResult<Json<MessagesPage>> {
    const BAD: &str = "afterSeq must be an integer >= -1, beforeSeq >= 0, tail and limit >= 1";
    let (Some(after), Some(limit)) = (int_param(&query, "afterSeq", -1), int_param(&query, "limit", PAGE_DEFAULT_LIMIT)) else {
        return Err(ApiError::bad_request(BAD));
    };
    // Perceived speed: a long chat paints its newest page first. `tail=N` is the newest N
    // messages, `beforeSeq=B` the `limit` messages ending just before seq B (backfill on scroll-up);
    // either way the page names its `afterSeq`, so the client knows where it sits.
    let tail = query.get("tail").map(|v| v.parse::<i64>().ok().filter(|n| *n >= 1));
    let before = query.get("beforeSeq").map(|v| v.parse::<i64>().ok().filter(|n| *n >= 0));
    let (at, limit) = match (tail, before) {
        (Some(None), _) | (_, Some(None)) => return Err(ApiError::bad_request(BAD)),
        (Some(Some(n)), None) => (PageAt::Tail, n),
        (None, Some(Some(b))) => (PageAt::Before(b), limit),
        (None, None) => (PageAt::After(after), limit),
        (Some(_), Some(_)) => return Err(ApiError::bad_request("tail and beforeSeq are exclusive")),
    };
    if after < -1 || limit < 1 {
        return Err(ApiError::bad_request(BAD));
    }
    let page = state.conversations.page(&id, at, limit.min(PAGE_MAX_LIMIT) as u32).await?;
    page.map(Json).ok_or_else(|| ApiError::not_found("Conversation not found"))
}

async fn diagnostics(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Query(query): Query<HashMap<String, String>>,
) -> ApiResult<Json<Value>> {
    let limit = query.get("limit").and_then(|v| v.parse::<u32>().ok()).filter(|n| *n > 0).map_or(20, |n| n.min(100));
    let include_events = query.get("includeEvents").map(String::as_str) == Some("true");
    let attempts = state.attempts.clone();
    let body = tokio::task::spawn_blocking(move || -> ApiResult<Value> {
        let db = locked(&attempts);
        let internal = |e: rusqlite::Error| ApiError::Internal(format!("attempt journal: {e}"));
        let parse = |rows: Vec<String>| -> Vec<Value> { rows.iter().filter_map(|r| serde_json::from_str(r).ok()).collect() };
        let list = parse(unleashd_ingest::attempts::query(&db, Some(&id), None, None, None, None, limit).map_err(internal)?);
        let mut body = json!({
            "serverBootId": turns::boot_id(),
            "latestAttempt": list.first().cloned().unwrap_or(Value::Null),
            "attempts": list,
        });
        if include_events {
            let events = unleashd_ingest::attempts::events(&db, None, Some(&id), None, (limit * 10).min(1000));
            body["recentEvents"] = Value::Array(parse(events.map_err(internal)?));
        }
        Ok(body)
    })
    .await??;
    Ok(Json(body))
}

async fn context_breakdown(State(state): State<AppState>, Path(id): Path<String>) -> ApiResult<Json<Value>> {
    let Some((mut subject, buddy)) = state.conversations.context_subject(&id).await? else {
        return Err(ApiError::not_found("Conversation not found"));
    };
    if let Some((buddy_id, workspace_id)) = buddy {
        subject.briefing = crate::buddies_runner::briefing_text(&state, &buddy_id, &workspace_id).await;
    }
    let window = context_meter::resolve_window(
        subject.model_id.as_deref(),
        subject.observed_model.as_deref(),
        // codex reports its window with its usage, so the session log can supply it too.
        subject.live.and_then(|(_, w)| w).or(subject.context.as_ref().and_then(|c| c.context_window)),
        context_meter::operator_override(),
    );
    Ok(Json(context_meter::breakdown(&subject, &window, &now_iso())))
}

pub fn router() -> Router<AppState> {
    Router::new()
        .route("/api/conversations", get(list))
        .route("/api/conversations/{conversationId}", get(detail))
        .route("/api/conversations/{conversationId}/messages", get(messages))
        .route("/api/conversations/{conversationId}/diagnostics", get(diagnostics))
        .route("/api/conversations/{conversationId}/context-breakdown", get(context_breakdown))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_json(text: String) -> Value {
        serde_json::from_str(&text).expect("valid JSON")
    }

    fn config(provider: Provider, model: ModelSelection) -> ConversationConfig {
        ConversationConfig { provider, model, reasoning: ReasoningSelection::Default }
    }

    /// Bus frames (what every socket's writer forwards) until `done` says stop.
    async fn frames_until(bus: &mut tokio::sync::broadcast::Receiver<String>, done: impl Fn(&[Value]) -> bool) -> Vec<Value> {
        let mut seen = Vec::new();
        while !done(&seen) {
            let text = tokio::time::timeout(Duration::from_secs(10), bus.recv()).await.expect("frame in time").expect("bus open");
            seen.push(serde_json::from_str(&text).expect("frame is JSON"));
        }
        seen
    }

    #[tokio::test]
    async fn a_failed_turn_is_a_scoped_attempt_not_a_broadcast_error() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let mut bus = state.events.subscribe_ws();
        // Cursor has no harness here: the turn fails before any process starts (no CLI is run).
        let cmd = CreateConversation {
            command_id: "k1".into(),
            conversation_id: "c1".into(),
            working_directory: dir.path().to_string_lossy().into_owned(),
            config: config(Provider::Cursor, ModelSelection::Default),
            initial_message: None,
            kind: CreateKind::Chat,
        };
        state.conversations.create_conversation(cmd).await.expect("created");
        state.conversations.queue_message("c1", "hi".into(), false).await.expect("accepted");
        let frames = frames_until(&mut bus, |seen| {
            seen.iter().any(|f| f["type"] == "message" && f["role"] == "system")
                && seen.iter().any(|f| f["type"] == "patch" && f["patch"] == json!({ "t": "run", "run": "idle" }))
        })
        .await;
        assert!(!frames.iter().any(|f| f["type"] == "error"), "no broadcast `error` frame: {frames:?}");
        let attempt = frames.iter().find(|f| f["patch"]["t"] == "attempt").expect("attempt patch");
        assert_eq!(attempt["id"], "c1");
        assert_eq!(
            (attempt["patch"]["latestAttempt"]["state"].clone(), attempt["patch"]["latestAttempt"]["terminalCause"].clone()),
            (json!("failed"), json!("spawn_failed"))
        );
        let system = frames.iter().find(|f| f["role"] == "system").expect("system message");
        assert_eq!(system["conversationId"], "c1");
        assert!(system["body"]["text"].as_str().is_some_and(|t| t.contains("cursor")));
        let complete = frames.iter().position(|f| f["type"] == "message_complete").expect("message_complete");
        let system_at = frames.iter().position(|f| f["role"] == "system").unwrap();
        assert!(complete < system_at, "message_complete commits the streamed reply before the system line");
        // The detail a reload reads agrees with the patch.
        let detail = parse_json(state.conversations.detail("c1").await.unwrap().unwrap());
        assert_eq!(detail["latestAttempt"], attempt["patch"]["latestAttempt"]);
    }

    #[tokio::test]
    async fn config_state_reports_an_unavailable_model() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let cwd = Some(dir.path().to_string_lossy().into_owned());
        let retired = config(Provider::Claude, ModelSelection::Explicit { model_id: "claude-retired-1".into(), exact: false });
        let input = new_record("c1".into(), ConversationKind::Chat, cwd.clone(), retired.clone());
        state.conversations.create_record(input).await.unwrap();
        let detail = parse_json(state.conversations.detail("c1").await.unwrap().unwrap());
        let resolution = &detail["config"]["resolution"];
        assert_eq!(resolution["status"], "unavailable");
        assert_eq!(resolution["error"]["code"], "model_unavailable");
        assert_eq!(resolution["error"]["modelId"], "claude-retired-1");
        assert!(resolution.get("lastResolved").is_none(), "absent, never null");
        let patch = ConfigPatch::Replace { config: retired };
        let rejected = state.conversations.set_conversation_config("k", "c1", 0, patch).await.unwrap_err();
        assert_eq!(rejected.code, "model_unavailable", "an unrunnable selection is never stored");
        let ok = config(Provider::Claude, ModelSelection::Default);
        assert!(catalog_error(&ok).is_none());
        let effort = ConversationConfig { reasoning: ReasoningSelection::Explicit { effort: "ludicrous".into() }, ..ok };
        assert_eq!(catalog_error(&effort).map(|e| e.code), Some("reasoning_unavailable"));
    }

    // Guard for `effective_config`: a Buddy's stale family member runs the newest one, effort
    // carried over or moved to the nearest offered level; an exact pin and a chat stay put.
    #[tokio::test]
    async fn a_buddy_runs_the_newest_family_member() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let cwd = Some(dir.path().to_string_lossy().into_owned());
        let buddy = || ConversationKind::Buddy {
            context: serde_json::from_value(json!({ "buddyId": "b1", "workspaceId": "w1" })).unwrap(),
            visibility: BuddyVisibility::Background,
        };
        let pick = |model: &str, exact: bool, effort: &str| ConversationConfig {
            provider: Provider::Codex,
            model: ModelSelection::Explicit { model_id: model.into(), exact },
            reasoning: ReasoningSelection::Explicit { effort: effort.into() },
        };
        let cases = [
            ("rolls", buddy(), pick("gpt-6.2-astra", false, "high"), "gpt-6.3-astra", "high"),
            ("rolls-effort", buddy(), pick("gpt-6-astra", false, "minimal"), "gpt-6.3-astra", "low"),
            ("exact", buddy(), pick("gpt-6.2-astra", true, "high"), "gpt-6.2-astra", "high"),
            ("chat", ConversationKind::Chat, pick("gpt-6.2-astra", false, "high"), "gpt-6.2-astra", "high"),
        ];
        for (id, kind, config, model, effort) in cases {
            state.conversations.create_record(new_record(id.into(), kind, cwd.clone(), config.clone())).await.unwrap();
            let detail = parse_json(state.conversations.detail(id).await.unwrap().unwrap());
            let value = &detail["config"]["resolution"]["value"];
            assert_eq!((value["modelId"].as_str(), value["reasoningEffort"].as_str()), (Some(model), Some(effort)), "{id}: {detail}");
            assert_eq!(detail["config"]["config"], json!(config), "{id}: the stored selection is never rewritten");
        }
    }

    #[tokio::test]
    async fn a_settled_turn_files_usage_and_patches_latest_turn() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let cwd = Some(dir.path().to_string_lossy().into_owned());
        let input = new_record("c1".into(), ConversationKind::Chat, cwd, config(Provider::Claude, ModelSelection::Default));
        state.conversations.create_record(input).await.unwrap();
        let mut bus = state.events.subscribe_ws();
        let usage = unleashd_ingest::records::ProviderTurnUsage {
            context_tokens: 1200,
            output_tokens: 30,
            cached_input_tokens: Some(1000),
            cache_write_tokens: Some(199),
            context_window: None,
            observed_at: now_iso(),
        };
        let outcome = TurnOutcome {
            reason: "success".into(),
            text: String::new(),
            session_id: Some("s1".into()),
            error: None,
            usage: Some(usage.clone()),
            observed_model: Some("claude-opus-5-5".into()),
            resumed: None,
        };
        state.conversations.observe_turn("c1", Provider::Claude, &outcome).await;
        let frames = frames_until(&mut bus, |seen| !seen.is_empty()).await;
        assert_eq!(
            frames[0],
            json!({ "type": "patch", "id": "c1", "patch": { "t": "turn", "latestTurn": {
                "observedModel": "claude-opus-5-5", "usage": serde_json::to_value(&usage).unwrap(),
            }}})
        );
        let record = state.conversations.record("c1").await.unwrap().unwrap();
        let current = record.current_session.expect("bound");
        assert_eq!((current.session_id.as_str(), current.latest_usage), ("s1", Some(usage)));
    }

    fn test_sub_agent(id: &str, status: &'static str) -> WireSubAgent {
        WireSubAgent {
            id: id.into(),
            description: String::new(),
            status,
            tool_uses: 0,
            tokens: 0,
            started_at: "1970-01-01T00:00:00.000Z".into(),
            current_action: None,
            completed_at: None,
        }
    }

    #[tokio::test]
    async fn sub_agent_patches_carry_only_changes() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let mut bus = state.events.subscribe_ws();
        let core = &state.conversations;
        let (a_run, b_run, b_done) = (test_sub_agent("a", "running"), test_sub_agent("b", "running"), test_sub_agent("b", "completed"));
        core.patch_sub_agents(vec![("c1".into(), vec![a_run.clone(), b_run.clone()])]);
        core.patch_sub_agents(vec![("c1".into(), vec![a_run.clone(), b_done.clone()])]);
        let frames = frames_until(&mut bus, |seen| seen.len() == 3).await;
        let sent: Vec<Value> = frames.iter().map(|f| f["patch"]["subAgent"].clone()).collect();
        let expected: Vec<Value> = [&a_run, &b_run, &b_done].into_iter().map(|a| serde_json::to_value(a).unwrap()).collect();
        assert_eq!(sent, expected);
        assert!(bus.try_recv().is_err(), "an unchanged sub-agent is not re-sent");
    }

    #[tokio::test]
    async fn a_failed_spawn_is_history_after_a_reload() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let mut bus = state.events.subscribe_ws();
        let cmd = CreateConversation {
            command_id: "k1".into(),
            conversation_id: "c1".into(),
            working_directory: dir.path().to_string_lossy().into_owned(),
            config: config(Provider::Cursor, ModelSelection::Default),
            initial_message: None,
            kind: CreateKind::Chat,
        };
        state.conversations.create_conversation(cmd).await.expect("created");
        state.conversations.queue_message("c1", "hello there".into(), false).await.expect("accepted");
        frames_until(&mut bus, |seen| seen.iter().any(|f| f["patch"] == json!({ "t": "run", "run": "idle" }))).await;
        let page = state.conversations.page("c1", PageAt::Tail, 50).await.unwrap().unwrap();
        let shown: Vec<(&str, &Value)> = page.messages.iter().map(|m| (m.role.as_str(), &m.body["text"])).collect();
        assert_eq!(page.total, 2);
        assert_eq!(shown[0], ("user", &json!("hello there")), "the owner's message is echoed when the spawn failed");
        assert_eq!(shown[1].0, "system");
        assert!(shown[1].1.as_str().is_some_and(|t| t.contains("cursor")), "{shown:?}");
        // Paging past the first note returns only the second.
        let rest = state.conversations.page("c1", PageAt::After(0), 50).await.unwrap().unwrap();
        assert_eq!(rest.messages.len(), 1);
    }

    fn note(anchor: u32, text: &str) -> ConversationNote {
        ConversationNote { anchor, role: "system".into(), text: text.into(), at_ms: 0 }
    }

    #[test]
    fn notes_splice_into_pages_at_stable_seqs() {
        // Transcript t0 t1 t2 t3; a note after t1 and one after t3 (the end when written).
        let transcript = |after: i64, n: u32| -> ApiResult<Vec<WireMessage>> {
            Ok((0..4i64)
                .filter(|k| *k > after)
                .take(n as usize)
                .map(|k| WireMessage {
                    role: "user".into(),
                    body: json!({ "t": "text", "text": format!("t{k}") }),
                    timestamp: String::new(),
                    completed_at: None,
                })
                .collect())
        };
        let notes = [note(2, "n-a"), note(4, "n-b")];
        let text = |m: &WireMessage| m.body["text"].as_str().unwrap().to_string();
        let all = |at, limit| {
            let (after, total, messages) = merged_window(&notes, 4, at, limit, transcript).unwrap();
            (after, total, messages.iter().map(text).collect::<Vec<_>>())
        };
        assert_eq!(all(PageAt::After(-1), 50), (-1, 6, ["t0", "t1", "n-a", "t2", "t3", "n-b"].map(String::from).to_vec()));
        // Windows agree with the whole, wherever they start.
        assert_eq!(all(PageAt::After(1), 2).2, ["n-a", "t2"]);
        assert_eq!(all(PageAt::After(2), 50).2, ["t2", "t3", "n-b"]);
        assert_eq!(all(PageAt::After(4), 50).2, ["n-b"]);
        assert_eq!(all(PageAt::Tail, 2), (3, 6, ["t3", "n-b"].map(String::from).to_vec()));
        // Backfill counts merged seqs too: the 2 before seq 4 are n-a (2) and t2 (3); near the start
        // it stops short rather than overlapping what the client already holds.
        assert_eq!(all(PageAt::Before(4), 2), (1, 6, ["n-a", "t2"].map(String::from).to_vec()));
        assert_eq!(all(PageAt::Before(1), 5), (-1, 6, ["t0"].map(String::from).to_vec()));
        // No transcript at all: the notes are the history.
        let none = |_: i64, _: u32| -> ApiResult<Vec<WireMessage>> { Ok(Vec::new()) };
        let (_, total, messages) = merged_window(&[note(0, "only")], 0, PageAt::After(-1), 50, none).unwrap();
        assert_eq!((total, messages.len()), (1, 1));
    }

    fn history_line(at: Option<f64>, role: Role, text: &str) -> Message {
        Message { seq: 0, role, at, completed_at: None, content: text.into(), tool_call: None, parts_json: None }
    }

    #[test]
    fn quota_note_only_once() {
        let history = [
            history_line(Some(10.0), Role::User, "hello"),
            history_line(Some(20.0), Role::System, QUOTA_NOTE),
            history_line(Some(100.0), Role::User, "try again"),
        ];
        let from = |start: u32| Ok(history[start as usize..].to_vec());
        // On either side of the ingest race, the trajectory already holds the diagnostic.
        for anchor in [1, 2] {
            let notes = vec![ConversationNote { at_ms: 30, ..note(anchor, "error: Gemini individual quota reached. Resets in 2m.") }];
            assert!(catch_up(notes, 3, from).unwrap().is_empty());
        }
        // A new turn, or an independent failure alongside the quota notice, must survive.
        let notes = vec![note(2, "unrelated failure"), ConversationNote { at_ms: 110, ..note(2, QUOTA_NOTE) }];
        let kept = catch_up(notes, 3, from).unwrap();
        assert_eq!(kept.iter().map(|n| n.anchor).collect::<Vec<_>>(), [2, 3]);
    }

    #[test]
    fn a_note_follows_lines_of_its_turn_ingested_after_it() {
        // Written at t=100 when 2 lines were ingested; the turn's last line (t=90) landed later,
        // then the next turn's (t=200). The note sits after t=90 and before t=200.
        let stamps = [Some(10.0), Some(20.0), Some(90.0), Some(200.0)];
        let after = |anchor: u32| Ok(stamps[anchor as usize..].iter().map(|at| history_line(*at, Role::User, "hi")).collect());
        let notes = catch_up(vec![ConversationNote { at_ms: 100, ..note(2, "failed") }], 4, after).unwrap();
        assert_eq!(notes[0].anchor, 3);
        // An unstamped line stops it: no guess about where it belongs.
        let unstamped = |_| Ok(vec![history_line(None, Role::User, "hi"), history_line(Some(1.0), Role::User, "hi")]);
        let notes = catch_up(vec![ConversationNote { at_ms: 100, ..note(0, "failed") }], 2, unstamped).unwrap();
        assert_eq!(notes[0].anchor, 0);
    }

    #[tokio::test]
    async fn sub_agent_cache_forgets_deleted_conversations() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let core = &state.conversations;
        core.patch_sub_agents(vec![("c1".into(), vec![test_sub_agent("a", "running")])]);
        assert!(locked(&core.sub_agents).contains_key("c1"));
        core.delete_conversation("c1").await.unwrap();
        assert!(!locked(&core.sub_agents).contains_key("c1"), "a deleted conversation leaves no cache entry");
    }

    fn row(id: &str, kind: RowKind, cwd: &str) -> Row {
        Row {
            id: id.into(),
            kind,
            parent: None,
            resumed_from: None,
            provider: Provider::Claude,
            cwd: cwd.into(),
            label: "l".into(),
            created_at: 1.0,
            activity_at: 2.0,
            message_count: 3,
            run: RunState::Idle,
            done: false,
        }
    }

    #[test]
    fn encoded_rows_intern_cwds_and_buddies_and_omit_defaults() {
        let buddy = || RowKind::Buddy { buddy_id: "b1".into(), workspace_id: "w1".into(), background: true };
        let mut second = row("c2", buddy(), "/a");
        second.run = RunState::Running;
        second.done = true;
        second.parent = Some("c1".into());
        let encoded = encode_rows(&[row("c1", buddy(), "/a"), second, row("c3", RowKind::Chat, "/b")]);
        assert_eq!(encoded["cwds"], json!(["/a", "/b"]));
        assert_eq!(encoded["buddies"], json!([["b1", "w1"]]));
        let rows = encoded["rows"].as_array().unwrap();
        assert_eq!(rows[0]["kind"], json!({ "t": "buddy", "b": 0, "bg": true }));
        assert_eq!(rows[1]["kind"]["b"], json!(0));
        assert_eq!((rows[2]["cwd"].clone(), rows[2]["provider"].clone()), (json!(1), json!("claude")));
        assert!(rows[0].get("run").is_none() && rows[0].get("done").is_none() && rows[0].get("parent").is_none());
        assert_eq!((rows[1]["run"].clone(), rows[1]["done"].clone()), (json!("running"), json!(true)));
        assert_eq!(rows[1]["parent"], json!("c1"));
    }

    #[test]
    fn worker_rows_keep_nullable_fields() {
        let kind = RowKind::Worker { swarm_id: None, worker_id: Some("w".into()), role: Some(WorkerRole::Review) };
        let encoded = encode_rows(&[row("c1", kind, "/a")]);
        assert_eq!(encoded["rows"][0]["kind"], json!({ "t": "worker", "swarmId": null, "workerId": "w", "role": "review" }));
    }

    #[test]
    fn config_patches_and_resolution() {
        let config = ConversationConfig {
            provider: Provider::Claude,
            model: ModelSelection::Explicit { model_id: "opus".into(), exact: false },
            reasoning: ReasoningSelection::Explicit { effort: "high".into() },
        };
        let switched = apply_patch(&config, ConfigPatch::SetProvider { provider: Provider::Codex });
        assert_eq!((switched.model.clone(), switched.reasoning.clone()), (ModelSelection::Default, ReasoningSelection::Default));
        let last = ResolvedExecutionConfig { provider: Provider::Claude, model_id: "opus".into(), reasoning_effort: None };
        let codex_default = catalog::default_model("codex").unwrap_or(DEFAULT_MODEL_ID);
        assert_eq!(resolve(&switched, Some(&last)).model_id, codex_default, "another provider's resolution never leaks");
        assert_eq!(resolve(&config, None).reasoning_effort.as_deref(), Some("high"));
    }

    // The route 404'd under the first Rust port (the meter showed nothing). Guard: a real record
    // through the router, before any provider session exists.
    #[tokio::test]
    async fn context_breakdown_serves_a_fresh_record_and_404s_an_unknown_one() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let id = state.conversations.create_builder_conversation(None).await.unwrap();
        let (status, out) =
            crate::test_support::call(router(), &state, "GET", &format!("/api/conversations/{id}/context-breakdown"), "").await;
        assert_eq!(status, axum::http::StatusCode::OK);
        assert_eq!((out["conversationId"].clone(), out["sessionId"].clone()), (json!(id), json!("")));
        assert_eq!((out["readingSource"].clone(), out["providerUsage"].clone()), (json!("estimated"), Value::Null));
        assert!(out["sections"]["mcp"]["chars"].as_u64().unwrap() > 0, "the Builder loads its tool manifest");
        assert!(out["contextWindow"]["tokens"].as_f64().unwrap() > 0.0);
        let missing = crate::test_support::call(router(), &state, "GET", "/api/conversations/nope/context-breakdown", "").await;
        assert_eq!(missing.0, axum::http::StatusCode::NOT_FOUND);
    }

    #[test]
    fn select_hello_slice_is_gap_free_with_reserves() {
        let at = |id: &str, activity_at: f64, kind: RowKind, parent: Option<&str>, done: bool| Row {
            activity_at,
            parent: parent.map(str::to_owned),
            done,
            ..row(id, kind, "/a")
        };
        let buddy = |id: &str, bg: bool| RowKind::Buddy { buddy_id: id.into(), workspace_id: "w".into(), background: bg };
        let mut rows = vec![
            at("r1", 10.0, RowKind::Chat, None, true),
            at("r2", 9.0, buddy("b-seen", false), None, false),
            at("r3", 8.0, RowKind::Chat, None, true),
            at("old-active", 7.0, RowKind::Chat, None, true),
            at("old-active-child", 6.0, RowKind::Chat, Some("old-active"), true),
            at("old-chat", 5.0, RowKind::Chat, None, false),
            at("old-b-seen", 4.0, buddy("b-seen", false), None, false),
            at("old-b-new-fg", 3.0, buddy("b-new", false), None, false),
            at("old-b-new-fg-2", 2.0, buddy("b-new", false), None, false),
            at("old-b-bg", 1.0, buddy("b-bg", true), None, false),
        ];
        rows.sort_by(cmp_row_newest);
        let active: HashSet<&str> = ["old-active"].into_iter().collect();
        let (slice, has_more, cursor) = select_hello_slice(&rows, 2, &active);
        let ids: Vec<&str> = slice.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, vec!["r1", "r2", "old-active", "old-active-child", "old-chat", "old-b-new-fg"]);
        assert!(has_more);
        assert_eq!(cursor, Some(RowCursor { activity_at: 9.0, id: "r2".into() }));
        let (all, all_more, all_cursor) = select_hello_slice(&rows, 20, &active);
        assert_eq!((all.len(), all_more, all_cursor), (rows.len(), false, None));
        // When reserves pull in every remaining row past `limit`, `has_more` is false.
        let open_rows = vec![at("o1", 3.0, RowKind::Chat, None, false), at("o2", 2.0, RowKind::Chat, None, false)];
        let (reserved, reserved_more, reserved_cursor) = select_hello_slice(&open_rows, 1, &HashSet::new());
        assert_eq!((reserved.len(), reserved_more, reserved_cursor), (2, false, None));
    }

    #[tokio::test]
    async fn list_endpoint_pages_excludes_archived_and_detail_includes_row() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let cwd = dir.path().to_string_lossy().into_owned();
        let buddy = |id: &str| RowKind::Buddy { buddy_id: id.into(), workspace_id: "w".into(), background: false };
        {
            let mut cache = locked(&state.conversations.rows);
            cache.insert("c1".into(), Row { activity_at: 30.0, ..row("c1", RowKind::Chat, &cwd) });
            cache.insert("c2".into(), Row { activity_at: 20.0, ..row("c2", RowKind::Chat, &cwd) });
            cache.insert("c3".into(), Row { activity_at: 10.0, done: true, ..row("c3", RowKind::Chat, &cwd) });
            cache.insert("b-arch".into(), Row { activity_at: 40.0, ..row("b-arch", buddy("arch"), &cwd) });
        }
        let archived: HashSet<String> = ["arch".into()].into_iter().collect();
        let slice = state.conversations.hello_rows(Some(2), &archived).await;
        assert_eq!((slice.total_rows, slice.has_more, slice.next_cursor.as_ref().map(|c| c.id.as_str())), (3, true, Some("c2")));
        let p1 = parse_json(state.conversations.list_page(2, None, &archived).await);
        assert_eq!((p1["totalRows"].clone(), p1["hasMore"].clone()), (json!(3), json!(true)));
        let cursor: RowCursor = serde_json::from_value(p1["nextCursor"].clone()).unwrap();
        let p2 = parse_json(state.conversations.list_page(2, Some(&cursor), &archived).await);
        assert_eq!((p2["hasMore"].clone(), p2["rows"][0]["id"].clone()), (json!(false), json!("c3")));
        assert_eq!(p2.get("nextCursor"), Some(&Value::Null), "final page must emit explicit null nextCursor");
        let (bad, _) = crate::test_support::call(router(), &state, "GET", "/api/conversations?beforeActivityAt=1", "").await;
        assert_eq!(bad, axum::http::StatusCode::BAD_REQUEST);
        let id = state.conversations.create_builder_conversation(Some(cwd.clone())).await.unwrap();
        let (status, body) = crate::test_support::call(router(), &state, "GET", &format!("/api/conversations/{id}"), "").await;
        assert_eq!(status, axum::http::StatusCode::OK);
        assert_eq!(
            (body["row"]["id"].clone(), body["row"]["kind"].clone(), body["row"]["cwd"].clone()),
            (json!(id), json!({ "t": "builder" }), json!(cwd))
        );
        assert!(body["row"]["parent"].is_null() && body["row"]["done"] == false && body["row"]["run"] == "idle");
    }
}
