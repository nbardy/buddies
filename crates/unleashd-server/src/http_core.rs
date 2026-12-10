//! Core REST routes + SPA static client serving (owned by Worker R1).

use crate::state::AppState;
use axum::Router;
use std::path::PathBuf;

pub fn router(_client_dist: Option<PathBuf>) -> Router<AppState> {
    Router::new()
}
