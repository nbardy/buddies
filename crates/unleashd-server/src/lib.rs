//! Native Rust backend for Unleashd / Buddies (`crates/unleashd-server`).
//!
//! Directly links `unleashd-buddies` and `unleashd-ingest` as pure Rust `rlib` crates (no napi
//! marshaling), serves the HTTP API + protocol v4 WebSocket + loopback Buddy MCP HTTP endpoint +
//! background Buddy runner + static client SPA.

pub mod auth;
pub mod buddies_channels;
pub mod buddies_mcp;
pub mod buddies_mentions;
pub mod buddies_policy;
pub mod buddies_routes;
pub mod buddies_runner;
pub mod catalog;
pub mod config;
pub mod conversations;
pub mod error;
pub mod etag;
pub mod events;
pub mod http_core;
pub mod state;
pub mod turns;
pub mod ws;

use crate::auth::AuthRuntime;
use crate::buddies_mcp::GrantStore;
use crate::config::ServerConfig;
use crate::conversations::ConversationManager;
use crate::error::ApiResult;
use crate::events::EventBus;
use crate::state::{AppState, ErrorJournal, StateInner};
use axum::Router;
use axum::middleware;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use tokio::sync::{Notify, RwLock};
use tower_http::compression::CompressionLayer;
use tower_http::limit::RequestBodyLimitLayer;
use unleashd_buddies::Database;
use unleashd_ingest::records::store::Records;
use unleashd_ingest::store::Reader as IngestReader;

/// Initialize stores, state, background subsystems, and return the ready `AppState`.
pub async fn init_state(config: ServerConfig) -> ApiResult<AppState> {
    config.ensure_dirs()?;

    let buddies_path = config.buddies_db.to_string_lossy().to_string();
    let buddies = Arc::new(Database::open(&buddies_path)?);
    let records = Arc::new(Mutex::new(Records::open(&config.records_db)?));

    // Ensure ingest DB exists before opening a reader.
    let _ingest_init = unleashd_ingest::store::Writer::open(&config.ingest_db)?;
    drop(_ingest_init);
    let ingest_reader = Arc::new(Mutex::new(IngestReader::open(&config.ingest_db)?));

    let opened_attempts = unleashd_ingest::attempts::open(&config.attempts_db)
        .map_err(|e| crate::error::ApiError::Internal(format!("attempts db: {e:?}")))?;
    let attempts = Arc::new(Mutex::new(opened_attempts.db));

    let settings_val = std::fs::read_to_string(config.settings_path())
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_else(|| serde_json::json!({}));

    let auth = Arc::new(AuthRuntime::from_env(&config));
    let events = Arc::new(EventBus::new());
    let grants = Arc::new(GrantStore::new());
    let conversations = Arc::new(ConversationManager::new(
        config.clone(),
        events.clone(),
        records.clone(),
        ingest_reader.clone(),
        attempts.clone(),
    ));

    Ok(AppState(Arc::new(StateInner {
        config,
        auth,
        buddies,
        ingest_reader,
        records,
        attempts,
        events,
        grants,
        conversations,
        settings: Arc::new(RwLock::new(settings_val)),
        error_journal: Arc::new(Mutex::new(ErrorJournal::default())),
        mcp_addr: Arc::new(RwLock::new(None)),
        runner_wake: Arc::new(Notify::new()),
    })))
}

/// Build the full Axum router with the auth gate FIRST before any `/api/*`, `/ws`, or SPA route.
pub fn build_router(state: AppState) -> Router {
    let protected = Router::new()
        .merge(ws::router())
        .merge(conversations::router())
        .merge(buddies_routes::router())
        .merge(http_core::router(state.config.client_dist.clone()))
        .layer(middleware::from_fn_with_state(state.clone(), auth::auth_middleware));

    Router::new()
        .merge(auth::public_routes())
        .merge(protected)
        // Inside compression, so the tag hashes the body before it is gzipped.
        .layer(middleware::from_fn(etag::etag))
        .layer(CompressionLayer::new())
        .layer(RequestBodyLimitLayer::new(50 * 1024 * 1024))
        .with_state(state)
}

/// Boot MCP server, ingest watcher, Buddy runner (if enabled), and listen on the configured socket.
pub async fn serve(config: ServerConfig) -> ApiResult<()> {
    let state = init_state(config.clone()).await?;

    // 1. Start the loopback-only Buddy MCP HTTP server on an ephemeral port.
    let mcp_addr = buddies_mcp::spawn_mcp_server(state.clone()).await?;
    *state.mcp_addr.write().await = Some(mcp_addr);
    tracing::info!(%mcp_addr, "buddies MCP server listening on loopback");

    // 2. Start transcript ingestion watcher.
    conversations::spawn_ingest_watcher(state.clone());

    // 3. Start Buddy runner if execution is enabled (copied-store guard).
    if state.config.execution_enabled {
        buddies_runner::spawn_runner(state.clone());
    } else {
        tracing::info!(
            reason = state.config.execution_disabled_reason.as_deref().unwrap_or("disabled"),
            "[buddies] Execution disabled"
        );
    }

    let addr: SocketAddr = format!("{}:{}", config.host, config.port)
        .parse()
        .map_err(|e| crate::error::ApiError::BadRequest(format!("invalid bind address: {e}")))?;
    let listener = tokio::net::TcpListener::bind(addr).await?;
    tracing::info!(%addr, "unleashd-server listening");

    axum::serve(
        listener,
        build_router(state).into_make_service_with_connect_info::<SocketAddr>(),
    )
    .await?;
    Ok(())
}
