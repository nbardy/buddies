//! Per-thread siloed delivery (2026-12-29 adversarial redesign; Pattern: route-at-send).
//!
//! One law: **1 Thread × 1 Buddy = 1 siloed conversation context.**
//! - `thread_read` is purely a read cursor `(reader, root_id, last_ord)` — never a cross-thread
//!   subscription table. A `Deliver` run (`delivery_scope = 'thread'`) strictly covers ONE thread:
//!   `post.root()`. No query here can ever pull posts from a second thread.
//! - Explicit `@mentions` (any author, minus self), owner 1:1 DM posts, and deterministic owner
//!   thread replies (task owner, direct reply to a Buddy, or sole active Buddy in a public thread)
//!   enqueue a `Deliver` run targeting that thread's deterministic seat (`buddies_channels`).
//! - Worker request returns (answers, failures, parent↔worker messages) live in `messages.rs` via
//!   `post.return_conversation_id` + `RunInput::Message` so spawning workers never subscribes a
//!   conversation to foreign DM threads.
//! - Live mid-turn notifications (`take_steering`) show unread posts of THIS thread on an owner
//!   write or at a Buddy tool boundary without killing thinking or prematurely fencing queued owner posts: at settle
//!   (`settle_steering`), if the turn replied after seeing them (strict monotonic `ord`), `last_ord`
//!   advances and fences them `consumed`; otherwise queued owner posts run as a clean follow-up.

use crate::error::{CoreError, Result};
use crate::posts::{POST_COLS, hydrate_posts, post_row};
use crate::runs::{RUN_COLS, RUN_WITH_ACTIVITY_SQL, WAITING_REASON_SQL, cancel_queued, enqueue, run_row};
use crate::store::{Store, collect, now_iso, require};
use crate::types::*;
use rusqlite::{OptionalExtension, Transaction, params};

/// The most posts one delivery quotes; older unread ones are counted and read with `channel_read`.
pub const SHOWN: i64 = 20;

/// Purposes that never wake anybody (`reply_failed` loop guard, 2026-10-07; expedition
/// `host_command` guard, 2026-11-03).
pub(crate) const WAKES_NOBODY: [&str; 2] = ["reply_failed", "host_command"];

/// `p` is not a request-addressed message (those reach their destination via `messages.rs`).
macro_rules! not_addressed {
    () => {
        "NOT EXISTS (SELECT 1 FROM run m WHERE m.input_kind = 'deliver' AND m.input_id = p.id AND m.delivery_scope <> 'thread')"
    };
}

/// `p` is not reserved for a queued delivery carrying an explicit model/provider pick for `?1`
/// unless `?5` is that run's own trigger post (guard: explicit chip picks are never swallowed).
macro_rules! not_other_pick {
    () => {
        "NOT EXISTS (SELECT 1 FROM run pk WHERE pk.input_kind = 'deliver' AND pk.delivery_scope = 'thread' \
         AND pk.buddy_id = ?1 AND pk.status = 'queued' AND pk.config IS NOT NULL AND pk.input_id = p.id AND p.id IS NOT ?5)"
    };
}

/// Moves `reader`'s cursor in ONE thread forward to `ord` (never back), then fences a Buddy's
/// covered unpicked attempt-1 deliveries in that thread.
pub(crate) fn advance(tx: &Transaction, reader: &Actor, root_id: &str, ord: &str) -> Result<()> {
    tx.prepare_cached(
        "INSERT INTO thread_read (reader, root_id, last_ord, updated_at) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(reader, root_id) DO UPDATE SET last_ord = excluded.last_ord, updated_at = excluded.updated_at
         WHERE excluded.last_ord > thread_read.last_ord",
    )?
    .execute(params![reader.key(), root_id, ord, now_iso()])?;
    match reader {
        Actor::Buddy { id } => fence(tx, id, root_id, ord),
        Actor::Owner => Ok(()),
    }
}

// Pattern: route-at-send (docs/patterns.md#route-at-send)
/// THE READ FENCE: advancing a Buddy's mark in `root_id` settles queued unpicked attempt-1 thread
/// deliveries at or below `through` as `consumed`. Explicit picks (`config IS NOT NULL`) and
/// retries (`attempt > 1`) are never fenced so they always run on their chosen model.
pub(crate) fn fence(tx: &Transaction, buddy_id: &str, root_id: &str, through: &str) -> Result<()> {
    cancel_queued(
        tx,
        "consumed",
        Some("the reader already read it"),
        "input_kind = 'deliver' AND delivery_scope = 'thread' AND buddy_id = ?2 AND attempt = 1 AND config IS NULL
           AND input_id IN (SELECT p.id FROM post p WHERE p.root_id = ?3 AND p.ord <= ?4
                            UNION ALL SELECT p.id FROM post p WHERE p.id = ?3 AND p.ord <= ?4)",
        params![now_iso(), buddy_id, root_id, through],
    )?;
    Ok(())
}

/// Decision K (2026-10-06): posting in `root_id` advances the Buddy's mark through `ord` only when
/// no unseen post by someone else lies between its mark and `ord`. Otherwise the mark stays so
/// those posts remain unread and deliverable.
pub(crate) fn catch_up(tx: &Transaction, reader: &Actor, root_id: &str, ord: &str) -> Result<()> {
    let buddy_id = match reader {
        Actor::Owner => return advance(tx, reader, root_id, ord),
        Actor::Buddy { id } => id,
    };
    let mark = read_mark(tx, buddy_id, root_id)?;
    let unseen: bool = tx
        .prepare_cached(&format!(
            "SELECT EXISTS(SELECT 1 FROM post p WHERE p.root_id = ?2 AND p.ord > ?3 AND p.ord < ?4 AND p.author_id IS NOT ?1 AND {})
                 OR EXISTS(SELECT 1 FROM post p WHERE p.id = ?2 AND p.ord > ?3 AND p.ord < ?4 AND p.author_id IS NOT ?1 AND {})",
            not_addressed!(),
            not_addressed!()
        ))?
        .query_row(params![buddy_id, root_id, mark, ord], |r| r.get(0))?;
    match unseen {
        false => advance(tx, reader, root_id, ord),
        true => Ok(tx
            .prepare_cached(
                "INSERT INTO thread_read (reader, root_id, last_ord, updated_at) VALUES (?1, ?2, '', ?3)
                 ON CONFLICT(reader, root_id) DO NOTHING",
            )?
            .execute(params![buddy_id, root_id, now_iso()])
            .map(|_| ())?),
    }
}

/// Wakes one explicitly mentioned Buddy (or owner DM recipient) in `post`'s thread, carrying any
/// owner mention-chip `config`.
pub(crate) fn wake(tx: &Transaction, channel: &Channel, post: &Post, mention: &Mention) -> Result<()> {
    let wakeable: bool = tx
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM buddy WHERE id = ?1 AND workspace_id = ?2 AND status = 'active')")?
        .query_row(params![mention.buddy_id, channel.workspace_id], |r| r.get(0))?;
    if !wakeable || post.author.buddy_id() == Some(mention.buddy_id.as_str()) {
        return Ok(());
    }
    enqueue(
        tx,
        EnqueueInput {
            buddy_id: mention.buddy_id.clone(),
            input: RunInput::Deliver { post_id: post.id.clone() },
            conversation_id: None,
            task_id: post.task_id.clone(),
            config: mention.config.clone(),
        },
    )
    .map(|_| ())
}

/// Deterministic owner follow-up routing (replaces the ephemeral LLM `<yes>/<no>` follow-up gate):
/// - Never fires for `WAKES_NOBODY`, Buddy-authored posts (no ping-pong), or DMs (handled by `wake`).
/// - Only fires when the owner posted without explicit `@mentions` (`skip` empty).
/// - Task channel: wakes the active task owner.
/// - Public thread reply: wakes the replied-to post's active Buddy (if replying directly to a reply),
///   else the sole active Buddy replying or already heard in this thread. Multi-Buddy threads require `@mention`.
pub(crate) fn implicit_owner_wake(tx: &Transaction, channel: &Channel, post: &Post, skip: &[String]) -> Result<()> {
    if post.author != Actor::Owner
        || !skip.is_empty()
        || post.purpose.as_deref().is_some_and(|p| WAKES_NOBODY.contains(&p))
    {
        return Ok(());
    }
    let target: Option<String> = match &channel.kind {
        ChannelKind::Direct { .. } => None,
        ChannelKind::Task { task_id } => {
            let owner_id = crate::tasks::get_task(tx, task_id)?.owner_id;
            active_buddy(tx, &owner_id, &channel.workspace_id)?.then_some(owner_id)
        }
        ChannelKind::Public { .. } => {
            let Some(root_id) = &post.root_id else { return Ok(()) };
            let replied_buddy = match post.reply_to_id.as_deref() {
                Some(reply_to) if reply_to != root_id => {
                    let parent = crate::posts::get_post(tx, reply_to)?;
                    match parent.author.buddy_id() {
                        Some(id) if active_buddy(tx, id, &channel.workspace_id)? => Some(id.to_string()),
                        _ => None,
                    }
                }
                _ => None,
            };
            match replied_buddy {
                Some(id) => Some(id),
                None => {
                    // Before its first post a running Buddy is already a participant. Otherwise an
                    // untagged correction has no queued backup. Guard: gemini_steers_without_a_tool.
                    let participants = collect(
                        tx.prepare_cached(
                            "SELECT p.author_id FROM post p JOIN buddy b ON b.id = p.author_id
                              WHERE p.root_id = ?1 AND p.author_id IS NOT NULL AND coalesce(p.purpose, '') <> 'reply_failed'
                                AND b.workspace_id = ?2 AND b.status = 'active'
                             UNION
                             SELECT p.author_id FROM post p JOIN buddy b ON b.id = p.author_id
                              WHERE p.id = ?1 AND p.author_id IS NOT NULL AND coalesce(p.purpose, '') <> 'reply_failed'
                                AND b.workspace_id = ?2 AND b.status = 'active'
                             UNION
                             SELECT r.buddy_id FROM run r JOIN post p ON p.id = r.input_id JOIN buddy b ON b.id = r.buddy_id
                              WHERE r.workspace_id = ?2 AND r.status IN ('queued','running','cancel_requested')
                                -- Match the partial run_workspace_live index before narrowing to running.
                                AND r.status = 'running' AND r.input_kind = 'deliver'
                                AND r.delivery_scope = 'thread' AND coalesce(p.root_id, p.id) = ?1 AND b.status = 'active'",
                        )?
                        .query_map(params![root_id, channel.workspace_id], |r| r.get::<_, String>(0))?,
                    )?;
                    (participants.len() == 1).then(|| participants.into_iter().next().unwrap())
                }
            }
        }
    };
    if let Some(buddy_id) = target {
        enqueue(
            tx,
            EnqueueInput {
                buddy_id,
                input: RunInput::Deliver { post_id: post.id.clone() },
                conversation_id: None,
                task_id: post.task_id.clone(),
                config: None,
            },
        )?;
    }
    Ok(())
}

fn active_buddy(tx: &Transaction, buddy_id: &str, workspace_id: &str) -> Result<bool> {
    Ok(tx
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM buddy WHERE id = ?1 AND workspace_id = ?2 AND status = 'active')")?
        .query_row(params![buddy_id, workspace_id], |r| r.get(0))?)
}

fn read_mark(tx: &Transaction, buddy_id: &str, root_id: &str) -> Result<String> {
    Ok(tx
        .prepare_cached("SELECT last_ord FROM thread_read WHERE reader = ?1 AND root_id = ?2")?
        .query_row(params![buddy_id, root_id], |r| r.get::<_, String>(0))
        .optional()?
        .unwrap_or_default())
}

/// What a claimed thread delivery shows: unread posts of THIS thread (`post.root()`) ONLY, newest
/// `SHOWN`, oldest first. Fixes `through_ord` on first compose so an adopted/requeued run never
/// advances past posts that arrived after it started.
pub(crate) fn compose(tx: &Transaction, run: &Run, post: &Post) -> Result<Delivery> {
    let root = post.root();
    let mark = read_mark(tx, &run.buddy_id, root)?;
    // A retried attempt (or an explicit-pick run) always shows its trigger even if already read.
    let forced = (run.attempt > 1 || run.config.is_some()).then_some(post.id.as_str());
    let own_pick = run.config.is_some().then_some(post.id.as_str());
    let cond = concat!(
        "((p.ord > ?3 AND ",
        not_addressed!(),
        " AND ",
        not_other_pick!(),
        " AND (p.author_id IS NOT ?1 OR p.id = ?6)) OR p.id = ?7) AND (?4 IS NULL OR p.ord <= ?4)"
    );
    let args = params![run.buddy_id, root, mark, run.through_ord, own_pick, post.id, forced];
    let mut posts = collect(
        tx.prepare_cached(&format!(
            "SELECT * FROM (
                 SELECT {POST_COLS} FROM post p WHERE p.root_id = ?2 AND {cond}
                 UNION ALL
                 SELECT {POST_COLS} FROM post p WHERE p.id = ?2 AND {cond}
             ) ORDER BY +ord DESC LIMIT {SHOWN}"
        ))?
        .query_map(args, post_row)?,
    )?;
    let total: i64 = tx
        .prepare_cached(&format!(
            "SELECT (SELECT count(*) FROM post p WHERE p.root_id = ?2 AND {cond})
                  + (SELECT count(*) FROM post p WHERE p.id = ?2 AND {cond})"
        ))?
        .query_row(args, |r| r.get(0))?;
    let Some(newest) = posts.first() else { return Ok(Delivery::Consumed) };
    tx.prepare_cached("UPDATE run SET through_ord = ?2 WHERE id = ?1 AND through_ord IS NULL")?.execute(params![run.id, newest.ord])?;
    posts.reverse();
    hydrate_posts(tx, &mut posts)?;
    Ok(Delivery::Posts { unshown: total - posts.len() as i64, posts })
}

/// Called by `mark_executing` for a thread delivery: advances ONLY this thread's read cursor to
/// `through_ord`, fencing covered unpicked deliveries of this thread.
pub(crate) fn delivered(tx: &Transaction, run: &Run, post: &Post) -> Result<()> {
    let Some(through) = &run.through_ord else { return Ok(()) };
    advance(tx, &Actor::Buddy { id: run.buddy_id.clone() }, post.root(), through)
}

fn pick_queued(tx: &Transaction, buddy_id: &str, root_id: &str) -> Result<bool> {
    Ok(tx
        .prepare_cached(
            "SELECT EXISTS(
                 SELECT 1 FROM run d
                  WHERE d.input_kind = 'deliver' AND d.delivery_scope = 'thread' AND d.buddy_id = ?1
                    AND d.status = 'queued' AND d.config IS NOT NULL
                    AND d.input_id IN (SELECT p.id FROM post p WHERE p.root_id = ?2 UNION ALL SELECT ?2)
             )",
        )?
        .query_row(params![buddy_id, root_id], |r| r.get(0))?)
}

fn live_turn(tx: &Transaction, buddy_id: &str, run_id: &str) -> Result<bool> {
    Ok(tx
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM run WHERE id = ?1 AND buddy_id = ?2 AND status = 'running')")?
        .query_row(params![run_id, buddy_id], |r| r.get(0))?)
}

/// Called at `after_settle` when a thread delivery or request turn finishes `Complete`:
/// - If the turn saw live steered posts (`steered_through_ord` / `steered_after_ord`) and then
///   posted in the thread strictly AFTER `steered_after_ord` (monotonic UUIDv7 `ord`), advance
///   `last_ord` to `steered_through_ord` so those handled posts are fenced `consumed`.
/// - If it did NOT post after seeing them: advance only when none of the shown posts were from the
///   owner; any unanswered owner post stays `queued` and runs cleanly as the next turn.
pub(crate) fn settle_steering(tx: &Transaction, run: &Run, post_id: &str) -> Result<()> {
    let (through, after): (Option<String>, Option<String>) = tx
        .prepare_cached("SELECT steered_through_ord, steered_after_ord FROM run WHERE id = ?1")?
        .query_row([&run.id], |r| Ok((r.get(0)?, r.get(1)?)))?;
    let (Some(through), Some(after)) = (through, after) else { return Ok(()) };
    let root = crate::posts::get_post(tx, post_id)?.root().to_string();
    let replied = match &run.conversation_id {
        Some(conv) => replied_after_ord(tx, &root, conv, &after)?,
        None => false,
    };
    if replied {
        return advance(tx, &Actor::Buddy { id: run.buddy_id.clone() }, &root, &through);
    }
    let mark = read_mark(tx, &run.buddy_id, &root)?;
    let owner_unanswered: bool = tx
        .prepare_cached(&format!(
            "SELECT EXISTS(SELECT 1 FROM post p WHERE p.root_id = ?1 AND p.author_id IS NULL AND p.ord > ?2 AND p.ord <= ?3 AND {})
                 OR EXISTS(SELECT 1 FROM post p WHERE p.id = ?1 AND p.author_id IS NULL AND p.ord > ?2 AND p.ord <= ?3 AND {})",
            not_addressed!(),
            not_addressed!()
        ))?
        .query_row(params![root, mark, through], |r| r.get(0))?;
    if !owner_unanswered {
        advance(tx, &Actor::Buddy { id: run.buddy_id.clone() }, &root, &through)?;
    }
    Ok(())
}

/// Indexed check: did `conversation_id` write a non-`reply_failed` post in `root_id` past `ord`?
pub(crate) fn replied_after_ord(tx: &Transaction, root_id: &str, conversation_id: &str, ord: &str) -> Result<bool> {
    Ok(tx
        .prepare_cached(
            "SELECT EXISTS(
                 SELECT 1 FROM post p
                  WHERE p.root_id = ?1 AND p.ord > ?3 AND p.conversation_id = ?2
                    AND coalesce(p.purpose, '') <> 'reply_failed'
             ) OR EXISTS(
                 SELECT 1 FROM post p
                  WHERE p.id = ?1 AND p.ord > ?3 AND p.conversation_id = ?2
                    AND coalesce(p.purpose, '') <> 'reply_failed'
             )",
        )?
        .query_row(params![root_id, conversation_id, ord], |r| r.get(0))?)
}

fn readable_root(tx: &Transaction, actor: &Actor, root_id: &str) -> Result<Post> {
    let root = crate::posts::get_post(tx, root_id)?;
    if let Some(thread) = &root.root_id {
        return Err(CoreError::Invalid(format!("post {} is a reply; its thread is {thread}", root.id)));
    }
    require(tx, actor, Op::ReadChannel, &Subject::Channel { id: root.channel_id.clone() })?;
    Ok(root)
}

fn latest_ord(tx: &Transaction, root: &str) -> Result<String> {
    Ok(tx
        .prepare_cached(
            "SELECT max(ord) FROM (SELECT p.ord FROM post p WHERE p.root_id = ?1 UNION ALL SELECT p.ord FROM post p WHERE p.id = ?1)",
        )?
        .query_row([root], |r| r.get(0))?)
}

// The queued copy is insurance until settle. Once shown it no longer waits for a tool call.
// Both channel views must keep showing explicit picks, retries and unrelated threads.
const NOT_ALREADY_SHOWN: &str = "NOT (r.status = 'queued' AND r.delivery_scope = 'thread' AND r.config IS NULL
    AND r.attempt = 1 AND EXISTS (
        SELECT 1 FROM run live JOIN post trigger_post ON trigger_post.id = live.input_id
         WHERE live.buddy_id = r.buddy_id AND live.status = 'running' AND live.input_kind = 'deliver'
           AND live.delivery_scope = 'thread' AND live.steered_through_ord >= p.ord AND live.steered_after_ord IS NOT NULL
           AND coalesce(trigger_post.root_id,trigger_post.id) = coalesce(p.root_id,p.id)))";

impl Store {
    /// Take one unread page. Both transports share the pick guard and the once-per-run cursor.
    /// Only a reply after delivery can consume an owner post at settle.
    pub fn take_steering(&mut self, actor: &Actor, run_id: &str, root_id: &str, boundary: SteeringBoundary) -> Result<Steering> {
        let Actor::Buddy { id: buddy_id } = actor else {
            return Err(CoreError::Invalid("only a Buddy turn takes live thread notifications".into()));
        };
        let buddy_id = buddy_id.clone();
        self.write(|tx| {
            let root = readable_root(tx, actor, root_id)?;
            if !live_turn(tx, &buddy_id, run_id)? {
                return Ok(Steering::Quiet);
            }
            if pick_queued(tx, &buddy_id, &root.id)? {
                return Ok(Steering::PickQueued);
            }
            let mark = read_mark(tx, &buddy_id, &root.id)?;
            let (shown, pending): (String, bool) = tx
                .prepare_cached("SELECT coalesce(steered_through_ord, ''), noticed_ord IS NOT NULL FROM run WHERE id = ?1")?
                .query_row([run_id], |r| Ok((r.get(0)?, r.get(1)?)))?;
            // Only one page can be in flight on the driver connection. A reconnect after a
            // backend crash may retry an unacknowledged page, never an acknowledged one.
            if pending && boundary == SteeringBoundary::BuddyTool {
                return Ok(Steering::Quiet);
            }
            let floor = shown.max(mark);
            // Only wake on owner input actually routed here. The page still includes intervening
            // posts, because there is just one read cursor for the whole thread.
            if boundary == SteeringBoundary::LivePrompt
                && !tx
                    .prepare_cached(
                        "SELECT EXISTS(SELECT 1 FROM run d JOIN post p ON d.input_id = p.id
                 WHERE d.buddy_id = ?1 AND d.status = 'queued' AND d.input_kind = 'deliver' AND d.delivery_scope = 'thread'
                   AND d.attempt = 1 AND p.author_id IS NULL AND coalesce(p.root_id, p.id) = ?2 AND p.ord > ?3)",
                    )?
                    .query_row(params![buddy_id, root.id, floor], |r| r.get::<_, bool>(0))?
            {
                return Ok(Steering::Quiet);
            }
            let cond = concat!("p.author_id IS NOT ?1 AND p.ord > ?3 AND ", not_addressed!());
            let mut posts = collect(
                tx.prepare_cached(&format!(
                    "SELECT * FROM (
                         SELECT {POST_COLS} FROM post p WHERE p.root_id = ?2 AND {cond}
                         UNION ALL
                         SELECT {POST_COLS} FROM post p WHERE p.id = ?2 AND {cond}
                     ) ORDER BY +ord DESC LIMIT ?4"
                ))?
                .query_map(params![buddy_id, root.id, floor, SHOWN], post_row)?,
            )?;
            let Some(newest) = posts.first() else { return Ok(Steering::Quiet) };
            let total: i64 = tx
                .prepare_cached(&format!(
                    "SELECT (SELECT count(*) FROM post p WHERE p.root_id = ?2 AND {cond})
                          + (SELECT count(*) FROM post p WHERE p.id = ?2 AND {cond})"
                ))?
                .query_row(params![buddy_id, root.id, floor], |r| r.get(0))?;
            // A reply already in flight when the prompt went out must not consume it.
            // Guard: a_live_prompt_needs_acknowledgement_before_a_reply_counts.
            match boundary {
                SteeringBoundary::BuddyTool => tx
                    .prepare_cached("UPDATE run SET steered_through_ord = ?2, steered_after_ord = ?3 WHERE id = ?1")?
                    .execute(params![run_id, newest.ord, latest_ord(tx, &root.id)?])?,
                SteeringBoundary::LivePrompt => {
                    tx.prepare_cached("UPDATE run SET noticed_ord = ?2 WHERE id = ?1")?.execute(params![run_id, newest.ord])?
                }
            };
            posts.reverse();
            hydrate_posts(tx, &mut posts)?;
            Ok(Steering::Taken { unshown: total - posts.len() as i64, posts })
        })
    }

    /// Only acceptance sets the reply boundary. A disconnect releases the page for MCP or
    /// the next run, without erasing an earlier, successful delivery.
    pub fn finish_steering(&mut self, run_id: &str, root: &str, through: &str, result: PromptDelivery) -> Result<()> {
        self.write(|tx| {
            match result {
                PromptDelivery::Accepted => tx
                    .prepare_cached(
                        "UPDATE run SET steered_through_ord = noticed_ord, steered_after_ord = ?3, noticed_ord = NULL
                     WHERE id = ?1 AND noticed_ord = ?2 AND status = 'running'",
                    )?
                    .execute(params![run_id, through, latest_ord(tx, root)?])?,
                PromptDelivery::Disconnected => tx
                    .prepare_cached("UPDATE run SET noticed_ord = NULL WHERE id = ?1 AND noticed_ord = ?2")?
                    .execute(params![run_id, through])?,
            };
            Ok(())
        })
    }

    /// Indexed check for D10/ending: did `conversation_id` post a real reply in `root_id` after `ord`?
    pub fn replied_in_thread(&self, root_id: &str, conversation_id: &str, after_ord: &str) -> Result<bool> {
        Ok(self
            .conn
            .prepare_cached(
                "SELECT EXISTS(
                     SELECT 1 FROM post p
                      WHERE p.root_id = ?1 AND p.ord > ?3 AND p.conversation_id = ?2
                        AND coalesce(p.purpose, '') <> 'reply_failed'
                 ) OR EXISTS(
                     SELECT 1 FROM post p
                      WHERE p.id = ?1 AND p.ord > ?3 AND p.conversation_id = ?2
                        AND coalesce(p.purpose, '') <> 'reply_failed'
                 )",
            )?
            .query_row(params![root_id, conversation_id, after_ord], |r| r.get(0))?)
    }

    /// What the claimed delivery or addressed-message run `run_id` shows.
    pub fn deliver_posts(&mut self, run_id: &str) -> Result<Delivery> {
        self.write(|tx| {
            let run = crate::runs::get_run(tx, run_id)?;
            match &run.input {
                RunInput::Deliver { post_id } => compose(tx, &run, &crate::posts::get_post(tx, post_id)?),
                RunInput::Message { post_id, .. } => crate::messages::compose(tx, &run, post_id),
                other => Err(CoreError::Invalid(format!("run {run_id} is not a delivery: {other:?}"))),
            }
        })
    }

    /// The Buddies replying in a channel: queued/running thread deliveries in `channel_id`, plus
    /// queued/running worker-return deliveries (`to_parent`) whose public receipt lives in `channel_id`.
    pub fn responding(&self, channel_id: &str) -> Result<Vec<Responding>> {
        let Some(workspace_id): Option<String> =
            self.conn.prepare_cached("SELECT workspace_id FROM channel WHERE id = ?1")?.query_row([channel_id], |r| r.get(0)).optional()?
        else {
            return Ok(Vec::new());
        };
        collect(
            self.conn
                .prepare_cached(&format!(
                    "SELECT r.buddy_id, CASE WHEN p.channel_id = ?2 THEN coalesce(p.root_id,p.id) ELSE receipt.root_id END,
                            coalesce(r.started_at, r.created_at), r.status <> 'queued',
                            CASE WHEN r.status = 'queued' THEN ({WAITING_REASON_SQL}) ELSE NULL END,
                            r.conversation_id, r.config IS NOT NULL
                     {RUN_WITH_ACTIVITY_SQL} JOIN post p ON p.id = r.input_id
                     LEFT JOIN worker_launch launch ON launch.request_id = p.reply_to_id
                     LEFT JOIN post receipt ON receipt.id = launch.receipt_id AND receipt.author_id = r.buddy_id
                     WHERE r.workspace_id = ?3 AND r.input_kind = 'deliver'
                       AND r.status IN ('queued','running','cancel_requested') AND {NOT_ALREADY_SHOWN}
                       AND ((r.delivery_scope = 'thread' AND p.channel_id = ?2)
                            OR (r.delivery_scope = 'to_parent' AND receipt.channel_id = ?2))
                     ORDER BY r.created_at"
                ))?
                .query_map(params![now_iso(), channel_id, workspace_id], |r| {
                    let waiting = r
                        .get::<_, Option<String>>(4)?
                        .map(|json| {
                            serde_json::from_str::<RunWaiting>(&json)
                                .map_err(|error| crate::store::corrupt(CoreError::Corrupt(format!("run waiting reason {json:?}: {error}"))))
                        })
                        .transpose()?;
                    Ok(Responding {
                        waiting,
                        buddy_id: r.get(0)?,
                        thread_root_id: r.get(1)?,
                        started_at: r.get(2)?,
                        running: r.get(3)?,
                        conversation_id: r.get(5)?,
                        picked: r.get(6)?,
                    })
                })?,
        )
    }

    /// All Buddies currently replying across every workspace: `(channel_id, Responding)` pairs so
    /// cross-workspace views (All-Projects Threads) show live replying indicators in one query
    /// without fanning out per-channel requests. Worker-return receipts emit an extra entry for
    /// the public/task thread where the launch receipt lives, matching `responding(channel_id)`.
    pub fn responding_all(&self) -> Result<Vec<(String, Responding)>> {
        let rows = collect(
            self.conn
                .prepare_cached(&format!(
                    "SELECT p.channel_id, coalesce(p.root_id, p.id), receipt.channel_id, receipt.root_id,
                            r.buddy_id, coalesce(r.started_at, r.created_at), r.status <> 'queued',
                            CASE WHEN r.status = 'queued' THEN ({WAITING_REASON_SQL}) ELSE NULL END,
                            r.conversation_id, r.config IS NOT NULL
                     FROM workspace
                     CROSS JOIN run r
                     JOIN buddy b ON b.id = r.buddy_id
                     LEFT JOIN (
                         SELECT buddy_id, count(*) AS active
                         FROM run INDEXED BY run_active_buddy
                         WHERE status IN ('running','cancel_requested')
                         GROUP BY buddy_id
                     ) activity ON activity.buddy_id = r.buddy_id
                     JOIN post p ON p.id = r.input_id
                     LEFT JOIN worker_launch launch ON launch.request_id = p.reply_to_id
                     LEFT JOIN post receipt ON receipt.id = launch.receipt_id AND receipt.author_id = r.buddy_id
                     WHERE r.workspace_id = workspace.id AND r.input_kind = 'deliver' AND r.delivery_scope = 'thread'
                       AND r.status IN ('queued','running','cancel_requested') AND {NOT_ALREADY_SHOWN}
                     ORDER BY r.created_at"
                ))?
                .query_map(params![now_iso()], |r| {
                    let waiting = r
                        .get::<_, Option<String>>(7)?
                        .map(|json| {
                            serde_json::from_str::<RunWaiting>(&json)
                                .map_err(|error| crate::store::corrupt(CoreError::Corrupt(format!("run waiting reason {json:?}: {error}"))))
                        })
                        .transpose()?;
                    let channel_id: String = r.get(0)?;
                    let root_id: String = r.get(1)?;
                    let receipt_channel_id: Option<String> = r.get(2)?;
                    let receipt_root_id: Option<String> = r.get(3)?;
                    let base = Responding {
                        waiting,
                        buddy_id: r.get(4)?,
                        thread_root_id: root_id.clone(),
                        started_at: r.get(5)?,
                        running: r.get(6)?,
                        conversation_id: r.get(8)?,
                        picked: r.get(9)?,
                    };
                    Ok((channel_id, receipt_channel_id, receipt_root_id, base))
                })?,
        )?;
        let mut out = Vec::with_capacity(rows.len());
        for (channel_id, receipt_channel_id, receipt_root_id, base) in rows {
            if let (Some(rc), Some(rr)) = (receipt_channel_id, receipt_root_id) {
                if rc != channel_id || rr != base.thread_root_id {
                    let mut receipt_resp = base.clone();
                    receipt_resp.thread_root_id = rr;
                    out.push((rc, receipt_resp));
                }
            }
            out.push((channel_id, base));
        }
        Ok(out)
    }

    /// The owner reruns a reply that failed on another model: the next attempt of the delivery of
    /// `post_id` to `buddy_id` (or a first one, when the failure predates deliveries), in the same
    /// conversation unless the provider changes (a started session cannot change provider; the
    /// host opens a new seat for a run with none). A delivery still queued or running starts
    /// nothing new, so a double click runs once.
    pub fn retry_delivery(&mut self, actor: &Actor, post_id: &str, buddy_id: &str, config: RunConfig) -> Result<Run> {
        self.write(|tx| {
            require(tx, actor, Op::EnqueueRun, &Subject::Buddy { id: buddy_id.to_string() })?;
            let post = crate::posts::get_post(tx, post_id)?;
            let latest = |tx: &Transaction| -> Result<Option<Run>> {
                Ok(tx
                    .prepare_cached(&format!(
                        "SELECT {RUN_COLS} FROM run WHERE input_kind = 'deliver' AND delivery_scope = 'thread' AND input_id = ?1 AND buddy_id = ?2 ORDER BY attempt DESC LIMIT 1"
                    ))?
                    .query_row(params![post_id, buddy_id], run_row)
                    .optional()?)
            };
            let id = match latest(tx)? {
                None => {
                    let mention = Mention { buddy_id: buddy_id.to_string(), config: Some(config) };
                    wake(tx, &crate::posts::get_channel(tx, &post.channel_id)?, &post, &mention)?;
                    return latest(tx)?.ok_or_else(|| CoreError::Invalid(format!("{buddy_id} cannot be woken for post {post_id}")));
                }
                Some(run) if matches!(run.status, RunStatus::Queued | RunStatus::Running | RunStatus::CancelRequested) => return Ok(run),
                Some(run) => {
                    let same_provider = run.config.as_ref().is_some_and(|old| old.provider == config.provider);
                    let conversation = if same_provider { run.conversation_id.clone() } else { None };
                    crate::runs::next_attempt(tx, &run, conversation, Some(&config))?
                }
            };
            crate::runs::get_run(tx, &id)
        })
    }
}
