//! Where owner-side Buddy work runs (port of `server/src/buddies/channels.ts`, the slot scan of
//! `buddy-conversation-slots.ts` and `openBranch` of `buddy-creation-service.ts`): the owner's DM
//! chat and its wake-up, the thread seats the composer's model chips show, a failed reply's retry,
//! and an owner chat's background branch. The crate owns waking and admission.
//!
//! A Buddy's STABLE conversations have ids derived from a seed, one per generation. The record of
//! each id is the whole state: absent (the first free generation), deleted (unusable forever) or
//! live (reopen it; its config is the seat's remembered pick). A later generation exists only
//! because an earlier one was deleted or replaced on another provider.

use crate::buddies_mentions::mentioned_ids;
use crate::buddies_policy::{TurnPlace, stable_conversation_id};
use crate::buddies_routes::{ReplyRetryResult, ThreadSeat, ThreadSeatsResult};
use crate::conversations::{CommandError, ConfigPatch, CreateConversation, CreateKind, runnable_fallback};
use crate::error::{ApiError, ApiResult};
use crate::state::AppState;
use regex::Regex;
use serde_json::Value;
use std::sync::{LazyLock, PoisonError};
use unleashd_buddies::types::{Actor, Buddy, BuddyStatus, ChannelRef, Post, PostQuery, Run, RunConfig};
use unleashd_buddies::{CoreError, Store};
use unleashd_ingest::model::Provider;
use unleashd_ingest::records::store::Records;
use unleashd_ingest::records::{
    BuddyContext, BuddyVisibility, ConversationConfig, ConversationCreation, ConversationKind, ModelSelection, NewRecord, Provenance,
    ReasoningSelection, RecordStatus,
};

const OWNER: Actor = Actor::Owner;
const MAX_GENERATIONS: u32 = 32;
const THREAD_PAGE: i64 = 200;

// Wake is silent (owner, 2026-10-07): this text is queued into the ongoing owner chat, no post.
pub const WAKE_MESSAGE: &str = "Wake-up check: catch up on the workspace channels and act on what matters to you.
1. Call inbox: requests you owe, and every channel with your unread count.
2. Read each channel with unread posts with channel_read (reading from the top marks it read); open threads with channel_read({read:{threadId}}).
3. For each thing that concerns you: answer it in its thread (post with replyToId) when a reply helps, create/update the work (task_write) and comment via post {channel:{task}}, hand it to its owner (post a request in a DM), or leave it.
4. Finish with a short summary: what you read, what you replied to, what work you started (with ids).";

fn thread_conversation_id(root_id: &str, buddy_id: &str, generation: u32) -> String {
    stable_conversation_id(&format!("channel-thread:{root_id}:{buddy_id}:{generation}"))
}

fn direct_conversation_id(workspace_id: &str, buddy_id: &str, generation: u32) -> String {
    stable_conversation_id(&format!("dm:{workspace_id}:{buddy_id}:{generation}"))
}

/// `runConfigOfPick`: a default model or effort stays absent; the host resolves it at claim.
pub fn run_config_of(config: &ConversationConfig) -> RunConfig {
    let model = match &config.model {
        ModelSelection::Explicit { model_id, .. } => Some(model_id.clone()),
        ModelSelection::Default => None,
    };
    let reasoning_effort = match &config.reasoning {
        ReasoningSelection::Explicit { effort } => Some(effort.clone()),
        ReasoningSelection::Default | ReasoningSelection::Disabled => None,
    };
    RunConfig { provider: config.provider.as_str().to_string(), model, reasoning_effort }
}

// ---- stable slots -----------------------------------------------------------------------------

#[derive(Clone)]
enum Slot {
    Absent,
    Deleted,
    /// `user`: the owner chose this config (an explicit thread override), not inferred.
    Live {
        config: ConversationConfig,
        user: bool,
    },
}

/// The current generation (None when none lives), every live id oldest first, the first unused.
struct Generations {
    current: Option<(String, ConversationConfig, bool)>,
    live: Vec<String>,
    next: Option<String>,
}

impl Generations {
    fn next(&self) -> ApiResult<String> {
        let full = format!("Every conversation generation here is used ({MAX_GENERATIONS})");
        self.next.clone().ok_or_else(|| ApiError::conflict("generations_exhausted", full))
    }
}

/// One request's view of the slots, each id read once (`memoSlots`); never a process cache.
struct Slots<'a> {
    records: &'a Records,
    seen: std::collections::HashMap<String, Slot>,
}

impl<'a> Slots<'a> {
    fn new(records: &'a Records) -> Self {
        Self { records, seen: Default::default() }
    }

    fn slot(&mut self, id: &str) -> ApiResult<Slot> {
        if let Some(slot) = self.seen.get(id) {
            return Ok(slot.clone());
        }
        let slot = match self.records.get(id)? {
            None => Slot::Absent,
            Some(r) if r.status == RecordStatus::Deleted => Slot::Deleted,
            Some(r) => Slot::Live { user: r.provenance == Provenance::User, config: r.config },
        };
        self.seen.insert(id.to_string(), slot.clone());
        Ok(slot)
    }

    // One records lock for the whole scan, so the TS probe-width batching has nothing to save.
    fn scan(&mut self, id_of: impl Fn(u32) -> String) -> ApiResult<Generations> {
        let mut out = Generations { current: None, live: Vec::new(), next: None };
        for generation in 0..MAX_GENERATIONS {
            let id = id_of(generation);
            match self.slot(&id)? {
                Slot::Absent => {
                    out.next = Some(id);
                    break;
                }
                Slot::Deleted => out.current = None,
                Slot::Live { config, user } => {
                    out.live.push(id.clone());
                    out.current = Some((id, config, user));
                }
            }
        }
        Ok(out)
    }
}

/// The records store on a blocking thread (the conversations manager locks records first too).
async fn with_records<T, F>(state: &AppState, f: F) -> ApiResult<T>
where
    T: Send + 'static,
    F: FnOnce(&mut Records) -> ApiResult<T> + Send + 'static,
{
    let records = state.records.clone();
    tokio::task::spawn_blocking(move || f(&mut records.lock().unwrap_or_else(PoisonError::into_inner))).await?
}

fn command_error(error: CommandError) -> ApiError {
    ApiError::conflict(error.code, error.message)
}

fn buddy_context(buddy_id: &str, workspace_id: &str, parent: Option<String>) -> BuddyContext {
    BuddyContext {
        knowledge_scope: None,
        coordination_run_id: None,
        buddy_id: buddy_id.to_string(),
        workspace_id: workspace_id.to_string(),
        buddy_project_id: None,
        legacy_work_item_id: None,
        automation_run_id: None,
        delegated_by_buddy_id: None,
        parent_buddy_conversation_id: parent.map(Some),
        allowed_buddy_operations: None,
    }
}

/// Null when the Buddy may act in the workspace, else why not.
fn ineligible(st: &Store, buddy_id: &str, workspace_id: &str) -> unleashd_buddies::Result<Option<&'static str>> {
    Ok(match st.list_buddies(workspace_id)?.into_iter().find(|b| b.id == buddy_id) {
        None => Some("Buddy is outside this workspace"),
        Some(b) if b.status != BuddyStatus::Active => Some("Buddy is not active"),
        Some(_) => None,
    })
}

/// The Buddy's own provider pick; an unpinned Buddy runs Claude (no installed-agent probe here).
fn profile_config(buddy: &Buddy) -> ApiResult<ConversationConfig> {
    let provider = match buddy.provider.as_deref() {
        None => Provider::Claude,
        Some(name) => Provider::parse(name)
            .ok_or_else(|| ApiError::bad_request(format!("{} runs on {name}, which this server cannot run", buddy.name)))?,
    };
    Ok(ConversationConfig {
        provider,
        model: buddy
            .model
            .clone()
            .map_or(ModelSelection::Default, |model_id| ModelSelection::Explicit { model_id, exact: buddy.model_exact }),
        reasoning: buddy.reasoning_effort.clone().map_or(ReasoningSelection::Default, |effort| ReasoningSelection::Explicit { effort }),
    })
}

// ---- the owner's DM chat ----------------------------------------------------------------------

/// Where a new DM generation's config comes from. Only the owner's own pick is held to the
/// catalog as given; the others degrade to a runnable selection (`runnable_fallback`).
enum Pick {
    Owner(ConversationConfig),
    Remembered(ConversationConfig),
    Profile,
}

/// The owner's DM generations with a Buddy (the newest live one is the current chat).
struct Direct {
    buddy: Buddy,
    folder: String,
    seats: Generations,
}

async fn direct(state: &AppState, buddy_id: &str, admit: bool) -> ApiResult<Direct> {
    let id = buddy_id.to_string();
    let (buddy, folder, refused) = state
        .buddies_read(move |st| {
            let buddy = st.get_buddy(&id)?;
            let refused = if admit { ineligible(st, &id, &buddy.workspace_id)? } else { None };
            let folder = st.get_workspace(&buddy.workspace_id)?.root_path;
            Ok((buddy, folder, refused))
        })
        .await?;
    if let Some(reason) = refused {
        return Err(ApiError::bad_request(reason));
    }
    let (workspace_id, owner) = (buddy.workspace_id.clone(), buddy.id.clone());
    let seats = with_records(state, move |r| Slots::new(r).scan(|g| direct_conversation_id(&workspace_id, &owner, g))).await?;
    Ok(Direct { buddy, folder, seats })
}

impl Direct {
    /// The current chat, else the first free generation, on its remembered config.
    fn current(&self) -> ApiResult<(String, Pick)> {
        match &self.seats.current {
            Some((id, config, _)) => Ok((id.clone(), Pick::Remembered(config.clone()))),
            None => Ok((self.seats.next()?, Pick::Profile)),
        }
    }

    // Pattern: lazy-runtimes (docs/patterns.md#lazy-runtimes): a stored generation is reopened as
    // is; replaying the create over it would rebuild the chat from THIS call's config.
    async fn open(&self, state: &AppState, id: String, pick: Pick) -> ApiResult<String> {
        if self.seats.live.contains(&id) {
            return Ok(id);
        }
        let owner = matches!(pick, Pick::Owner(_));
        let config = match pick {
            Pick::Owner(config) | Pick::Remembered(config) => config,
            Pick::Profile => profile_config(&self.buddy)?,
        };
        let config = match (owner, runnable_fallback(&config)) {
            (false, Some((runnable, why))) => {
                tracing::warn!(buddy = %self.buddy.id, conversation = %id, "DM opens on a runnable default: {why}");
                runnable
            }
            _ => config,
        };
        let context = buddy_context(&self.buddy.id, &self.buddy.workspace_id, None);
        let create = CreateConversation {
            command_id: format!("buddy-dm-{id}"),
            conversation_id: id.clone(),
            working_directory: self.folder.clone(),
            config,
            initial_message: None,
            kind: CreateKind::Buddy { context },
        };
        state.conversations.create_conversation(create).await.map_err(command_error)?;
        Ok(id)
    }
}

/// The owner's ongoing chat with a Buddy (not a channel DM): open it.
pub async fn open_dm(state: &AppState, buddy_id: &str) -> ApiResult<String> {
    let direct = direct(state, buddy_id, true).await?;
    let (id, pick) = direct.current()?;
    direct.open(state, id, pick).await
}

/// Queue the wake-up check in that chat, after any turn already running there.
pub async fn wake_buddy(state: &AppState, buddy_id: &str) -> ApiResult<String> {
    let id = open_dm(state, buddy_id).await?;
    state.conversations.queue_message(&id, WAKE_MESSAGE.to_string(), false).await.map_err(command_error)?;
    Ok(id)
}

/// The owner's DM generations with a Buddy, oldest first; the newest is the current chat.
pub async fn dm_chain(state: &AppState, buddy_id: &str) -> ApiResult<Vec<String>> {
    Ok(direct(state, buddy_id, false).await?.seats.live)
}

/// A new DM generation without handoff; earlier chats stay visible. A message retries on a
/// different harness; otherwise the config defaults to the current chat's.
pub async fn new_dm(state: &AppState, buddy_id: &str, config: Option<ConversationConfig>, message: Option<String>) -> ApiResult<String> {
    let direct = direct(state, buddy_id, true).await?;
    let current = direct.seats.current.as_ref().map(|(_, config, _)| config.clone());
    let same = config.as_ref().map(|c| c.provider) == current.as_ref().map(|c| c.provider);
    if message.is_some() && same {
        let failed = config.as_ref().map_or("undefined", |c| c.provider.as_str());
        return Err(ApiError::bad_request(format!("Pick a different harness. {failed} is the one that failed.")));
    }
    let pick = match (config, current) {
        (Some(config), _) => Pick::Owner(config),
        (None, Some(current)) => Pick::Remembered(current),
        (None, None) => Pick::Profile,
    };
    let id = direct.open(state, direct.seats.next()?, pick).await?;
    if let Some(message) = message {
        state.conversations.queue_message(&id, message, false).await.map_err(command_error)?;
    }
    Ok(id)
}

// ---- thread seats -----------------------------------------------------------------------------

/// Every post in a thread, root first; None when `root_id` names a reply (it has no seats).
fn whole_thread(st: &Store, root_id: &str) -> unleashd_buddies::Result<Option<Vec<Post>>> {
    let root = st.get_post(&OWNER, root_id)?;
    if root.root_id.is_some() {
        return Ok(None);
    }
    let (mut replies, mut before) = (Vec::new(), None);
    loop {
        let page = st.list_posts(&OWNER, PostQuery::Thread { root_id: root.id.clone() }, before, THREAD_PAGE)?;
        replies.extend(page.posts);
        match page.next {
            Some(next) => before = Some(next),
            None => break,
        }
    }
    replies.reverse();
    Ok(Some(std::iter::once(root).chain(replies).collect()))
}

// Pattern: one-definition (docs/patterns.md#one-definition)
/// What the thread already decided for a Buddy (`threadChoice` with no pick): an explicit
/// override on its seat, else the model of its latest reply from anywhere (a DM, a worker), else
/// its seat. None: only then does the profile decide, so a thread read never fails on it.
fn thread_choice(slots: &mut Slots, thread: &[Post], buddy_id: &str) -> ApiResult<Option<ConversationConfig>> {
    let root = &thread[0].id;
    let seats = slots.scan(|g| thread_conversation_id(root, buddy_id, g))?;
    if let Some((_, config, true)) = seats.current {
        return Ok(Some(config));
    }
    for post in thread.iter().rev() {
        let mine = matches!(&post.author, Actor::Buddy { id } if id == buddy_id);
        if let (true, Some(id)) = (mine && post.purpose.as_deref() != Some("reply_failed"), &post.conversation_id)
            && let Slot::Live { config, .. } = slots.slot(id)?
        {
            return Ok(Some(config));
        }
    }
    Ok(seats.current.map(|(_, config, _)| config))
}

/// Every Buddy in the thread (authors and @mentions, first seen first) with its next reply's config.
fn seats_of(slots: &mut Slots, thread: &[Post]) -> ApiResult<Vec<ThreadSeat>> {
    let mut buddies: Vec<String> = Vec::new();
    for post in thread {
        let author = match &post.author {
            Actor::Buddy { id } => Some(id.clone()),
            Actor::Owner => None,
        };
        for id in author.into_iter().chain(mentioned_ids(&post.body)) {
            if !buddies.contains(&id) {
                buddies.push(id);
            }
        }
    }
    let mut seats = Vec::new();
    for buddy_id in buddies {
        if let Some(config) = thread_choice(slots, thread, &buddy_id)? {
            seats.push(ThreadSeat { buddy_id, config });
        }
    }
    Ok(seats)
}

/// `ThreadSeatsResult` per root: an unreadable root fails alone, never the whole batch.
pub async fn thread_seats(state: &AppState, roots: Vec<String>) -> ApiResult<Value> {
    let ids = roots.clone();
    let threads: Vec<Result<Option<Vec<Post>>, String>> =
        state.buddies_read(move |st| Ok(ids.iter().map(|id| whole_thread(st, id).map_err(|e| e.to_string())).collect())).await?;
    let seats = with_records(state, move |records| {
        let mut slots = Slots::new(records);
        let mut out = std::collections::BTreeMap::new();
        for (root, thread) in roots.into_iter().zip(threads) {
            let seats = thread.and_then(|t| match t {
                None => Ok(Vec::new()),
                Some(t) => seats_of(&mut slots, &t).map_err(|e| e.to_string()),
            });
            let result = match seats {
                Ok(seats) => ThreadSeatsResult::Seats { seats },
                Err(message) => ThreadSeatsResult::Failed { message },
            };
            out.insert(root, result);
        }
        Ok(out)
    })
    .await?;
    Ok(serde_json::to_value(seats)?)
}

// ---- reply retry ------------------------------------------------------------------------------

// Match shared/src/harness-retry.ts and PostFailure in the native app.
// Two quota failures in #bugfixes left the old missing-post notice with no retry.
// Fix-guard: retry_matches_harness_errors_and_missing_replies.
static HARNESS_RETRY: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(concat!(
        r"(?i)out_of_tokens|out of tokens|you['’]ve hit your weekly limit|could not decide whether to reply",
        r"|\bGemini individual quota reached\b|^(?:Couldn['’]t reply: )?the turn ended without a channel post(?: — last output: .+)?$",
        r"|Model is unavailable for|at capacity|completed the turn with reason:\s*error|not supported when using",
        r"|provider|workspace routing discovery|reconnect|timed? ?out|connection|network|spawn_failed",
    ))
    .unwrap()
});

/// Retry a harness failure on the owner's pick, keeping the notice; the new attempt is a later
/// reply. Duplicate clicks coalesce in `retry_delivery`. Answers a `ReplyRetryResult`.
pub async fn retry_reply(state: &AppState, post_id: String, config: &ConversationConfig) -> ApiResult<Value> {
    let run_config = run_config_of(config);
    let (buddy_id, refused) = state
        .buddies_write(move |st| {
            let failed = st.get_post(&OWNER, &post_id)?;
            let (Some("reply_failed"), Actor::Buddy { id: buddy_id }, Some(trigger)) =
                (failed.purpose.as_deref(), &failed.author, &failed.reply_to_id)
            else {
                return Err(CoreError::Invalid("Only a failed Buddy reply can be retried".into()));
            };
            if !HARNESS_RETRY.is_match(&failed.body) {
                return Err(CoreError::Invalid("Only an out-of-tokens or provider-error failure can be retried".into()));
            }
            let channel = st.open_channel(&OWNER, ChannelRef::Id { id: failed.channel_id.clone() })?;
            if let Some(reason) = ineligible(st, buddy_id, &channel.workspace_id)? {
                return Ok((buddy_id.clone(), Some(reason)));
            }
            st.retry_delivery(&OWNER, trigger, buddy_id, run_config)?;
            Ok((buddy_id.clone(), None))
        })
        .await?;
    Ok(serde_json::to_value(match refused {
        Some(reason) => ReplyRetryResult::Rejected { buddy_id, reason: reason.into() },
        None => {
            state.notify_buddies_changed();
            ReplyRetryResult::Started { buddy_id }
        }
    })?)
}

// ---- a run's own conversation -----------------------------------------------------------------

/// A run's pick as a conversation selection (`workerConversationConfig`): an absent model or
/// effort stays the provider's default, so a "default" chip pick stays default on the seat.
fn pick_config(pick: &RunConfig) -> ApiResult<ConversationConfig> {
    let provider = Provider::parse(&pick.provider)
        .ok_or_else(|| ApiError::bad_request(format!("The run's pick names {}, which this server cannot run", pick.provider)))?;
    Ok(ConversationConfig {
        provider,
        model: pick.model.clone().map_or(ModelSelection::Default, |model_id| ModelSelection::Explicit { model_id, exact: false }),
        reasoning: pick.reasoning_effort.clone().map_or(ReasoningSelection::Default, |effort| ReasoningSelection::Explicit { effort }),
    })
}

/// Where a run's turn runs, on the run's own pick when it has one (`runner.ts` `fresh`/`existing`/
/// `seat`). A fresh place is made on the pick, else on the Buddy's profile; an existing place is
/// reconfigured to a pick that differs. A seat is the thread's current generation; a pick on
/// another provider opens the next generation (a started seat keeps its provider), as Node did.
/// Without a pick nothing changes: the place runs on what it already has.
/// Fix-guard: the port made every place from the profile and never applied `run.config`, so the
/// owner's chip pick (codex / gpt-6.3-astra / persistent) ran on the Buddy's agy profile
/// (run_01a2775f…, 2026-12-15), as did every retry pick and MCP worker config. Guard:
/// tests/run_pick.rs.
pub async fn run_conversation(state: &AppState, run: &Run, place: TurnPlace) -> ApiResult<String> {
    let pick = run.config.as_ref().map(pick_config).transpose()?;
    let id = match place {
        TurnPlace::Existing { conversation_id } => {
            if let Some(pick) = pick {
                reconfigure(state, &conversation_id, pick).await?;
            }
            return Ok(conversation_id);
        }
        TurnPlace::Fresh => format!("buddy-run-{}", run.id),
        TurnPlace::Seat { root_id } => {
            let buddy = run.buddy_id.clone();
            let seats = with_records(state, move |r| Slots::new(r).scan(|g| thread_conversation_id(&root_id, &buddy, g))).await?;
            match (seats.current.as_ref(), &pick) {
                (Some((_, current, _)), Some(pick)) if current.provider != pick.provider => seats.next()?,
                (Some((id, ..)), _) => id.clone(),
                (None, _) => seats.next()?,
            }
        }
    };
    open_run_conversation(state, &run.buddy_id, &id, pick.clone()).await?;
    if let Some(pick) = pick {
        reconfigure(state, &id, pick).await?;
    }
    Ok(id)
}

/// Set a live conversation to `pick` when it differs. A started conversation keeps its provider:
/// changing it fails `provider_locked` rather than running the old one.
async fn reconfigure(state: &AppState, conversation_id: &str, pick: ConversationConfig) -> ApiResult<()> {
    let id = conversation_id.to_string();
    let record = with_records(state, move |r| Ok(r.get(&id)?)).await?;
    let record = record.filter(|r| r.status == RecordStatus::Active);
    let record = record.ok_or_else(|| ApiError::not_found(format!("the run's conversation {conversation_id} is not open")))?;
    if record.config == pick {
        return Ok(());
    }
    let command = format!("run-pick-{conversation_id}-{}", record.config_revision);
    let patch = ConfigPatch::Replace { config: pick };
    state.conversations.set_conversation_config(&command, conversation_id, record.config_revision, patch).await.map_err(command_error)?;
    Ok(())
}

// Pattern: lazy-runtimes (docs/patterns.md#lazy-runtimes)
/// The conversation a run's `Fresh` or `Seat` place names, made on first use: a background Buddy
/// conversation on the run's pick, else the Buddy's own pick, in its workspace's folder. An
/// existing one is found as is (a seat is stable across the thread's turns, and a restart finds it).
/// Fix-guard: nothing created it, so every run in a fresh place ended
/// `spawn_failed: conversation buddy-run-... not found` and no Buddy turn outside a DM could run.
/// The e2e suite never saw it (execution is off on its temp stores). Guards:
/// tests/copied_store.rs (the opted-in control boot launches its CLI) and tests/run_lease.rs.
async fn open_run_conversation(state: &AppState, buddy_id: &str, conversation_id: &str, pick: Option<ConversationConfig>) -> ApiResult<()> {
    let id = buddy_id.to_string();
    let (buddy, folder) = state
        .buddies_read(move |st| {
            let buddy = st.get_buddy(&id)?;
            let folder = st.get_workspace(&buddy.workspace_id)?.root_path;
            Ok((buddy, folder))
        })
        .await?;
    // The owner's pick is held to the catalog as given; the profile degrades to a runnable one.
    let (config, provenance) = match pick {
        Some(pick) => match crate::conversations::catalog_error(&pick) {
            Some(error) => return Err(ApiError::conflict(error.code, error.message)),
            None => (pick, Provenance::User),
        },
        None => match runnable_fallback(&profile_config(&buddy)?) {
            Some((runnable, why)) => {
                tracing::warn!(buddy = %buddy.id, conversation = %conversation_id, "run conversation opens on a runnable default: {why}");
                (runnable, Provenance::LegacyInferred)
            }
            None => (profile_config(&buddy)?, Provenance::LegacyInferred),
        },
    };
    let context = buddy_context(&buddy.id, &buddy.workspace_id, None);
    let conversation = conversation_id.to_string();
    with_records(state, move |records| {
        // A deleted seat stays deleted (as `open_owner_branch`): the run fails naming why, instead
        // of `run_buddy_turn` reporting a bare "not found" on a record that exists.
        if let Some(existing) = records.get(&conversation)? {
            return match existing.status {
                RecordStatus::Active => Ok(()),
                RecordStatus::Deleted => Err(ApiError::not_found(format!("the run's conversation {conversation} was deleted"))),
            };
        }
        let input = NewRecord {
            conversation_id: conversation.clone(),
            kind: ConversationKind::Buddy { context, visibility: BuddyVisibility::Background },
            session_bindings: Vec::new(),
            current_session: None,
            working_directory: Some(folder),
            creation: Some(ConversationCreation { command_id: Some(conversation), ..ConversationCreation::default() }),
            config,
            last_resolved_config: None,
            provenance,
        };
        // A concurrent first use that won the race made the same conversation: `Exists` is fine.
        records.create(input, chrono::Utc::now().timestamp_millis())?;
        Ok(())
    })
    .await
}

// ---- owner chat branch ------------------------------------------------------------------------

// Pattern: route-at-send (docs/patterns.md#route-at-send)
/// One background branch per owner chat, at a stable id, so every thread the chat subscribes
/// shares it and a restart finds it: a background child of the chat on the chat's config. An
/// existing branch is returned as is (the chat's config may have moved since it opened).
/// Not ported: the native fork of the chat's session on the branch's first turn; it starts fresh.
pub async fn open_owner_branch(state: &AppState, buddy_id: &str, owner_conversation_id: &str) -> ApiResult<String> {
    let id = stable_conversation_id(&format!("branch:{owner_conversation_id}"));
    let buddy = buddy_id.to_string();
    let workspace_id = state.buddies_read(move |st| Ok(st.get_buddy(&buddy)?.workspace_id)).await?;
    let (branch, chat, buddy) = (id.clone(), owner_conversation_id.to_string(), buddy_id.to_string());
    with_records(state, move |records| {
        if let Some(existing) = records.get(&branch)? {
            return match existing.status {
                RecordStatus::Active => Ok(()),
                RecordStatus::Deleted => Err(ApiError::not_found(format!("the background branch of {chat} was deleted"))),
            };
        }
        let parent = records.get(&chat)?.filter(|r| r.status == RecordStatus::Active);
        let parent = parent.ok_or_else(|| ApiError::not_found(format!("Owner chat {chat} is not loaded")))?;
        let context = buddy_context(&buddy, &workspace_id, Some(chat.clone()));
        let input = NewRecord {
            conversation_id: branch.clone(),
            kind: ConversationKind::Buddy { context, visibility: BuddyVisibility::Background },
            session_bindings: Vec::new(),
            current_session: None,
            working_directory: parent.working_directory,
            creation: Some(ConversationCreation {
                command_id: Some(branch),
                resumed_from_conversation_id: Some(chat),
                ..ConversationCreation::default()
            }),
            config: parent.config,
            last_resolved_config: parent.last_resolved_config,
            provenance: Provenance::User,
        };
        // A concurrent open that won the race is the same branch: `Exists` is fine.
        records.create(input, chrono::Utc::now().timestamp_millis())?;
        Ok(())
    })
    .await?;
    Ok(id)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Guard for `runnable_fallback`: a Buddy profile naming a retired model (or an effort its model
    // lost) still opens its DM, on the provider's default, while the owner's own pick stays strict.
    #[tokio::test]
    async fn a_retired_profile_model_still_opens_the_dm() {
        let (dir, state) = crate::buddies_mcp::tests::test_state().await;
        let root = dir.path().to_string_lossy().into_owned();
        let buddy_id = state
            .buddies_write(move |st| {
                let ws = st.create_workspace(
                    &OWNER,
                    unleashd_buddies::types::WorkspaceInput { repository_identity: None, name: "W".into(), root_path: root },
                )?;
                let input = unleashd_buddies::types::BuddyCreate {
                    workspace_id: ws.id,
                    slug: "old".into(),
                    name: "Old".into(),
                    role: "r".into(),
                    manager: unleashd_buddies::types::ManagerRef::Nobody,
                    provider: Some("claude".into()),
                    model: Some("claude-retired-0".into()),
                    reasoning_effort: Some("no-such-effort".into()),
                    key: "k".into(),
                };
                Ok(st.create_buddy(&OWNER, input)?.id)
            })
            .await
            .expect("buddy");
        let id = open_dm(&state, &buddy_id).await.expect("the DM opens despite the retired model");
        let lookup = id.clone();
        let record = with_records(&state, move |r| Ok(r.get(&lookup)?)).await.unwrap().expect("record");
        assert_eq!(record.config.provider, Provider::Claude);
        assert_eq!(record.config.model, ModelSelection::Default);
        assert_eq!(record.config.reasoning, ReasoningSelection::Default);
        assert_eq!(open_dm(&state, &buddy_id).await.unwrap(), id, "reopening reuses the chat");

        let retired = ConversationConfig {
            provider: Provider::Claude,
            model: ModelSelection::Explicit { model_id: "claude-retired-0".into(), exact: false },
            reasoning: ReasoningSelection::Default,
        };
        let refused = new_dm(&state, &buddy_id, Some(retired), None).await.expect_err("the owner's pick is strict");
        assert_eq!(refused.status_and_code(), (axum::http::StatusCode::CONFLICT, "model_unavailable"));
    }

    #[test]
    fn retry_matches_harness_errors_and_missing_replies() {
        for yes in [
            "Out of tokens: limit",
            "You’ve hit your weekly limit",
            "request timed out",
            "Codex completed the turn with reason: error",
            "Couldn't reply: spawn_failed: agy not found",
            "Couldn’t reply: the turn ended without a channel post",
            "Couldn’t reply: the turn ended without a channel post — last output: Waiting on the shared mobile build queue.",
            "Couldn't reply: error: Gemini individual quota reached. Resets in 19m12s.",
        ] {
            assert!(HARNESS_RETRY.is_match(yes), "{yes}");
        }
        for no in [
            "Buddy is not active",
            "post not found",
            "Couldn’t reply: the turn ended without a channel post because the Buddy was archived",
            "Couldn’t reply: workspace quota reached",
        ] {
            assert!(!HARNESS_RETRY.is_match(no), "{no}");
        }
    }
}
