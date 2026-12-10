//! Conversation manager, ingest watcher bridge, and `/api/conversations/*` routes (owned by Worker R2).

use crate::config::ServerConfig;
use crate::error::ApiResult;
use crate::events::EventBus;
use crate::state::AppState;
use axum::Router;
use serde_json::Value;
use std::sync::{Arc, Mutex};
use unleashd_ingest::records::store::Records;
use unleashd_ingest::store::Reader as IngestReader;

pub struct ConversationManager {
    pub config: ServerConfig,
    pub events: Arc<EventBus>,
    pub records: Arc<Mutex<Records>>,
    pub ingest_reader: Arc<Mutex<IngestReader>>,
    pub attempts: Arc<Mutex<rusqlite::Connection>>,
}

impl ConversationManager {
    pub fn new(
        config: ServerConfig,
        events: Arc<EventBus>,
        records: Arc<Mutex<Records>>,
        ingest_reader: Arc<Mutex<IngestReader>>,
        attempts: Arc<Mutex<rusqlite::Connection>>,
    ) -> Self {
        Self { config, events, records, ingest_reader, attempts }
    }

    pub async fn create_builder_conversation(
        &self,
        _working_directory: Option<String>,
    ) -> ApiResult<String> {
        Ok(uuid::Uuid::new_v4().to_string())
    }

    pub async fn dispatch_buddy_turn(
        &self,
        _conversation_id: &str,
        _prompt: &str,
        _max_runtime_ms: u64,
        _mcp_bearer: Option<String>,
    ) -> ApiResult<Value> {
        Ok(serde_json::json!({ "status": "stub" }))
    }

    pub async fn stop_conversation(&self, _conversation_id: &str) -> ApiResult<bool> {
        Ok(false)
    }

    pub async fn tail_messages(&self, _conversation_id: &str, _limit: usize) -> ApiResult<Vec<Value>> {
        Ok(Vec::new())
    }
}

pub fn router() -> Router<AppState> {
    Router::new()
}

pub fn spawn_ingest_watcher(_state: AppState) {}
