//! Shared server state (`AppState`) passed to all Axum handlers, WS hub, MCP server, and runner.

use crate::auth::AuthRuntime;
use crate::buddies_mcp::GrantStore;
use crate::config::ServerConfig;
use crate::conversations::ConversationManager;
use crate::error::{ApiError, ApiResult};
use crate::events::EventBus;
use serde_json::Value;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use tokio::sync::{Notify, RwLock};
use unleashd_buddies::Database;
use unleashd_ingest::records::store::Records;
use unleashd_ingest::store::Reader as IngestReader;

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
    pub error_journal: Arc<Mutex<crate::error_journal::ErrorJournal>>,
    pub mcp_addr: Arc<RwLock<Option<SocketAddr>>>,
    pub upstream: Arc<crate::upstream::Upstream>,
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

    /// Ids of every archived Buddy, across workspaces: their conversations stay stored but are
    /// hidden from the list and from deep search.
    pub async fn archived_buddy_ids(&self) -> ApiResult<Vec<String>> {
        self.buddies_read(|store| {
            let mut ids = Vec::new();
            for workspace in store.list_workspaces()? {
                let buddies = store.list_buddies(&workspace.id)?;
                ids.extend(buddies.into_iter().filter(|b| b.status == unleashd_buddies::types::BuddyStatus::Archived).map(|b| b.id));
            }
            Ok(ids)
        })
        .await
    }

    /// Notify the Buddy runner and WebSocket subscribers that Buddy state changed.
    pub fn notify_buddies_changed(&self) {
        self.events.emit_buddy(crate::events::BuddyEvent::Changed);
        self.runner_wake.notify_one();
    }
}
