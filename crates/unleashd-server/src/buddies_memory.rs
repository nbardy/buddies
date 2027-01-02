//! Buddy memory upkeep: the reviewer after a completed turn, the long-term refine (automatic and
//! the owner's), their receipts, and the liveness alarm. Port of `memory-review.ts` /
//! `memory-review-runner.ts`, reshaped on 2026-12-16 by the owner's decision: "working memory is
//! like just FIFO and long term memory is the one that gets refined and compressed".
//!
//! Working memory is a FIFO the crate trims in the write's own transaction (`append_working`);
//! no model touches it except by appending. What it evicts rides on the revision, so the pending
//! set is derived from history (`pending`), never kept in a table: a crash between eviction and
//! refine loses nothing, and boot looks again (`resume`).
//!
//! A refine (the one model-curated half) runs per Buddy, never two at once, debounced, when
//! long_term passes 80% of its cap, the pending evicted entries pass `EVICTED_TRIGGER` characters,
//! an evicted `OWNER:` question is held by neither memory (`stranded_owner_lines`), or when the
//! owner asks. Its own write wakes nothing; a complete refine looks once more after its pause, for
//! what was evicted while it ran, and a failed one is retried on a doubling delay (`retry_delay`).
//!
//! A review is complete only when its reviewer read both memory docs through its own grant and
//! answered (`verdict`). The CLI exiting 0 proves nothing: a Codex reviewer refused its MCP tools
//! exited 0 and was recorded complete with no writes (2026-12-15 memory audit, B2).
//!
//! Every review leaves one receipt: an `event` row, op `memory_review`, payload `Receipt`, read
//! back by `GET /api/buddies/{buddyId}/memory-reviews`. A complete refine's receipt also carries
//! `consumedThrough`, the working revision up to which evicted entries are no longer pending.

use crate::buddies_mcp::{REVIEWER_CALL_CAP, ReviewMode, ReviewerUsage, TurnGrantRole};
use crate::buddies_policy::{
    self as policy, MEMORY_REFINE_TIMEOUT_MS, MEMORY_REVIEW_MODELS, MEMORY_REVIEW_TIMEOUT_MS, ReviewSources, ReviewSubject,
};
use crate::buddies_runner::{BuddyState, read_buddy_state};
use crate::error_journal::Severity;
use crate::state::AppState;
use crate::turns::{Ephemeral, McpAccess, run_ephemeral_cli_prompt};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};
use tokio::process::Command;
use tokio::sync::Semaphore;
use unleashd_buddies::docs::{Evicted, LONG_TERM_MAX_CHARS, MemoryLiveness};
use unleashd_buddies::store::now_iso;
use unleashd_buddies::types::{Actor, BuddyStatus, Doc, DocKind, DocScope, EventInput};
use unleashd_buddies::{CoreError, Store};

/// Reviews at once, turn reviews and refine passes together (memory-review.ts `concurrency ?? 2`).
const MAX_CONCURRENT_REVIEWS: usize = 2;
static SLOTS: Semaphore = Semaphore::const_new(MAX_CONCURRENT_REVIEWS);
/// The tail of a reviewed conversation the reviewer reads (bounded again by `review_transcript`).
const REVIEW_MESSAGES: usize = 200;
/// A refine pass lists this many of the workspace's newest agent_notes files.
const REFINE_NOTES: usize = 25;
/// …and this much of its recent `git log`.
const REFINE_COMMITS: usize = 40;
const REFINE_COMMITS_MAX_CHARS: usize = 6_000;
/// The reviewer's own report, as the receipt keeps it.
const REPORT_MAX_CHARS: usize = 1_500;
/// The event op of a receipt.
pub const RECEIPT_OP: &str = "memory_review";

/// long_term past this (80% of its cap) wakes a refine, which aims at `REFINE_AIM` (50%): the gap
/// is the hysteresis that keeps a refined doc from waking the next refine on its next write.
const LONG_TERM_TRIGGER: usize = LONG_TERM_MAX_CHARS * 4 / 5;
const REFINE_AIM: usize = LONG_TERM_MAX_CHARS / 2;
/// Pending evicted entries past this many characters wake a refine (about half of working's cap).
const EVICTED_TRIGGER: usize = 1_000;
/// A refine reads at most this much evicted text; the rest stays pending for the next one.
const EVICTED_PROMPT_MAX: usize = 20_000;
/// A receipt lists this many entries per list, each clipped.
const RECEIPT_ITEMS: usize = 20;
const RECEIPT_ITEM_CHARS: usize = 200;

/// What one review looks at.
#[derive(Debug, Clone)]
pub enum Subject {
    /// A completed turn (the runner's `finish`).
    Turn { conversation_id: String, attempt_id: String },
    /// A long-term refine over the Buddy's long_term and its pending evicted entries.
    Refine { why: RefineWhy },
}

/// What woke a refine.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RefineWhy {
    /// The owner's refine action.
    Owner,
    /// long_term passed 80% of its cap: the refine aims at 50%.
    Size,
    /// Evicted entries are waiting.
    Evicted,
}

impl RefineWhy {
    fn as_str(self) -> &'static str {
        match self {
            Self::Owner => "owner",
            Self::Size => "size",
            Self::Evicted => "evicted",
        }
    }
}

#[derive(Debug, Clone)]
pub struct Job {
    pub review_id: String,
    pub buddy_id: String,
    pub workspace_id: String,
    pub subject: Subject,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    Complete,
    Failed,
    Skipped,
}

/// One rung's try, kept in the receipt whether or not it succeeded.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Attempt {
    pub provider: String,
    pub model: String,
    pub calls: u32,
    pub writes: u32,
    /// Tools a read-only reviewer asked for and was refused (agy only).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub denied: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, Serialize)]
pub struct Sizes {
    pub before: usize,
    pub after: usize,
}

/// A memory review's receipt (the `memory_review` event payload).
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Receipt {
    pub id: String,
    /// `turn` | `refine`.
    pub mode: &'static str,
    pub status: Status,
    pub buddy_id: String,
    pub workspace_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub conversation_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub attempt_id: Option<String>,
    /// What woke a refine: `owner` | `size` | `evicted`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub trigger: Option<&'static str>,
    /// The model of the rung that completed it; the last rung tried otherwise; `none` if skipped.
    pub model: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fallback_from: Option<String>,
    /// New revisions of each doc during the review.
    pub writes: Writes,
    pub characters: Characters,
    /// Working entries pushed out: by a turn review's appends, or the batch a refine read.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub evicted: Vec<String>,
    /// A refine's own account of the evicted entries it kept (`PROMOTED:` lines) and let go
    /// (`DISCARDED:` lines).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub promoted: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub discarded: Vec<String>,
    /// A complete refine: evicted entries up to this working revision are no longer pending.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub consumed_through: Option<i64>,
    pub attempts: Vec<Attempt>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub report: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub finished_at: String,
}

#[derive(Debug, Clone, Copy, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Writes {
    pub working: i64,
    pub long_term: i64,
}

#[derive(Debug, Clone, Copy, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Characters {
    pub working: Sizes,
    pub long_term: Sizes,
}

/// Whether a rung's run counts. `answer` is the CLI's reply or its failure.
pub fn verdict(answer: Result<&str, String>, usage: &ReviewerUsage) -> Result<String, String> {
    let reply = answer?.trim();
    let refused = usage.refused.load(Ordering::SeqCst);
    if refused > 0 {
        return Err(format!("called {refused} tool(s) outside the reviewer grant"));
    }
    let (working, long_term) = (usage.read_working.load(Ordering::SeqCst), usage.read_long_term.load(Ordering::SeqCst));
    if !(working && long_term) {
        return Err(format!(
            "did not read its memory (doc_read working: {working}, long_term: {long_term}); its tools may have been refused"
        ));
    }
    if reply.is_empty() {
        return Err("ended without a report".into());
    }
    Ok(reply.chars().take(REPORT_MAX_CHARS).collect())
}

/// Start one turn review in the background, bounded by `SLOTS`; its receipt is written when it ends.
pub fn spawn(state: AppState, job: Job) {
    tokio::spawn(async move {
        let Ok(_slot) = SLOTS.acquire().await else { return };
        let receipt = review(&state, &job).await;
        record(&state, &receipt).await;
    });
}

/// Buddies with a refine in flight, and when each may next be woken by a write: a second ask for
/// the same Buddy waits for none, and a refine that just ended (or failed) is not woken again by
/// the very next write.
#[derive(Default)]
struct Upkeep {
    active: HashSet<String>,
    quiet_until: HashMap<String, Instant>,
    /// Refines in a row that did not complete, per Buddy; a complete one clears it.
    failures: HashMap<String, u32>,
}

static UPKEEP: LazyLock<Mutex<Upkeep>> = LazyLock::new(Mutex::default);

fn upkeep() -> std::sync::MutexGuard<'static, Upkeep> {
    UPKEEP.lock().unwrap_or_else(|e| e.into_inner())
}

fn env_ms(name: &str, default: u64) -> Duration {
    Duration::from_millis(std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default))
}

/// After a complete refine, a write that crosses a trigger waits this long (default 2 minutes).
/// Tests set it to 0 to prove a refine's own write wakes nothing, not merely nothing inside the pause.
fn quiet_after_complete() -> Duration {
    static BASE: LazyLock<Duration> = LazyLock::new(|| env_ms("UNLEASHD_MEMORY_REFINE_QUIET_MS", 120_000));
    *BASE
}

/// A refine that failed is tried again after this many failures in a row: the base (default 2
/// minutes), doubling, never past 8x the base (16 minutes).
fn retry_delay(failures: u32) -> Duration {
    static BASE: LazyLock<Duration> = LazyLock::new(|| env_ms("UNLEASHD_MEMORY_REFINE_RETRY_MS", 120_000));
    *BASE * (1u32 << failures.saturating_sub(1).min(3))
}

/// Failed refines in a row that are retried by themselves; after that the Buddy waits for a write
/// (`rearm`) or a boot, so a dead ladder costs five retries, not one per pause.
const RETRIES: u32 = 5;

/// What a refine request did for one Buddy.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "status")]
pub enum RefineStart {
    Started { buddy_id: String, review_id: String },
    AlreadyRunning { buddy_id: String },
}

/// Queue a refine for each Buddy (the owner's `POST /api/buddies/memory/refine`).
pub fn refine(state: &AppState, buddies: Vec<(String, String)>) -> Vec<RefineStart> {
    buddies
        .into_iter()
        .map(|(buddy_id, workspace_id)| match start(state, &buddy_id, &workspace_id, RefineWhy::Owner) {
            Some(review_id) => RefineStart::Started { buddy_id, review_id },
            None => RefineStart::AlreadyRunning { buddy_id },
        })
        .collect()
}

/// Begin a refine unless one is running for this Buddy (or, for a write-woken one, one just ended).
fn start(state: &AppState, buddy_id: &str, workspace_id: &str, why: RefineWhy) -> Option<String> {
    {
        let mut up = upkeep();
        let quiet = why != RefineWhy::Owner && up.quiet_until.get(buddy_id).is_some_and(|until| Instant::now() < *until);
        if quiet || !up.active.insert(buddy_id.to_string()) {
            return None;
        }
    }
    let review_id = format!("refine-{}", uuid::Uuid::new_v4());
    let job = Job {
        review_id: review_id.clone(),
        buddy_id: buddy_id.to_string(),
        workspace_id: workspace_id.to_string(),
        subject: Subject::Refine { why },
    };
    let state = state.clone();
    tokio::spawn(async move {
        let receipt = match SLOTS.acquire().await {
            Ok(_slot) => Some(review(&state, &job).await),
            Err(_) => None,
        };
        // An unrecorded refine consumed nothing, so it counts as failed (or it would look, and run, forever).
        let ok = match &receipt {
            Some(receipt) => record(&state, receipt).await && receipt.status == Status::Complete,
            None => false,
        };
        // Receipt first, then free the Buddy: the next look at the pending set sees what this consumed.
        let (until, look_again) = {
            let mut up = upkeep();
            up.active.remove(&job.buddy_id);
            let failures = if ok {
                up.failures.remove(&job.buddy_id);
                0
            } else {
                let count = up.failures.entry(job.buddy_id.clone()).or_default();
                *count += 1;
                *count
            };
            let until = Instant::now() + if ok { quiet_after_complete() } else { retry_delay(failures) };
            up.quiet_until.insert(job.buddy_id.clone(), until);
            (until, failures <= RETRIES)
        };
        // Fix-guard (2026-12-16 review): writes during a refine or its pause start nothing, so
        // entries evicted then (or past EVICTED_PROMPT_MAX) waited for a later write that might
        // never come. Look once more. No loop: a complete refine always moves the watermark past
        // what it read, and Size needs growth (`due`).
        // Fix-guard (2026-12-16 follow-up): a failed refine waited for the next write or a boot,
        // behind a 30-minute pause, so an open owner question could sit in neither memory for
        // hours with nothing to wake it. It looks again after `retry_delay` (2, 4, 8, 16, 16
        // minutes), `RETRIES` times; `consider` starts nothing that is no longer due.
        // Guard: `a_failed_refine_is_retried_without_another_write`.
        if look_again {
            tokio::time::sleep_until(until.into()).await;
            look(&state, &job.buddy_id, &job.workspace_id);
        }
    });
    Some(review_id)
}

// Pattern: wake-on-write (docs/patterns.md#wake-on-write)
// Owner, 2026-12-16: long-term memory is the half a model refines, and it is refined when there is
// something to refine: a write that leaves long_term over 80% of its cap, or working evicting
// entries that now total EVICTED_TRIGGER characters. The refine's own write never comes here.
// Guard: tests/memory_fifo.rs.
/// A memory doc was just written by a Buddy, its reviewer or the owner: wake a refine if due.
pub fn written(state: &AppState, doc: &Doc) {
    let relevant = matches!(doc.scope, DocScope::Buddy)
        && match doc.kind {
            DocKind::Working => true,
            DocKind::LongTerm => doc.content.chars().count() > LONG_TERM_TRIGGER,
            DocKind::Soul | DocKind::Shared => false,
        };
    if !relevant || !state.config.execution_enabled {
        return;
    }
    if let Some(until) = rearm(&doc.buddy_id) {
        let (state, buddy_id, workspace_id) = (state.clone(), doc.buddy_id.clone(), doc.workspace_id.clone());
        tokio::spawn(async move {
            tokio::time::sleep_until(until.into()).await;
            consider(&state, &buddy_id, &workspace_id).await;
        });
        return;
    }
    look(state, &doc.buddy_id, &doc.workspace_id);
}

// Fix-guard (2026-12-16 review): once the retries were spent, a write inside the last delay started
// nothing and nothing looked again, and a write after it bought one try with no retry: an owner
// question evicted then waited for yet another write. A write gives a failing Buddy its last two
// tries back, at the longest delay. Guard:
// `a_refine_that_keeps_failing_is_retried_five_times_and_then_waits_for_a_write`.
/// Count a write against a Buddy's failed refines; when its retries were spent and no refine runs,
/// the instant its delay ends, which the caller must look at (nothing else is waiting for it).
fn rearm(buddy_id: &str) -> Option<Instant> {
    let mut up = upkeep();
    let spent = {
        let failures = up.failures.get_mut(buddy_id)?;
        let spent = *failures > RETRIES;
        *failures = (*failures).min(RETRIES - 1);
        spent
    };
    (spent && !up.active.contains(buddy_id)).then(|| up.quiet_until.get(buddy_id).copied()).flatten()
}

/// `consider` in the background.
fn look(state: &AppState, buddy_id: &str, workspace_id: &str) {
    let (state, buddy_id, workspace_id) = (state.clone(), buddy_id.to_string(), workspace_id.to_string());
    tokio::spawn(async move { consider(&state, &buddy_id, &workspace_id).await });
}

// Fix-guard (2026-12-16 review): a refine that ended above 80% (its model kept the text) was due
// again on every later working write, one model run per pause, forever. Size now needs long_term to
// have grown past what the last complete refine left. Guard:
// `a_refines_own_write_wakes_no_refine_even_over_the_size_trigger`.
// Fix-guard (2026-12-16 follow-up): a lone short `OWNER:` entry evicted from working is far under
// the size triggers and sat in neither memory. It is its own trigger; the FIFO stays pure (the
// crate evicts by size only, this reads what it evicted). Guard:
// `an_evicted_owner_question_wakes_a_refine_and_an_answered_one_does_not`.
/// Which trigger holds, if any.
fn due(long_term: &str, working: &str, pending: &Pending) -> Option<RefineWhy> {
    let evicted: usize = pending.evicted.iter().map(|e| e.entry.chars().count()).sum();
    if long_term.chars().count() > LONG_TERM_TRIGGER.max(pending.settled) {
        Some(RefineWhy::Size)
    } else if evicted > EVICTED_TRIGGER || !stranded_owner_lines(long_term, working, &pending.evicted).is_empty() {
        Some(RefineWhy::Evicted)
    } else {
        None
    }
}

/// Open owner questions among the pending evicted entries that neither long_term nor working
/// holds: the refine's own question set (`policy::open_owner_lines`, answered by long_term, the
/// evicted text or working), minus what is already kept verbatim where a Buddy reads it.
fn stranded_owner_lines(long_term: &str, working: &str, evicted: &[Evicted]) -> Vec<String> {
    let text = evicted.iter().map(|e| e.entry.as_str()).collect::<Vec<_>>().join("\n");
    let open = policy::open_owner_lines(&[text.as_str()], &[long_term, text.as_str(), working]);
    policy::lost_owner_lines(&policy::lost_owner_lines(&open, long_term), working)
}

/// Start a refine for the Buddy if a trigger holds.
async fn consider(state: &AppState, buddy_id: &str, workspace_id: &str) {
    let (b, w) = (buddy_id.to_string(), workspace_id.to_string());
    let why = state
        .buddies_read(move |s| {
            let Ok(now) = read_buddy_state(s, &b, &w)? else { return Ok(None) };
            let text = |doc: Option<&Doc>| doc.map_or(String::new(), |d| d.content.clone());
            Ok(due(&text(now.long_term.as_ref()), &text(now.working.as_ref()), &pending(s, &b)?))
        })
        .await;
    match why {
        Ok(Some(why)) => {
            start(state, buddy_id, workspace_id, why);
        }
        Ok(None) => {}
        Err(error) => tracing::warn!(buddy = buddy_id, %error, "[memory-refine] could not read the Buddy"),
    }
}

/// At boot, once the MCP endpoint listens: a refine that was due when the last backend stopped
/// (evicted entries wait in revision history, long_term may already be over) runs now.
pub fn resume(state: AppState) {
    tokio::spawn(async move {
        for _ in 0..300 {
            if state.mcp_addr.read().await.is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        let buddies = state
            .buddies_read(|s| {
                let mut out = Vec::new();
                for workspace in s.list_workspaces()? {
                    out.extend(
                        s.list_buddies(&workspace.id)?
                            .into_iter()
                            .filter(|b| b.status == BuddyStatus::Active)
                            .map(|b| (b.id, b.workspace_id)),
                    );
                }
                Ok(out)
            })
            .await
            .unwrap_or_default();
        for (buddy_id, workspace_id) in buddies {
            consider(&state, &buddy_id, &workspace_id).await;
        }
    });
}

/// What the last complete refine left, and what has been evicted since.
struct Pending {
    /// The working revision up to which evicted entries were consumed.
    consumed: i64,
    /// long_term's characters when that refine ended.
    settled: usize,
    /// Entries evicted after `consumed`, oldest first.
    evicted: Vec<Evicted>,
}

/// Read from the receipts and the revision history.
fn pending(s: &Store, buddy_id: &str) -> Result<Pending, CoreError> {
    let last: Value = match s.latest_consuming_receipt(buddy_id, RECEIPT_OP)? {
        Some(event) => serde_json::from_str(&event.payload)?,
        None => Value::Null,
    };
    let consumed = last["consumedThrough"].as_i64().unwrap_or(0);
    let settled = last["characters"]["longTerm"]["after"].as_u64().unwrap_or(0) as usize;
    let evicted = s.working_evictions(&Actor::Buddy { id: buddy_id.to_string() }, buddy_id, consumed)?;
    Ok(Pending { consumed, settled, evicted })
}

fn chars(doc: Option<&Doc>) -> usize {
    doc.map_or(0, |d| d.content.chars().count())
}

async fn buddy_state(state: &AppState, job: &Job) -> Result<BuddyState, String> {
    let (buddy_id, workspace_id) = (job.buddy_id.clone(), job.workspace_id.clone());
    state.buddies_read(move |s| read_buddy_state(s, &buddy_id, &workspace_id)).await.map_err(|e| e.to_string())?
}

/// The refine's input: the evicted entries it reads (whole revisions, at most `EVICTED_PROMPT_MAX`
/// characters), and the working revision they run through.
struct Batch {
    entries: Vec<String>,
    through: i64,
}

fn batch(consumed: i64, evicted: Vec<Evicted>) -> Batch {
    let (mut entries, mut through, mut size) = (Vec::new(), consumed, 0);
    let mut iter = evicted.into_iter().peekable();
    while let Some(first) = iter.next() {
        // A revision's entries go together, so `through` never splits one.
        let mut group = vec![first];
        while iter.peek().is_some_and(|e| e.revision == group[0].revision) {
            group.extend(iter.next());
        }
        let group_size: usize = group.iter().map(|e| e.entry.chars().count()).sum();
        if size > 0 && size + group_size > EVICTED_PROMPT_MAX {
            break;
        }
        size += group_size;
        through = group[0].revision;
        entries.extend(group.into_iter().map(|e| e.entry));
    }
    Batch { entries, through }
}

/// A refine's `PROMOTED:` / `DISCARDED:` report lines, clipped.
fn report_lines(report: &str, tag: &str) -> Vec<String> {
    report
        .lines()
        .map(|l| l.trim_start_matches(|c: char| c.is_whitespace() || matches!(c, '-' | '*' | '•')))
        .filter_map(|l| l.strip_prefix(tag))
        .map(|l| l.trim().chars().take(RECEIPT_ITEM_CHARS).collect::<String>())
        .filter(|l| !l.is_empty())
        .take(RECEIPT_ITEMS)
        .collect()
}

/// One review: the ladder over the Buddy's state and its subject.
async fn review(state: &AppState, job: &Job) -> Receipt {
    let (conversation_id, attempt_id, mode, trigger) = match &job.subject {
        Subject::Turn { conversation_id, attempt_id } => (Some(conversation_id.clone()), Some(attempt_id.clone()), "turn", None),
        Subject::Refine { why } => (None, None, "refine", Some(why.as_str())),
    };
    let mut receipt = Receipt {
        id: job.review_id.clone(),
        mode,
        status: Status::Skipped,
        buddy_id: job.buddy_id.clone(),
        workspace_id: job.workspace_id.clone(),
        conversation_id,
        attempt_id,
        trigger,
        model: "none".into(),
        fallback_from: None,
        writes: Writes::default(),
        characters: Characters::default(),
        evicted: Vec::new(),
        promoted: Vec::new(),
        discarded: Vec::new(),
        consumed_through: None,
        attempts: Vec::new(),
        report: None,
        error: None,
        finished_at: String::new(),
    };
    let skip = |mut receipt: Receipt, error: String| {
        receipt.error = Some(error);
        receipt.finished_at = now_iso();
        receipt
    };
    let before = match buddy_state(state, job).await {
        Ok(before) => before,
        Err(error) => return skip(receipt, error),
    };
    let root = PathBuf::from(&before.workspace.root_path);
    let (messages, notes, commits, timeout) = match &job.subject {
        Subject::Turn { conversation_id, .. } => match state.conversations.tail_messages(conversation_id, REVIEW_MESSAGES).await {
            Ok(messages) => (messages, Vec::new(), String::new(), MEMORY_REVIEW_TIMEOUT_MS),
            Err(error) => return skip(receipt, format!("the turn's transcript is unreadable: {error}")),
        },
        Subject::Refine { .. } => (Vec::new(), recent_notes(&root).await, recent_commits(&root).await, MEMORY_REFINE_TIMEOUT_MS),
    };
    // A refine's input, and the open owner questions its long_term must keep (plus expired ones).
    let (refine_batch, owner_lines, stale_owner_lines) = match &job.subject {
        Subject::Turn { .. } => (None, Vec::new(), Vec::new()),
        Subject::Refine { .. } => {
            let buddy_id = job.buddy_id.clone();
            let lt_doc_id = before.long_term.as_ref().map(|d| d.id.clone());
            let (Pending { consumed, evicted, .. }, lt_revisions) = match state
                .buddies_read(move |s| {
                    let pend = pending(s, &buddy_id)?;
                    let revs = match lt_doc_id {
                        Some(id) => s.doc_revisions(&Actor::Buddy { id: buddy_id }, &id)?,
                        None => Vec::new(),
                    };
                    Ok((pend, revs))
                })
                .await
            {
                Ok(read) => read,
                Err(error) => return skip(receipt, format!("the pending evicted entries are unreadable: {error}")),
            };
            let batch = batch(consumed, evicted);
            let (long_term, working) =
                (before.long_term.as_ref().map_or("", |d| d.content.as_str()), before.working.as_ref().map_or("", |d| d.content.as_str()));
            let evicted_text = batch.entries.join("\n");
            let rev_refs: Vec<(&str, &str)> = match (lt_revisions.is_empty(), before.long_term.as_ref()) {
                (true, Some(doc)) => vec![(doc.content.as_str(), doc.updated_at.as_str())],
                _ => lt_revisions.iter().map(|r| (r.content.as_str(), r.created_at.as_str())).collect(),
            };
            let answers = [long_term, evicted_text.as_str(), working];
            let owner_lines = policy::fresh_owner_lines(&rev_refs, evicted_text.as_str(), &answers, chrono::Utc::now());
            let stale_owner_lines: Vec<String> =
                policy::open_owner_lines(&[long_term], &answers).into_iter().filter(|line| !owner_lines.contains(line)).collect();
            (Some(batch), owner_lines, stale_owner_lines)
        }
    };
    let Some(addr) = *state.mcp_addr.read().await else {
        return skip(receipt, "the Buddy MCP endpoint is not listening".into());
    };
    let review_mode = match &job.subject {
        Subject::Turn { .. } => ReviewMode::Turn { since: before.working.as_ref().map_or(0, |d| d.revision) },
        Subject::Refine { .. } => ReviewMode::Refine { owner_lines: owner_lines.clone() },
    };
    // The prompt quotes both memory docs, so it is built from the state at the rung's start.
    let prompt_for = |now: &BuddyState| {
        let subject = match (&job.subject, &refine_batch) {
            (Subject::Turn { conversation_id, .. }, _) => ReviewSubject::Turn { conversation_id, messages: &messages },
            (Subject::Refine { why }, Some(batch)) => ReviewSubject::Refine {
                notes: &notes,
                commits: &commits,
                evicted: &batch.entries,
                aim: (*why != RefineWhy::Evicted || chars(before.long_term.as_ref()) > LONG_TERM_TRIGGER).then_some(REFINE_AIM),
                stale_owner_lines: &stale_owner_lines,
            },
            (Subject::Refine { .. }, None) => return None,
        };
        Some(policy::memory_review_prompt(&ReviewSources {
            buddy: &now.buddy,
            soul: now.soul.as_ref(),
            working: now.working.as_ref(),
            long_term: now.long_term.as_ref(),
            tasks: &now.tasks,
            subject,
        }))
    };
    let Some(first_prompt) = prompt_for(&before) else { return skip(receipt, "a refine without its batch".into()) };
    let url = format!("http://127.0.0.1:{}/mcp", addr.port());
    let mut report = None;
    let mut full_reply = String::new();
    for (index, rung) in MEMORY_REVIEW_MODELS.iter().enumerate() {
        // Fix-guard (2026-12-16 follow-up): the first rung's prompt showed working as it was before
        // the review, so a rung that appended and then failed left the next rung a prompt without
        // those entries, and it appended them again. Each later rung is told the memory as it is
        // now (the grant drops what working held since the review began too: `unseen_entries`).
        // Guards: `a_rung_after_a_failed_one_is_told_what_it_appended`,
        // `a_turn_review_appends_only_entries_working_lacks`.
        let prompt = if index == 0 {
            first_prompt.clone()
        } else {
            match buddy_state(state, job).await {
                Ok(now) => prompt_for(&now).unwrap_or_else(|| first_prompt.clone()),
                Err(error) => {
                    tracing::warn!(buddy = %job.buddy_id, %error, "[memory-review] could not re-read the memory for the next rung; using the first prompt");
                    first_prompt.clone()
                }
            }
        };
        // One grant per rung: a killed process can never reach the next rung's tools.
        let usage = Arc::new(ReviewerUsage::default());
        let grant = state.grants.issue(TurnGrantRole::Reviewer {
            buddy_id: job.buddy_id.clone(),
            workspace_id: job.workspace_id.clone(),
            review: format!("{}#{index}", job.review_id),
            usage: Arc::clone(&usage),
            mode: review_mode.clone(),
        });
        let effort = match job.subject {
            Subject::Turn { .. } => rung.effort,
            Subject::Refine { .. } => rung.effort.map(|_| "medium"),
        };
        let scope = Ephemeral::Reviewer {
            cwd: root.clone(),
            mcp: McpAccess { url: url.clone(), bearer: grant.token.clone() },
            usage: Arc::clone(&usage),
        };
        let answer = run_ephemeral_cli_prompt(
            rung.provider,
            Some(rung.model.to_string()),
            effort.map(str::to_string),
            prompt,
            Duration::from_millis(timeout),
            scope,
        )
        .await
        .map_err(|e| e.to_string());
        state.grants.revoke(&grant.token);
        let mut judged = verdict(answer.as_deref().map_err(Clone::clone), &usage);
        // Fix-guard (2026-12-16 review): a refine whose write was refused (over the cap, a
        // conflict) and that then reported anyway was complete, and its receipt consumed evicted
        // entries that had landed nowhere. Guard: memory_curation.rs `overcap` and `placeholder`.
        if judged.is_ok() && matches!(job.subject, Subject::Refine { .. }) && usage.write_refused.load(Ordering::SeqCst) {
            judged = Err("ended with its long_term write refused, so nothing it promoted was saved".into());
        }
        // A refine whose long_term ended without an open owner question did not finish, whether
        // its write was refused or it wrote nothing: the next rung runs on the same batch.
        if judged.is_ok() && !owner_lines.is_empty() {
            judged = match buddy_state(state, job).await {
                Ok(now) => {
                    match policy::lost_owner_lines(&owner_lines, now.long_term.as_ref().map_or("", |d| d.content.as_str())).as_slice() {
                        [] => judged,
                        lost => Err(format!("long_term does not keep the open owner question(s): {}", lost.join(" | "))),
                    }
                }
                Err(error) => Err(error),
            };
        }
        receipt.attempts.push(Attempt {
            provider: rung.provider.as_str().to_string(),
            model: rung.model.to_string(),
            calls: usage.calls.load(Ordering::SeqCst).min(REVIEWER_CALL_CAP + 1),
            writes: usage.writes.load(Ordering::SeqCst),
            denied: usage.denied.lock().unwrap_or_else(|e| e.into_inner()).clone(),
            error: judged.as_ref().err().cloned(),
        });
        receipt.model = rung.model.to_string();
        match judged {
            Ok(text) => {
                full_reply = answer.unwrap_or_default();
                report = Some(text);
                break;
            }
            Err(error) => {
                tracing::warn!(model = rung.model, buddy = %job.buddy_id, %error, "[memory-review] reviewer failed; trying the next rung")
            }
        }
    }
    let after = buddy_state(state, job).await.ok();
    let revision = |doc: Option<&Doc>| doc.map_or(0, |d| d.revision);
    let written =
        |pick: fn(&BuddyState) -> Option<&Doc>| after.as_ref().map_or(0, |a| (revision(pick(a)) - revision(pick(&before))).max(0));
    receipt.writes = Writes { working: written(|b| b.working.as_ref()), long_term: written(|b| b.long_term.as_ref()) };
    let sizes = |pick: fn(&BuddyState) -> Option<&Doc>| Sizes {
        before: chars(pick(&before)),
        after: after.as_ref().map_or(chars(pick(&before)), |a| chars(pick(a))),
    };
    receipt.characters = Characters { working: sizes(|b| b.working.as_ref()), long_term: sizes(|b| b.long_term.as_ref()) };
    if matches!(job.subject, Subject::Refine { .. }) {
        // A refine's grant cannot write working: revisions the Buddy appended meanwhile are not its writes.
        receipt.writes.working = 0;
    }
    let clip = |entry: &String| entry.chars().take(RECEIPT_ITEM_CHARS).collect::<String>();
    match &refine_batch {
        Some(batch) => receipt.evicted = batch.entries.iter().take(RECEIPT_ITEMS).map(clip).collect(),
        None => {
            // A turn review's own appends may have pushed entries out.
            let (buddy_id, after_revision) = (job.buddy_id.clone(), revision(before.working.as_ref()));
            let pushed = state
                .buddies_read(move |s| s.working_evictions(&Actor::Buddy { id: buddy_id.clone() }, &buddy_id, after_revision))
                .await
                .unwrap_or_default();
            receipt.evicted = pushed.iter().take(RECEIPT_ITEMS).map(|e| clip(&e.entry)).collect();
        }
    }
    match report {
        Some(text) => {
            receipt.status = Status::Complete;
            if let Some(batch) = &refine_batch {
                receipt.consumed_through = Some(batch.through);
                receipt.promoted = report_lines(&full_reply, "PROMOTED:");
                receipt.discarded = report_lines(&full_reply, "DISCARDED:");
            }
            receipt.report = Some(text);
            let first = MEMORY_REVIEW_MODELS[0].model;
            if receipt.model != first {
                receipt.fallback_from = Some(first.to_string());
            }
        }
        None => {
            receipt.status = Status::Failed;
            let errors: Vec<String> =
                receipt.attempts.iter().map(|a| format!("{}: {}", a.model, a.error.as_deref().unwrap_or("failed"))).collect();
            receipt.error = Some(errors.join("; "));
        }
    }
    receipt.finished_at = now_iso();
    receipt
}

/// Append the receipt and log it; whether it was stored. A review whose every rung failed is an error-journal entry.
async fn record(state: &AppState, receipt: &Receipt) -> bool {
    let payload = serde_json::to_string(receipt).unwrap_or_else(|_| "{}".into());
    match receipt.status {
        Status::Complete => tracing::info!(
            buddy = %receipt.buddy_id, mode = receipt.mode, model = %receipt.model,
            working = receipt.writes.working, long_term = receipt.writes.long_term, "[memory-review] complete"
        ),
        Status::Skipped => {
            tracing::warn!(buddy = %receipt.buddy_id, mode = receipt.mode, error = ?receipt.error, "[memory-review] skipped")
        }
        Status::Failed => {
            tracing::warn!(buddy = %receipt.buddy_id, mode = receipt.mode, error = ?receipt.error, "[memory-review] every reviewer rung failed");
            journal(state, &format!("[memory-review] every reviewer rung failed for Buddy {}", receipt.buddy_id));
        }
    }
    let input = EventInput {
        workspace_id: receipt.workspace_id.clone(),
        op: RECEIPT_OP.into(),
        payload,
        key: Some(format!("memory-review:{}", receipt.id)),
        buddy_id: Some(receipt.buddy_id.clone()),
        task_id: None,
    };
    let actor = Actor::Buddy { id: receipt.buddy_id.clone() };
    match state.buddies_write(move |s| s.append_event(&actor, input)).await {
        Ok(_) => true,
        Err(error) => {
            tracing::warn!(review = %receipt.id, %error, "[memory-review] receipt failed");
            false
        }
    }
}

fn journal(state: &AppState, message: &str) {
    let captured =
        state.error_journal.lock().unwrap_or_else(|e| e.into_inner()).capture(Severity::Error, Some("memory"), message, None, None);
    if let Err(error) = captured {
        tracing::warn!(%error, "[memory] could not journal");
    }
}

/// The workspace's newest agent_notes/*.md files, newest first: (path relative to the root, mtime).
async fn recent_notes(root: &Path) -> Vec<(String, String)> {
    let mut found: Vec<(std::time::SystemTime, String)> = Vec::new();
    let mut dirs = vec![root.join("agent_notes")];
    // The notes directory and one level below it (the importer's buddy-notes/<buddy>/).
    for depth in 0..2 {
        let mut next = Vec::new();
        for dir in dirs {
            let Ok(mut entries) = tokio::fs::read_dir(&dir).await else { continue };
            while let Ok(Some(entry)) = entries.next_entry().await {
                let path = entry.path();
                let Ok(meta) = entry.metadata().await else { continue };
                if meta.is_dir() && depth == 0 {
                    next.push(path);
                } else if path.extension().is_some_and(|e| e == "md")
                    && let (Ok(modified), Ok(relative)) = (meta.modified(), path.strip_prefix(root))
                {
                    found.push((modified, relative.to_string_lossy().into_owned()));
                }
            }
        }
        dirs = next;
    }
    found.sort_by(|a, b| b.0.cmp(&a.0));
    found
        .into_iter()
        .take(REFINE_NOTES)
        .map(|(at, path)| (path, chrono::DateTime::<chrono::Utc>::from(at).format("%Y-%m-%d").to_string()))
        .collect()
}

/// `git log --all` in the workspace, newest first; empty when it is not a repository.
async fn recent_commits(root: &Path) -> String {
    let log = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["log", "--all", "--date-order", "--format=%h %ad %d %s", "--date=short", "-n", &REFINE_COMMITS.to_string()])
        .stdin(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .output();
    match tokio::time::timeout(Duration::from_secs(15), log).await {
        Ok(Ok(out)) if out.status.success() => String::from_utf8_lossy(&out.stdout).chars().take(REFINE_COMMITS_MAX_CHARS).collect(),
        _ => String::new(),
    }
}

// ---- liveness ---------------------------------------------------------------------------------

/// How often the liveness alarm looks, and over what window.
const LIVENESS_EVERY: Duration = Duration::from_secs(3_600);
const LIVENESS_WINDOW_HOURS: i64 = 24;

pub const LIVENESS_ALARM: &str =
    "[memory] Buddy turns completed in the last 24 h, but no memory review completed and no memory doc was written";

// Fix-guard (2026-12-15 memory audit, Phase A): memory stopped for five days (108 silent
// spawn failures, then reviews that did nothing) and nothing said so. Guard:
// `liveness_alarms_only_when_turns_complete_and_nothing_lands`.
/// The alarm text when turns completed in the window and no memory landed.
pub fn liveness_alarm(seen: MemoryLiveness) -> Option<&'static str> {
    (seen.completed_turns > 0 && seen.reviews == 0 && seen.doc_writes == 0).then_some(LIVENESS_ALARM)
}

/// Check memory liveness now and every hour (only where Buddies execute: the runner starts it).
pub fn spawn_liveness_monitor(state: AppState) {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(LIVENESS_EVERY);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tick.tick().await;
            let since = (chrono::Utc::now() - chrono::TimeDelta::hours(LIVENESS_WINDOW_HOURS)).format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
            match state.buddies_read(move |s| s.memory_liveness(&since)).await {
                Ok(seen) => {
                    if let Some(alarm) = liveness_alarm(seen) {
                        tracing::warn!(?seen, "{alarm}");
                        journal(&state, alarm);
                    }
                }
                Err(error) => tracing::warn!(%error, "[memory] liveness check failed"),
            }
        }
    });
}

/// A receipt row for the API: the payload, plus when it was written; `None` for a payload that is
/// not a JSON object (the list skips it rather than serve a row `MemoryReviewSchema` rejects).
pub fn receipt_view(at: &str, payload: &str) -> Option<Value> {
    let mut view = serde_json::from_str::<Value>(payload).ok().filter(Value::is_object)?;
    view["at"] = json!(at);
    Some(view)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn usage(working: bool, long_term: bool, refused: u32) -> ReviewerUsage {
        let usage = ReviewerUsage::default();
        usage.read_working.store(working, Ordering::SeqCst);
        usage.read_long_term.store(long_term, Ordering::SeqCst);
        usage.refused.store(refused, Ordering::SeqCst);
        usage
    }

    // B2: "ran and was refused its tools" looked like "ran and wrote NONE". A review is complete
    // only when it read both docs through its grant, stayed inside it and answered.
    #[test]
    fn a_review_counts_only_when_it_read_both_docs_inside_its_grant() {
        assert_eq!(verdict(Ok(" NONE "), &usage(true, true, 0)), Ok("NONE".to_string()));
        let refused = verdict(Ok("NONE"), &usage(false, false, 0)).unwrap_err();
        assert!(refused.contains("did not read its memory"), "{refused}");
        assert!(verdict(Ok("saved"), &usage(true, false, 0)).is_err(), "one doc read is not a review");
        assert!(verdict(Ok(""), &usage(true, true, 0)).unwrap_err().contains("without a report"));
        assert!(verdict(Ok("saved"), &usage(true, true, 1)).unwrap_err().contains("outside the reviewer grant"));
        assert_eq!(verdict(Err("codex exited (1)".into()), &usage(true, true, 0)), Err("codex exited (1)".to_string()));
    }

    #[test]
    fn liveness_alarms_only_when_turns_complete_and_nothing_lands() {
        let seen = |completed_turns, reviews, doc_writes| MemoryLiveness { completed_turns, reviews, doc_writes };
        assert_eq!(liveness_alarm(seen(11, 0, 0)), Some(LIVENESS_ALARM));
        assert_eq!(liveness_alarm(seen(0, 0, 0)), None, "no turns: nothing to remember");
        assert_eq!(liveness_alarm(seen(11, 1, 0)), None);
        assert_eq!(liveness_alarm(seen(11, 0, 3)), None);
    }
}
