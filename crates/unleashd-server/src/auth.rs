//! Shared-secret auth gate: policy, request classification, the one `decide_auth`, the session
//! cookie, login/logout/pair routes, one-time pairing codes, and the Tailscale reads behind
//! mobile access. Port of `server/src/auth/{policy,gate,express,pairing,tailnet-owner,
//! mobile-access}.ts`; docs/auth.md explains the threat model.
//!
//! The gate admits a request when it carries the key (Bearer header, `unleashd_auth` cookie, or a
//! `?token=` link that is turned into the cookie), or when it comes from this machine's browser or
//! the owner's tailnet device — judged only from what a web page cannot forge.

use crate::config::ServerConfig;
use crate::state::AppState;
use axum::Json;
use axum::Router;
use axum::body::Bytes;
use axum::extract::{ConnectInfo, Request, State};
use axum::http::{HeaderMap, HeaderValue, Method, StatusCode, Uri, header};
use axum::middleware::Next;
use axum::response::{Html, IntoResponse, Response};
use axum::routing::get;
use qrcode::{Color, EcLevel, QrCode};
use rand::RngCore;
use serde::Serialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fmt::Write as _;
use std::io::ErrorKind;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;
use url::form_urlencoded;

pub const SESSION_COOKIE: &str = "unleashd_auth";
pub const LOGIN_PATH: &str = "/__auth/login";
pub const LOGOUT_PATH: &str = "/__auth/logout";
/// The Connect-mobile QR target: `?code=<one-time pairing code>`.
pub const PAIR_PATH: &str = "/__auth/pair";
const TOKEN_QUERY_PARAM: &str = "token";
const MINIMUM_TOKEN_LENGTH: usize = 16;
/// A year, not a session cookie: a phone signs in once, not every time Safari evicts the tab.
/// Set by `Set-Cookie`, so WebKit ITP's 7-day script-storage cap does not apply (< Chrome's 400 d).
const COOKIE_MAX_AGE_SECONDS: u64 = 60 * 60 * 24 * 365;
pub const PAIRING_TTL: Duration = Duration::from_secs(5 * 60);
/// Codes nobody scanned: keep the newest few, never an unbounded list.
const MAX_OUTSTANDING_CODES: usize = 8;
/// The macOS app bundles its CLI here; it is not on PATH unless the user linked it.
pub const TAILSCALE_CANDIDATES: [&str; 2] = ["tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"];
const CLI_TIMEOUT: Duration = Duration::from_secs(5);
const OWNER_REFRESH: Duration = Duration::from_secs(60);

// ---------------------------------------------------------------------------------------------
// Policy
// ---------------------------------------------------------------------------------------------

// Pattern: sum-types (docs/patterns.md#sum-types)
/// D = required ⊕ open ⊕ invalid. There is no "maybe authenticated" state. No `Debug`: the
/// required variant holds the key.
#[derive(Clone)]
pub enum AuthPolicy {
    /// `UNLEASHD_AUTH_DISABLED=1` and no key configured: every reachable host has full access.
    Open,
    /// `raw_token` is kept because a pairing code is exchanged for a cookie holding the key.
    Required { digest: [u8; 32], raw_token: String },
    /// The configured key is unusable (too short, unreadable or empty file). The TS server refused
    /// to start; here the gate fails closed and every gated request answers 503 with `error`.
    Invalid { error: String },
}

/// Where the owner's key lives, so Setup can say where to find it (wire: `MobileAccess.key`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum KeyLocation {
    Env,
    File { path: String },
}

pub fn digest_token(token: &str) -> [u8; 32] {
    Sha256::digest(token.as_bytes()).into()
}

/// Constant time: both sides are SHA-256 digests, so the lengths always match.
pub fn token_matches(presented: &str, expected: &[u8; 32]) -> bool {
    bool::from(digest_token(presented)[..].ct_eq(&expected[..]))
}

fn required(token: String) -> AuthPolicy {
    if token.chars().count() < MINIMUM_TOKEN_LENGTH {
        return AuthPolicy::Invalid {
            error: format!(
                "Auth token is {} characters; at least {MINIMUM_TOKEN_LENGTH} are required. \
                 Generate one with: openssl rand -hex 32",
                token.chars().count()
            ),
        };
    }
    AuthPolicy::Required { digest: digest_token(&token), raw_token: token }
}

/// κ: configuration → policy. Precedence: `UNLEASHD_AUTH_TOKEN`, `UNLEASHD_AUTH_TOKEN_FILE`, the
/// conventional file. A named file that cannot be read is a configuration error, never an
/// invitation to make up another key. With none configured, `UNLEASHD_AUTH_DISABLED=1` opens the
/// gate; otherwise a key is created (a missing key once meant "open on loopback", which let any
/// website drive ws://localhost/ws — 2026-10-05).
pub fn resolve_policy(inline: Option<String>, file: Option<PathBuf>, disabled: bool, default_path: &Path) -> AuthPolicy {
    if let Some(token) = inline {
        return required(token);
    }
    if let Some(path) = file {
        return match std::fs::read_to_string(&path) {
            Ok(text) if !text.trim().is_empty() => required(text.trim().to_string()),
            Ok(_) => AuthPolicy::Invalid { error: format!("{} is empty", path.display()) },
            Err(e) => AuthPolicy::Invalid { error: format!("UNLEASHD_AUTH_TOKEN_FILE could not be read: {e}") },
        };
    }
    if let Ok(text) = std::fs::read_to_string(default_path) {
        if !text.trim().is_empty() {
            return required(text.trim().to_string());
        }
    }
    if disabled {
        return AuthPolicy::Open;
    }
    create_key(default_path)
}

fn create_key(path: &Path) -> AuthPolicy {
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    let created = (|| -> std::io::Result<()> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let mut options = std::fs::OpenOptions::new();
        // create_new: two processes resolving at once — the first writer wins, the other reads it.
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        std::io::Write::write_all(&mut options.open(path)?, format!("{token}\n").as_bytes())
    })();
    match created {
        Ok(()) => {
            tracing::warn!(path = %path.display(), "auth: created a new access key");
            required(token)
        }
        Err(e) if e.kind() == ErrorKind::AlreadyExists => match std::fs::read_to_string(path) {
            Ok(text) => required(text.trim().to_string()),
            Err(e) => AuthPolicy::Invalid { error: format!("{}: {e}", path.display()) },
        },
        Err(e) => AuthPolicy::Invalid { error: format!("Could not create the access key at {}: {e}", path.display()) },
    }
}

// ---------------------------------------------------------------------------------------------
// Classification and the decision
// ---------------------------------------------------------------------------------------------

/// Who owns this machine on the tailnet. `tailscale serve` stamps `Tailscale-User-Login` and
/// overwrites a value the client sent, so the gate admits that header only when it names this owner.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TailnetOwner {
    Known { login: String },
    Unknown,
}

/// Where a request came from. Only the first two are admitted without the key.
/// - local: peer is loopback, nothing forwarded it, Host is a loopback name (a DNS-rebinding page
///   arrives with its own domain), any Origin is the page's own (browsers allow cross-site WS).
/// - tailnet: forwarded by `tailscale serve` (connects from loopback, stamps the login).
/// - remote: everything else — LAN, Funnel, a forged header, a cross-site Origin.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RequestSource {
    Local,
    Tailnet { login: String },
    Remote,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wants {
    Html,
    Json,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthDecision {
    Allow,
    /// Valid `?token=` on a navigation: store it as a cookie and strip the query.
    Establish {
        token: String,
        location: String,
    },
    Challenge {
        wants: Wants,
    },
    /// The policy is `Invalid`: nothing is admitted until the key is fixed.
    Refuse {
        error: String,
    },
}

/// The request facts the gate reads. `peer` is the TCP peer.
pub struct GateRequest<'a> {
    pub method: &'a Method,
    pub uri: &'a Uri,
    pub headers: &'a HeaderMap,
    pub peer: IpAddr,
}

fn header_str<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name).and_then(|v| v.to_str().ok())
}

fn query_param(uri: &Uri, name: &str) -> Option<String> {
    form_urlencoded::parse(uri.query()?.as_bytes()).find(|(key, _)| key == name).map(|(_, value)| value.into_owned())
}

fn cookie_value(headers: &HeaderMap, name: &str) -> Option<String> {
    headers.get_all(header::COOKIE).iter().filter_map(|v| v.to_str().ok()).flat_map(|v| v.split(';')).find_map(|part| {
        let (key, value) = part.split_once('=')?;
        (key.trim() == name).then(|| pct_decode(value.trim()))
    })
}

enum Credential {
    Header(String),
    Cookie(String),
    Query(String),
    None,
}

fn read_credential(req: &GateRequest) -> Credential {
    if let Some((scheme, rest)) = header_str(req.headers, "authorization").and_then(|a| a.split_once(char::is_whitespace)) {
        let token = rest.trim();
        if scheme.eq_ignore_ascii_case("bearer") && !token.is_empty() {
            return Credential::Header(token.to_string());
        }
    }
    if let Some(token) = cookie_value(req.headers, SESSION_COOKIE).filter(|t| !t.is_empty()) {
        return Credential::Cookie(token);
    }
    match query_param(req.uri, TOKEN_QUERY_PARAM).map(|t| t.trim().to_string()) {
        Some(token) if !token.is_empty() => Credential::Query(token),
        _ => Credential::None,
    }
}

fn is_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => v4.is_loopback(),
        IpAddr::V6(v6) => v6.is_loopback() || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback()),
    }
}

fn is_loopback_text(text: &str) -> bool {
    let lower = text.trim().to_ascii_lowercase();
    let bare = lower.strip_prefix("::ffff:").unwrap_or(&lower);
    bare.parse::<IpAddr>().is_ok_and(is_loopback_ip)
}

fn host_of(req: &GateRequest) -> String {
    header_str(req.headers, "host")
        .map(str::to_string)
        .or_else(|| req.uri.authority().map(|a| a.to_string()))
        .unwrap_or_default()
        .to_ascii_lowercase()
}

fn is_loopback_hostname(host: &str) -> bool {
    let hostname =
        url::Url::parse(&format!("http://{host}")).ok().and_then(|u| u.host_str().map(str::to_ascii_lowercase)).unwrap_or_default();
    hostname == "localhost" || hostname.ends_with(".localhost") || hostname == "[::1]" || is_loopback_text(&hostname)
}

/// No Origin (a navigation, curl) or the page's own origin. `Origin: null` is foreign.
fn origin_is_own(req: &GateRequest) -> bool {
    let Some(raw) = req.headers.get(header::ORIGIN) else { return true };
    let Some(origin) = raw.to_str().ok().and_then(|o| url::Url::parse(o).ok()) else { return false };
    let Some(host) = origin.host_str() else { return false };
    let origin_host = match origin.port() {
        Some(port) => format!("{host}:{port}"),
        None => host.to_string(),
    };
    origin_host.to_ascii_lowercase() == host_of(req)
}

/// κ: request → source. Classification only; the policy decides what each may do.
pub fn classify_request(req: &GateRequest) -> RequestSource {
    // Serve connects from loopback, so a non-loopback peer carrying a Tailscale header forged it.
    if !is_loopback_ip(req.peer) || !origin_is_own(req) {
        return RequestSource::Remote;
    }
    if let Some(login) = header_str(req.headers, "tailscale-user-login").map(str::trim) {
        if !login.is_empty() {
            return RequestSource::Tailnet { login: login.to_string() };
        }
    }
    if req.headers.contains_key("tailscale-funnel-request") {
        return RequestSource::Remote;
    }
    let forwarded_locally = header_str(req.headers, "x-forwarded-for").is_none_or(|chain| chain.split(',').all(is_loopback_text));
    if forwarded_locally && is_loopback_hostname(&host_of(req)) { RequestSource::Local } else { RequestSource::Remote }
}

fn admitted_without_key(source: &RequestSource, owner: &TailnetOwner) -> bool {
    match (source, owner) {
        (RequestSource::Local, _) => true,
        (RequestSource::Tailnet { login }, TailnetOwner::Known { login: owner }) => login == owner,
        (RequestSource::Tailnet { .. }, TailnetOwner::Unknown) | (RequestSource::Remote, _) => false,
    }
}

fn is_navigation(method: &Method) -> bool {
    method == Method::GET || method == Method::HEAD
}

fn location_without_token(uri: &Uri) -> String {
    let kept: Vec<(String, String)> = uri
        .query()
        .map(|q| {
            form_urlencoded::parse(q.as_bytes())
                .filter(|(key, _)| key != TOKEN_QUERY_PARAM)
                .map(|(k, v)| (k.into_owned(), v.into_owned()))
                .collect()
        })
        .unwrap_or_default();
    if kept.is_empty() {
        return uri.path().to_string();
    }
    let query = form_urlencoded::Serializer::new(String::new()).extend_pairs(kept).finish();
    format!("{}?{query}", uri.path())
}

/// δ: the one decision, used by the middleware, the login page and (through it) the WS upgrade.
pub fn decide_auth(policy: &AuthPolicy, req: &GateRequest, owner: &TailnetOwner) -> AuthDecision {
    let digest = match policy {
        AuthPolicy::Open => return AuthDecision::Allow,
        AuthPolicy::Invalid { error } => return AuthDecision::Refuse { error: error.clone() },
        AuthPolicy::Required { digest, .. } => digest,
    };
    match read_credential(req) {
        Credential::Query(token) if token_matches(&token, digest) && is_navigation(req.method) => {
            return AuthDecision::Establish { token, location: location_without_token(req.uri) };
        }
        Credential::Header(token) | Credential::Cookie(token) | Credential::Query(token) if token_matches(&token, digest) => {
            return AuthDecision::Allow;
        }
        _ => {}
    }
    if admitted_without_key(&classify_request(req), owner) {
        return AuthDecision::Allow;
    }
    let accepts_html = header_str(req.headers, "accept").is_some_and(|a| a.contains("text/html"));
    AuthDecision::Challenge { wants: if is_navigation(req.method) && accepts_html { Wants::Html } else { Wants::Json } }
}

// ---------------------------------------------------------------------------------------------
// Pairing codes
// ---------------------------------------------------------------------------------------------

/// One-time codes for the Connect-mobile QR: the key never lands in the phone's history, a proxy
/// log or a screenshot. Single use, five minutes, in memory (a restart voids them: the safe side).
#[derive(Default)]
pub struct PairingStore {
    outstanding: Mutex<Vec<(String, Instant)>>,
}

impl PairingStore {
    /// A fresh code and its expiry in epoch milliseconds (the wire's `expiresAt`).
    pub fn issue(&self) -> (String, i64) {
        let mut bytes = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut bytes);
        let code = base64::Engine::encode(&base64::engine::general_purpose::URL_SAFE_NO_PAD, bytes);
        let mut outstanding = self.outstanding.lock().unwrap_or_else(|e| e.into_inner());
        if outstanding.len() >= MAX_OUTSTANDING_CODES {
            outstanding.remove(0);
        }
        outstanding.push((code.clone(), Instant::now() + PAIRING_TTL));
        let expires_at = chrono::Utc::now().timestamp_millis() + PAIRING_TTL.as_millis() as i64;
        (code, expires_at)
    }

    /// Consumes the code whether or not it is still live: a second scan never works.
    pub fn redeem(&self, code: &str) -> bool {
        let mut outstanding = self.outstanding.lock().unwrap_or_else(|e| e.into_inner());
        let Some(index) = outstanding.iter().position(|(c, _)| c == code) else { return false };
        outstanding.remove(index).1 > Instant::now()
    }
}

// ---------------------------------------------------------------------------------------------
// Runtime: policy + owner watch + pairing + mobile access
// ---------------------------------------------------------------------------------------------

pub struct AuthRuntime {
    pub policy: AuthPolicy,
    pub key: KeyLocation,
    pub pairing: PairingStore,
    owner: Arc<RwLock<TailnetOwner>>,
}

fn env_trimmed(name: &str) -> Option<String> {
    std::env::var(name).ok().map(|v| v.trim().to_string()).filter(|v| !v.is_empty())
}

impl AuthRuntime {
    pub fn from_env(config: &ServerConfig) -> Self {
        let inline = env_trimmed("UNLEASHD_AUTH_TOKEN");
        let file = env_trimmed("UNLEASHD_AUTH_TOKEN_FILE");
        let default_path = config.auth_token_default_path();
        let key = match (&inline, &file) {
            (Some(_), _) => KeyLocation::Env,
            (None, Some(path)) => KeyLocation::File { path: path.clone() },
            (None, None) => KeyLocation::File { path: default_path.display().to_string() },
        };
        let disabled = std::env::var("UNLEASHD_AUTH_DISABLED").ok().as_deref() == Some("1");
        let runtime = Self::new(resolve_policy(inline, file.map(PathBuf::from), disabled, &default_path), key);
        match &runtime.policy {
            AuthPolicy::Invalid { error } => tracing::error!(%error, "auth: key unusable; gate refuses all"),
            _ => tracing::info!("{}", runtime.describe()),
        }
        if matches!(runtime.policy, AuthPolicy::Required { .. }) {
            runtime.watch_tailnet_owner();
        }
        runtime
    }

    pub fn new(policy: AuthPolicy, key: KeyLocation) -> Self {
        Self { policy, key, pairing: PairingStore::default(), owner: Arc::new(RwLock::new(TailnetOwner::Unknown)) }
    }

    pub fn describe(&self) -> &'static str {
        match self.policy {
            AuthPolicy::Required { .. } => "auth: key required, except this machine's browser and the owner's tailnet devices",
            AuthPolicy::Open => "auth: DISABLED by UNLEASHD_AUTH_DISABLED=1 — every reachable host has full access",
            AuthPolicy::Invalid { .. } => "auth: key unusable — every gated request is refused",
        }
    }

    /// The last owner read; `Unknown` until the first read lands (tailnet devices then need the key).
    pub fn owner(&self) -> TailnetOwner {
        self.owner.read().map(|o| o.clone()).unwrap_or(TailnetOwner::Unknown)
    }

    pub fn decide(&self, req: &GateRequest) -> AuthDecision {
        decide_auth(&self.policy, req, &self.owner())
    }

    /// Re-read every minute: Tailscale can sign in or out while the server runs. A failed read
    /// keeps the last value (mapping it to Unknown signed the owner's phone out on one slow
    /// `tailscale status`; 2026-10-05). A real sign-out still lands: it reads Unknown.
    fn watch_tailnet_owner(&self) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else { return };
        let slot = self.owner.clone();
        handle.spawn(async move {
            let mut tick = tokio::time::interval(OWNER_REFRESH);
            loop {
                tick.tick().await;
                if let Ok(next) = read_tailnet_owner().await {
                    if let Ok(mut owner) = slot.write() {
                        *owner = next;
                    }
                }
            }
        });
    }

    /// `MobileAccess` (shared/src/mobile-access.ts): the first unmet step, or the HTTPS URL. The
    /// URL is read from Tailscale itself, never composed from a guess: only a Serve handler on this
    /// node's CURRENT name proxying to `ui_port` counts (the MagicDNS rename of 2026-09-09).
    pub async fn mobile_access(&self, ui_port: u16) -> Value {
        self.read_mobile_access(ui_port).await.unwrap_or_else(|message| json!({ "kind": "failed", "message": message }))
    }

    async fn read_mobile_access(&self, ui_port: u16) -> Result<Value, String> {
        let Some((cli, status)) = find_tailscale().await? else {
            return Ok(json!({ "kind": "tailscale_missing" }));
        };
        let state = status["BackendState"].as_str().unwrap_or("NoState");
        let host = status["Self"]["DNSName"].as_str().unwrap_or("").trim_end_matches('.');
        if state != "Running" || host.is_empty() {
            return Ok(json!({ "kind": "tailscale_stopped", "state": state }));
        }
        let serve = run_json(cli, &["serve", "status", "--json"]).await.map_err(|e| match e {
            CliError::Missing => "tailscale CLI disappeared".to_string(),
            CliError::Failed(message) => message,
        })?;
        let serving = serves_ui(&serve, host, ui_port);
        match &self.policy {
            // Serve connects from loopback, so open auth would publish the app unsigned.
            AuthPolicy::Open => {
                return Ok(json!({
                    "kind": "access_key_missing",
                    "command": "unset UNLEASHD_AUTH_DISABLED",
                    "exposed": serving,
                }));
            }
            AuthPolicy::Invalid { error } => return Err(error.clone()),
            AuthPolicy::Required { .. } => {}
        }
        if !serving {
            return Ok(json!({
                "kind": "serve_missing",
                "host": host,
                "command": format!("tailscale serve --bg --https=443 http://127.0.0.1:{ui_port}"),
            }));
        }
        let funnel = serve["AllowFunnel"][format!("{host}:443").as_str()].as_bool() == Some(true);
        Ok(json!({ "kind": "ready", "url": format!("https://{host}/"), "funnel": funnel, "key": self.key }))
    }

    /// `MobilePairing`: the Serve URL with a one-time code, never the key.
    pub fn pairing_for(&self, ready_url: &str) -> Result<Value, String> {
        let mut link = url::Url::parse(ready_url).and_then(|u| u.join(PAIR_PATH)).map_err(|e| e.to_string())?;
        let (code, expires_at) = self.pairing.issue();
        link.query_pairs_mut().append_pair("code", &code);
        Ok(json!({ "url": link.as_str(), "svg": qr_svg(link.as_str())?, "expiresAt": expires_at }))
    }
}

/// The QR the phone scans, as the TS server's `QRCode.toString(link, { type: 'svg', margin: 1,
/// errorCorrectionLevel: 'M' })`: a one-module quiet zone and one `<path>` of dark runs per row,
/// drawn from the module matrix (the crate's `svg` renderer is not enabled).
fn qr_svg(link: &str) -> Result<String, String> {
    let code = QrCode::with_error_correction_level(link.as_bytes(), EcLevel::M).map_err(|e| e.to_string())?;
    let (width, size) = (code.width(), code.width() + 2);
    let mut path = String::new();
    for (y, row) in code.to_colors().chunks(width).enumerate() {
        let mut x = 0;
        while x < width {
            let run = row[x..].iter().take_while(|c| **c == Color::Dark).count();
            if run > 0 {
                let _ = write!(path, "M{} {}h{run}v1h-{run}z", x + 1, y + 1);
            }
            x += run.max(1);
        }
    }
    Ok(format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {size} {size}" shape-rendering="crispEdges"><rect width="{size}" height="{size}" fill="#fff"/><path fill="#000" d="{path}"/></svg>"##
    ))
}

fn serves_ui(serve: &Value, host: &str, ui_port: u16) -> bool {
    let proxy = serve["Web"][format!("{host}:443").as_str()]["Handlers"]["/"]["Proxy"].as_str().unwrap_or("");
    let Some(rest) = proxy.strip_prefix("http://").or_else(|| proxy.strip_prefix("https://")) else {
        return false;
    };
    let rest = rest.strip_suffix('/').unwrap_or(rest);
    rest.rsplit_once(':')
        .is_some_and(|(h, port)| matches!(h, "127.0.0.1" | "localhost" | "[::1]") && port.parse::<u16>().ok() == Some(ui_port))
}

pub enum CliError {
    Missing,
    Failed(String),
}

/// Run a CLI that prints JSON. A non-JSON answer (the app-bundled CLI printing "The Tailscale GUI
/// failed to start") is an error value, never a crash (it killed the TS server, 2026-10-05).
pub async fn run_json(file: &str, args: &[&str]) -> Result<Value, CliError> {
    let mut command = tokio::process::Command::new(file);
    command.args(args).stdin(Stdio::null()).kill_on_drop(true);
    let what = format!("{file} {}", args.join(" "));
    let output = match tokio::time::timeout(CLI_TIMEOUT, command.output()).await {
        Err(_) => return Err(CliError::Failed(format!("{what} timed out"))),
        Ok(Err(e)) if e.kind() == ErrorKind::NotFound => return Err(CliError::Missing),
        Ok(Err(e)) => return Err(CliError::Failed(format!("{what}: {e}"))),
        Ok(Ok(output)) => output,
    };
    let stdout = String::from_utf8_lossy(&output.stdout);
    let text = stdout.trim();
    // `status` exits non-zero while logged out but still prints the state we need.
    if !output.status.success() && !text.starts_with('{') {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let detail: String = stderr.trim().chars().take(200).collect();
        return Err(CliError::Failed(format!("{what} exited {}: {detail}", output.status)));
    }
    serde_json::from_str(if text.is_empty() { "{}" } else { text })
        .map_err(|_| CliError::Failed(format!("{what} printed: {}", text.chars().take(200).collect::<String>())))
}

/// The first Tailscale CLI that runs, with its `status --json`; `None` when none is installed.
pub async fn find_tailscale() -> Result<Option<(&'static str, Value)>, String> {
    for path in TAILSCALE_CANDIDATES {
        match run_json(path, &["status", "--json", "--peers=false"]).await {
            Ok(status) => return Ok(Some((path, status))),
            Err(CliError::Missing) => continue,
            Err(CliError::Failed(message)) => return Err(message),
        }
    }
    Ok(None)
}

/// κ: `tailscale status --json` → owner. A tagged or logged-out node has no owning user.
async fn read_tailnet_owner() -> Result<TailnetOwner, String> {
    let Some((_, status)) = find_tailscale().await? else { return Ok(TailnetOwner::Unknown) };
    let login = status["Self"]["UserID"]
        .as_i64()
        .and_then(|id| status["User"][id.to_string().as_str()]["LoginName"].as_str())
        .filter(|login| !login.is_empty());
    Ok(login.map_or(TailnetOwner::Unknown, |login| TailnetOwner::Known { login: login.to_string() }))
}

// ---------------------------------------------------------------------------------------------
// Cookies, responses, routes
// ---------------------------------------------------------------------------------------------

/// encodeURIComponent's unreserved set; everything else is %XX.
fn pct_encode(text: &str) -> String {
    text.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

fn pct_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let hex = |c: u8| (c as char).to_digit(16);
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                out.push((hi * 16 + lo) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Lax, not Strict: Strict withholds the cookie when a link from Messages/Mail opens the app. Lax
/// still withholds it from cross-site fetch, XHR, the WS handshake and cross-site POSTs.
pub fn session_cookie(token: &str, secure: bool) -> String {
    let secure = if secure { "; Secure" } else { "" };
    format!("{SESSION_COOKIE}={}; Path=/; HttpOnly; SameSite=Lax; Max-Age={COOKIE_MAX_AGE_SECONDS}{secure}", pct_encode(token))
}

fn cleared_cookie() -> String {
    format!("{SESSION_COOKIE}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0")
}

fn is_secure(headers: &HeaderMap) -> bool {
    header_str(headers, "x-forwarded-proto").and_then(|p| p.split(',').next()).is_some_and(|p| p.trim() == "https")
}

/// Only same-origin paths are honoured, so a crafted `redirectTo` is never an open redirect.
pub fn safe_redirect_target(value: Option<&str>) -> String {
    match value {
        Some(v) if v.starts_with('/') && !v.starts_with("//") => v.to_string(),
        _ => "/".to_string(),
    }
}

fn with_header(mut response: Response, name: header::HeaderName, value: Option<&str>) -> Response {
    if let Some(value) = value.and_then(|v| HeaderValue::from_str(v).ok()) {
        response.headers_mut().insert(name, value);
    }
    response
}

/// 302 Found, as the TS gate sends (axum's `Redirect::to` is 303).
fn found(location: &str, cookie: Option<&str>) -> Response {
    let response = with_header(StatusCode::FOUND.into_response(), header::LOCATION, Some(location));
    with_header(response, header::SET_COOKIE, cookie)
}

fn refused(error: &str) -> Response {
    let body = json!({ "error": "auth_misconfigured", "message": error });
    (StatusCode::SERVICE_UNAVAILABLE, Json(body)).into_response()
}

/// Peer of the connection. Absent ConnectInfo (a router served without
/// `into_make_service_with_connect_info`) reads as a non-loopback peer: fail closed, never local.
fn peer_of(req: &Request) -> IpAddr {
    req.extensions().get::<ConnectInfo<SocketAddr>>().map_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED), |ConnectInfo(addr)| addr.ip())
}

fn gate_request(req: &Request) -> GateRequest<'_> {
    GateRequest { method: req.method(), uri: req.uri(), headers: req.headers(), peer: peer_of(req) }
}

/// Mount BEFORE every gated route (lib.rs layers it over the API, WS and SPA).
pub async fn auth_middleware(State(state): State<AppState>, req: Request, next: Next) -> Response {
    let decision = state.auth.decide(&gate_request(&req));
    match decision {
        AuthDecision::Allow => next.run(req).await,
        AuthDecision::Establish { token, location } => {
            // A WS upgrade cannot follow a redirect; a valid key admits it as-is.
            if req.headers().contains_key(header::UPGRADE) {
                return next.run(req).await;
            }
            found(&location, Some(&session_cookie(&token, is_secure(req.headers()))))
        }
        AuthDecision::Challenge { wants: Wants::Json } => {
            let body = json!({ "error": "unauthorized", "message": "Missing or invalid access key" });
            (StatusCode::UNAUTHORIZED, Json(body)).into_response()
        }
        AuthDecision::Challenge { wants: Wants::Html } => {
            let target = req.uri().path_and_query().map_or("/", |pq| pq.as_str());
            (StatusCode::UNAUTHORIZED, Html(login_html(Notice::None, target))).into_response()
        }
        AuthDecision::Refuse { error } => refused(&error),
    }
}

/// Login/logout/pair answer without a credential, so they are mounted outside the gate.
pub fn public_routes() -> Router<AppState> {
    Router::new().route(LOGIN_PATH, get(login_page).post(login_submit)).route(LOGOUT_PATH, get(logout)).route(PAIR_PATH, get(pair))
}

async fn login_page(State(state): State<AppState>, req: Request) -> Response {
    let redirect_to = safe_redirect_target(query_param(req.uri(), "redirectTo").as_deref());
    // Already admitted: a form would only ask for a key nobody needs.
    if state.auth.decide(&gate_request(&req)) == AuthDecision::Allow {
        return found(&redirect_to, None);
    }
    let notice = Notice::from_query(query_param(req.uri(), "error").as_deref());
    Html(login_html(notice, &redirect_to)).into_response()
}

/// The enhanced form asks for JSON to tell "wrong key" from "server unreachable"; a plain form
/// POST (no JS) gets HTML and a 302.
async fn login_submit(State(state): State<AppState>, headers: HeaderMap, body: Bytes) -> Response {
    let fields: Vec<(String, String)> = if header_str(&headers, "content-type").is_some_and(|c| c.contains("json")) {
        serde_json::from_slice::<Value>(&body)
            .ok()
            .and_then(|v| v.as_object().cloned())
            .map(|o| o.into_iter().filter_map(|(k, v)| Some((k, v.as_str()?.to_string()))).collect())
            .unwrap_or_default()
    } else {
        form_urlencoded::parse(&body).map(|(k, v)| (k.into_owned(), v.into_owned())).collect()
    };
    let field = |name: &str| fields.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str());
    let redirect_to = safe_redirect_target(field("redirectTo"));
    let accept = header_str(&headers, "accept").unwrap_or("");
    let wants_json = accept.contains("application/json") && !accept.contains("text/html");
    let digest = match &state.auth.policy {
        AuthPolicy::Open if wants_json => return Json(json!({ "ok": true, "redirectTo": redirect_to })).into_response(),
        AuthPolicy::Open => return found(&redirect_to, None),
        AuthPolicy::Invalid { error } => return refused(error),
        AuthPolicy::Required { digest, .. } => digest,
    };
    let submitted = field("token").unwrap_or("").trim();
    if submitted.is_empty() || !token_matches(submitted, digest) {
        if wants_json {
            return (StatusCode::UNAUTHORIZED, Json(json!({ "ok": false, "error": "invalid_key" }))).into_response();
        }
        return (StatusCode::UNAUTHORIZED, Html(login_html(Notice::InvalidKey, &redirect_to))).into_response();
    }
    let cookie = session_cookie(submitted, is_secure(&headers));
    if wants_json {
        let response = Json(json!({ "ok": true, "redirectTo": redirect_to })).into_response();
        return with_header(response, header::SET_COOKIE, Some(&cookie));
    }
    found(&redirect_to, Some(&cookie))
}

async fn logout() -> Response {
    found(&format!("{LOGIN_PATH}?error=signed-out"), Some(&cleared_cookie()))
}

/// The QR lands here: the code is exchanged for the same year-long cookie the form sets.
async fn pair(State(state): State<AppState>, req: Request) -> Response {
    let code = query_param(req.uri(), "code").unwrap_or_default();
    match &state.auth.policy {
        AuthPolicy::Open => found("/", None),
        AuthPolicy::Invalid { error } => refused(error),
        AuthPolicy::Required { raw_token, .. } => {
            if code.is_empty() || !state.auth.pairing.redeem(&code) {
                return found(&format!("{LOGIN_PATH}?error=pairing-expired"), None);
            }
            found("/", Some(&session_cookie(raw_token, is_secure(req.headers()))))
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Login page: standalone, server-rendered — it must render before any app JS is reachable.
// ---------------------------------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Notice {
    None,
    InvalidKey,
    SignedOut,
    PairingExpired,
}

impl Notice {
    fn from_query(value: Option<&str>) -> Self {
        match value {
            Some("invalid-key") => Notice::InvalidKey,
            Some("signed-out") => Notice::SignedOut,
            Some("pairing-expired") => Notice::PairingExpired,
            _ => Notice::None,
        }
    }

    fn markup(self) -> &'static str {
        match self {
            Notice::None => "",
            Notice::InvalidKey => r#"<p class="notice err" role="alert">Invalid access key, try again.</p>"#,
            Notice::SignedOut => r#"<p class="notice" role="status">You have been signed out.</p>"#,
            Notice::PairingExpired => {
                r#"<p class="notice err" role="alert">That QR code was already used or has expired. Show a new one in Setup → Connect from mobile.</p>"#
            }
        }
    }
}

fn escape_html(text: &str) -> String {
    text.replace('&', "&amp;").replace('"', "&quot;").replace('<', "&lt;").replace('>', "&gt;")
}

fn login_html(notice: Notice, redirect_to: &str) -> String {
    format!(
        r#"<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>Buddies — sign in</title>
<style>
:root{{color-scheme:dark}}*{{box-sizing:border-box}}
body{{margin:0;min-height:100svh;display:grid;place-items:center;padding:24px 16px;background:#002b36;color:#93a1a1;font:16px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}}
main{{width:min(380px,100%)}}h1{{font-size:1.5rem;margin:0 0 6px;color:#eee8d5}}.lede,.hint{{color:#657b83;font-size:.92rem}}
form{{display:grid;gap:12px}}input{{font-size:16px;padding:12px 14px;border-radius:10px;background:#073642;color:#93a1a1;border:1px solid #586e75}}
button{{font-size:16px;padding:12px;border-radius:10px;border:0;background:#6c71c4;color:#fdf6e3;font-weight:600;cursor:pointer}}
.notice{{padding:10px 12px;border-radius:8px;background:#073642}}.err{{color:#fdf6e3;background:#5c1f1e}}code{{font:.85em ui-monospace,Menlo,monospace}}
</style></head><body><main>
<h1>Buddies</h1><p class="lede">This server is private. Enter your access key to continue.</p>
{notice}
<form method="post" action="{LOGIN_PATH}">
<input type="hidden" name="redirectTo" value="{redirect}">
<input type="password" name="token" placeholder="Access key" autocomplete="current-password" autocapitalize="off" spellcheck="false" autofocus required aria-label="Access key">
<button type="submit">Unlock</button>
</form>
<p class="hint">Easiest: on the computer running Buddies, open Setup → Connect from mobile and scan the QR code. The key itself is in <code>~/.agent-viewer/auth-token</code>.</p>
</main></body></html>"#,
        notice = notice.markup(),
        redirect = escape_html(redirect_to),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderName;

    const KEY: &str = "0123456789abcdef0123456789abcdef";

    struct Owned {
        method: Method,
        uri: Uri,
        headers: HeaderMap,
        peer: IpAddr,
    }

    impl Owned {
        fn gate(&self) -> GateRequest<'_> {
            GateRequest { method: &self.method, uri: &self.uri, headers: &self.headers, peer: self.peer }
        }
    }

    fn request(method: &str, peer: &str, uri: &str, headers: &[(&'static str, &str)]) -> Owned {
        let mut map = HeaderMap::new();
        for (name, value) in headers {
            map.append(HeaderName::from_static(*name), HeaderValue::from_str(value).unwrap());
        }
        Owned {
            method: Method::from_bytes(method.as_bytes()).unwrap(),
            uri: uri.parse().unwrap(),
            headers: map,
            peer: peer.parse().unwrap(),
        }
    }

    fn decide(req: &Owned, owner: &TailnetOwner) -> AuthDecision {
        decide_auth(&required(KEY.to_string()), &req.gate(), owner)
    }

    const LAN: &str = "192.168.1.20";
    const JSON_CHALLENGE: AuthDecision = AuthDecision::Challenge { wants: Wants::Json };

    #[test]
    fn open_policy_allows_anyone() {
        let req = request("GET", LAN, "/api/settings", &[("host", "mac.lan:3001")]);
        assert_eq!(decide_auth(&AuthPolicy::Open, &req.gate(), &TailnetOwner::Unknown), AuthDecision::Allow);
    }

    #[test]
    fn short_key_fails_closed() {
        let req = request("GET", "127.0.0.1", "/", &[("host", "localhost:3001")]);
        let decision = decide_auth(&required("short".into()), &req.gate(), &TailnetOwner::Unknown);
        assert!(matches!(decision, AuthDecision::Refuse { .. }));
    }

    #[test]
    fn bearer_and_cookie_admit_a_remote_peer() {
        let bearer = format!("Bearer {KEY}");
        let req = request("POST", LAN, "/api/mkdir", &[("host", "mac.lan:3001"), ("authorization", bearer.as_str())]);
        assert_eq!(decide(&req, &TailnetOwner::Unknown), AuthDecision::Allow);
        let cookie = format!("other=1; {SESSION_COOKIE}={KEY}");
        let req = request("GET", LAN, "/api/settings", &[("host", "mac.lan:3001"), ("cookie", cookie.as_str())]);
        assert_eq!(decide(&req, &TailnetOwner::Unknown), AuthDecision::Allow);
        let req = request("GET", LAN, "/api/settings", &[("host", "mac.lan:3001"), ("authorization", "Bearer wrong-key-0123456789")]);
        assert_eq!(decide(&req, &TailnetOwner::Unknown), JSON_CHALLENGE);
    }

    #[test]
    fn query_token_establishes_a_cookie_and_strips_itself() {
        let uri = format!("/chat/1?x=2&token={KEY}");
        let req = request("GET", LAN, &uri, &[("host", "mac.lan:3001")]);
        assert_eq!(
            decide(&req, &TailnetOwner::Unknown),
            AuthDecision::Establish { token: KEY.to_string(), location: "/chat/1?x=2".to_string() }
        );
        let req = request("POST", LAN, &uri, &[("host", "mac.lan:3001")]);
        assert_eq!(decide(&req, &TailnetOwner::Unknown), AuthDecision::Allow);
    }

    #[test]
    fn this_machines_browser_needs_no_key() {
        let req = request("GET", "127.0.0.1", "/api/settings", &[("host", "localhost:3001")]);
        assert_eq!(decide(&req, &TailnetOwner::Unknown), AuthDecision::Allow);
        let own = request("GET", "::1", "/ws", &[("host", "localhost:3001"), ("origin", "http://localhost:3001")]);
        assert_eq!(decide(&own, &TailnetOwner::Unknown), AuthDecision::Allow);
    }

    #[test]
    fn cross_origin_and_rebinding_are_rejected() {
        let cross = request("GET", "127.0.0.1", "/ws", &[("host", "localhost:3001"), ("origin", "https://evil.example")]);
        assert_eq!(decide(&cross, &TailnetOwner::Unknown), JSON_CHALLENGE);
        let null = request("GET", "127.0.0.1", "/ws", &[("host", "localhost:3001"), ("origin", "null")]);
        assert_eq!(decide(&null, &TailnetOwner::Unknown), JSON_CHALLENGE);
        let rebound = request("GET", "127.0.0.1", "/", &[("host", "evil.example:3001"), ("accept", "text/html")]);
        assert_eq!(decide(&rebound, &TailnetOwner::Unknown), AuthDecision::Challenge { wants: Wants::Html });
        let forwarded = request("GET", "127.0.0.1", "/api/x", &[("host", "localhost"), ("x-forwarded-for", "10.0.0.5")]);
        assert_eq!(decide(&forwarded, &TailnetOwner::Unknown), JSON_CHALLENGE);
    }

    #[test]
    fn tailnet_header_admits_only_the_owner_from_loopback() {
        let owner = TailnetOwner::Known { login: "me@example.com".into() };
        let headers = [("host", "mac.tail.ts.net"), ("tailscale-user-login", "me@example.com")];
        let served = request("GET", "127.0.0.1", "/api/settings", &headers);
        assert_eq!(decide(&served, &owner), AuthDecision::Allow);
        assert_eq!(decide(&served, &TailnetOwner::Unknown), JSON_CHALLENGE);
        let forged = request("GET", LAN, "/api/settings", &headers);
        assert_eq!(decide(&forged, &owner), JSON_CHALLENGE);
        let shared = request("GET", "127.0.0.1", "/", &[("host", "mac.tail.ts.net"), ("tailscale-user-login", "guest@x.com")]);
        assert_eq!(decide(&shared, &owner), JSON_CHALLENGE);
        let funnel = request("GET", "127.0.0.1", "/", &[("host", "localhost"), ("tailscale-funnel-request", "?1")]);
        assert_eq!(decide(&funnel, &owner), JSON_CHALLENGE);
    }

    #[test]
    fn pairing_codes_are_single_use() {
        let store = PairingStore::default();
        let (code, _) = store.issue();
        assert!(store.redeem(&code));
        assert!(!store.redeem(&code));
        assert!(!store.redeem("never-issued"));
    }

    #[test]
    fn qr_svg_paths_redraw_the_module_matrix() {
        let link = "https://mac.tail1234.ts.net/__auth/pair?code=AbCdEfGhIjKlMnOpQrStUv";
        let svg = qr_svg(link).unwrap();
        let code = QrCode::with_error_correction_level(link.as_bytes(), EcLevel::M).unwrap();
        let size = code.width() + 2;
        assert!(svg.contains(&format!(r#"viewBox="0 0 {size} {size}""#)));
        // Replay every `M x y h run` back onto a grid: it must equal the dark modules exactly.
        let d = svg.split(r#"d=""#).nth(1).unwrap().split('"').next().unwrap();
        let mut drawn = vec![false; code.width() * code.width()];
        for cmd in d.split('M').filter(|c| !c.is_empty()) {
            let (xy, rest) = cmd.split_once('h').unwrap();
            let (x, y) = xy.split_once(' ').unwrap();
            let (x, y): (usize, usize) = (x.parse::<usize>().unwrap() - 1, y.parse::<usize>().unwrap() - 1);
            let run: usize = rest.split('v').next().unwrap().parse().unwrap();
            (x..x + run).for_each(|cx| drawn[y * code.width() + cx] = true);
        }
        let dark: Vec<bool> = code.to_colors().iter().map(|c| *c == Color::Dark).collect();
        assert_eq!(drawn, dark);
    }

    #[test]
    fn cookie_round_trips_and_redirects_stay_same_origin() {
        let cookie = session_cookie("a b;c", true);
        let value = cookie.split(';').next().unwrap().split_once('=').unwrap().1;
        assert_eq!(pct_decode(value), "a b;c");
        assert!(cookie.ends_with("; Secure"));
        assert_eq!(safe_redirect_target(Some("//evil.example")), "/");
        assert_eq!(safe_redirect_target(Some("/chat/1?x=1")), "/chat/1?x=1");
    }
}
