//! Runtime paths, listen config, and the copied-store execution gate.
//!
//! Mirrors `server/src/app-data.ts`, `server/src/buddies/core.ts`, and
//! `server/src/buddies/execution-gate.ts`: any non-default store path disables
//! background Buddy execution unless `UNLEASHD_BUDDY_EXECUTION=1` is explicit.

use std::env;
use std::path::{Path, PathBuf};

/// Explicit opt-in for running Buddies against a non-default store (tests only).
pub const BUDDY_EXECUTION_ENV: &str = "UNLEASHD_BUDDY_EXECUTION";

/// Foreground Buddy turn deadline (24h, never derived from lease — see `server/src/constants/timeouts.ts`).
pub const TURN_MAX_RUNTIME_MS: u64 = 24 * 60 * 60 * 1000;
/// Background Buddy turn deadline (0 = no absolute cutoff; bridge/idle watchdogs and lease still apply).
pub const BUDDY_BACKGROUND_TURN_MS: u64 = 0;
/// 5-minute lease heartbeat — strictly separate from turn deadlines.
pub const BUDDY_RUN_LEASE_MS: u64 = 5 * 60 * 1000;
/// Runner backstop poll interval (5s; wake-on-write handles normal traffic).
pub const BUDDY_RUNNER_BACKSTOP_MS: u64 = 5 * 1000;

/// A provider turn that has written nothing for this long shows "no output for N min" to the owner
/// and writes one error-journal entry. 15 minutes: Claude streams its thinking and Codex's
/// longest silent reasoning step seen is a few minutes, so a quarter hour is already unusual, while
/// a long build or a persistent-effort think is legitimate and is only ever noticed, never killed
/// on silence alone (`silence.rs`).
pub const TURN_SILENCE_NOTICE_MS: u64 = 15 * 60 * 1000;
/// A silent turn is ended (`provider_idle_timeout`) only after this much silence AND an idle process
/// tree (no child process, no CPU use) for `TURN_SILENCE_QUIET_MS`. 3 hours: longer than any single
/// provider request legitimately runs, shorter than the 24 h foreground deadline.
pub const TURN_SILENCE_END_MS: u64 = 3 * 60 * 60 * 1000;
/// How long the process tree must have shown no child and no CPU use before a silent turn is ended.
pub const TURN_SILENCE_QUIET_MS: u64 = 30 * 60 * 1000;

pub fn turn_silence_notice_ms() -> u64 {
    env_ms("UNLEASHD_TURN_SILENCE_NOTICE_MS", TURN_SILENCE_NOTICE_MS)
}
pub fn turn_silence_end_ms() -> u64 {
    env_ms("UNLEASHD_TURN_SILENCE_END_MS", TURN_SILENCE_END_MS)
}
pub fn turn_silence_quiet_ms() -> u64 {
    env_ms("UNLEASHD_TURN_SILENCE_QUIET_MS", TURN_SILENCE_QUIET_MS)
}

fn env_ms(name: &str, default: u64) -> u64 {
    env::var(name).ok().and_then(|v| v.parse::<u64>().ok()).filter(|ms| *ms > 0).unwrap_or(default)
}

/// The run lease. `UNLEASHD_BUDDY_RUN_LEASE_MS` shortens it so `tests/run_lease.rs` can watch a
/// holder die and a lease expire in seconds; production never sets it.
pub fn run_lease_ms() -> u64 {
    env_ms("UNLEASHD_BUDDY_RUN_LEASE_MS", BUDDY_RUN_LEASE_MS)
}

/// The runner's claim-gate tick (`UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS`, a test knob like the lease).
pub fn runner_backstop_ms() -> u64 {
    env_ms("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", BUDDY_RUNNER_BACKSTOP_MS)
}

#[derive(Debug, Clone)]
pub struct ServerConfig {
    pub host: String,
    pub port: u16,
    pub data_dir: PathBuf,
    pub buddies_home: PathBuf,
    pub buddies_db: PathBuf,
    pub records_db: PathBuf,
    pub ingest_db: PathBuf,
    pub attempts_db: PathBuf,
    pub uploads_dir: PathBuf,
    pub executions_dir: PathBuf,
    pub client_dist: Option<PathBuf>,
    pub default_cwd: PathBuf,
    /// The install's own checkout (`UNLEASHD_CHECKOUT_ROOT`): where the Builder opens with no workspace.
    /// Held here so a test injects it instead of mutating process env.
    pub checkout_root: Option<PathBuf>,
    pub execution_enabled: bool,
    pub execution_disabled_reason: Option<String>,
}

impl ServerConfig {
    pub fn from_env(host: Option<String>, port: Option<u16>, client_dist: Option<PathBuf>) -> Self {
        let home = env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
        let default_data = home.join(".agent-viewer");
        let default_buddies = home.join(".buddies");

        let custom_data = env::var_os("UNLEASHD_DATA_DIR").filter(|v| !v.is_empty()).map(PathBuf::from);
        let custom_buddies_home = env::var_os("BUDDIES_HOME").filter(|v| !v.is_empty()).map(PathBuf::from);
        let custom_buddies_db = env::var_os("UNLEASHD_BUDDIES_DB").filter(|v| !v.is_empty()).map(PathBuf::from);

        let data_dir = custom_data.clone().unwrap_or(default_data);
        let buddies_home = custom_buddies_home.clone().unwrap_or(default_buddies);
        let buddies_db = custom_buddies_db.clone().unwrap_or_else(|| buddies_home.join("buddies-v3.sqlite"));
        let records_db = data_dir.join("records-v1.sqlite");
        let ingest_db = data_dir.join("ingest-v1.sqlite");
        let attempts_db = data_dir.join("attempts-v1.sqlite");
        let uploads_dir = data_dir.join("uploads");
        let executions_dir = data_dir.join("executions");

        let non_default_store = custom_data.is_some() || custom_buddies_home.is_some() || custom_buddies_db.is_some();
        let explicit_exec = env::var(BUDDY_EXECUTION_ENV).ok().as_deref() == Some("1");
        let (execution_enabled, execution_disabled_reason) = if non_default_store && !explicit_exec {
            (false, Some("non-default store path without UNLEASHD_BUDDY_EXECUTION=1".to_string()))
        } else {
            (true, None)
        };

        let dev_default_port = if env::var("NODE_ENV").ok().as_deref() == Some("development") {
            env::var("UNLEASHD_DEV_API_PORT").ok().and_then(|s| s.parse().ok()).unwrap_or(7499)
        } else {
            3001
        };
        let port = port.or_else(|| env::var("PORT").ok().and_then(|s| s.parse().ok())).unwrap_or(dev_default_port);
        let host = host.or_else(|| env::var("HOST").ok()).unwrap_or_else(|| "127.0.0.1".to_string());
        let default_cwd = env::current_dir().unwrap_or_else(|_| home.clone());

        Self {
            host,
            port,
            data_dir,
            buddies_home,
            buddies_db,
            records_db,
            ingest_db,
            attempts_db,
            uploads_dir,
            executions_dir,
            client_dist,
            default_cwd,
            checkout_root: env::var_os("UNLEASHD_CHECKOUT_ROOT").filter(|v| !v.is_empty()).map(PathBuf::from),
            execution_enabled,
            execution_disabled_reason,
        }
    }

    /// Ensure required parent directories exist before opening SQLite files.
    pub fn ensure_dirs(&self) -> std::io::Result<()> {
        for dir in [&self.data_dir, &self.buddies_home, &self.uploads_dir, &self.executions_dir] {
            std::fs::create_dir_all(dir)?;
        }
        if let Some(parent) = self.buddies_db.parent() {
            std::fs::create_dir_all(parent)?;
        }
        Ok(())
    }

    pub fn channel_media_dir(&self, channel_id: &str) -> PathBuf {
        self.uploads_dir.join("channel-media").join(channel_id)
    }

    /// The Node server's records store, read once by the boot import (records/legacy_import.rs)
    /// and never written.
    pub fn legacy_records_db(&self) -> PathBuf {
        self.data_dir.join("conversation-records.sqlite")
    }

    pub fn settings_path(&self) -> PathBuf {
        self.data_dir.join("settings.json")
    }

    /// One `palette_N.json` per palette (the Node layout; see `palettes.rs`).
    pub fn palettes_dir(&self) -> PathBuf {
        self.data_dir.join("palettes")
    }

    pub fn auth_token_default_path(&self) -> PathBuf {
        self.data_dir.join("auth-token")
    }

    pub fn is_subpath(root: &Path, candidate: &Path) -> bool {
        candidate.starts_with(root)
    }
}
