//! Owner Buddy REST API `/api/buddies/*` (owned by Worker R3).

use crate::state::AppState;
use axum::Router;

pub fn router() -> Router<AppState> {
    Router::new()
}
