//! CLI turn execution, streaming event fold, watchdog, and execution journal (owned by Worker R2).

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnOutcome {
    pub reason: String,
    pub text: String,
    pub session_id: Option<String>,
}
