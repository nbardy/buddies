//! Protocol v4 WebSocket hub (owned by Worker R2).

use crate::state::AppState;
use axum::Router;

pub fn router() -> Router<AppState> {
    Router::new()
}
