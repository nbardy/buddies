//! Auth gate, session cookie, login/logout/pair routes, and mobile access (owned by Worker R1).

use crate::config::ServerConfig;
use crate::state::AppState;
use axum::Router;
use axum::extract::{Request, State};
use axum::middleware::Next;
use axum::response::Response;

pub const SESSION_COOKIE: &str = "unleashd_auth";

pub struct AuthRuntime {
    pub policy_description: String,
}

impl AuthRuntime {
    pub fn from_env(_config: &ServerConfig) -> Self {
        Self { policy_description: "stub".to_string() }
    }
}

pub fn public_routes() -> Router<AppState> {
    Router::new()
}

pub async fn auth_middleware(
    State(_state): State<AppState>,
    req: Request,
    next: Next,
) -> Response {
    next.run(req).await
}
