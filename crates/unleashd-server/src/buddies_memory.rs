//! Buddy memory upkeep: the reviewer after a completed turn, the owner's refine pass, their
//! receipts, and the liveness alarm. Port of `memory-review.ts` / `memory-review-runner.ts`.
//! The prompt, the ladder and which turns owe a review are decisions in `buddies_policy.rs`; the
//! reviewer's narrow grant is `buddies_mcp::TurnGrantRole::Reviewer`.
//!
//! A review is complete only when its reviewer read both memory docs through its own grant and
//! answered (`verdict`). The CLI exiting 0 proves nothing: a Codex reviewer refused its MCP tools
//! exited 0 and was recorded complete with no writes (2026-12-15 memory audit, B2).
//!
//! Every review leaves one receipt: an `event` row, op `memory_review`, payload `Receipt`, read
//! back by `GET /api/buddies/{buddyId}/memory-reviews`.

use crate::buddies_mcp::{REVIEWER_CALL_CAP, ReviewerUsage, TurnGrantRole};
use crate::buddies_policy::{
    self as policy, MEMORY_REFINE_TIMEOUT_MS, MEMORY_REVIEW_MODELS, MEMORY_REVIEW_TIMEOUT_MS, ReviewSources, ReviewSubject,
};
use crate::buddies_runner::{BuddyState, read_buddy_state};
use crate::error_journal::Severity;
use crate::state::AppState;
use crate::turns::{Ephemeral, McpAccess, run_ephemeral_cli_prompt};
use serde::Serialize;
use serde_json::{Value, json};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;
use tokio::process::Command;
use tokio::sync::Semaphore;
use unleashd_buddies::docs::MemoryLiveness;
use unleashd_buddies::store::now_iso;
use unleashd_buddies::types::{Actor, Doc, EventInput};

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

/// What one review looks at.
#[derive(Debug, Clone)]
pub enum Subject {
    /// A completed turn (the runner's `finish`).
    Turn { conversation_id: String, attempt_id: String },
    /// The owner's refine pass over the Buddy's whole memory.
    Refine,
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
    /// The model of the rung that completed it; the last rung tried otherwise; `none` if skipped.
    pub model: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fallback_from: Option<String>,
    /// New revisions of each doc during the review.
    pub writes: Writes,
    pub characters: Characters,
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

/// Start one review in the background, bounded by `SLOTS`; its receipt is written when it ends.
pub fn spawn(state: AppState, job: Job) {
    tokio::spawn(async move {
        let Ok(_slot) = SLOTS.acquire().await else { return };
        let receipt = review(&state, &job).await;
        record(&state, &receipt).await;
    });
}

/// Refine passes in flight, by Buddy: a second ask for the same Buddy waits for none.
static REFINING: LazyLock<Mutex<HashSet<String>>> = LazyLock::new(Mutex::default);

/// What a refine request did for one Buddy.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", tag = "status")]
pub enum RefineStart {
    Started { buddy_id: String, review_id: String },
    AlreadyRunning { buddy_id: String },
}

/// Queue a refine pass for each Buddy (the owner's `POST /api/buddies/memory/refine`).
pub fn refine(state: &AppState, buddies: Vec<(String, String)>) -> Vec<RefineStart> {
    buddies
        .into_iter()
        .map(|(buddy_id, workspace_id)| {
            if !REFINING.lock().unwrap_or_else(|e| e.into_inner()).insert(buddy_id.clone()) {
                return RefineStart::AlreadyRunning { buddy_id };
            }
            let review_id = format!("refine-{}", uuid::Uuid::new_v4());
            let job = Job { review_id: review_id.clone(), buddy_id: buddy_id.clone(), workspace_id, subject: Subject::Refine };
            let state = state.clone();
            tokio::spawn(async move {
                let buddy = job.buddy_id.clone();
                let receipt = match SLOTS.acquire().await {
                    Ok(_slot) => Some(review(&state, &job).await),
                    Err(_) => None,
                };
                if let Some(receipt) = receipt {
                    record(&state, &receipt).await;
                }
                REFINING.lock().unwrap_or_else(|e| e.into_inner()).remove(&buddy);
            });
            RefineStart::Started { buddy_id, review_id }
        })
        .collect()
}

fn chars(doc: Option<&Doc>) -> usize {
    doc.map_or(0, |d| d.content.chars().count())
}

async fn buddy_state(state: &AppState, job: &Job) -> Result<BuddyState, String> {
    let (buddy_id, workspace_id) = (job.buddy_id.clone(), job.workspace_id.clone());
    state.buddies_read(move |s| read_buddy_state(s, &buddy_id, &workspace_id)).await.map_err(|e| e.to_string())?
}

/// One review: the ladder over the Buddy's state and its subject.
async fn review(state: &AppState, job: &Job) -> Receipt {
    let (conversation_id, attempt_id, mode) = match &job.subject {
        Subject::Turn { conversation_id, attempt_id } => (Some(conversation_id.clone()), Some(attempt_id.clone()), "turn"),
        Subject::Refine => (None, None, "refine"),
    };
    let mut receipt = Receipt {
        id: job.review_id.clone(),
        mode,
        status: Status::Skipped,
        buddy_id: job.buddy_id.clone(),
        workspace_id: job.workspace_id.clone(),
        conversation_id,
        attempt_id,
        model: "none".into(),
        fallback_from: None,
        writes: Writes::default(),
        characters: Characters::default(),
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
        Subject::Refine => (Vec::new(), recent_notes(&root).await, recent_commits(&root).await, MEMORY_REFINE_TIMEOUT_MS),
    };
    let Some(addr) = *state.mcp_addr.read().await else {
        return skip(receipt, "the Buddy MCP endpoint is not listening".into());
    };
    let subject = match &job.subject {
        Subject::Turn { conversation_id, .. } => ReviewSubject::Turn { conversation_id, messages: &messages },
        Subject::Refine => ReviewSubject::Refine { notes: &notes, commits: &commits },
    };
    let prompt = policy::memory_review_prompt(&ReviewSources {
        buddy: &before.buddy,
        soul: before.soul.as_ref(),
        working: before.working.as_ref(),
        long_term: before.long_term.as_ref(),
        tasks: &before.tasks,
        subject,
    });
    let url = format!("http://127.0.0.1:{}/mcp", addr.port());
    let mut report = None;
    for (index, rung) in MEMORY_REVIEW_MODELS.iter().enumerate() {
        // One grant per rung: a killed process can never reach the next rung's tools.
        let usage = Arc::new(ReviewerUsage::default());
        let grant = state.grants.issue(TurnGrantRole::Reviewer {
            buddy_id: job.buddy_id.clone(),
            workspace_id: job.workspace_id.clone(),
            review: format!("{}#{index}", job.review_id),
            usage: Arc::clone(&usage),
        });
        let effort = match job.subject {
            Subject::Turn { .. } => rung.effort,
            Subject::Refine => rung.effort.map(|_| "medium"),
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
            prompt.clone(),
            Duration::from_millis(timeout),
            scope,
        )
        .await
        .map_err(|e| e.to_string());
        state.grants.revoke(&grant.token);
        let judged = verdict(answer.as_deref().map_err(Clone::clone), &usage);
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
    match report {
        Some(text) => {
            receipt.status = Status::Complete;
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

/// Append the receipt and log it. A review whose every rung failed is an error-journal entry.
async fn record(state: &AppState, receipt: &Receipt) {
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
    if let Err(error) = state.buddies_write(move |s| s.append_event(&actor, input)).await {
        tracing::warn!(review = %receipt.id, %error, "[memory-review] receipt failed");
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
