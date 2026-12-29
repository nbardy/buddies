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
    self as policy, BriefedSession, Briefing, BriefingSources, GATE_MODELS, GATE_TIMEOUT_MS, GateInput, MemoryReviewTrigger,
    ReplyGateDecision, RunFacts, TurnPolicyDecision, lease_renew_ms,
};
use crate::catalog;
use crate::config::{run_lease_ms, runner_backstop_ms};
use crate::conversations::{AdoptedRun, SeatBusy};
use crate::error::{ApiError, ApiResult};
use crate::events::{BuddyEvent, ChannelThreads};
use crate::state::AppState;
use crate::error_journal::Severity;
use crate::turns::{Access, Adopted, Ephemeral, RunSeat, TurnOutcome, run_ephemeral_cli_prompt};
use serde_json::Value;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use tokio::sync::Semaphore;
use tokio::sync::broadcast::error::RecvError;
use tokio::task::JoinHandle;
use tokio::time::MissedTickBehavior;
use unleashd_buddies::store::now_iso;
use unleashd_buddies::types::{
    Actor, AnswerInput, Buddy, BuddyStatus, Channel, ChannelKind, ChannelRef, Claim, Delivery, Doc, DocKind, DocRef, DocScope, Outcome, Post, PostInput, PostKind,
    PostQuery, RequestEndpoint, RequestState, Run, RunHold, RunInput, RunQuery, RunStatus, Task, TaskQuery, Workspace,
};
use unleashd_buddies::{CoreError, Store};

/// Turns this process runs at once. The crate caps each Buddy (`max_active_runs`); this bounds the host.
const MAX_CONCURRENT_TURNS: usize = 16;
/// How often a deferred run looks for its seat to free (the wake is the busy run's own settle when
/// there is one; this covers a turn that is no run's).
const SEAT_POLL: Duration = Duration::from_secs(1);

pub fn spawn_runner(state: AppState) {
    if !state.config.execution_enabled {
        tracing::info!(reason = state.config.execution_disabled_reason.as_deref().unwrap_or("disabled"), "[buddies-runner] not started");
        return;
    }
    let runner = Arc::new(Runner {
        state,
        holds: Arc::default(),
        slots: Arc::new(Semaphore::new(MAX_CONCURRENT_TURNS)),
        sessions: Mutex::default(),
        reviews: Mutex::default(),
        waiting: Arc::default(),
    });
    crate::buddies_memory::spawn_liveness_monitor(runner.state.clone());
    // Pattern: execution-adoption (docs/patterns.md#execution-adoption)
    // Runs whose turns outlived the last backend are held BEFORE the first claim: the gate renews
    // every held run before it expires lapsed leases, so a boot that took longer than the lease
    // still finds them alive (the lease is renewed, never swept, `Store::claim_run_at`).
    for adopted in runner.state.conversations.take_adopted_runs() {
        let hold =
            Hold { lease_token: adopted.seat.lease_token.clone(), conversation_id: Some(adopted.conversation_id.clone()), stopping: false };
        lock(&runner.holds).insert(adopted.seat.run_id.clone(), hold);
        tokio::spawn(Arc::clone(&runner).drive_adopted(adopted));
    }
    crate::buddies_memory::resume(runner.state.clone());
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
    /// conversation id → what its provider session was last briefed with (in memory: a restart
    /// re-briefs once, never more).
    sessions: Mutex<HashMap<String, BriefedSession>>,
    reviews: Mutex<MemoryReviewTrigger>,
    /// Seats a deferred run waits on (`await_seat`).
    waiting: Arc<Mutex<std::collections::HashSet<String>>>,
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
        requires_reply: bool,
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
pub(crate) struct BuddyState {
    pub buddy: Buddy,
    pub workspace: Workspace,
    pub soul: Option<Doc>,
    pub working: Option<Doc>,
    pub long_term: Option<Doc>,
    pub tasks: Vec<Task>,
}

/// `Err`: the Buddy cannot take a turn (inactive, or its workspace is gone).
pub(crate) fn read_buddy_state(s: &Store, buddy_id: &str, workspace_id: &str) -> unleashd_buddies::Result<Result<BuddyState, String>> {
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
            // Seats a deferred run waits on are not claimed again until they free (`await_seat`
            // wakes us): a seat busy with a turn no run holds is invisible to the gate, and each
            // re-claim at the 5 s backstop showed "X is replying" (2026-12-16).
            let busy: Vec<String> = lock(&self.waiting).iter().cloned().collect();
            let claim = self.state.buddies_write(move |s| s.claim_run_skipping(&now_iso(), policy::run_budgets(), &held, &busy)).await?;
            let Some(claim) = claim else { return Ok(()) };
            let hold = Hold { lease_token: claim.lease_token.clone(), conversation_id: None, stopping: false };
            lock(&self.holds).insert(claim.run.id.clone(), hold);
            let me = Arc::clone(self);
            tokio::spawn(async move {
                let deferred = me.execute_claimed_run(claim).await;
                drop(permit);
                // A deferred run waits for its seat to free and is woken by that (`await_seat`, or
                // the busy run's own settle): waking now would claim it again at once, in a loop.
                if !deferred {
                    me.state.runner_wake.notify_one();
                }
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

    /// `true`: the run went back to its queue behind a busy seat.
    async fn execute_claimed_run(self: &Arc<Self>, claim: Claim) -> bool {
        let Claim { run, lease_token } = claim;
        self.responding_changed(&run).await;
        let mut deferred = false;
        match self.run_turn(&run, &lease_token).await {
            // The claim above showed "replying"; the run is queued again, so say so once.
            Ok(Turned::Deferred) => {
                deferred = true;
                self.responding_changed(&run).await;
            }
            Ok(Turned::Skipped(reason)) => self.settle(&run, &lease_token, Outcome::Cancelled { reason }).await,
            Ok(Turned::Ran { conversation_id, owner, requires_reply, outcome }) => {
                self.finish(&run, &lease_token, &conversation_id, owner, Some(requires_reply), outcome).await;
            }
            Err(failure) => self.fail(&run, &lease_token, failure).await,
        }
        lock(&self.holds).remove(&run.id);
        deferred
    }

    /// An adopted turn's run: this backend holds its lease from boot (registered in `spawn_runner`),
    /// renews it at once and on the heartbeat, and settles it from the turn's real outcome, with
    /// the same ending a run this backend started would get (the answer a request is owed, the
    /// notice a delivery is owed, the memory review).
    async fn drive_adopted(self: Arc<Self>, adopted: AdoptedRun) {
        let AdoptedRun { conversation_id, seat: RunSeat { run_id, lease_token, owner }, outcome } = adopted;
        let heartbeat = self.spawn_heartbeat(&run_id, &lease_token, true);
        let outcome = outcome.await;
        heartbeat.abort();
        let outcome = match outcome {
            Ok(Adopted::Ended(outcome)) => turn_outcome(serde_json::to_value(&outcome).map_err(ApiError::from)),
            Ok(Adopted::Lost) => return self.give_up(&run_id, &lease_token).await,
            Err(_) => {
                Outcome::Failed { code: "execution_failed".into(), error: "the adopted turn's watcher ended without an outcome".into() }
            }
        };
        let id = run_id.clone();
        match self.state.buddies_read(move |s| s.get_run(&id)).await {
            // The run can have ended without this turn (another backend on the same store settled it,
            // or its gate expired it before this one booted). A late answer is still delivered (its
            // key posts once); a late failure would be a false "Couldn't reply" beside the real end.
            Ok(run) => match (&run.status, &outcome) {
                (RunStatus::Running | RunStatus::CancelRequested, _) | (RunStatus::Failed, Outcome::Complete { .. }) => {
                    self.finish(&run, &lease_token, &conversation_id, owner, None, outcome).await;
                }
                (status, _) => tracing::info!(run = %run_id, ?status, "[buddies-runner] an adopted turn's run had already ended"),
            },
            Err(error) => tracing::warn!(run = %run_id, %error, "[buddies-runner] an adopted turn's run could not be read; not settled"),
        }
        lock(&self.holds).remove(&run_id);
        self.state.runner_wake.notify_one();
    }

    /// The adopted turn died with its backend: let its lease lapse now, so the claim gate ends the
    /// run as a dead holder's (`lease_expired`), which resumes a request once in its conversation
    /// (crate `resume`, decision G). Settling it here as `process_exit` would close the request.
    async fn give_up(&self, run_id: &str, lease_token: &str) {
        lock(&self.holds).remove(run_id);
        let (id, token) = (run_id.to_string(), lease_token.to_string());
        // 1 ms in the past: the gate expires a lease strictly before now.
        if let Err(error) = self.state.buddies_write(move |s| s.renew_run(&id, &token, -1)).await {
            tracing::warn!(run = %run_id, %error, "[buddies-runner] a lost turn's lease was not released; it lapses by itself");
        }
        self.state.runner_wake.notify_one();
    }

    /// The relevance gate: `GATE_MODELS` in order, the next rung on an error, a timeout or an answer
    /// that is neither `<yes>` nor `<no>`. `Err` carries every rung's failure.
    async fn ask_gate(&self, prompt: &str) -> Result<bool, String> {
        let mut failures = Vec::new();
        for rung in GATE_MODELS {
            let answer = run_ephemeral_cli_prompt(
                rung.provider,
                Some(rung.model.to_string()),
                rung.effort.map(str::to_string),
                prompt.to_string(),
                Duration::from_millis(GATE_TIMEOUT_MS),
                Ephemeral::Gate,
            )
            .await
            .map_err(|e| e.to_string());
            match policy::gate_verdict(answer.as_deref().map_err(Clone::clone)) {
                Ok(verdict) => return Ok(verdict),
                Err(error) => {
                    tracing::warn!(model = rung.model, %error, "[buddies-runner] gate rung failed");
                    failures.push(format!("{}: {error}", rung.model));
                }
            }
        }
        Err(failures.join("; "))
    }

    fn journal_gate_failure(&self, run: &Run, error: &str) {
        let message = format!("[buddies-gate] every gate rung failed for run {} (Buddy {}): {error}", run.id, run.buddy_id);
        let captured = self.state.error_journal.lock().unwrap_or_else(|e| e.into_inner()).capture(Severity::Error, Some("buddies"), &message, None, None);
        if let Err(error) = captured {
            tracing::warn!(%error, "[buddies-runner] could not journal a gate failure");
        }
    }

    /// Wake the claim loop when `conversation_id` is free again (once per seat at a time).
    fn await_seat(&self, conversation_id: &str) {
        if !lock(&self.waiting).insert(conversation_id.to_string()) {
            return;
        }
        let (state, waiting, conversation_id) = (self.state.clone(), Arc::clone(&self.waiting), conversation_id.to_string());
        tokio::spawn(async move {
            while state.conversations.is_busy(&conversation_id).await {
                tokio::time::sleep(SEAT_POLL).await;
            }
            lock(&waiting).remove(&conversation_id);
            state.runner_wake.notify_one();
        });
    }

    async fn run_turn(&self, run: &Run, lease_token: &str) -> Result<Turned, Failure> {
        let (facts, gate) = {
            let run = run.clone();
            self.state.buddies_write(move |s| gather(s, &run)).await?
        };
        // Pattern: route-at-send (docs/patterns.md#route-at-send): a thread follow-up runs only when
        // the gate says it is relevant; nothing is spawned or placed before that.
        match gate {
            Some(ReplyGateDecision::Skip { reason }) => return Ok(Turned::Skipped(reason)),
            Some(ReplyGateDecision::Ask { prompt }) => match self.ask_gate(&prompt).await {
                Ok(true) => {}
                Ok(false) => return Ok(Turned::Skipped("the relevance gate said no".into())),
                Err(error) => {
                    let from_owner = matches!(&facts, RunFacts::Delivery { trigger, .. } if trigger.author == Actor::Owner);
                    self.journal_gate_failure(run, &error);
                    // An owner's message is never dropped silently: the run fails and `fail` posts
                    // the visible `reply_failed` notice. A Buddy's post only skips, so two Buddies
                    // can never notify each other about a broken gate.
                    return match from_owner {
                        true => Err(Failure { code: "gate_failed".into(), error: format!("the relevance gate could not be asked: {error}") }),
                        false => Ok(Turned::Skipped(format!("the relevance gate could not be asked: {error}"))),
                    };
                }
            },
            Some(ReplyGateDecision::Respond { .. }) | None => {}
        }
        let (content, owner, requires_reply, place, max_runtime_ms) = match policy::decide(run, facts, chrono::Utc::now()) {
            TurnPolicyDecision::Skip { reason } => return Ok(Turned::Skipped(reason)),
            TurnPolicyDecision::Turn { prompt, owner, requires_reply, place, max_runtime_ms } => {
                (prompt, owner, requires_reply, place, max_runtime_ms)
            }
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
        let context = policy::context_json(run);
        let (prompt, briefed) = policy::briefed_prompt(&context, seen.as_ref(), &briefing, &content);
        // If the CLI no longer has the session this prompt assumes (`Termination::SessionGone`), the
        // turn starts over on a new one, and a new session needs the whole briefing.
        let fresh_prompt = seen.is_some().then(|| policy::briefed_prompt(&context, None, &briefing, &content).0);
        // Reserve the seat BEFORE anything is marked executed. Busy here means a turn the gate
        // cannot see (one an older build left running, or a run still being placed): the run goes
        // back to its queue and is woken when the seat frees, never failed and never retried hot
        // (2026-12-15: "Couldn't reply: ... is running a turn" x4). Pattern: thread-seat-busy.
        let stop = match self.state.conversations.reserve_buddy_seat(&conversation_id).await {
            Ok(stop) => stop,
            Err(SeatBusy) => {
                let (id, token, conversation) = (run.id.clone(), lease_token.to_string(), conversation_id.clone());
                self.state.buddies_write(move |s| s.defer_run(&id, &token, &conversation)).await?;
                tracing::debug!(run = %run.id, conversation = %conversation_id, "[buddies-runner] seat busy; the run waits");
                self.await_seat(&conversation_id);
                return Ok(Turned::Deferred);
            }
        };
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
        if let Err(error) = self.state.buddies_write(move |s| s.mark_executing(&id, &token)).await {
            self.state.conversations.release_buddy_seat(&conversation_id).await;
            return Err(error.into());
        }
        if let Some(hold) = lock(&self.holds).get_mut(&run.id) {
            hold.conversation_id = Some(conversation_id.clone());
        }
        // What this turn will actually run on, beside the pick (the family roll-forward is decided
        // per turn in `conversations::effective_config`): the run says so even after the catalog moves.
        if let Some(ran) = self.state.conversations.ran_config(&conversation_id).await {
            let (id, token) = (run.id.clone(), lease_token.to_string());
            if let Err(error) = self.state.buddies_write(move |s| s.record_run_ran(&id, &token, &ran)).await {
                tracing::warn!(run = %run.id, %error, "[buddies-runner] could not record the model a run ran on");
            }
        }
        let heartbeat = self.spawn_heartbeat(&run.id, lease_token, false);
        // The run travels with the turn (its sealed grant file): a successor backend renews and settles it.
        let access = Access {
            bearer: Some(grant.grant.token.clone()),
            run: Some(RunSeat { run_id: run.id.clone(), lease_token: lease_token.to_string(), owner }),
            fresh_prompt,
        };
        let result = self.state.conversations.run_buddy_turn(&conversation_id, &prompt, max_runtime_ms, access, stop).await;
        heartbeat.abort();
        drop(grant);
        // A prompt that never reached a provider briefed nothing: the next turn briefs again.
        match result.is_ok() {
            true => lock(&self.sessions).insert(conversation_id.clone(), briefed),
            false => lock(&self.sessions).remove(&conversation_id),
        };
        Ok(Turned::Ran { conversation_id, owner, requires_reply, outcome: turn_outcome(result) })
    }

    // Pattern: lease-heartbeat (docs/patterns.md#lease-heartbeat)
    // THE RENEWAL SITE: every lease_renew_ms() while the turn runs, never on provider progress (a
    // silent hour-long think would need an hour-long lease). `lease_lost`: the claim gate already
    // ended the run; the turn continues unowned, never killed. A failed renewal retries next tick.
    // `renew_now`: an adopting backend renews before its first tick (its predecessor's last renewal
    // may be minutes old); a fresh claim just wrote the lease.
    fn spawn_heartbeat(&self, run_id: &str, lease_token: &str, renew_now: bool) -> JoinHandle<()> {
        let (state, holds, run_id, lease_token) =
            (self.state.clone(), Arc::clone(&self.holds), run_id.to_string(), lease_token.to_string());
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(lease_renew_ms()));
            tick.set_missed_tick_behavior(MissedTickBehavior::Delay);
            if !renew_now {
                tick.tick().await; // immediate: the claim just wrote the lease
            }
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

    async fn finish(
        self: &Arc<Self>,
        run: &Run,
        lease_token: &str,
        conversation_id: &str,
        owner: bool,
        requires_reply: Option<bool>,
        outcome: Outcome,
    ) {
        match outcome {
            Outcome::Complete { text } => {
                let (r, c, t) = (run.clone(), conversation_id.to_string(), text.clone());
                match self.state.buddies_write(move |s| ending(s, &r, &c, &t, requires_reply)).await {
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
            RunInput::Post { post_id } | RunInput::Message { post_id, to: RequestEndpoint::Parent } => (post_id.clone(), false),
            RunInput::Chat { .. } | RunInput::Message { to: RequestEndpoint::Worker, .. } => return,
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

    /// A settled turn that owes a memory review gets one in the background (`buddies_memory`).
    fn review_memory(&self, run: &Run, conversation_id: &str, owner: bool, posted: bool) {
        let origin = policy::turn_origin(run, owner);
        let Some(review_id) = lock(&self.reviews).review(conversation_id, &run.id, origin, posted) else { return };
        let subject = crate::buddies_memory::Subject::Turn { conversation_id: conversation_id.to_string(), attempt_id: run.id.clone() };
        let job = crate::buddies_memory::Job { review_id, buddy_id: run.buddy_id.clone(), workspace_id: run.workspace_id.clone(), subject };
        crate::buddies_memory::spawn(self.state.clone(), job);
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
            // The cause is in `error`: `text` is what the turn had streamed, usually nothing, and the
            // owner's notice then read "Couldn't reply: " and no more.
            "provider_idle_timeout" | "max_runtime_timeout" => {
                Outcome::Failed { code: reason.clone(), error: error.filter(|e| !e.is_empty()).unwrap_or(text) }
            }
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
fn gather(s: &mut Store, run: &Run) -> unleashd_buddies::Result<(RunFacts, Option<ReplyGateDecision>)> {
    let owner = Actor::Owner;
    let mut gate = None;
    let facts = match &run.input {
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
            let channel = s.open_channel(&owner, ChannelRef::Id { id: trigger.channel_id.clone() })?;
            // A delivery already read (a live turn took it as steering) asks nobody.
            if matches!(delivery, Delivery::Posts { .. }) {
                gate = Some(reply_gate(s, run, &trigger, &channel)?);
            }
            RunFacts::Delivery { delivery, trigger, channel }
        }
        RunInput::Message { .. } => RunFacts::Messages { delivery: s.deliver_posts(&run.id)? },
    };
    Ok((facts, gate))
}

/// How many thread replies the gate prompt may read.
const GATE_THREAD_TAIL: i64 = 12;

fn reply_gate(s: &mut Store, run: &Run, trigger: &Post, channel: &Channel) -> unleashd_buddies::Result<ReplyGateDecision> {
    let owner = Actor::Owner;
    let root = s.get_post(&owner, trigger.root())?;
    let thread = s.list_posts(&owner, PostQuery::Thread { root_id: trigger.root().to_string() }, None, GATE_THREAD_TAIL)?.posts;
    let roster = s.list_buddies(&channel.workspace_id)?;
    let owns_task = match &channel.kind {
        ChannelKind::Task { task_id } => s.get_task(task_id)?.owner_id == run.buddy_id,
        ChannelKind::Public { .. } | ChannelKind::Direct { .. } => false,
    };
    Ok(policy::should_reply_in_channel(&GateInput { run, trigger, channel, root: &root, thread: &thread, roster: &roster, owns_task }))
}

/// The attempt before a retry, in the same conversation (crate runs.rs `next_attempt`).
fn previous_attempt(s: &Store, run: &Run) -> unleashd_buddies::Result<Option<Run>> {
    let Some(conversation_id) = run.conversation_id.clone().filter(|_| run.attempt >= 2) else { return Ok(None) };
    Ok(s.list_runs(RunQuery::Conversation { conversation_id }, 20)?
        .into_iter()
        .find(|r| r.input_key == run.input_key && r.attempt == run.attempt - 1))
}

/// Indexed check: whether `conversation_id` posted a real reply in `root_id` after `after_ord`.
fn posted_after(s: &Store, root_id: &str, after_ord: &str, conversation_id: &str) -> unleashd_buddies::Result<bool> {
    s.replied_in_thread(root_id, conversation_id, after_ord)
}

// A request always gets an answer: the final text when the turn did not answer.
// A delivery containing an owner @mention or DM post must have posted (design D10).
fn ending(s: &mut Store, run: &Run, conversation_id: &str, text: &str, requires_reply: Option<bool>) -> unleashd_buddies::Result<Ending> {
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
            let posted = posted_after(s, trigger.root(), &trigger.ord, conversation_id)?;
            let owed = match requires_reply {
                Some(owed) => owed,
                None => {
                    let channel = s.open_channel(&owner, ChannelRef::Id { id: trigger.channel_id.clone() })?;
                    policy::requires_channel_reply(&trigger, &channel, &run.buddy_id)
                }
            };
            Ok(Ending { posted, unreplied: !posted && owed, announce: None })
        }
        RunInput::Message { post_id, .. } => {
            let trigger = s.get_post(&owner, post_id)?;
            let root = trigger.return_thread_id.as_deref().unwrap_or(trigger.root());
            Ok(quiet(posted_after(s, root, &trigger.ord, conversation_id)?))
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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    // 108 Buddy runs failed "spawn_failed: " with no cause (2026-12-11..14, memory audit Phase A):
    // a spawn failure's cause is in `error`, its `text` empty.
    #[test]
    fn a_spawn_failure_keeps_its_cause() {
        let outcome = turn_outcome(Ok(json!({
            "reason": "spawn_failed",
            "text": "",
            "session_id": null,
            "error": "Couldn't start gemini: the `agy` command was not found on this server's PATH.",
        })));
        let Outcome::Failed { code, error } = outcome else { panic!("{outcome:?}") };
        assert_eq!(code, "execution_failed");
        assert_eq!(error, "spawn_failed: Couldn't start gemini: the `agy` command was not found on this server's PATH.");
    }
}
