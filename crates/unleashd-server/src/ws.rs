//! Protocol v4 WebSocket (port of `server/src/transport/conversation-websocket.ts`).
//!
//! One socket = a writer task (bus frames + this socket's replies, in order) and a reader loop
//! that parses `ClientMessage` and answers correlated commands with one `ack`.

use crate::conversations::{CommandError, CommandReply, ConfigPatch, CreateConversation, WireEncodedRows};
use crate::events::{PROTOCOL_MISMATCH_CLOSE_CODE, PROTOCOL_VERSION, RowCursor};
use crate::state::AppState;
use axum::Router;
use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Query, State};
use axum::response::Response;
use axum::routing::get;
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, mpsc};

/// `ClientMessageSchema` (shared/src/index.ts).
#[derive(Debug, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum ClientMessage {
    CreateConversation(CreateConversation),
    SetConversationConfig { command_id: String, conversation_id: String, expected_revision: i64, patch: ConfigPatch },
    StopConversation { conversation_id: String },
    DeleteConversation { conversation_id: String },
    SetConversationDone { conversation_id: String, done: bool },
    QueueMessage { command_id: String, conversation_id: String, content: String },
    InterruptAndSend { command_id: String, conversation_id: String, content: String },
    CancelQueuedMessage { conversation_id: String, message_id: String },
    ClearQueue { conversation_id: String },
    PromoteQueuedMessage { conversation_id: String, message_id: String },
}

#[derive(Debug, Deserialize)]
struct WsQuery {
    protocol: Option<String>,
    limit: Option<String>,
}

/// The protocol a socket's upgrade URL names; anything but v4 (or none: pre-v3 code) is closed.
fn protocol_matches(query: &WsQuery) -> bool {
    query.protocol.as_deref().and_then(|p| p.parse::<u32>().ok()) == Some(PROTOCOL_VERSION)
}

async fn upgrade(ws: WebSocketUpgrade, Query(query): Query<WsQuery>, State(state): State<AppState>) -> Response {
    let matches = protocol_matches(&query);
    let limit = query.limit.as_deref().and_then(|v| v.parse::<usize>().ok()).filter(|&n| n > 0);
    ws.on_upgrade(move |socket| async move {
        if matches {
            session(socket, state, limit).await;
        } else {
            close_mismatch(socket).await;
        }
    })
}

/// Another protocol cannot read these frames: a typed close, not a list that stops updating.
async fn close_mismatch(mut socket: WebSocket) {
    let frame = CloseFrame { code: PROTOCOL_MISMATCH_CLOSE_CODE, reason: format!("protocol {PROTOCOL_VERSION}").into() };
    let _ = socket.send(Message::Close(Some(frame))).await;
}

#[derive(Serialize)]
struct HelloProtocol {
    version: u32,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct HelloFrame<'a> {
    r#type: &'static str,
    protocol: HelloProtocol,
    default_cwd: std::borrow::Cow<'a, str>,
    loading: bool,
    archived_buddy_ids: &'a [String],
    total_rows: usize,
    has_more: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    next_cursor: Option<&'a RowCursor>,
    #[serde(flatten)]
    encoded: WireEncodedRows<'a>,
}

async fn hello(state: &AppState, limit: Option<usize>) -> String {
    let archived = state.archived_buddy_ids().await.unwrap_or_else(|error| {
        tracing::warn!(%error, "archived Buddy ids unavailable for hello");
        Vec::new()
    });
    let archived_set: HashSet<String> = archived.iter().cloned().collect();
    let slice = state.conversations.hello_rows(limit, &archived_set).await;
    let frame = HelloFrame {
        r#type: "hello",
        protocol: HelloProtocol { version: PROTOCOL_VERSION },
        default_cwd: state.config.default_cwd.to_string_lossy(),
        loading: slice.loading,
        archived_buddy_ids: &archived,
        total_rows: slice.total_rows,
        has_more: slice.has_more,
        next_cursor: slice.next_cursor.as_ref(),
        encoded: slice.encoded_rows(),
    };
    serde_json::to_string(&frame).expect("HelloFrame serializes")
}

/// A frame at or above this size goes out gzipped as ONE binary frame (the client inflates it with
/// `DecompressionStream`). Fix-guard: axum's tungstenite has no permessage-deflate, so the 729 KB
/// hello was sent raw on every connect (the Node server deflated it to ~180 KB); gzip is 4.8x
/// smaller on it. Guard: `ws::tests::big_hello_is_gzipped`.
const GZIP_FRAME_MIN_BYTES: usize = 16 * 1024;

fn gzip_text(text: String) -> Message {
    use std::io::Write;
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    match encoder.write_all(text.as_bytes()).and_then(|()| encoder.finish()) {
        Ok(bytes) => Message::Binary(bytes.into()),
        Err(_) => Message::Text(text.into()),
    }
}

#[cfg(test)]
fn gzip_if_big(text: String) -> Message {
    if text.len() < GZIP_FRAME_MIN_BYTES {
        return Message::Text(text.into());
    }
    gzip_text(text)
}

async fn ws_frame(text: String) -> Option<Message> {
    if text.len() < GZIP_FRAME_MIN_BYTES {
        return Some(Message::Text(text.into()));
    }
    tokio::task::spawn_blocking(move || gzip_text(text)).await.ok()
}

/// Ping every interval; a peer that has not answered since the last ping is dropped, so a
/// half-open socket (a slept laptop, a dead link behind a proxy) closes and the client reconnects
/// from a fresh `hello`. Fix-guard: the Rust port never pinged, so a half-open peer held its
/// session task and bus subscription until the OS gave up on the TCP connection (hours).
/// Guard: `tests/websocket.rs` `a_half_open_peer_is_dropped_and_a_responsive_one_kept`.
const LIVENESS_INTERVAL_MS: u64 = 20_000;

/// `UNLEASHD_WS_LIVENESS_MS` overrides the interval so the guard runs in milliseconds.
fn liveness_interval() -> Duration {
    let ms = std::env::var("UNLEASHD_WS_LIVENESS_MS").ok().and_then(|v| v.parse::<u64>().ok()).filter(|ms| *ms > 0);
    Duration::from_millis(ms.unwrap_or(LIVENESS_INTERVAL_MS))
}

async fn session(socket: WebSocket, state: AppState, limit: Option<usize>) {
    let (mut sink, mut stream) = socket.split();
    // Subscribe before `hello` is built, so no change between the two is lost.
    let mut bus = state.events.subscribe_ws();
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<String>();
    // The hello goes first, straight to the sink, so a bus frame can never overtake it.
    let Some(first) = ws_frame(hello(&state, limit).await).await else {
        return;
    };
    if sink.send(first).await.is_err() {
        return;
    }
    // Any frame from the peer proves it is alive; the reader sets this, the writer's tick reads it.
    let alive = Arc::new(AtomicBool::new(true));
    let writer_alive = Arc::clone(&alive);
    let interval = liveness_interval();
    // The writer's end (a missed pong, a lagged bus) must end the SESSION, or the reader waits on a
    // peer that will never speak and the TCP connection is never dropped. Fix-guard: dropping the
    // sender wakes the reader's select; the in-flight command is never cancelled, only the wait.
    let (gone_tx, mut gone_rx) = tokio::sync::oneshot::channel::<()>();
    let writer = tokio::spawn(async move {
        let _gone = gone_tx;
        let mut tick = tokio::time::interval_at(tokio::time::Instant::now() + interval, interval);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut last_tick = Instant::now();
        loop {
            let text = tokio::select! {
                _ = tick.tick() => {
                    // A live peer can miss a pong when this process stalled (a late tick: its
                    // pong is queued unread behind us); a half-open socket shows no stall.
                    let late = last_tick.elapsed() > interval.mul_f64(1.5);
                    last_tick = Instant::now();
                    if !writer_alive.swap(false, Ordering::AcqRel) && !late {
                        break;
                    }
                    if sink.send(Message::Ping(axum::body::Bytes::new())).await.is_err() {
                        break;
                    }
                    continue;
                }
                own = out_rx.recv() => match own { Some(text) => text, None => break },
                shared = bus.recv() => match shared {
                    Ok(text) => text,
                    // A lagged socket missed frames it cannot rebuild: close it, and the
                    // client's reconnect starts from a fresh `hello`.
                    Err(broadcast::error::RecvError::Lagged(_)) | Err(broadcast::error::RecvError::Closed) => break,
                },
            };
            let Some(frame) = ws_frame(text).await else { break };
            if sink.send(frame).await.is_err() {
                break;
            }
        }
        // A half-open peer may never drain the close frame: bounded, then the socket is dropped.
        let _ = tokio::time::timeout(Duration::from_secs(2), sink.close()).await;
    });
    loop {
        let message = tokio::select! {
            next = stream.next() => match next {
                Some(Ok(message)) => message,
                _ => break,
            },
            _ = &mut gone_rx => break,
        };
        alive.store(true, Ordering::Release);
        match message {
            Message::Text(text) => {
                if let Some(reply) = handle(&state, text.as_str()).await
                    && out_tx.send(reply).is_err()
                {
                    break;
                }
            }
            Message::Close(_) => break,
            Message::Binary(_) | Message::Ping(_) | Message::Pong(_) => {}
        }
    }
    drop(out_tx);
    writer.abort();
}

fn ack(command_id: &str, result: Value) -> String {
    json!({ "type": "ack", "commandId": command_id, "result": result }).to_string()
}

fn rejected(command_id: &str, conversation_id: Option<&str>, error: &CommandError) -> String {
    ack(command_id, json!({ "t": "rejected", "conversationId": conversation_id, "error": error }))
}

/// `ErrorMessageSchema`: a malformed frame from THIS socket. It goes to this socket only (the
/// client rejects its pending sends on it), so it is not a bus `ServerFrame`.
fn protocol_error(message: String) -> String {
    json!({ "type": "error", "message": message }).to_string()
}

/// The correlation of a command: (commandId, conversationId), read before full parsing so an
/// invalid command is still rejected under its own id.
fn correlation(raw: &Value) -> (Option<String>, Option<String>) {
    let field = |key: &str| raw.get(key).and_then(Value::as_str).filter(|v| !v.is_empty()).map(str::to_owned);
    (field("commandId"), field("conversationId"))
}

/// Handle one inbound text frame; the returned frame goes to this socket only.
async fn handle(state: &AppState, text: &str) -> Option<String> {
    let raw: Value = match serde_json::from_str(text) {
        Ok(raw) => raw,
        Err(error) => return Some(protocol_error(format!("Invalid JSON: {error}"))),
    };
    let (command_id, conversation_id) = correlation(&raw);
    let result = match serde_json::from_value::<ClientMessage>(raw) {
        Ok(message) => dispatch(state, message).await,
        Err(error) => Err(CommandError::new("invalid_message", format!("Invalid message: {error}"))),
    };
    match (command_id, result) {
        (Some(id), Ok(CommandReply::Created(rows))) => Some(ack(&id, json!({ "t": "created", "rows": rows }))),
        (Some(id), Ok(CommandReply::Accepted)) => Some(ack(&id, json!({ "t": "accepted" }))),
        (_, Ok(_)) => None,
        (Some(id), Err(error)) => Some(rejected(&id, conversation_id.as_deref(), &error)),
        (None, Err(error)) => Some(protocol_error(error.message)),
    }
}

async fn dispatch(state: &AppState, message: ClientMessage) -> Result<CommandReply, CommandError> {
    let conversations = &state.conversations;
    let nonempty = |content: &str| match content.is_empty() {
        true => Err(CommandError::new("invalid_message", "content must not be empty")),
        false => Ok(()),
    };
    match message {
        ClientMessage::CreateConversation(cmd) => conversations.create_conversation(cmd).await,
        ClientMessage::SetConversationConfig { command_id, conversation_id, expected_revision, patch } => {
            conversations.set_conversation_config(&command_id, &conversation_id, expected_revision, patch).await
        }
        ClientMessage::StopConversation { conversation_id } => {
            conversations.stop_conversation(&conversation_id).await?;
            Ok(CommandReply::Silent)
        }
        ClientMessage::DeleteConversation { conversation_id } => conversations.delete_conversation(&conversation_id).await,
        ClientMessage::SetConversationDone { conversation_id, done } => conversations.set_conversation_done(&conversation_id, done).await,
        ClientMessage::QueueMessage { conversation_id, content, .. } => {
            nonempty(&content)?;
            conversations.queue_message(&conversation_id, content, false).await
        }
        ClientMessage::InterruptAndSend { conversation_id, content, .. } => {
            nonempty(&content)?;
            conversations.queue_message(&conversation_id, content, true).await
        }
        ClientMessage::CancelQueuedMessage { conversation_id, message_id } => {
            conversations.cancel_queued_message(&conversation_id, &message_id).await
        }
        ClientMessage::ClearQueue { conversation_id } => conversations.clear_queue(&conversation_id).await,
        ClientMessage::PromoteQueuedMessage { conversation_id, message_id } => {
            conversations.promote_queued_message(&conversation_id, &message_id).await
        }
    }
}

pub fn router() -> Router<AppState> {
    Router::new().route("/ws", get(upgrade))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;

    fn parse(value: Value) -> ClientMessage {
        serde_json::from_value(value).expect("valid client message")
    }

    #[test]
    fn protocol_must_name_v4() {
        let query = |p: Option<&str>| WsQuery { protocol: p.map(str::to_owned), limit: None };
        assert!(protocol_matches(&query(Some("4"))));
        assert!(!protocol_matches(&query(Some("3"))));
        assert!(!protocol_matches(&query(Some("four"))));
        assert!(!protocol_matches(&query(None)), "pre-v3 code names no protocol");
    }

    #[test]
    fn create_conversation_parses_camel_case_fields_and_kinds() {
        let message = parse(json!({
            "type": "create_conversation",
            "commandId": "cmd1",
            "conversationId": "c1",
            "workingDirectory": "/tmp",
            "config": { "provider": "claude", "model": { "mode": "default" }, "reasoning": { "mode": "disabled" } },
            "initialMessage": "hi",
            "kind": { "t": "fork", "from": "c0" },
        }));
        let ClientMessage::CreateConversation(cmd) = message else { panic!("wrong variant") };
        assert_eq!((cmd.command_id.as_str(), cmd.initial_message.as_deref()), ("cmd1", Some("hi")));
        assert!(matches!(cmd.kind, crate::conversations::CreateKind::Fork { ref from } if from == "c0"));
    }

    #[test]
    fn config_and_queue_commands_parse() {
        let message = parse(json!({
            "type": "set_conversation_config", "commandId": "k", "conversationId": "c1", "expectedRevision": 3,
            "patch": { "kind": "set_model", "model": { "mode": "explicit", "modelId": "opus" } },
        }));
        assert!(matches!(message, ClientMessage::SetConversationConfig { expected_revision: 3, patch: ConfigPatch::SetModel { .. }, .. }));
        let message = parse(json!({ "type": "promote_queued_message", "conversationId": "c1", "messageId": "m1" }));
        assert!(matches!(message, ClientMessage::PromoteQueuedMessage { ref message_id, .. } if message_id == "m1"));
        assert!(serde_json::from_value::<ClientMessage>(json!({ "type": "init" })).is_err());
    }

    #[test]
    fn rejection_carries_correlation() {
        let (command, conversation) = correlation(&json!({ "type": "queue_message", "commandId": "k", "conversationId": "c1" }));
        let frame: Value = serde_json::from_str(&rejected(
            command.as_deref().unwrap(),
            conversation.as_deref(),
            &CommandError::new("conversation_not_found", "gone"),
        ))
        .unwrap();
        assert_eq!(
            frame,
            json!({ "type": "ack", "commandId": "k", "result": {
                "t": "rejected", "conversationId": "c1", "error": { "code": "conversation_not_found", "message": "gone" },
            }})
        );
    }

    #[test]
    fn big_hello_is_gzipped() {
        let text = format!("{{\"rows\":\"{}\"}}", "x".repeat(100_000));
        let Message::Binary(bytes) = gzip_if_big(text.clone()) else { panic!("big frame stays text") };
        assert!(bytes.len() < text.len() / 10);
        let mut back = String::new();
        flate2::read::GzDecoder::new(&bytes[..]).read_to_string(&mut back).unwrap();
        assert_eq!(back, text);
        assert!(matches!(gzip_if_big("{}".into()), Message::Text(_)));
    }
}
