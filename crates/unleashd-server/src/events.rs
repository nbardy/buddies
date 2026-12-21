//! Server-wide event bus: WebSocket protocol v4 frames + internal Buddy wake/change events.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::broadcast;
use unleashd_buddies::types::{Channel, Post};

/// Protocol v4 wire constants (must stay in lockstep with `shared/src/index.ts`).
pub const PROTOCOL_VERSION: u32 = 4;
pub const PROTOCOL_MISMATCH_CLOSE_CODE: u16 = 4426;

/// Which thread roots a `channel_changed` invalidation touched.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, schemars::JsonSchema)]
#[serde(untagged)]
pub enum ChannelThreads {
    All(AllTag),
    Ids(Vec<String>),
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, schemars::JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum AllTag {
    All,
}

impl ChannelThreads {
    pub fn all() -> Self {
        Self::All(AllTag::All)
    }

    pub fn none() -> Self {
        Self::Ids(Vec::new())
    }

    pub fn one(root_id: impl Into<String>) -> Self {
        Self::Ids(vec![root_id.into()])
    }
}

/// Pagination cursor for newest-first conversation rows (`activity_at DESC, id DESC`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RowCursor {
    pub activity_at: f64,
    pub id: String,
}

/// Outbound server → client WS protocol v4 frames that every socket receives.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ServerFrame {
    Rows(Value),
    Removed {
        ids: Vec<String>,
    },
    Ready {
        #[serde(rename = "conversationIds")]
        conversation_ids: Vec<String>,
        #[serde(rename = "totalRows", skip_serializing_if = "Option::is_none")]
        total_rows: Option<usize>,
        #[serde(rename = "hasMore", default)]
        has_more: bool,
        #[serde(rename = "nextCursor", skip_serializing_if = "Option::is_none")]
        next_cursor: Option<RowCursor>,
    },
    Patch {
        id: String,
        patch: Value,
    },
    Message {
        #[serde(rename = "conversationId")]
        conversation_id: String,
        role: String,
        body: Value,
    },
    Chunk {
        #[serde(rename = "conversationId")]
        conversation_id: String,
        text: String,
    },
    MessageComplete {
        #[serde(rename = "conversationId")]
        conversation_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    // No `error` variant: `error` is the per-socket protocol-error reply (`ws::protocol_error`).
    // Fix-guard: the port broadcast it for every failed turn, and every client's `handleError`
    // rejected ALL its in-flight sends with another conversation's failure text. A turn's end is
    // `message_complete` plus its `attempt` patch and system message. Guard:
    // conversations::tests::a_failed_turn_is_a_scoped_attempt_not_a_broadcast_error.
}

// Pattern: one-type-source (docs/patterns.md#one-type-source)
/// The Buddy frames every socket receives, beside `ServerFrame`. They are the wire type: the
/// client's `buddy_archived`, `buddies_changed` and `channel_changed` schemas are generated from
/// this enum (crates/unleashd-wire).
#[derive(Debug, Clone, Serialize, schemars::JsonSchema)]
#[serde(tag = "type", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum BuddyFrame {
    BuddyArchived {
        buddy_id: String,
    },
    /// Debounced: some Buddy state was written; clients refresh their cached Buddy views.
    BuddiesChanged,
    /// One channel's posts or responders changed. `threads` defaults to `all` for a frame from a
    /// not-yet-reloaded backend that predates it: a wider, still correct invalidation.
    ChannelChanged {
        channel_id: String,
        #[serde(default = "ChannelThreads::all")]
        threads: ChannelThreads,
    },
}

/// Internal Buddy domain events for runner wake-on-write and follow-thread listeners.
#[derive(Debug, Clone)]
pub enum BuddyEvent {
    Changed,
    Posted { post: Post, channel: Channel },
    BuddyArchived { buddy_id: String },
    ChannelChanged { channel_id: String, threads: ChannelThreads },
}

pub struct EventBus {
    ws_tx: broadcast::Sender<String>,
    buddy_tx: broadcast::Sender<BuddyEvent>,
}

impl EventBus {
    pub fn new() -> Self {
        let (ws_tx, _) = broadcast::channel(2048);
        let (buddy_tx, _) = broadcast::channel(1024);
        Self { ws_tx, buddy_tx }
    }

    pub fn subscribe_ws(&self) -> broadcast::Receiver<String> {
        self.ws_tx.subscribe()
    }

    pub fn subscribe_buddies(&self) -> broadcast::Receiver<BuddyEvent> {
        self.buddy_tx.subscribe()
    }

    pub fn broadcast_frame(&self, frame: &impl Serialize) {
        if let Ok(json) = serde_json::to_string(frame) {
            let _ = self.ws_tx.send(json);
        }
    }

    pub fn broadcast_raw(&self, json: String) {
        let _ = self.ws_tx.send(json);
    }

    pub fn emit_buddy(&self, event: BuddyEvent) {
        match &event {
            BuddyEvent::Changed => self.broadcast_frame(&BuddyFrame::BuddiesChanged),
            BuddyEvent::BuddyArchived { buddy_id } => {
                self.broadcast_frame(&BuddyFrame::BuddyArchived { buddy_id: buddy_id.clone() });
            }
            BuddyEvent::ChannelChanged { channel_id, threads } => {
                self.broadcast_frame(&BuddyFrame::ChannelChanged { channel_id: channel_id.clone(), threads: threads.clone() });
            }
            BuddyEvent::Posted { post, channel } => {
                let threads = post.root_id.as_deref().map(ChannelThreads::one).unwrap_or_else(|| ChannelThreads::one(&post.id));
                self.broadcast_frame(&BuddyFrame::ChannelChanged { channel_id: channel.id.clone(), threads });
            }
        }
        let _ = self.buddy_tx.send(event);
    }
}

impl Default for EventBus {
    fn default() -> Self {
        Self::new()
    }
}
