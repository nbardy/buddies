//! Shared test scaffolding: a real `AppState` over temp stores, and one-shot router calls.

use crate::config::ServerConfig;
use crate::state::AppState;
use axum::Router;
use axum::body::Body;
use axum::http::{Request, StatusCode};
use http_body_util::BodyExt;
use serde_json::Value;
use tower::ServiceExt;

pub async fn state_in(dir: &tempfile::TempDir) -> AppState {
    state_with(dir, |_| {}).await
}

/// `state_in` with the config adjusted first (inject what production reads from the environment).
pub async fn state_with(dir: &tempfile::TempDir, adjust: impl FnOnce(&mut ServerConfig)) -> AppState {
    let (data, buddies) = (dir.path().join("data"), dir.path().join("buddies"));
    let mut config = ServerConfig {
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
        data_dir: data,
        buddies_home: buddies,
    };
    adjust(&mut config);
    crate::init_state(config).await.expect("state")
}

/// One request through `router` (no auth gate); the body parsed as JSON (`Null` when it is not).
pub async fn call(router: Router<AppState>, state: &AppState, method: &str, uri: &str, body: &str) -> (StatusCode, Value) {
    let request = Request::builder().method(method).uri(uri).header("content-type", "application/json");
    let response = router.with_state(state.clone()).oneshot(request.body(Body::from(body.to_string())).unwrap()).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (status, serde_json::from_slice(&bytes).unwrap_or(Value::Null))
}
