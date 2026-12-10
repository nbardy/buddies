//! Buddy turn policy, briefing assembly, channel reply gate, and memory review trigger (owned by Worker R5).

use unleashd_buddies::types::{Buddy, Workspace};

pub fn assemble_briefing(buddy: &Buddy, workspace: &Workspace) -> String {
    format!("You are {} in workspace {}.", buddy.name, workspace.name)
}
