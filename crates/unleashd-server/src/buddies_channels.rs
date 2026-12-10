//! Buddy channels domain service: DM open/new/chain, wake, thread seats, reply retry,
//! and owner-chat background branch opening (owned by Worker G1).

use crate::error::ApiResult;
use crate::state::AppState;

/// Open or return the background branch conversation for an owner chat (`subscribes_self = false`).
pub async fn open_owner_branch(
    _state: &AppState,
    _buddy_id: &str,
    owner_conversation_id: &str,
) -> ApiResult<String> {
    Ok(owner_conversation_id.to_string())
}
