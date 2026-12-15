//! Native Rust backend for Unleashd / Buddies (`crates/unleashd-server`).
//!
//! Links `unleashd-buddies` and `unleashd-ingest` as plain Rust crates and serves the HTTP API +
//! protocol v4 WebSocket + loopback Buddy MCP HTTP endpoint + background Buddy runner + static
//! client SPA.

pub mod agy_acp;
pub mod auth;
pub mod buddies_channels;
pub mod buddies_mcp;
pub mod buddies_memory;
pub mod buddies_mentions;
pub mod buddies_policy;
pub mod buddies_routes;
pub mod buddies_runner;
pub mod catalog;
pub mod config;
pub mod content;
pub mod context_meter;
pub mod conversations;
pub mod error;
pub mod error_journal;
pub mod etag;
pub mod events;
pub mod expedition;
pub mod http_core;
pub mod palettes;
pub mod silence;
pub mod state;
#[cfg(test)]
mod test_support;
pub mod turns;
pub mod upstream;
pub mod ws;

use crate::auth::AuthRuntime;
use crate::buddies_mcp::GrantStore;
use crate::config::ServerConfig;
use crate::conversations::ConversationManager;
use crate::error::ApiResult;
use crate::error_journal::ErrorJournal;
use crate::events::EventBus;
use crate::state::{AppState, StateInner};
use axum::Router;
use axum::middleware;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use tokio::sync::{Notify, RwLock};
use tower_http::compression::CompressionLayer;
use tower_http::limit::RequestBodyLimitLayer;
use unleashd_buddies::Database;
use unleashd_ingest::records::LegacyImport;
use unleashd_ingest::records::store::Records;
use unleashd_ingest::store::Reader as IngestReader;

/// Initialize stores, state, background subsystems, and return the ready `AppState`.
pub async fn init_state(config: ServerConfig) -> ApiResult<AppState> {
    config.ensure_dirs()?;

    let buddies_path = config.buddies_db.to_string_lossy().to_string();
    let buddies = Arc::new(Database::open(&buddies_path)?);
    let mut records = Records::open(&config.records_db)?;
    import_legacy_records(&config, &mut records);
    let records = Arc::new(Mutex::new(records));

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

    // Boot phase `error_journal_fold`: the journal's files are folded off the boot path, and server
    // errors (`tracing::error!`) feed it from here on.
    let error_journal = Arc::new(Mutex::new(ErrorJournal::open_lazy(&config.data_dir.join("observability"), http_core::server_boot_id())));
    {
        let config = config.clone();
        error_journal::fold_in_background(error_journal.clone(), move |elapsed, groups| {
            boot_phase(&config, "error_journal_fold", elapsed, serde_json::json!({ "groups": groups }));
        });
    }
    error_journal::feed_errors_into(error_journal.clone());
    let auth = Arc::new(AuthRuntime::from_env(&config));
    let events = Arc::new(EventBus::new());
    let grants = Arc::new(GrantStore::new());
    let conversations =
        Arc::new(ConversationManager::new(config.clone(), events.clone(), records.clone(), ingest_reader.clone(), attempts.clone()));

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
        error_journal: error_journal.clone(),
        mcp_addr: Arc::new(RwLock::new(None)),
        upstream: Arc::new(upstream::Upstream::new()),
        runner_wake: Arc::new(Notify::new()),
    })))
}

/// Boot phase `records_legacy_import`: fold the Node server's `conversation-records.sqlite` into
/// the records store once, before discovery (`load_all`) can re-list its sessions as new chats.
/// A failure keeps the server up with the records it has and retries next boot (the meta key is
/// written only by a finished import), so it is logged as an error, never swallowed.
fn import_legacy_records(config: &ServerConfig, records: &mut Records) {
    let started = std::time::Instant::now();
    let outcome = records.import_legacy(&config.records_db, &config.legacy_records_db());
    let detail = match &outcome {
        Ok(LegacyImport::Imported(counts)) => {
            for id in &counts.kept_existing {
                tracing::warn!(conversation = %id, "[records] legacy record not imported: a record made since the cutover holds its id");
            }
            for (id, reason) in &counts.rejected {
                tracing::error!(conversation = %id, %reason, "[records] legacy record does not decode; left in the legacy file");
            }
            tracing::info!(
                records = counts.records,
                sessions = counts.sessions,
                inputs = counts.inputs,
                folded = counts.folded,
                kept_existing = counts.kept_existing.len(),
                rejected = counts.rejected.len(),
                backup = %counts.backup.display(),
                "[records] imported the Node-era conversation records"
            );
            serde_json::json!({ "outcome": "imported", "records": counts.records, "folded": counts.folded,
                "rejected": counts.rejected.len() })
        }
        Ok(LegacyImport::AlreadyImported) => serde_json::json!({ "outcome": "already_imported" }),
        Ok(LegacyImport::Absent) => serde_json::json!({ "outcome": "absent" }),
        Err(error) => {
            tracing::error!(%error, "[records] legacy records import failed; retrying next boot");
            serde_json::json!({ "outcome": "failed", "error": error.to_string() })
        }
    };
    boot_phase(config, "records_legacy_import", started.elapsed(), detail);
}

/// One line in `<data dir>/observability/perf/boot.jsonl`, the shape the dev supervisor writes
/// (tools/boot-phases.mjs) with `source: 'backend'`, joined on `UNLEASHD_BOOT_ID` when it set one.
/// Diagnostics only: a write failure never fails a boot.
fn boot_phase(config: &ServerConfig, phase: &str, elapsed: std::time::Duration, extra: serde_json::Value) {
    use std::io::Write;
    let boot_id = std::env::var("UNLEASHD_BOOT_ID").unwrap_or_else(|_| turns::boot_id().to_string());
    let mut line = serde_json::json!({
        "bootId": boot_id,
        "source": "backend",
        "phase": phase,
        "ms": (elapsed.as_secs_f64() * 10_000.0).round() / 10.0,
        "at": chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
    });
    if let (Some(line), serde_json::Value::Object(extra)) = (line.as_object_mut(), extra) {
        line.extend(extra);
    }
    let directory = config.data_dir.join("observability").join("perf");
    let _ = std::fs::create_dir_all(&directory).and_then(|()| {
        let mut file = std::fs::OpenOptions::new().create(true).append(true).open(directory.join("boot.jsonl"))?;
        writeln!(file, "{line}")
    });
}

/// Build the full Axum router with the auth gate FIRST before any `/api/*`, `/ws`, or SPA route.
pub fn build_router(state: AppState) -> Router {
    let protected = Router::new()
        .merge(ws::router())
        .merge(conversations::router())
        .merge(buddies_routes::router())
        .merge(expedition::router())
        .merge(palettes::router())
        .merge(upstream::router())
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
    // The port first: a backend that cannot have it (one already runs there) must exit before it
    // adopts a live turn or claims a run. Requests wait in the socket until `axum::serve`.
    let addr: SocketAddr = format!("{}:{}", config.host, config.port)
        .parse()
        .map_err(|e| crate::error::ApiError::BadRequest(format!("invalid bind address: {e}")))?;
    let listener = tokio::net::TcpListener::bind(addr).await?;
    let state = init_state(config.clone()).await?;

    // 1. Bind the loopback-only Buddy MCP endpoint; it is served once adopted turns have their grants.
    let endpoint = buddies_mcp::bind_endpoint(&state.config).await?;
    let mcp_addr = endpoint[0].local_addr()?;
    *state.mcp_addr.write().await = Some(mcp_addr);

    // 2. Adopt the turns the last backend left running, then start transcript ingestion.
    let started = std::time::Instant::now();
    let adopted = conversations::adopt_executions(&state).await;
    boot_phase(&state.config, "adopt_executions", started.elapsed(), serde_json::json!({ "conversations": adopted }));
    buddies_mcp::serve_endpoint(endpoint, state.clone());
    tracing::info!(%mcp_addr, "buddies MCP server listening on loopback");
    conversations::spawn_ingest_watcher(state.clone());

    // The home workspace and the 6-hourly fetch-only check; neither blocks startup.
    upstream::spawn(state.clone());

    // 3. Start Buddy runner if execution is enabled (copied-store guard).
    if state.config.execution_enabled {
        buddies_runner::spawn_runner(state.clone());
    } else {
        tracing::info!(reason = state.config.execution_disabled_reason.as_deref().unwrap_or("disabled"), "[buddies] Execution disabled");
    }

    tracing::info!(%addr, "unleashd-server listening");

    axum::serve(listener, build_router(state).into_make_service_with_connect_info::<SocketAddr>()).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use unleashd_ingest::model::Provider;
    use unleashd_ingest::records::*;

    /// Boot reads the Node-era records: a legacy done record is in the store the list is built
    /// from, and the phase is in boot.jsonl.
    #[tokio::test]
    async fn boot_imports_the_node_era_records() {
        let dir = tempfile::tempdir().expect("tempdir");
        let (data, buddies) = (dir.path().join("data"), dir.path().join("buddies"));
        std::fs::create_dir_all(&data).unwrap();
        {
            let mut legacy = Records::open(&data.join("conversation-records.sqlite")).unwrap();
            let config =
                ConversationConfig { provider: Provider::Claude, model: ModelSelection::Default, reasoning: ReasoningSelection::Default };
            legacy
                .create(
                    NewRecord {
                        conversation_id: "legacy-done".into(),
                        kind: ConversationKind::Builder,
                        session_bindings: vec![],
                        current_session: None,
                        working_directory: Some("/work".into()),
                        creation: None,
                        config,
                        last_resolved_config: None,
                        provenance: Provenance::User,
                    },
                    1_790_000_000_000,
                )
                .unwrap();
            legacy.set_done("legacy-done", true, 1_790_000_000_001).unwrap();
        }
        let config = ServerConfig {
            host: "127.0.0.1".into(),
            port: 0,
            buddies_db: buddies.join("buddies-v3.sqlite"),
            records_db: data.join("records-v1.sqlite"),
            ingest_db: data.join("ingest-v1.sqlite"),
            attempts_db: data.join("attempts-v1.sqlite"),
            uploads_dir: data.join("uploads"),
            executions_dir: data.join("executions"),
            client_dist: None,
            default_cwd: dir.path().to_path_buf(),
            checkout_root: None,
            execution_enabled: false,
            execution_disabled_reason: Some("test".into()),
            data_dir: data.clone(),
            buddies_home: buddies,
        };
        let state = init_state(config).await.expect("state");
        let summaries = state.records.lock().unwrap().list_summaries().unwrap();
        let record = summaries.iter().find(|s| s.conversation_id == "legacy-done").expect("imported");
        assert!(record.done && record.kind == ConversationKind::Builder);
        let boot = std::fs::read_to_string(data.join("observability/perf/boot.jsonl")).unwrap();
        let line: serde_json::Value = serde_json::from_str(boot.lines().next().unwrap()).unwrap();
        assert_eq!((line["phase"].as_str(), line["outcome"].as_str()), (Some("records_legacy_import"), Some("imported")));
    }
}
