//! Loopback Buddy MCP Streamable HTTP server + turn capability grants (owned by Worker R4).

use crate::error::ApiResult;
use crate::state::AppState;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Mutex;
use unleashd_buddies::types::Actor;

#[derive(Debug, Clone)]
pub enum TurnGrantRole {
    Buddy {
        buddy_id: String,
        workspace_id: String,
        conversation_id: String,
        run_id: Option<String>,
        subscribes_self: bool,
    },
    Builder {
        conversation_id: String,
    },
}

#[derive(Debug, Clone)]
pub struct TurnGrant {
    pub token: String,
    pub actor: Actor,
    pub role: TurnGrantRole,
}

#[derive(Default)]
pub struct GrantStore {
    grants: Mutex<HashMap<String, TurnGrant>>,
}

impl GrantStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn issue(&self, role: TurnGrantRole) -> TurnGrant {
        let token = format!("gr_{}", uuid::Uuid::new_v4().simple());
        let actor = match &role {
            TurnGrantRole::Buddy { buddy_id, .. } => Actor::Buddy { id: buddy_id.clone() },
            TurnGrantRole::Builder { .. } => Actor::Owner,
        };
        let grant = TurnGrant { token: token.clone(), actor, role };
        if let Ok(mut map) = self.grants.lock() {
            map.insert(token, grant.clone());
        }
        grant
    }

    pub fn lookup(&self, token: &str) -> Option<TurnGrant> {
        self.grants.lock().ok()?.get(token).cloned()
    }

    pub fn revoke(&self, token: &str) {
        if let Ok(mut map) = self.grants.lock() {
            map.remove(token);
        }
    }
}

pub async fn spawn_mcp_server(_state: AppState) -> ApiResult<SocketAddr> {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    Ok(listener.local_addr()?)
}
