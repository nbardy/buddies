//! Shared server state (`AppState`) passed to all Axum handlers, WS hub, MCP server, and runner.

use crate::auth::AuthRuntime;
use crate::buddies_mcp::GrantStore;
use crate::config::ServerConfig;
use crate::conversations::ConversationManager;
use crate::error::{ApiError, ApiResult};
use crate::events::EventBus;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use tokio::sync::{Notify, RwLock};
use unleashd_buddies::Database;
use unleashd_ingest::records::store::Records;
use unleashd_ingest::store::Reader as IngestReader;

/// Grouped in-memory + durable error journal entry (port of `error-journal.ts`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ErrorJournalEntry {
    pub fingerprint: String,
    pub source: String,
    pub message: String,
    pub count: u64,
    #[serde(rename = "firstSeenAt")]
    pub first_seen_at: String,
    #[serde(rename = "lastSeenAt")]
    pub last_seen_at: String,
    pub acknowledged: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub details: Option<Value>,
}

#[derive(Default)]
pub struct ErrorJournal {
    pub entries: HashMap<String, ErrorJournalEntry>,
}

impl ErrorJournal {
    pub fn record(&mut self, source: &str, message: &str, details: Option<Value>) -> ErrorJournalEntry {
        let now = chrono::Utc::now().to_rfc3339();
        let fp = format!("{source}:{}", &message.chars().take(120).collect::<String>());
        let entry = self.entries.entry(fp.clone()).or_insert_with(|| ErrorJournalEntry {
            fingerprint: fp,
            source: source.to_string(),
            message: message.to_string(),
            count: 0,
            first_seen_at: now.clone(),
            last_seen_at: now.clone(),
            acknowledged: false,
            details: details.clone(),
        });
        entry.count += 1;
        entry.last_seen_at = now;
        entry.acknowledged = false;
        if details.is_some() {
            entry.details = details;
        }
        entry.clone()
    }

    pub fn acknowledge(&mut self, fingerprint: &str) -> bool {
        if let Some(entry) = self.entries.get_mut(fingerprint) {
            entry.acknowledged = true;
            true
        } else {
            false
        }
    }

    pub fn list(&self) -> Vec<ErrorJournalEntry> {
        let mut out: Vec<_> = self.entries.values().cloned().collect();
        out.sort_by(|a, b| b.last_seen_at.cmp(&a.last_seen_at));
        out
    }
}

pub struct StateInner {
    pub config: ServerConfig,
    pub auth: Arc<AuthRuntime>,
    pub buddies: Arc<Database>,
    pub ingest_reader: Arc<Mutex<IngestReader>>,
    pub records: Arc<Mutex<Records>>,
    pub attempts: Arc<Mutex<rusqlite::Connection>>,
    pub events: Arc<EventBus>,
    pub grants: Arc<GrantStore>,
    pub conversations: Arc<ConversationManager>,
    pub settings: Arc<RwLock<Value>>,
    pub error_journal: Arc<Mutex<ErrorJournal>>,
    pub mcp_addr: Arc<RwLock<Option<SocketAddr>>>,
    pub runner_wake: Arc<Notify>,
}

#[derive(Clone)]
pub struct AppState(pub Arc<StateInner>);

impl std::ops::Deref for AppState {
    type Target = StateInner;
    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl AppState {
    /// Run a read closure against the pooled `unleashd-buddies` WAL readers on a blocking thread.
    pub async fn buddies_read<T, F>(&self, f: F) -> ApiResult<T>
    where
        T: Send + 'static,
        F: FnOnce(&unleashd_buddies::Store) -> unleashd_buddies::Result<T> + Send + 'static,
    {
        let db = self.buddies.clone();
        tokio::task::spawn_blocking(move || db.read(f))
            .await?
            .map_err(ApiError::from)
    }

    /// Run a write closure against the single `unleashd-buddies` WAL writer on a blocking thread.
    pub async fn buddies_write<T, F>(&self, f: F) -> ApiResult<T>
    where
        T: Send + 'static,
        F: FnOnce(&mut unleashd_buddies::Store) -> unleashd_buddies::Result<T> + Send + 'static,
    {
        let db = self.buddies.clone();
        tokio::task::spawn_blocking(move || db.write(f))
            .await?
            .map_err(ApiError::from)
    }

    /// Notify the Buddy runner and WebSocket subscribers that Buddy state changed.
    pub fn notify_buddies_changed(&self) {
        self.events.emit_buddy(crate::events::BuddyEvent::Changed);
        self.runner_wake.notify_one();
    }
}
