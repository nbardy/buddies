//! The install's upstream loop. Port of `server/src/upstream/{git-upstream,unleashd-home,routes}.ts`.
//!
//! `spawn` bootstraps the "Buddies" home workspace (the install's own checkout, its #upstream
//! channel, Product Dev and the Upstream Release Manager) and runs the fetch-only check now and
//! every 6 hours. `GET /api/upstream/status` reports the cached result; `POST /api/upstream/update`
//! is an owner post in #upstream that @mentions the Release Manager, whose merge turn does the
//! actual update. The server only ever fetches: moving the checkout is a Buddy turn the owner starts.
//!
//! Fix-guard (2026-12-14): the first Rust port reported `home: pending` forever and had no update
//! route, so the client's update prompt (`offerFor`: behind AND home ready) never appeared.
//! Guards: `tests` below.

use crate::error::{ApiError, ApiResult};
use crate::state::AppState;
use axum::body::Bytes;
use axum::extract::{Path as UrlPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Serialize;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;
use unleashd_buddies::types::{
    Actor, Buddy, BuddyCreate, BuddyStatus, ChannelInput, ChannelKind, DocKind, DocRef, DocScope, DocWrite, ManagerRef, WorkspaceInput,
};

const CHECK_INTERVAL: Duration = Duration::from_secs(6 * 60 * 60);
const GIT_TIMEOUT: Duration = Duration::from_secs(60);
/// The branch an install tracks: every install is a clone of nbardy/buddies `main`.
const UPSTREAM_BRANCH: &str = "main";
// Public copy is "Buddies" (the 2026-10 rename); the keys below stay "unleashd" because they are
// identity, not display. The name/role/soul are written ONLY when a piece is created: reuse is keyed
// on folder identity, the seat slug and the public channel name, so an install bootstrapped before a
// rename keeps what the owner sees and edited, and a retired seat stays retired.
const WORKSPACE_NAME: &str = "Buddies";
const BOOTSTRAP_KEY: &str = "unleashd-bootstrap";
const UPSTREAM_CHANNEL: &str = "upstream";

// Pattern: one-type-source (docs/patterns.md#one-type-source)
// These four types are the wire (GET /api/upstream/status, POST /api/upstream/update): the client's
// schemas are generated from them (crates/unleashd-wire), not written beside them.
/// Why a check could not compare: "no remote" and "fetch failed" never read as "up to date".
#[derive(Debug, Clone, Copy, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum UpstreamUnavailableReason {
    NotGitCheckout,
    NoRemote,
    FetchFailed,
    CompareFailed,
}

/// `Pending` until the first check finishes; then whether the checkout is behind upstream `main`.
#[derive(Debug, Clone, Serialize, schemars::JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum UpstreamCheckState {
    Pending,
    Current { remote: String, sha: String, checked_at: String },
    Behind { remote: String, sha: String, behind: u64, ahead: u64, checked_at: String },
    Unavailable { reason: UpstreamUnavailableReason, detail: String, checked_at: String },
}

/// The install's own workspace, its #upstream channel and the two Buddies the bootstrap guarantees.
#[derive(Debug, Clone, PartialEq, Serialize, schemars::JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case", rename_all_fields = "camelCase")]
pub enum UnleashdHomeState {
    Pending,
    Ready { repo_root: String, workspace_id: String, channel_id: String, product_dev_id: String, release_manager_id: String },
    Failed { detail: String },
}

#[derive(Debug, Clone, Serialize, schemars::JsonSchema)]
pub struct UpstreamStatus {
    pub check: UpstreamCheckState,
    pub home: UnleashdHomeState,
}

#[derive(Debug, Clone, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct UpstreamUpdateResult {
    pub workspace_id: String,
    pub channel_id: String,
    pub post_id: String,
}

/// What the status route reads; both start `pending` until the first check and bootstrap finish.
pub struct Upstream {
    check: Mutex<UpstreamCheckState>,
    home: Mutex<UnleashdHomeState>,
    /// Updates run one at a time: a double click would otherwise post twice before either lands.
    update: tokio::sync::Mutex<()>,
}

impl Upstream {
    pub fn new() -> Self {
        Self {
            check: Mutex::new(UpstreamCheckState::Pending),
            home: Mutex::new(UnleashdHomeState::Pending),
            update: tokio::sync::Mutex::new(()),
        }
    }

    fn set<T>(slot: &Mutex<T>, value: T) {
        *slot.lock().unwrap_or_else(|e| e.into_inner()) = value;
    }

    fn get<T: Clone>(slot: &Mutex<T>) -> T {
        slot.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

impl Default for Upstream {
    fn default() -> Self {
        Self::new()
    }
}

pub fn router() -> Router<AppState> {
    Router::new().route("/api/upstream/status", get(status)).route("/api/upstream/update", post(request_update))
}

async fn status(State(s): State<AppState>) -> Json<UpstreamStatus> {
    Json(UpstreamStatus { check: Upstream::get(&s.upstream.check), home: Upstream::get(&s.upstream.home) })
}

// ── git ──────────────────────────────────────────────────────────────────────────────────────

async fn git(dir: &Path, args: &[&str]) -> Result<String, String> {
    let run = tokio::process::Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .kill_on_drop(true)
        // A background fetch must fail, not wait on a credential prompt nobody sees; ssh reads a
        // passphrase from /dev/tty, so an owner's own GIT_SSH_COMMAND is kept and the default is batch.
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_SSH_COMMAND", std::env::var("GIT_SSH_COMMAND").unwrap_or_else(|_| "ssh -o BatchMode=yes".into()))
        .output();
    let output = match tokio::time::timeout(GIT_TIMEOUT, run).await {
        Err(_) => return Err(format!("git {}: timed out", args.join(" "))),
        Ok(Err(e)) => return Err(format!("git {}: {e}", args.join(" "))),
        Ok(Ok(output)) => output,
    };
    match output.status.success() {
        true => Ok(String::from_utf8_lossy(&output.stdout).trim().to_string()),
        false => Err(format!("git {}: {}", args.join(" "), String::from_utf8_lossy(&output.stderr).trim())),
    }
}

pub enum Checkout {
    Root(PathBuf),
    NotCheckout(String),
}

/// The install's checkout for code living in `directory`: the MAIN worktree of its repository, not
/// `--show-toplevel`. Agents run servers from linked worktrees against the live ~/.buddies store;
/// resolving the toplevel there registered every worktree as its own workspace with its own two
/// Buddies. The first entry of `git worktree list` is always the main worktree.
pub async fn resolve_checkout(directory: &Path) -> Checkout {
    match git(directory, &["worktree", "list", "--porcelain"]).await {
        Ok(listing) => match listing.lines().next().and_then(|first| first.strip_prefix("worktree ")) {
            Some(root) => Checkout::Root(PathBuf::from(root)),
            None => Checkout::NotCheckout(format!("unexpected worktree listing: {}", listing.lines().next().unwrap_or(""))),
        },
        Err(detail) => Checkout::NotCheckout(detail),
    }
}

fn unavailable(reason: UpstreamUnavailableReason, detail: String) -> UpstreamCheckState {
    UpstreamCheckState::Unavailable { reason, detail, checked_at: now() }
}

fn now() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

/// Fetch, then compare `HEAD` with `<remote>/main`: `UpstreamCheck`. Never merges, resets or pulls.
pub async fn check_upstream(checkout: &Checkout) -> UpstreamCheckState {
    let root = match checkout {
        Checkout::NotCheckout(detail) => return unavailable(UpstreamUnavailableReason::NotGitCheckout, detail.clone()),
        Checkout::Root(root) => root,
    };
    let remotes = match git(root, &["remote"]).await {
        Ok(remotes) => remotes,
        Err(detail) => return unavailable(UpstreamUnavailableReason::NotGitCheckout, detail),
    };
    let has = |name: &str| remotes.lines().any(|r| r == name);
    // `upstream` when the owner configured one (a fork's source), else `origin`.
    let Some(remote) = ["upstream", "origin"].into_iter().find(|r| has(r)) else {
        return unavailable(UpstreamUnavailableReason::NoRemote, "no `upstream` or `origin` remote".into());
    };
    if let Err(detail) = git(root, &["fetch", "--quiet", remote, UPSTREAM_BRANCH]).await {
        return unavailable(UpstreamUnavailableReason::FetchFailed, detail);
    }
    let tracking = format!("{remote}/{UPSTREAM_BRANCH}");
    // `rev-list --left-right --count HEAD...<remote>/main` prints "<ahead>\t<behind>".
    let counts = match git(root, &["rev-list", "--left-right", "--count", &format!("HEAD...{tracking}")]).await {
        Ok(counts) => counts,
        Err(detail) => return unavailable(UpstreamUnavailableReason::CompareFailed, detail),
    };
    let mut numbers = counts.split_whitespace().map(str::parse::<u64>);
    let (Some(Ok(ahead)), Some(Ok(behind)), None) = (numbers.next(), numbers.next(), numbers.next()) else {
        return unavailable(UpstreamUnavailableReason::CompareFailed, format!("unexpected rev-list output: {counts:?}"));
    };
    let sha = match git(root, &["rev-parse", &tracking]).await {
        Ok(sha) => sha,
        Err(detail) => return unavailable(UpstreamUnavailableReason::CompareFailed, detail),
    };
    match behind {
        0 => UpstreamCheckState::Current { remote: remote.into(), sha, checked_at: now() },
        _ => UpstreamCheckState::Behind { remote: remote.into(), sha, behind, ahead, checked_at: now() },
    }
}

// ── the home workspace ───────────────────────────────────────────────────────────────────────

struct Seat {
    slug: &'static str,
    name: &'static str,
    role: &'static str,
    soul: &'static str,
    /// An existing, active workspace Buddy that already fills this seat.
    fills: fn(&Buddy) -> bool,
}

const PRODUCT_DEV: Seat = Seat {
    slug: "product-dev",
    name: "Product Dev",
    role: "Owns the product roadmap and development of this Buddies install",
    soul: "You are Product Dev for this Buddies install.\n\nYou own its product roadmap and development: decide what to build next from the owner’s goals and real usage, break it into Tasks, build or delegate it, and verify it works in the running app.\n\nKeep changes small and reviewable. Report what shipped, what is next, and anything you need from the owner.",
    fills: |buddy| buddy.name.trim().to_lowercase().starts_with("product dev"),
};

const RELEASE_MANAGER: Seat = Seat {
    slug: "upstream-release-manager",
    name: "Upstream Release Manager",
    role: "Keeps this checkout merged with upstream Buddies",
    soul: "You are the Upstream Release Manager for this Buddies install.\n\nYou keep this checkout merged with upstream: commit any local edits first, fetch upstream main, and MERGE it in. Never reset, rebase, force-push or discard local work.\n\nResolve conflicts by keeping both the local changes and upstream’s intent; ask the owner when the two genuinely disagree.\n\nAfter merging run `pnpm install && pnpm build`, then report in the thread what changed upstream, which conflicts you resolved and how, and whether the build passed.",
    fills: |buddy| buddy.name.trim() == "Upstream Release Manager",
};

fn ensure_seat(st: &mut unleashd_buddies::Store, workspace_id: &str, seat: &Seat) -> unleashd_buddies::Result<String> {
    let buddies = st.list_buddies(workspace_id)?;
    let ours = buddies.iter().find(|b| b.slug == seat.slug);
    // An active Buddy holding the seat beats our own RETIRED hire: merging a duplicate workspace
    // (2026-10-14 checkout rename) brought in a retired `product-dev`, and returning it made an
    // archived Buddy the seat. A retired hire with no active holder still stays retired.
    if let Some(ours) = ours.filter(|b| b.status == BuddyStatus::Active) {
        return Ok(ours.id.clone());
    }
    if let Some(filled) = buddies.iter().find(|b| b.status == BuddyStatus::Active && (seat.fills)(b)) {
        return Ok(filled.id.clone());
    }
    if let Some(ours) = ours {
        return Ok(ours.id.clone());
    }
    let key = format!("{BOOTSTRAP_KEY}:buddy:{}", seat.slug);
    let hired = st.create_buddy(
        &Actor::Owner,
        BuddyCreate {
            workspace_id: workspace_id.to_string(),
            slug: seat.slug.into(),
            name: seat.name.into(),
            role: seat.role.into(),
            manager: ManagerRef::Nobody,
            provider: None,
            model: None,
            reasoning_effort: None,
            key: key.clone(),
        },
    )?;
    let doc = DocRef { buddy_id: hired.id.clone(), scope: DocScope::Buddy, kind: DocKind::Soul, name: String::new() };
    st.write_doc(
        &Actor::Owner,
        DocWrite { doc, content: seat.soul.into(), base_revision: 0, reason: "hired".into(), key: format!("{key}:soul") },
    )?;
    Ok(hired.id)
}

// Pattern: idempotency-keys (docs/patterns.md#idempotency-keys)
/// Converges: a second run changes nothing. Returns the `ready` home state.
pub async fn bootstrap_home(s: &AppState, repo_root: &Path) -> ApiResult<UnleashdHomeState> {
    let root = std::fs::canonicalize(repo_root)?;
    let repository_identity = crate::buddies_routes::repository_identity(&root).await?;
    let input = WorkspaceInput { repository_identity, name: WORKSPACE_NAME.into(), root_path: root.to_string_lossy().into_owned() };
    let home = s
        .buddies_write(move |st| {
            let workspace = st.create_workspace(&Actor::Owner, input)?;
            let existing = st
                .inbox(&Actor::Owner, &workspace.id)?
                .channels
                .into_iter()
                .map(|row| row.channel)
                .find(|c| matches!(&c.kind, ChannelKind::Public { name, .. } if name.eq_ignore_ascii_case(UPSTREAM_CHANNEL)));
            let channel_id = match existing {
                Some(channel) => channel.id,
                None => {
                    let input = ChannelInput {
                        workspace_id: workspace.id.clone(),
                        name: UPSTREAM_CHANNEL.into(),
                        purpose: "Merging upstream Buddies into this install: update requests, conflict reports and build results.".into(),
                        key: format!("{BOOTSTRAP_KEY}:channel:{UPSTREAM_CHANNEL}"),
                    };
                    st.create_channel(&Actor::Owner, input)?.id
                }
            };
            let product_dev = ensure_seat(st, &workspace.id, &PRODUCT_DEV)?;
            let release_manager = ensure_seat(st, &workspace.id, &RELEASE_MANAGER)?;
            Ok(UnleashdHomeState::Ready {
                repo_root: workspace.root_path,
                workspace_id: workspace.id,
                channel_id,
                product_dev_id: product_dev,
                release_manager_id: release_manager,
            })
        })
        .await?;
    s.notify_buddies_changed();
    Ok(home)
}

/// Where this server's code lives: the checkout is resolved from here, never from a request or
/// the process cwd. Node used `__dirname`; the crate's source folder is its equivalent. Fix-guard
/// (2026-12-14 review): defaulting to the cwd meant a server started from any other repository
/// registered THAT repository as the "Buddies" home (and hired two Buddies) in the live store.
/// Guard: `the_checkout_is_where_the_code_lives_not_the_cwd`.
fn checkout_directory() -> PathBuf {
    std::env::var_os("UNLEASHD_CHECKOUT_ROOT").map_or_else(|| PathBuf::from(env!("CARGO_MANIFEST_DIR")), PathBuf::from)
}

async fn refresh(s: &AppState, checkout: &Checkout) {
    let latest = check_upstream(checkout).await;
    if let UpstreamCheckState::Unavailable { reason, detail, .. } = &latest {
        // Offline or no remote is ordinary for a local install: the status route reports it.
        tracing::info!(?reason, %detail, "[upstream] check unavailable");
    }
    Upstream::set(&s.upstream.check, latest);
}

/// Bootstrap and the first check now, then a check every 6 hours. Neither blocks startup.
pub fn spawn(s: AppState) {
    tokio::spawn(async move {
        let checkout = resolve_checkout(&checkout_directory()).await;
        let home = match &checkout {
            Checkout::NotCheckout(detail) => {
                tracing::info!(%detail, "[upstream] not a git checkout; no home workspace");
                UnleashdHomeState::Failed { detail: detail.clone() }
            }
            Checkout::Root(root) => bootstrap_home(&s, root).await.unwrap_or_else(|error| {
                tracing::error!(%error, "[upstream] could not bootstrap the home workspace");
                UnleashdHomeState::Failed { detail: error.to_string() }
            }),
        };
        Upstream::set(&s.upstream.home, home);
        loop {
            refresh(&s, &checkout).await;
            tokio::time::sleep(CHECK_INTERVAL).await;
        }
    });
}

// ── the update request ───────────────────────────────────────────────────────────────────────

fn update_body(release_manager: &Buddy, repo_root: &str, remote: &str) -> String {
    let name = release_manager.name.replace(['[', ']'], "");
    format!(
        "[@{name}](buddy:{id}) For folder {repo_root}: fetch upstream {remote}/{UPSTREAM_BRANCH} and merge in our changes. Commit any local edits first, merge (never reset or rebase), resolve conflicts, then run pnpm install && pnpm build, then report what changed.",
        id = release_manager.id
    )
}

/// An owner post in #upstream @mentioning the Release Manager, which starts its merge turn.
/// 409 when the home is not ready or upstream is not ahead; 201 `{workspaceId, channelId, postId}`.
async fn request_update(State(s): State<AppState>) -> ApiResult<(StatusCode, Json<UpstreamUpdateResult>)> {
    let _one_at_a_time = s.upstream.update.lock().await;
    let (home, check) = (Upstream::get(&s.upstream.home), Upstream::get(&s.upstream.check));
    let UnleashdHomeState::Ready { repo_root, workspace_id, channel_id, release_manager_id, .. } = &home else {
        let state = if matches!(home, UnleashdHomeState::Failed { .. }) { "failed" } else { "pending" };
        return Err(ApiError::conflict("upstream_refused", format!("The unleashd workspace is {state}")));
    };
    let UpstreamCheckState::Behind { remote, sha, .. } = &check else {
        let state = match &check {
            UpstreamCheckState::Current { .. } => "current",
            UpstreamCheckState::Unavailable { .. } => "unavailable",
            UpstreamCheckState::Pending | UpstreamCheckState::Behind { .. } => "pending",
        };
        return Err(ApiError::conflict("upstream_refused", format!("Upstream is not ahead of this checkout ({state})")));
    };
    // A deleted Buddy is the crate's typed not_found (the route answers 404).
    let release_manager = {
        let id = release_manager_id.clone();
        s.buddies_read(move |st| st.get_buddy(&id)).await?
    };
    // A key deduplicates the write: a repeated click replays the same post and wakes nobody.
    let marker = format!("upstream {remote}/{UPSTREAM_BRANCH} {sha}");
    let body = json!({
        "kind": "inform",
        "body": update_body(&release_manager, repo_root, remote),
        "purpose": "message",
        "evidence": [marker],
        "key": format!("upstream-update:{remote}:{sha}"),
    });
    let posted = crate::buddies_routes::post_create(State(s.clone()), UrlPath(channel_id.clone()), Bytes::from(body.to_string())).await?;
    let bytes = axum::body::to_bytes(posted.into_body(), usize::MAX).await.map_err(|e| ApiError::Internal(e.to_string()))?;
    let post: Value = serde_json::from_slice(&bytes)?;
    let post_id = post["post"]["id"].as_str().ok_or_else(|| ApiError::Internal("the owner post carried no id".into()))?;
    Ok((
        StatusCode::CREATED,
        Json(UpstreamUpdateResult { workspace_id: workspace_id.clone(), channel_id: channel_id.clone(), post_id: post_id.to_string() }),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::StatusCode;

    async fn call(state: &AppState, method: &str, uri: &str) -> (StatusCode, Value) {
        crate::test_support::call(router(), state, method, uri, "").await
    }

    fn sh(dir: &Path, args: &[&str]) {
        let status = std::process::Command::new("git")
            .args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"])
            .args(args)
            .current_dir(dir)
            .status()
            .unwrap();
        assert!(status.success(), "git {args:?}");
    }

    #[tokio::test]
    async fn a_clone_behind_its_origin_reports_behind_and_a_plain_folder_is_unavailable() {
        let dir = tempfile::tempdir().unwrap();
        let (origin, clone) = (dir.path().join("origin"), dir.path().join("clone"));
        std::fs::create_dir_all(&origin).unwrap();
        sh(&origin, &["init", "-q", "-b", "main"]);
        sh(&origin, &["commit", "-q", "--allow-empty", "-m", "one"]);
        sh(dir.path(), &["clone", "-q", origin.to_str().unwrap(), clone.to_str().unwrap()]);
        let checkout = resolve_checkout(&clone).await;
        assert!(matches!(&checkout, Checkout::Root(root) if root.ends_with("clone")));
        assert!(matches!(check_upstream(&checkout).await, UpstreamCheckState::Current { .. }));
        sh(&origin, &["commit", "-q", "--allow-empty", "-m", "two"]);
        let UpstreamCheckState::Behind { behind, remote, .. } = check_upstream(&checkout).await else { panic!("expected behind") };
        assert_eq!((behind, remote.as_str()), (1, "origin"));
        let plain = dir.path().join("plain");
        std::fs::create_dir_all(&plain).unwrap();
        assert!(matches!(
            check_upstream(&resolve_checkout(&plain).await).await,
            UpstreamCheckState::Unavailable { reason: UpstreamUnavailableReason::NotGitCheckout, .. }
        ));
    }

    #[test]
    fn the_checkout_is_where_the_code_lives_not_the_cwd() {
        // Only meaningful without the operator override (a sandbox sets it on purpose).
        if std::env::var_os("UNLEASHD_CHECKOUT_ROOT").is_none() {
            assert_eq!(checkout_directory(), PathBuf::from(env!("CARGO_MANIFEST_DIR")));
            assert_ne!(checkout_directory(), std::env::temp_dir());
        }
    }

    #[tokio::test]
    async fn bootstrap_converges_and_the_update_is_one_owner_post() {
        let dir = tempfile::tempdir().unwrap();
        let state = crate::test_support::state_in(&dir).await;
        let root = dir.path().join("checkout");
        std::fs::create_dir_all(&root).unwrap();
        let first = bootstrap_home(&state, &root).await.unwrap();
        let UnleashdHomeState::Ready { channel_id, .. } = first.clone() else { panic!("expected ready") };
        assert_eq!(bootstrap_home(&state, &root).await.unwrap(), first, "a second run changes nothing");
        assert_eq!(call(&state, "GET", "/api/upstream/status").await.1["home"]["kind"], "pending");

        // Refused until the home is ready AND upstream is ahead.
        assert_eq!(call(&state, "POST", "/api/upstream/update").await.0, StatusCode::CONFLICT);
        Upstream::set(&state.upstream.home, first.clone());
        assert_eq!(call(&state, "POST", "/api/upstream/update").await.0, StatusCode::CONFLICT);
        let behind =
            UpstreamCheckState::Behind { remote: "origin".into(), sha: "abc123".into(), behind: 2, ahead: 0, checked_at: "t".into() };
        Upstream::set(&state.upstream.check, behind);
        let (status, posted) = call(&state, "POST", "/api/upstream/update").await;
        assert_eq!(status, StatusCode::CREATED);
        assert_eq!(posted["channelId"], channel_id.as_str());
        let (_, again) = call(&state, "POST", "/api/upstream/update").await;
        assert_eq!(again["postId"], posted["postId"], "a repeated click replays the same post");
        let status = call(&state, "GET", "/api/upstream/status").await.1;
        assert_eq!((status["home"]["kind"].clone(), status["check"]["kind"].clone()), (json!("ready"), json!("behind")));
    }
}
