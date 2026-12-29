//! Request-addressed messages & returns (unified `RunInput::Message`).
//!
//! Every request-scoped message between a request's two endpoints goes through ONE path:
//! - worker = the latest attempt of the request's `post` run (`buddy_id`, `conversation_id`).
//! - parent = `post.return_conversation_id`, stored immutably on the request at creation.
//!
//! Used uniformly for:
//! 1. Parent ↔ worker mid-flight messages (`ChannelRef::Request { request_id, to }`).
//! 2. Worker final answers (`posts::answer` → `deliver_return`).
//! 3. Worker failure notices (`runs::close_request` → `deliver_return`).
//!
//! Because return routing uses `post.return_conversation_id` instead of `thread_read`, spawning
//! workers never subscribes the parent conversation to foreign DM threads. Closing a request
//! cancels queued `to_worker` runs so a finished or stopped worker is never revived.

use crate::deliveries::SHOWN;
use crate::error::{CoreError, Result};
use crate::posts::{NewPost, get_post, write_post};
use crate::runs::{RUN_COLS, cancel_queued, enqueue, run_row};
use crate::store::{collect, now_iso};
use crate::types::*;
use rusqlite::types::Value;
use rusqlite::{OptionalExtension, Transaction, params, params_from_iter};

struct Endpoint {
    buddy_id: String,
    conversation: Option<String>,
}

fn worker(tx: &Transaction, request: &Post) -> Result<Endpoint> {
    let run = tx
        .prepare_cached(&format!("SELECT {RUN_COLS} FROM run WHERE input_kind = 'post' AND input_id = ?1 ORDER BY attempt DESC LIMIT 1"))?
        .query_row([&request.id], run_row)
        .optional()?
        .ok_or_else(|| CoreError::Invalid(format!("request {} has no worker run", request.id)))?;
    Ok(Endpoint { buddy_id: run.buddy_id, conversation: run.conversation_id })
}

fn parent_conversation(tx: &Transaction, request_id: &str) -> Result<Option<String>> {
    Ok(tx
        .prepare_cached("SELECT return_conversation_id FROM post WHERE id = ?1")?
        .query_row([request_id], |r| r.get::<_, Option<String>>(0))
        .optional()?
        .flatten())
}

fn parent(tx: &Transaction, request: &Post) -> Result<Endpoint> {
    match &request.author {
        Actor::Buddy { id } => Ok(Endpoint { buddy_id: id.clone(), conversation: parent_conversation(tx, &request.id)? }),
        Actor::Owner => Err(CoreError::Invalid(format!("request {} is the owner's: reply in its thread instead", request.id))),
    }
}

fn require_awaiting(request: &Post) -> Result<()> {
    match &request.request {
        RequestState::Awaiting => Ok(()),
        other => {
            Err(CoreError::Invalid(format!("request {} is not awaiting ({other:?}): its worker is done; send a new request", request.id)))
        }
    }
}

fn require_plain(input: &PostInput) -> Result<()> {
    let extra: Vec<&str> = [
        (input.kind == PostKind::Request, "kind request"),
        (input.reply_to_id.is_some(), "replyToId"),
        (input.task_id.is_some(), "taskId"),
        (input.run_config.is_some(), "worker"),
        (!input.mentions.is_empty(), "mentions"),
        (input.broadcast, "broadcast"),
    ]
    .into_iter()
    .filter_map(|(set, name)| set.then_some(name))
    .collect();
    match extra.as_slice() {
        [] => Ok(()),
        names => Err(CoreError::Invalid(format!("a request message takes only body, evidence and key; drop {}", names.join(", ")))),
    }
}

/// Writes a mid-flight parent↔worker message and its receipt run (`RunInput::Message`).
pub(crate) fn write(tx: &Transaction, actor: &Actor, request_id: &str, to: RequestEndpoint, input: &PostInput) -> Result<String> {
    require_plain(input)?;
    let request = get_post(tx, request_id)?;
    require_awaiting(&request)?;
    let (from, dest, sender) = match to {
        RequestEndpoint::Worker => (parent(tx, &request)?, worker(tx, &request)?, "parent"),
        RequestEndpoint::Parent => (worker(tx, &request)?, parent(tx, &request)?, "worker"),
    };
    let writes_from_endpoint =
        actor.buddy_id() == Some(from.buddy_id.as_str()) && from.conversation.is_some() && input.from_conversation_id == from.conversation;
    if !writes_from_endpoint {
        return Err(CoreError::Denied(format!("only the {sender} conversation of request {} may message its {}", request.id, to.as_str())));
    }
    let conversation = dest.conversation.ok_or_else(|| {
        CoreError::Invalid(format!("request {}'s {} has no conversation yet (not started); send it once it runs", request.id, to.as_str()))
    })?;
    let channel = crate::posts::get_channel(tx, &request.channel_id)?;
    if channel.archived_at.is_some() {
        return Err(CoreError::Invalid("channel is archived; restore it before posting".into()));
    }
    let id = write_post(
        tx,
        NewPost {
            channel_id: &request.channel_id,
            author: actor.buddy_id(),
            root_id: Some(request.root()),
            reply_to_id: Some(&request.id),
            task_id: request.task_id.as_deref(),
            purpose: input.purpose.as_deref(),
            body: &input.body,
            evidence: &input.evidence,
            conversation_id: input.from_conversation_id.as_deref(),
            ..NewPost::default()
        },
    )?;
    enqueue(
        tx,
        EnqueueInput {
            buddy_id: dest.buddy_id,
            input: RunInput::Message { post_id: id.clone(), to },
            conversation_id: Some(conversation),
            task_id: request.task_id.clone(),
            config: None,
        },
    )?;
    Ok(id)
}

/// Delivers a request's answer or `run_failed` notice back to `request.return_conversation_id`.
/// No return conversation (owner request, or host-spawned expedition request): wakes nobody.
pub(crate) fn deliver_return(tx: &Transaction, request: &Post, post: &Post) -> Result<()> {
    let Actor::Buddy { id: buddy_id } = &request.author else { return Ok(()) };
    let Some(conversation) = parent_conversation(tx, &request.id)? else { return Ok(()) };
    let active: bool = tx
        .prepare_cached("SELECT EXISTS(SELECT 1 FROM buddy WHERE id = ?1 AND status = 'active')")?
        .query_row([buddy_id], |r| r.get(0))?;
    if !active {
        return Ok(());
    }
    enqueue(
        tx,
        EnqueueInput {
            buddy_id: buddy_id.clone(),
            input: RunInput::Message { post_id: post.id.clone(), to: RequestEndpoint::Parent },
            conversation_id: Some(conversation),
            task_id: request.task_id.clone(),
            config: None,
        },
    )?;
    Ok(())
}

/// What a claimed `RunInput::Message` run shows: its own post plus any queued sibling `Message`
/// runs for the same `conversation_id`, oldest first (bounded by `through_ord` on re-compose).
pub(crate) fn compose(tx: &Transaction, run: &Run, post_id: &str) -> Result<Delivery> {
    let RunInput::Message { to, .. } = &run.input else {
        return Err(CoreError::Invalid(format!("run {} is not a message", run.id)));
    };
    let mut messages = vec![AddressedMessage { run_id: run.id.clone(), to: *to, post: get_post(tx, post_id)? }];
    if let Some(conv) = &run.conversation_id {
        for msg in pending(tx, conv)? {
            if msg.run_id != run.id && run.through_ord.as_deref().is_none_or(|cap| msg.post.ord.as_str() <= cap) {
                messages.push(msg);
            }
        }
    }
    messages.sort_by(|a, b| a.post.ord.cmp(&b.post.ord));
    if messages.len() > SHOWN as usize {
        messages.truncate(SHOWN as usize);
    }
    if let Some(newest) = messages.last() {
        tx.prepare_cached("UPDATE run SET through_ord = ?2 WHERE id = ?1 AND through_ord IS NULL")?
            .execute(params![run.id, newest.post.ord])?;
    }
    Ok(Delivery::Messages { messages })
}

/// Called by `mark_executing` for a `Message` run: fences queued sibling `Message` runs for the
/// same `conversation_id` whose post `ord <= run.through_ord` as `consumed`.
pub(crate) fn delivered(tx: &Transaction, run: &Run) -> Result<()> {
    let (Some(conv), Some(through)) = (&run.conversation_id, &run.through_ord) else { return Ok(()) };
    let sibling_ids: Vec<String> = pending(tx, conv)?
        .into_iter()
        .filter(|m| m.run_id != run.id && m.post.ord.as_str() <= through.as_str())
        .map(|m| m.run_id)
        .collect();
    acknowledge(tx, conv, &sibling_ids)?;
    Ok(())
}

/// Request left `awaiting`: cancel queued `to_worker` messages so a finished/stopped worker is
/// never revived. `to_parent` messages still reach the parent.
pub(crate) fn close(tx: &Transaction, request_id: &str) -> Result<()> {
    cancel_queued(
        tx,
        "request_closed",
        Some("its request is no longer awaiting"),
        "input_kind = 'deliver' AND delivery_scope = 'to_worker' AND input_id IN (SELECT id FROM post WHERE reply_to_id = ?2)",
        params![now_iso(), request_id],
    )?;
    Ok(())
}

/// Queued messages for `conversation`, oldest first.
pub(crate) fn pending(tx: &Transaction, conversation_id: &str) -> Result<Vec<AddressedMessage>> {
    let runs = collect(
        tx.prepare_cached(&format!(
            "SELECT {RUN_COLS} FROM run WHERE conversation_id = ?1 AND status = 'queued' AND input_kind = 'deliver'
               AND delivery_scope <> 'thread' ORDER BY created_at, id"
        ))?
        .query_map([conversation_id], run_row)?,
    )?;
    runs.into_iter()
        .map(|run| match run.input {
            RunInput::Message { post_id, to } => Ok(AddressedMessage { run_id: run.id, to, post: get_post(tx, &post_id)? }),
            other => Err(CoreError::Corrupt(format!("run {} has delivery_scope but input {other:?}", run.id))),
        })
        .collect()
}

pub(crate) fn acknowledge(tx: &Transaction, conversation_id: &str, run_ids: &[String]) -> Result<usize> {
    if run_ids.is_empty() {
        return Ok(0);
    }
    let marks = vec!["?"; run_ids.len()].join(",");
    let mut args: Vec<Value> = vec![now_iso().into(), conversation_id.to_string().into()];
    args.extend(run_ids.iter().map(|id| Value::from(id.clone())));
    let sql = format!(
        "UPDATE run SET status = 'cancelled', error_code = 'consumed', error = 'shown at a tool boundary', ended_at = ?1
         WHERE status = 'queued' AND conversation_id = ?2 AND delivery_scope <> 'thread' AND id IN ({marks})"
    );
    Ok(tx.prepare(&sql)?.execute(params_from_iter(args))?)
}

impl crate::store::Store {
    /// Atomically take and acknowledge all queued request-addressed messages for `conversation_id`.
    pub fn take_pending_messages(&mut self, conversation_id: &str) -> Result<Vec<AddressedMessage>> {
        self.write(|tx| {
            let pending = pending(tx, conversation_id)?;
            if !pending.is_empty() {
                let ids: Vec<String> = pending.iter().map(|m| m.run_id.clone()).collect();
                acknowledge(tx, conversation_id, &ids)?;
            }
            Ok(pending)
        })
    }

    pub fn pending_messages(&mut self, conversation_id: &str) -> Result<Vec<AddressedMessage>> {
        self.write(|tx| pending(tx, conversation_id))
    }

    pub fn acknowledge_messages(&mut self, conversation_id: &str, run_ids: &[String]) -> Result<usize> {
        self.write(|tx| acknowledge(tx, conversation_id, run_ids))
    }
}
