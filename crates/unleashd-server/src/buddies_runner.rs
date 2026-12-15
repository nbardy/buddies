//! The background Buddy runner (port of `server/src/buddies/runner.ts`): one executor over the
//! crate's durable run queue. It wakes on writes, claims to idle, and drives each claimed run
//! through one turn: place it, brief it, grant it, heartbeat its lease, dispatch, settle.
//! Decisions live in `buddies_policy.rs`; this file only performs them.
//!
//! Invariants (AGENTS.md):
//! - Lease ≠ deadline. The lease is renewed every `lease_renew_ms()` while the turn runs; the turn's
//!   deadline comes from the run's own `deadline` column (Pattern: lease-heartbeat).
//! - The claim gate (`Store::claim_run`) is the ONE place a dead holder's run ends: nothing here
//!   sweeps runs, at boot or ever.
//! - Nothing runs unless `config.execution_enabled` (the copied-store guard).
//! - Wake-on-write: the loop sleeps on `runner_wake`, Buddy events and the backstop timer.
//! - An owner's Stop reaches a running turn on the next Buddy change, not the next renewal.

use crate::buddies_mcp::{TurnGrant, TurnGrantRole};
use crate::buddies_policy::{
    self as policy, BriefedSession, Briefing, BriefingSources, GATE_TIMEOUT_MS, GateInput, MEMORY_REVIEW_TIMEOUT_MS, MemoryReviewTrigger,
    ReplyGateDecision, ReviewSources, RunFacts, TurnPolicyDecision, lease_renew_ms,
};
use crate::catalog;
use crate::config::{run_lease_ms, runner_backstop_ms};
use crate::error::{ApiError, ApiResult};
use crate::events::{BuddyEvent, ChannelThreads};
use crate::state::AppState;
use crate::turns::{Ephemeral, McpAccess, TurnOutcome, run_ephemeral_cli_prompt};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use tokio::sync::Semaphore;
use tokio::sync::broadcast::error::RecvError;
use tokio::task::JoinHandle;
use tokio::time::MissedTickBehavior;
use unleashd_buddies::store::now_iso;
use unleashd_buddies::types::{
    Actor, AnswerInput, Buddy, BuddyStatus, Channel, ChannelKind, ChannelRef, Claim, Delivery, Doc, DocKind, DocRef, DocScope, EventInput,
    Outcome, Post, PostInput, PostKind, PostQuery, RequestState, Run, RunHold, RunInput, RunQuery, RunStatus, Task, TaskQuery, Workspace,
};
use unleashd_buddies::{CoreError, Store};
use unleashd_ingest::model::Provider;

/// Turns this process runs at once. The crate caps each Buddy (`max_active_runs`); this bounds the host.
const MAX_CONCURRENT_TURNS: usize = 16;
/// Replies the follow-up gate shows (runner.ts `thread(rootId, 12)`).
const GATE_THREAD_TAIL: i64 = 12;
/// Replies scanned for a turn's own post (runner.ts `thread(…, 200)`).
const REPLY_SCAN: i64 = 200;
/// Memory reviews at once (memory-review.ts `concurrency ?? 2`).
const MAX_CONCURRENT_REVIEWS: usize = 2;
/// The tail of a reviewed conversation the reviewer reads (bounded again by `review_transcript`).
const REVIEW_MESSAGES: usize = 200;

pub fn spawn_runner(state: AppState) {
    if !state.config.execution_enabled {
        tracing::info!(reason = state.config.execution_disabled_reason.as_deref().unwrap_or("disabled"), "[buddies-runner] not started");
        return;
    }
    let runner = Arc::new(Runner {
        state,
        holds: Arc::default(),
        slots: Arc::new(Semaphore::new(MAX_CONCURRENT_TURNS)),
        review_slots: Semaphore::new(MAX_CONCURRENT_REVIEWS),
        sessions: Mutex::default(),
        reviews: Mutex::default(),
    });
    tokio::spawn(runner.run_claim_loop());
}

type Holds = Arc<Mutex<HashMap<String, Hold>>>;

/// A run this process drives: each claim renews its lease first.
struct Hold {
    lease_token: String,
    /// Set once the turn is about to dispatch: what an owner's Stop stops.
    conversation_id: Option<String>,
    /// A Stop was delivered; the turn's settle records the run cancelled.
    stopping: bool,
}

struct Runner {
    state: AppState,
    holds: Holds,
    slots: Arc<Semaphore>,
    review_slots: Semaphore,
    /// conversation id → what its provider session was last briefed with (in memory: a restart
    /// re-briefs once, never more).
    sessions: Mutex<HashMap<String, BriefedSession>>,
    reviews: Mutex<MemoryReviewTrigger>,
}

/// A failed run's typed cause, as `settle_run` records it.
struct Failure {
    code: String,
    error: String,
}

impl From<ApiError> for Failure {
    fn from(error: ApiError) -> Self {
        Failure { code: "execution_failed".into(), error: error.to_string() }
    }
}

/// How a claimed run left `run_turn`.
enum Turned {
    /// Back in the queue behind its busy seat (`defer_run`): nothing to settle.
    Deferred,
    Skipped(String),
    Ran {
        conversation_id: String,
        owner: bool,
        outcome: Outcome,
    },
}

/// What a completed turn's ending found (runner.ts `requestEnding` / `deliveryEnding`).
struct Ending {
    /// The turn wrote a post in its thread (memory review: a background turn reviews only then).
    posted: bool,
    /// The owner's @mention or DM went unanswered (design D10): the run fails visibly.
    unreplied: bool,
    announce: Option<(Post, Channel)>,
}

/// The run's MCP grant, revoked however the turn ends (the token is readable by the agent's shell).
struct GrantGuard<'a> {
    state: &'a AppState,
    grant: TurnGrant,
}

impl Drop for GrantGuard<'_> {
    fn drop(&mut self) {
        self.state.grants.revoke(&self.grant.token);
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Stop a held run's turn once. Not yet dispatched (the conversation runs nothing): the Stop
/// stays owed, so the next check delivers it.
async fn stop_turn(state: &AppState, holds: &Holds, run_id: &str) {
    let conversation_id = {
        let mut holds = lock(holds);
        let Some(hold) = holds.get_mut(run_id).filter(|h| !h.stopping) else { return };
        let Some(conversation_id) = hold.conversation_id.clone() else { return };
        hold.stopping = true;
        conversation_id
    };
    let delivered = match state.conversations.stop_conversation(&conversation_id).await {
        Ok(delivered) => delivered,
        Err(error) => {
            tracing::warn!(run = %run_id, %error, "[buddies-runner] could not stop a cancelled turn");
            false
        }
    };
    if !delivered && let Some(hold) = lock(holds).get_mut(run_id) {
        hold.stopping = false;
    }
}

/// What a briefing and a memory review read about one Buddy (briefing.ts `readBuddyState`).
struct BuddyState {
    buddy: Buddy,
    workspace: Workspace,
    soul: Option<Doc>,
    working: Option<Doc>,
    long_term: Option<Doc>,
    tasks: Vec<Task>,
}

/// `Err`: the Buddy cannot take a turn (inactive, or its workspace is gone).
fn read_buddy_state(s: &Store, buddy_id: &str, workspace_id: &str) -> unleashd_buddies::Result<Result<BuddyState, String>> {
    let buddy = s.get_buddy(buddy_id)?;
    if buddy.status != BuddyStatus::Active {
        return Ok(Err(format!("Buddy is {}; only active Buddies can start conversations", buddy.status.as_str())));
    }
    let Some(workspace) = s.list_workspaces()?.into_iter().find(|w| w.id == workspace_id) else {
        return Ok(Err(format!("Buddy workspace {workspace_id} not found")));
    };
    let me = Actor::Buddy { id: buddy.id.clone() };
    let read = |kind| s.read_doc(&me, DocRef { buddy_id: buddy.id.clone(), scope: DocScope::Buddy, kind, name: String::new() });
    let (soul, working, long_term) = (read(DocKind::Soul)?, read(DocKind::Working)?, read(DocKind::LongTerm)?);
    let tasks = s.list_tasks(TaskQuery::Owner { buddy_id: buddy.id.clone() })?;
    Ok(Ok(BuddyState { buddy, workspace, soul, working, long_term, tasks }))
}

/// The briefing text a Buddy's turn is sent, for the context meter; `None` when the Buddy cannot
/// take a turn (inactive, or its workspace is gone), so the meter then counts no briefing.
pub async fn briefing_text(state: &AppState, buddy_id: &str, workspace_id: &str) -> Option<String> {
    let (buddy_id, workspace_id) = (buddy_id.to_string(), workspace_id.to_string());
    let read = state.buddies_read(move |s| read_buddy_state(s, &buddy_id, &workspace_id)).await.ok()?;
    let b = read.ok()?;
    let sources = BriefingSources {
        buddy: &b.buddy,
        workspace: &b.workspace,
        soul: b.soul.as_ref(),
        working: b.working.as_ref(),
        long_term: b.long_term.as_ref(),
        tasks: &b.tasks,
    };
    policy::assemble_briefing(&sources).ok().map(|briefing| briefing.text)
}

/// The seat model a gate asks: the run's explicit pick, else the Buddy's profile, else Claude
/// (the host default for a profile with no provider); the model through the catalog, onto its
/// family's newest unless the profile pins it exactly (`conversations::effective_config`).
fn seat_model(run: &Run, buddy: &Buddy) -> Result<(Provider, Option<String>), String> {
    let (provider, model, exact) = match &run.config {
        Some(config) => (config.provider.as_str(), config.model.as_deref(), false),
        None => (buddy.provider.as_deref().unwrap_or("claude"), buddy.model.as_deref(), buddy.model_exact),
    };
    let parsed = Provider::parse(provider).ok_or_else(|| format!("unknown provider {provider}"))?;
    let model = match model {
        Some(model) => {
            let named = catalog::normalize_model_id(provider, model);
            match catalog::superseded_by(provider, &named).filter(|_| !exact) {
                Some(latest) => Some(latest.id.clone()),
                None => Some(named),
            }
        }
        None => catalog::default_model(provider).map(str::to_owned),
    };
    Ok((parsed, model))
}

impl Runner {
    // Pattern: wake-on-write (docs/patterns.md#wake-on-write)
    async fn run_claim_loop(self: Arc<Self>) {
        let mut events = self.state.events.subscribe_buddies();
        tracing::info!("[buddies-runner] started");
        loop {
            if let Err(error) = self.drain().await {
                tracing::warn!(%error, "[buddies-runner] drain failed");
            }
            tokio::select! {
                _ = self.state.runner_wake.notified() => {}
                event = events.recv() => match event {
                    Err(RecvError::Closed) => return,
                    // A Stop is a Buddy change: deliver it now, not at the next renewal (up to 60 s).
                    Ok(BuddyEvent::Changed) | Err(RecvError::Lagged(_)) => self.stop_cancelled().await,
                    Ok(_) => {}
                },
                _ = tokio::time::sleep(Duration::from_millis(runner_backstop_ms())) => {}
            }
        }
    }

    /// Fire due schedules, then claim until the queue or the host's turn slots run out.
    async fn drain(self: &Arc<Self>) -> ApiResult<()> {
        let now = now_iso();
        // Due slots (missed ones collapse) become silent chat runs; a fire posts nothing.
        if !self.state.buddies_write(move |s| s.due_schedules(&now)).await?.is_empty() {
            self.state.events.emit_buddy(BuddyEvent::Changed);
        }
        loop {
            let Ok(permit) = Arc::clone(&self.slots).try_acquire_owned() else { return Ok(()) };
            // Pattern: lease-heartbeat (docs/patterns.md#lease-heartbeat)
            // The gate renews this process's runs before it expires lapsed leases (a 306 s sleep
            // outlasted the 300 s lease, 2026-10-06).
            let held = self.held();
            let claim = self.state.buddies_write(move |s| s.claim_run(policy::run_budgets(), &held)).await?;
            let Some(claim) = claim else { return Ok(()) };
            let hold = Hold { lease_token: claim.lease_token.clone(), conversation_id: None, stopping: false };
            lock(&self.holds).insert(claim.run.id.clone(), hold);
            let me = Arc::clone(self);
            tokio::spawn(async move {
                me.execute_claimed_run(claim).await;
                drop(permit);
                me.state.runner_wake.notify_one();
            });
        }
    }

    fn held(&self) -> Vec<RunHold> {
        lock(&self.holds).iter().map(|(run_id, hold)| RunHold { run_id: run_id.clone(), lease_token: hold.lease_token.clone() }).collect()
    }

    /// Stop every dispatched turn whose run the owner asked to cancel.
    async fn stop_cancelled(&self) {
        let ids: Vec<String> = lock(&self.holds)
            .iter()
            .filter(|(_, hold)| hold.conversation_id.is_some() && !hold.stopping)
            .map(|(id, _)| id.clone())
            .collect();
        if ids.is_empty() {
            return;
        }
        let cancelled = self
            .state
            .buddies_read(move |s| {
                Ok(ids
                    .into_iter()
                    .filter(|id| s.get_run(id).is_ok_and(|r| r.status == RunStatus::CancelRequested))
                    .collect::<Vec<String>>())
            })
            .await
            .unwrap_or_else(|error| {
                tracing::warn!(%error, "[buddies-runner] could not check for cancelled runs");
                Vec::new()
            });
        for run_id in cancelled {
            stop_turn(&self.state, &self.holds, &run_id).await;
        }
    }

    async fn execute_claimed_run(self: &Arc<Self>, claim: Claim) {
        let Claim { run, lease_token } = claim;
        self.responding_changed(&run).await;
        match self.run_turn(&run, &lease_token).await {
            Ok(Turned::Deferred) => {}
            Ok(Turned::Skipped(reason)) => self.settle(&run, &lease_token, Outcome::Cancelled { reason }).await,
            Ok(Turned::Ran { conversation_id, owner, outcome }) => {
                self.finish(&run, &lease_token, &conversation_id, owner, outcome).await;
            }
            Err(failure) => self.fail(&run, &lease_token, failure).await,
        }
        lock(&self.holds).remove(&run.id);
    }

    async fn run_turn(&self, run: &Run, lease_token: &str) -> Result<Turned, Failure> {
        let mut facts = {
            let run = run.clone();
            self.state.buddies_write(move |s| gather(s, &run)).await?
        };
        if let RunFacts::Delivery { gate, .. } = &mut facts
            && let Some(ReplyGateDecision::Ask { prompt }) = gate.as_ref()
        {
            *gate = Some(self.ask_gate(run, prompt.clone()).await);
        }
        let (content, owner, place, max_runtime_ms) = match policy::decide(run, facts, chrono::Utc::now()) {
            TurnPolicyDecision::Skip { reason } => return Ok(Turned::Skipped(reason)),
            TurnPolicyDecision::Turn { prompt, owner, place, max_runtime_ms } => (prompt, owner, place, max_runtime_ms),
        };
        // The run's pick decides the harness (run.config); the place is made or reconfigured to it.
        let conversation_id = crate::buddies_channels::run_conversation(&self.state, run, place).await?;
        // Decision J: a provider-only pick gets its default model recorded before anything spawns,
        // so the run says which model answered. The seat keeps the pick as made ("default").
        let recorded = match &run.config {
            Some(config) if config.model.is_none() => match catalog::default_model(&config.provider) {
                Some(model) => {
                    let (id, token, model) = (run.id.clone(), lease_token.to_string(), model.to_string());
                    Some(self.state.buddies_write(move |s| s.record_run_model(&id, &token, &model)).await?)
                }
                None => None,
            },
            _ => None,
        };
        let run = recorded.as_ref().unwrap_or(run);
        // Pattern: thread-seat-busy (docs/patterns.md#thread-seat-busy): wait for a busy seat, never
        // fail. Binding an owner chat to its own conversation changes nothing.
        let (id, token, conversation) = (run.id.clone(), lease_token.to_string(), conversation_id.clone());
        match self.state.buddies_write(move |s| s.bind_run(&id, &token, &conversation)).await {
            Ok(_) => {}
            Err(ApiError::Core(CoreError::ConversationBusy(_))) => {
                let (id, token, conversation) = (run.id.clone(), lease_token.to_string(), conversation_id.clone());
                self.state.buddies_write(move |s| s.defer_run(&id, &token, &conversation)).await?;
                return Ok(Turned::Deferred);
            }
            Err(error) => return Err(error.into()),
        }
        let briefing = self.briefing(run).await.map_err(|error| Failure { code: "briefing_failed".into(), error })?;
        let seen = lock(&self.sessions).get(&conversation_id).cloned();
        let (prompt, briefed) = policy::briefed_prompt(&policy::context_json(run), seen.as_ref(), &briefing, &content);
        // An owner-typed chat subscribes its branch; every other turn subscribes itself (grants.ts).
        let owner_chat = matches!((&run.input, &run.conversation_id), (RunInput::Chat { .. }, Some(_)));
        let grant = GrantGuard {
            state: &self.state,
            grant: self.state.grants.issue(TurnGrantRole::Buddy {
                buddy_id: run.buddy_id.clone(),
                workspace_id: run.workspace_id.clone(),
                conversation_id: conversation_id.clone(),
                run_id: Some(run.id.clone()),
                subscribes_self: !owner_chat,
            }),
        };
        // Pattern: durable-intake (docs/patterns.md#durable-intake): the last write before the spawn;
        // a delivery fences its posts here. A holder that dies after it is never replayed.
        let (id, token) = (run.id.clone(), lease_token.to_string());
        self.state.buddies_write(move |s| s.mark_executing(&id, &token)).await?;
        if let Some(hold) = lock(&self.holds).get_mut(&run.id) {
            hold.conversation_id = Some(conversation_id.clone());
        }
        let heartbeat = self.spawn_heartbeat(&run.id, lease_token);
        let result =
            self.state.conversations.dispatch_buddy_turn(&conversation_id, &prompt, max_runtime_ms, Some(grant.grant.token.clone())).await;
        heartbeat.abort();
        drop(grant);
        // A prompt that never reached a provider briefed nothing: the next turn briefs again.
        match result.is_ok() {
            true => lock(&self.sessions).insert(conversation_id.clone(), briefed),
            false => lock(&self.sessions).remove(&conversation_id),
        };
        Ok(Turned::Ran { conversation_id, owner, outcome: turn_outcome(result) })
    }

    // Pattern: lease-heartbeat (docs/patterns.md#lease-heartbeat)
    // THE RENEWAL SITE: every lease_renew_ms() while the turn runs, never on provider progress (a
    // silent hour-long think would need an hour-long lease). `lease_lost`: the claim gate already
    // ended the run; the turn continues unowned, never killed. A failed renewal retries next tick.
    fn spawn_heartbeat(&self, run_id: &str, lease_token: &str) -> JoinHandle<()> {
        let (state, holds, run_id, lease_token) =
            (self.state.clone(), Arc::clone(&self.holds), run_id.to_string(), lease_token.to_string());
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(lease_renew_ms()));
            tick.set_missed_tick_behavior(MissedTickBehavior::Delay);
            tick.tick().await; // immediate: the claim just wrote the lease
            loop {
                tick.tick().await;
                let (id, token) = (run_id.clone(), lease_token.clone());
                match state.buddies_write(move |s| s.renew_run(&id, &token, run_lease_ms() as i64)).await {
                    // The owner's Stop, if the change event missed it: kill the turn; its settle
                    // records the run cancelled.
                    Ok(run) if run.status == RunStatus::CancelRequested => stop_turn(&state, &holds, &run_id).await,
                    Ok(_) => {}
                    Err(ApiError::Core(CoreError::LeaseLost(_))) => {
                        tracing::error!(run = %run_id, "[buddies-runner] lost its lease: the claim gate ended it; the turn continues unowned");
                        return;
                    }
                    Err(error) => tracing::warn!(run = %run_id, %error, "[buddies-runner] lease renewal failed"),
                }
            }
        })
    }

    async fn buddy_state(&self, run: &Run) -> Result<BuddyState, String> {
        let (buddy_id, workspace_id) = (run.buddy_id.clone(), run.workspace_id.clone());
        self.state.buddies_read(move |s| read_buddy_state(s, &buddy_id, &workspace_id)).await.map_err(|e| e.to_string())?
    }

    /// The briefing every turn kind reads (briefing.ts `composeBriefing`).
    async fn briefing(&self, run: &Run) -> Result<Briefing, String> {
        let b = self.buddy_state(run).await?;
        policy::assemble_briefing(&BriefingSources {
            buddy: &b.buddy,
            workspace: &b.workspace,
            soul: b.soul.as_ref(),
            working: b.working.as_ref(),
            long_term: b.long_term.as_ref(),
            tasks: &b.tasks,
        })
    }

    /// The follow-up gate's model question, on the Buddy's seat model (channel-reply-gate.ts).
    async fn ask_gate(&self, run: &Run, prompt: String) -> ReplyGateDecision {
        let buddy_id = run.buddy_id.clone();
        let seat = match self.state.buddies_read(move |s| s.get_buddy(&buddy_id)).await {
            Ok(buddy) => seat_model(run, &buddy),
            Err(error) => Err(error.to_string()),
        };
        let answer = match seat {
            Ok((provider, model)) => {
                let timeout = Duration::from_millis(GATE_TIMEOUT_MS);
                run_ephemeral_cli_prompt(provider, model, prompt, timeout, Ephemeral::Gate).await.map_err(|e| e.to_string())
            }
            Err(error) => Err(error),
        };
        policy::gate_verdict(answer.as_deref().map_err(Clone::clone))
    }

    async fn finish(self: &Arc<Self>, run: &Run, lease_token: &str, conversation_id: &str, owner: bool, outcome: Outcome) {
        match outcome {
            Outcome::Complete { text } => {
                let (r, c, t) = (run.clone(), conversation_id.to_string(), text.clone());
                match self.state.buddies_write(move |s| ending(s, &r, &c, &t)).await {
                    Ok(Ending { unreplied: true, .. }) => {
                        let error = "the turn ended without a channel post".to_string();
                        self.fail(run, lease_token, Failure { code: "execution_failed".into(), error }).await;
                    }
                    Ok(Ending { posted, announce, unreplied: false }) => {
                        self.announce(announce);
                        self.settle(run, lease_token, Outcome::Complete { text }).await;
                        self.review_memory(run, conversation_id, owner, posted);
                    }
                    Err(error) => self.fail(run, lease_token, error.into()).await,
                }
            }
            Outcome::Failed { code, error } => self.fail(run, lease_token, Failure { code, error }).await,
            cancelled @ Outcome::Cancelled { .. } => self.settle(run, lease_token, cancelled).await,
        }
    }

    /// A failed delivery leaves a visible notice (D10): its posts were marked read at turn start.
    /// An owner's Stop that the turn's death raced says nothing; settle records it cancelled.
    async fn fail(&self, run: &Run, lease_token: &str, Failure { code, error }: Failure) {
        let (r, reason) = (run.clone(), error.clone());
        match self.state.buddies_write(move |s| failure_notice(s, &r, &reason)).await {
            Ok(notice) => self.announce(notice),
            Err(e) => tracing::warn!(run = %run.id, error = %e, "[buddies-runner] no failure notice"),
        }
        self.settle(run, lease_token, Outcome::Failed { code, error }).await;
    }

    async fn settle(&self, run: &Run, lease_token: &str, outcome: Outcome) {
        let (id, token) = (run.id.clone(), lease_token.to_string());
        let settled = self
            .state
            .buddies_write(move |s| {
                // A run the owner asked to stop can only end cancelled (crate rule).
                let outcome = match s.get_run(&id)?.status {
                    RunStatus::CancelRequested => Outcome::Cancelled { reason: "cancelled by request".into() },
                    RunStatus::Queued | RunStatus::Running | RunStatus::Complete | RunStatus::Failed | RunStatus::Cancelled => outcome,
                };
                s.settle_run(&id, &token, outcome)
            })
            .await;
        match settled {
            Ok(_) => {}
            // The gate ended it meanwhile, or it already settled: the queue moved on.
            Err(ApiError::Core(CoreError::LeaseLost(_))) => tracing::warn!(run = %run.id, "[buddies-runner] could not settle: lease lost"),
            Err(error) => tracing::warn!(run = %run.id, %error, "[buddies-runner] could not settle"),
        }
        self.state.notify_buddies_changed();
        self.responding_changed(run).await;
    }

    /// "X is replying…" (crate `responding`): tell a delivery's channel and any worker return thread.
    async fn responding_changed(&self, run: &Run) {
        let (post_id, in_channel) = match &run.input {
            RunInput::Deliver { post_id } => (post_id.clone(), true),
            RunInput::Post { post_id } => (post_id.clone(), false),
            RunInput::Chat { .. } | RunInput::Message { .. } => return,
        };
        let Ok(trigger) = self.state.buddies_read(move |s| s.get_post(&Actor::Owner, &post_id)).await else { return };
        let emit = |channel_id: String, threads| self.state.events.emit_buddy(BuddyEvent::ChannelChanged { channel_id, threads });
        if in_channel {
            emit(trigger.channel_id.clone(), ChannelThreads::one(trigger.root()));
        }
        if let Some(channel_id) = trigger.return_channel_id.clone() {
            emit(channel_id, trigger.return_thread_id.clone().map_or_else(ChannelThreads::none, ChannelThreads::one));
        }
    }

    fn announce(&self, post: Option<(Post, Channel)>) {
        if let Some((post, channel)) = post {
            self.state.events.emit_buddy(BuddyEvent::Posted { post, channel });
        }
    }

    /// A settled turn that owes a memory review gets one in the background (bounded by
    /// `review_slots`), and its receipt is an `event` row (op `memory_review`).
    fn review_memory(self: &Arc<Self>, run: &Run, conversation_id: &str, owner: bool, posted: bool) {
        let origin = policy::turn_origin(run, owner);
        let Some(review_id) = lock(&self.reviews).review(conversation_id, &run.id, origin, posted) else { return };
        let (me, run, conversation_id) = (Arc::clone(self), run.clone(), conversation_id.to_string());
        tokio::spawn(async move {
            let Ok(_slot) = me.review_slots.acquire().await else { return };
            let mut receipt = me.memory_review(&review_id, &run, &conversation_id).await;
            for (key, value) in [
                ("id", json!(review_id)),
                ("buddyId", json!(run.buddy_id)),
                ("workspaceId", json!(run.workspace_id)),
                ("conversationId", json!(conversation_id)),
                ("attemptId", json!(run.id)),
                ("finishedAt", json!(now_iso())),
            ] {
                receipt[key] = value;
            }
            let input = EventInput {
                workspace_id: run.workspace_id.clone(),
                op: "memory_review".into(),
                payload: receipt.to_string(),
                key: Some(format!("memory-review:{review_id}")),
                buddy_id: Some(run.buddy_id.clone()),
                task_id: None,
            };
            let actor = Actor::Buddy { id: run.buddy_id.clone() };
            if let Err(error) = me.state.buddies_write(move |s| s.append_event(&actor, input)).await {
                tracing::warn!(run = %run.id, %error, "[memory-review] receipt failed");
            }
        });
    }

    /// One review (memory-review.ts `review`): the reviewer ladder over the Buddy's state and the
    /// turn's transcript. Returns the receipt's status, model and writes. Writes are counted by doc
    /// revision: the MCP endpoint does not report a reviewer's calls back.
    async fn memory_review(&self, review_id: &str, run: &Run, conversation_id: &str) -> Value {
        let skipped =
            |error: String| json!({ "status": "skipped", "model": "none", "writes": { "working": 0, "longTerm": 0 }, "error": error });
        let before = match self.buddy_state(run).await {
            Ok(state) => state,
            Err(error) => return skipped(error),
        };
        let messages = match self.state.conversations.tail_messages(conversation_id, REVIEW_MESSAGES).await {
            Ok(messages) => messages,
            Err(error) => return skipped(format!("the turn's transcript is unreadable: {error}")),
        };
        let Some(addr) = *self.state.mcp_addr.read().await else {
            return skipped("the Buddy MCP endpoint is not listening".into());
        };
        let prompt = policy::memory_review_prompt(&ReviewSources {
            buddy: &before.buddy,
            soul: before.soul.as_ref(),
            working: before.working.as_ref(),
            long_term: before.long_term.as_ref(),
            tasks: &before.tasks,
            conversation_id,
            messages: &messages,
        });
        let (url, cwd) = (format!("http://127.0.0.1:{}/mcp", addr.port()), PathBuf::from(&before.workspace.root_path));
        let mut failures: Vec<String> = Vec::new();
        let mut answered = None;
        for (provider, model) in policy::MEMORY_REVIEW_MODELS {
            // One grant per rung: a killed process can never reach the next rung's tools.
            let grant = GrantGuard {
                state: &self.state,
                grant: self.state.grants.issue(TurnGrantRole::Buddy {
                    buddy_id: run.buddy_id.clone(),
                    workspace_id: run.workspace_id.clone(),
                    conversation_id: format!("memory-review:{review_id}"),
                    run_id: None,
                    subscribes_self: true,
                }),
            };
            let scope = Ephemeral::Reviewer { cwd: cwd.clone(), mcp: McpAccess { url: url.clone(), bearer: grant.grant.token.clone() } };
            let timeout = Duration::from_millis(MEMORY_REVIEW_TIMEOUT_MS);
            match run_ephemeral_cli_prompt(provider, Some(model.to_string()), prompt.clone(), timeout, scope).await {
                Ok(_) => {
                    answered = Some(model);
                    break;
                }
                Err(error) => {
                    tracing::warn!(%model, %error, "[memory-review] reviewer failed; trying the next rung");
                    failures.push(format!("{model}: {error}"));
                }
            }
        }
        let after = self.buddy_state(run).await.ok();
        let revision = |doc: Option<&Doc>| doc.map_or(0, |d| d.revision);
        let written =
            |pick: fn(&BuddyState) -> Option<&Doc>| after.as_ref().map_or(0, |a| (revision(pick(a)) - revision(pick(&before))).max(0));
        let writes = json!({ "working": written(|b| b.working.as_ref()), "longTerm": written(|b| b.long_term.as_ref()) });
        let first = policy::MEMORY_REVIEW_MODELS[0].1;
        match answered {
            Some(model) => {
                let mut receipt = json!({ "status": "complete", "model": model, "writes": writes });
                if model != first {
                    receipt["fallbackFrom"] = json!(first);
                }
                receipt
            }
            None => json!({
                "status": "failed",
                "model": policy::MEMORY_REVIEW_MODELS.last().map_or(first, |m| m.1),
                "writes": writes,
                "error": failures.join("; "),
            }),
        }
    }
}

/// Classify the dispatcher's answer once (turns.rs `TurnOutcome`); an unreadable one is a failure.
fn turn_outcome(result: ApiResult<Value>) -> Outcome {
    let value = match result {
        Ok(value) => value,
        Err(error) => return Outcome::Failed { code: "execution_failed".into(), error: error.to_string() },
    };
    match serde_json::from_value::<TurnOutcome>(value.clone()) {
        Err(error) => Outcome::Failed { code: "execution_failed".into(), error: format!("unreadable turn outcome {value}: {error}") },
        Ok(TurnOutcome { reason, text, error, .. }) => match reason.as_str() {
            "success" | "complete" => Outcome::Complete { text },
            "cancelled" | "user_stop" => Outcome::Cancelled { reason: reason.clone() },
            // Inactivity and the deadline stay typed run causes, not a generic provider failure.
            "provider_idle_timeout" | "max_runtime_timeout" => Outcome::Failed { code: reason.clone(), error: text },
            // Fix-guard: a spawn failure carries its cause in `error` and an empty `text`; the run
            // once said only "spawn_failed: " and the owner could not tell why nothing ran.
            other => Outcome::Failed {
                code: "execution_failed".into(),
                error: format!("{other}: {}", error.filter(|e| !e.is_empty()).unwrap_or(text)),
            },
        },
    }
}

// ---- store reads and writes, each one blocking hop -------------------------------------------

// Pattern: sum-types (docs/patterns.md#sum-types): classify the claimed run once, per input kind.
fn gather(s: &mut Store, run: &Run) -> unleashd_buddies::Result<RunFacts> {
    let owner = Actor::Owner;
    Ok(match &run.input {
        RunInput::Chat { .. } => {
            let body = run.body.clone().ok_or_else(|| CoreError::Invalid(format!("chat run {} has no body", run.id)))?;
            match &run.conversation_id {
                Some(conversation_id) => RunFacts::OwnerChat {
                    conversation_id: conversation_id.clone(),
                    content: policy::chat_content(&body).map_err(CoreError::Invalid)?,
                },
                None => RunFacts::Schedule { body },
            }
        }
        RunInput::Post { post_id } => RunFacts::Request { post: s.get_post(&owner, post_id)?, previous: previous_attempt(s, run)? },
        RunInput::Deliver { post_id } => {
            let delivery = s.deliver_posts(&run.id)?;
            let trigger = s.get_post(&owner, post_id)?;
            let followed = run.conversation_id.is_some() || matches!(&delivery, Delivery::Posts { subscribed: Some(_), .. });
            let gate = match followed {
                true => None,
                false => Some(reply_gate(s, run, &trigger)?),
            };
            RunFacts::Delivery { delivery, trigger, gate }
        }
        RunInput::Message { post_id, to } => RunFacts::Message { post: s.get_post(&owner, post_id)?, to: *to },
    })
}

/// The attempt before a retry, in the same conversation (crate runs.rs `next_attempt`).
fn previous_attempt(s: &Store, run: &Run) -> unleashd_buddies::Result<Option<Run>> {
    let Some(conversation_id) = run.conversation_id.clone().filter(|_| run.attempt >= 2) else { return Ok(None) };
    Ok(s.list_runs(RunQuery::Conversation { conversation_id }, 20)?
        .into_iter()
        .find(|r| r.input_key == run.input_key && r.attempt == run.attempt - 1))
}

fn reply_gate(s: &mut Store, run: &Run, trigger: &Post) -> unleashd_buddies::Result<ReplyGateDecision> {
    let owner = Actor::Owner;
    let channel = s.open_channel(&owner, ChannelRef::Id { id: trigger.channel_id.clone() })?;
    let root = s.get_post(&owner, trigger.root())?;
    let thread = s.list_posts(&owner, PostQuery::Thread { root_id: trigger.root().to_string() }, None, GATE_THREAD_TAIL)?.posts;
    let roster = s.list_buddies(&channel.workspace_id)?;
    let owns_task = match &channel.kind {
        ChannelKind::Task { task_id } => s.get_task(task_id)?.owner_id == run.buddy_id,
        ChannelKind::Public { .. } | ChannelKind::Direct { .. } => false,
    };
    Ok(policy::should_reply_in_channel(&GateInput {
        run,
        trigger,
        channel: &channel,
        root: &root,
        thread: &thread,
        roster: &roster,
        owns_task,
    }))
}

/// The trigger's thread replies after it, newest first, and whether `conversation_id` wrote one.
fn posted_after(s: &Store, trigger: &Post, conversation_id: &str) -> unleashd_buddies::Result<bool> {
    let thread = s.list_posts(&Actor::Owner, PostQuery::Thread { root_id: trigger.root().to_string() }, None, REPLY_SCAN)?.posts;
    Ok(policy::replied(&thread, trigger, Some(conversation_id)))
}

// A request always gets an answer: the final text when the turn did not answer, written from the
// run's conversation so a self-spawned worker's answer cannot read its spawner's thread.
// A delivery for the owner's @mention or DM post must have posted (design D10).
fn ending(s: &mut Store, run: &Run, conversation_id: &str, text: &str) -> unleashd_buddies::Result<Ending> {
    let owner = Actor::Owner;
    let quiet = |posted| Ending { posted, unreplied: false, announce: None };
    match &run.input {
        RunInput::Chat { .. } => Ok(quiet(false)),
        RunInput::Post { post_id } => {
            if s.get_post(&owner, post_id)?.request != RequestState::Awaiting {
                return Ok(quiet(true));
            }
            let body = match text.trim() {
                "" => "(no answer text)",
                trimmed => trimmed,
            };
            let answer = s.answer(
                &Actor::Buddy { id: run.buddy_id.clone() },
                AnswerInput {
                    request_id: post_id.clone(),
                    body: body.to_string(),
                    evidence: vec![],
                    from_conversation_id: Some(conversation_id.to_string()),
                    key: format!("run:{}:answer", run.id),
                },
            )?;
            let channel = s.open_channel(&owner, ChannelRef::Id { id: answer.channel_id.clone() })?;
            Ok(Ending { posted: false, unreplied: false, announce: Some((answer, channel)) })
        }
        RunInput::Deliver { post_id } => {
            let trigger = s.get_post(&owner, post_id)?;
            let channel = s.open_channel(&owner, ChannelRef::Id { id: trigger.channel_id.clone() })?;
            let posted = posted_after(s, &trigger, conversation_id)?;
            let unreplied = !posted && policy::requires_channel_reply(&trigger, &channel, &run.buddy_id);
            Ok(Ending { posted, unreplied, announce: None })
        }
        RunInput::Message { post_id, .. } => {
            let trigger = s.get_post(&owner, post_id)?;
            Ok(quiet(posted_after(s, &trigger, conversation_id)?))
        }
    }
}

// The owner's "retry on another harness" reads this notice (`retry_delivery`); its key posts once.
fn failure_notice(s: &mut Store, run: &Run, reason: &str) -> unleashd_buddies::Result<Option<(Post, Channel)>> {
    // Re-read: the run's conversation is the one it was bound to after the claim.
    let current = s.get_run(&run.id)?;
    if current.status == RunStatus::CancelRequested {
        return Ok(None);
    }
    let post_id = match &run.input {
        RunInput::Deliver { post_id } => post_id,
        RunInput::Chat { .. } | RunInput::Post { .. } | RunInput::Message { .. } => return Ok(None),
    };
    let trigger = s.get_post(&Actor::Owner, post_id)?;
    let notice = s.post(
        &Actor::Buddy { id: run.buddy_id.clone() },
        ChannelRef::Id { id: trigger.channel_id.clone() },
        PostInput {
            kind: PostKind::Inform,
            body: format!("Couldn’t reply: {reason}"),
            purpose: Some("reply_failed".into()),
            evidence: vec![],
            reply_to_id: Some(trigger.id.clone()),
            task_id: None,
            from_conversation_id: current.conversation_id,
            mentions: vec![],
            run_config: None,
            broadcast: false,
            key: format!("thread-reply:{}:{}:{}", trigger.id, run.buddy_id, run.attempt),
        },
    )?;
    let channel = s.open_channel(&Actor::Owner, ChannelRef::Id { id: notice.channel_id.clone() })?;
    Ok(Some((notice, channel)))
}
