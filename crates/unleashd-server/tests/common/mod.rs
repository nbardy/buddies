//! Real-process scaffolding for the regression guards ported from the Node server's tests
//! (`server/test/*`, deleted in 1f40427): a temp-store `unleashd-server` binary, a raw-socket HTTP
//! client that may send any `Host`/`Origin`, and a WebSocket client that inflates gzip hellos.
//!
//! Every backend runs with a scrubbed environment: no real HOME, a PATH of fakes plus `/usr/bin`,
//! temp stores, an upstream checkout that is not a git repository. Nothing reaches the owner's
//! stores or a real agent CLI.
#![allow(dead_code)]

use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::{self, Message, client::IntoClientRequest};

pub const TOKEN: &str = "b8e4d1fa03c25769b8e4d1fa03c25769";
pub const PROTOCOL: u32 = 4;

/// One temp tree: `home`, `data`, `buddies`, `bin` (fakes on PATH), `fake` (their scratch files).
pub struct Stores {
    pub root: tempfile::TempDir,
}

/// A fake CLI that outlives its test must not outlive the machine's patience: every pid a fake
/// recorded in `<fake>/*.pid` is killed when the stores go.
impl Drop for Stores {
    fn drop(&mut self) {
        let Ok(entries) = std::fs::read_dir(self.fake()) else { return };
        for entry in entries.flatten().filter(|e| e.path().extension().is_some_and(|x| x == "pid")) {
            if let Some(pid) = std::fs::read_to_string(entry.path()).ok().and_then(|t| t.trim().parse::<u32>().ok()) {
                signal_pid(pid, "KILL");
            }
        }
    }
}

impl Stores {
    pub fn new() -> Self {
        let root = tempfile::tempdir().expect("tempdir");
        let stores = Self { root };
        for dir in [stores.home(), stores.data(), stores.buddies(), stores.bin(), stores.fake(), stores.workspace()] {
            std::fs::create_dir_all(dir).unwrap();
        }
        stores
    }

    pub fn home(&self) -> PathBuf {
        self.root.path().join("home")
    }
    pub fn data(&self) -> PathBuf {
        self.root.path().join("data")
    }
    pub fn buddies(&self) -> PathBuf {
        self.root.path().join("buddies")
    }
    pub fn bin(&self) -> PathBuf {
        self.root.path().join("bin")
    }
    /// Where fake CLIs leave their marker files.
    pub fn fake(&self) -> PathBuf {
        self.root.path().join("fake")
    }
    pub fn workspace(&self) -> PathBuf {
        self.root.path().join("workspace")
    }

    /// An executable on the backend's PATH.
    pub fn write_bin(&self, name: &str, script: &str) {
        use std::os::unix::fs::PermissionsExt;
        let path = self.bin().join(name);
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    pub fn marker(&self, name: &str) -> bool {
        self.fake().join(name).exists()
    }
    pub fn read_marker(&self, name: &str) -> String {
        std::fs::read_to_string(self.fake().join(name)).unwrap_or_default()
    }
    pub fn touch_marker(&self, name: &str) {
        std::fs::write(self.fake().join(name), "").unwrap();
    }
}

/// How one backend process is started.
#[derive(Clone, Default)]
pub struct Options {
    /// Extra environment, after the defaults.
    pub env: Vec<(String, String)>,
    /// A data directory other than `<root>/data` (two backends sharing one Buddies store).
    pub data_dir: Option<PathBuf>,
    /// Keep the gate on with this key (default: `UNLEASHD_AUTH_DISABLED=1`).
    pub token: Option<String>,
    /// Set no auth variable at all: a fresh install, whose key the server makes for itself.
    pub fresh_install: bool,
    /// Pre-chosen port (the fake `tailscale` has to name it).
    pub port: Option<u16>,
    pub client_dist: Option<PathBuf>,
}

impl Options {
    pub fn env(mut self, key: &str, value: impl Into<String>) -> Self {
        self.env.push((key.to_string(), value.into()));
        self
    }
    /// Buddy execution on a temp store needs the explicit opt-in (config.rs).
    pub fn executing(self) -> Self {
        self.env("UNLEASHD_BUDDY_EXECUTION", "1")
    }
    pub fn token(mut self) -> Self {
        self.token = Some(TOKEN.to_string());
        self
    }
    pub fn fresh_install(mut self) -> Self {
        self.fresh_install = true;
        self
    }
}

pub fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

pub struct Backend {
    child: Child,
    pub port: u16,
    log: Arc<Mutex<String>>,
}

impl Backend {
    pub fn start(stores: &Stores, options: &Options) -> Backend {
        // `free_port` releases its port before the backend binds it, so on a loaded machine another
        // process can take it first: execution_adoption failed with EADDRINUSE on 2026-12-15 (load
        // 20-85). A port the test did not pre-choose is retried on a fresh one.
        for _ in 0..4 {
            match Backend::try_start(stores, options) {
                Ok(backend) => return backend,
                Err(log) if options.port.is_none() && log.contains("Address already in use") => continue,
                Err(log) => panic!("backend exited before listening:\n{log}"),
            }
        }
        panic!("backend found no free port in 4 tries");
    }

    fn try_start(stores: &Stores, options: &Options) -> Result<Backend, String> {
        let port = options.port.unwrap_or_else(free_port);
        let data = options.data_dir.clone().unwrap_or_else(|| stores.data());
        let mut command = Command::new(env!("CARGO_BIN_EXE_unleashd-server"));
        command
            .env_clear()
            .env("HOME", stores.home())
            .env("PATH", format!("{}:/usr/bin:/bin", stores.bin().display()))
            .env("UNLEASHD_DATA_DIR", &data)
            .env("BUDDIES_HOME", stores.buddies())
            .env("UNLEASHD_BUDDIES_DB", stores.buddies().join("buddies-v3.sqlite"))
            .env("HOST", "127.0.0.1")
            .env("PORT", port.to_string())
            .env("FAKE_DIR", stores.fake())
            // Not a git checkout: the upstream bootstrap and its 6-hourly fetch find nothing to do.
            .env("UNLEASHD_CHECKOUT_ROOT", stores.home())
            .env("RUST_LOG", "info");
        match (&options.token, options.fresh_install) {
            (Some(token), _) => command.env("UNLEASHD_AUTH_TOKEN", token),
            (None, true) => &mut command,
            (None, false) => command.env("UNLEASHD_AUTH_DISABLED", "1"),
        };
        if let Some(dist) = &options.client_dist {
            command.env("UNLEASHD_CLIENT_DIST", dist);
        }
        for (key, value) in &options.env {
            command.env(key, value);
        }
        let mut child = command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().expect("spawn backend");
        let log = Arc::new(Mutex::new(String::new()));
        let pipes: [Option<Box<dyn Read + Send>>; 2] = [
            child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>),
            child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>),
        ];
        for mut pipe in pipes.into_iter().flatten() {
            let log = Arc::clone(&log);
            std::thread::spawn(move || {
                let mut buf = [0u8; 4096];
                while let Ok(n) = pipe.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                    log.lock().unwrap().push_str(&String::from_utf8_lossy(&buf[..n]));
                }
            });
        }
        let mut backend = Backend { child, port, log };
        backend.wait_listening()?;
        Ok(backend)
    }

    fn wait_listening(&mut self) -> Result<(), String> {
        let deadline = Instant::now() + Duration::from_secs(90);
        loop {
            if self.log().contains("unleashd-server listening") {
                return Ok(());
            }
            if let Some(status) = self.child.try_wait().unwrap() {
                // Let the pipe readers drain what the child wrote before it exited.
                std::thread::sleep(Duration::from_millis(100));
                return Err(format!("({status}) {}", self.log()));
            }
            assert!(Instant::now() < deadline, "backend never listened:\n{}", self.log());
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    pub fn log(&self) -> String {
        self.log.lock().unwrap().clone()
    }
    pub fn pid(&self) -> u32 {
        self.child.id()
    }
    pub fn exited(&mut self) -> bool {
        self.child.try_wait().unwrap().is_some()
    }
    /// SIGKILL and reap: the abrupt death the adoption and lease guards are about.
    pub fn kill(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
    pub fn signal(&self, signal: &str) {
        signal_pid(self.pid(), signal);
    }
    pub fn http(&self, method: &str, path: &str, headers: &[(&str, &str)], body: &[u8]) -> Reply {
        http(self.port, method, path, headers, body)
    }
    pub fn get(&self, path: &str) -> Reply {
        self.http("GET", path, &[], b"")
    }
    /// JSON call as an admitted caller (this machine's browser needs no key).
    pub fn api(&self, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        let payload = body.map(|b| b.to_string()).unwrap_or_default();
        let headers = [("content-type", "application/json")];
        let reply = self.http(method, path, &headers, payload.as_bytes());
        (reply.status, serde_json::from_slice(&reply.body).unwrap_or(Value::Null))
    }
    pub fn ws_url(&self, query: &str) -> String {
        format!("ws://127.0.0.1:{}/ws{query}", self.port)
    }
}

impl Drop for Backend {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub fn signal_pid(pid: u32, signal: &str) -> bool {
    Command::new("kill").arg(format!("-{signal}")).arg(pid.to_string()).stderr(Stdio::null()).status().is_ok_and(|s| s.success())
}

pub fn process_alive(pid: u32) -> bool {
    signal_pid(pid, "0")
}

/// Poll `read` until `ok` holds; the panic names `what` and the last value.
pub fn eventually<T: std::fmt::Debug>(what: &str, within: Duration, mut read: impl FnMut() -> T, ok: impl Fn(&T) -> bool) -> T {
    let deadline = Instant::now() + within;
    loop {
        let value = read();
        if ok(&value) {
            return value;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}; last: {value:?}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

// ── HTTP over a raw socket ──────────────────────────────────────────────────────────────────────
// HTTP/1.0: the body is delimited by EOF (no chunking to undo), and any `Host` or `Origin` can be
// sent, which fetch refuses (the rebinding and cross-site cases).

#[derive(Debug)]
pub struct Reply {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Reply {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.as_str())
    }
    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.body).into_owned()
    }
    pub fn json(&self) -> Value {
        serde_json::from_slice(&self.body).unwrap_or_else(|e| panic!("not JSON ({e}): {}", self.text()))
    }
    pub fn gunzip(&self) -> String {
        let mut out = String::new();
        flate2::read::GzDecoder::new(&self.body[..]).read_to_string(&mut out).expect("gzip body");
        out
    }
}

pub fn http(port: u16, method: &str, path: &str, headers: &[(&str, &str)], body: &[u8]) -> Reply {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).expect("connect");
    stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
    let mut request = format!("{method} {path} HTTP/1.0\r\n");
    if !headers.iter().any(|(k, _)| k.eq_ignore_ascii_case("host")) {
        request.push_str(&format!("host: 127.0.0.1:{port}\r\n"));
    }
    for (key, value) in headers {
        request.push_str(&format!("{key}: {value}\r\n"));
    }
    request.push_str(&format!("content-length: {}\r\n\r\n", body.len()));
    stream.write_all(request.as_bytes()).unwrap();
    stream.write_all(body).unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).expect("read response");
    parse_reply(&raw)
}

fn parse_reply(raw: &[u8]) -> Reply {
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").expect("response head");
    let head = String::from_utf8_lossy(&raw[..split]).into_owned();
    let mut lines = head.split("\r\n");
    let status = lines.next().unwrap().split_whitespace().nth(1).unwrap().parse().unwrap();
    let headers = lines.filter_map(|l| l.split_once(':')).map(|(k, v)| (k.trim().to_string(), v.trim().to_string())).collect();
    Reply { status, headers, body: raw[split + 4..].to_vec() }
}

/// The status of a WebSocket upgrade sent with exactly these headers: 101 admitted, 401 refused.
pub fn upgrade_status(port: u16, query: &str, headers: &[(&str, &str)]) -> u16 {
    let mut stream = TcpStream::connect(("127.0.0.1", port)).expect("connect");
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut request = format!("GET /ws{query} HTTP/1.1\r\n");
    if !headers.iter().any(|(k, _)| k.eq_ignore_ascii_case("host")) {
        request.push_str(&format!("host: 127.0.0.1:{port}\r\n"));
    }
    for (key, value) in headers {
        request.push_str(&format!("{key}: {value}\r\n"));
    }
    request.push_str(
        "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\nsec-websocket-version: 13\r\n\r\n",
    );
    stream.write_all(request.as_bytes()).unwrap();
    let mut head = Vec::new();
    let mut byte = [0u8; 1];
    while !head.ends_with(b"\r\n\r\n") && stream.read(&mut byte).is_ok_and(|n| n == 1) {
        head.push(byte[0]);
    }
    String::from_utf8_lossy(&head).split_whitespace().nth(1).and_then(|s| s.parse().ok()).expect("status line")
}

// ── WebSocket client ────────────────────────────────────────────────────────────────────────────

type Socket = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

pub struct Ws {
    socket: Socket,
    /// Set when the frame the last `next_json` returned was a gzip binary frame.
    pub last_was_binary: bool,
}

impl Ws {
    pub async fn connect(url: &str, headers: &[(&str, &str)]) -> Result<Ws, tungstenite::Error> {
        let mut request = url.into_client_request().unwrap();
        for (key, value) in headers {
            request.headers_mut().insert(
                tungstenite::http::HeaderName::from_bytes(key.as_bytes()).unwrap(),
                tungstenite::http::HeaderValue::from_str(value).unwrap(),
            );
        }
        let (socket, _) = tokio_tungstenite::connect_async(request).await?;
        Ok(Ws { socket, last_was_binary: false })
    }

    /// A v4 socket as an admitted caller.
    pub async fn open(backend: &Backend) -> Ws {
        Ws::connect(&backend.ws_url(&format!("?protocol={PROTOCOL}")), &[]).await.expect("ws connect")
    }

    /// The next data frame as JSON. A binary frame is the gzip hello; it is inflated here.
    pub async fn next_json(&mut self) -> Value {
        loop {
            let message = tokio::time::timeout(Duration::from_secs(20), self.socket.next())
                .await
                .expect("no frame within 20s")
                .expect("socket ended")
                .expect("socket error");
            match message {
                Message::Text(text) => {
                    self.last_was_binary = false;
                    return serde_json::from_str(text.as_str()).expect("text frame is JSON");
                }
                Message::Binary(bytes) => {
                    self.last_was_binary = true;
                    let mut inflated = String::new();
                    flate2::read::GzDecoder::new(&bytes[..]).read_to_string(&mut inflated).expect("binary frame is gzip");
                    return serde_json::from_str(&inflated).expect("inflated frame is JSON");
                }
                Message::Close(frame) => panic!("closed while waiting for a frame: {frame:?}"),
                _ => {}
            }
        }
    }

    /// Frames until one satisfies `want`.
    pub async fn until(&mut self, what: &str, want: impl Fn(&Value) -> bool) -> Value {
        for _ in 0..500 {
            let frame = self.next_json().await;
            if want(&frame) {
                return frame;
            }
        }
        panic!("no frame matched {what}");
    }

    pub async fn hello(&mut self) -> Value {
        let frame = self.next_json().await;
        assert_eq!(frame["type"], "hello", "first frame: {frame}");
        frame
    }

    pub async fn send(&mut self, frame: Value) {
        self.socket.send(Message::Text(frame.to_string().into())).await.expect("send");
    }

    /// Wait for the peer's close frame: (code, reason).
    pub async fn closed_with(&mut self) -> (u16, String) {
        loop {
            let message = tokio::time::timeout(Duration::from_secs(10), self.socket.next()).await.expect("no close within 10s");
            match message {
                Some(Ok(Message::Close(Some(frame)))) => return (frame.code.into(), frame.reason.as_str().to_string()),
                Some(Ok(Message::Close(None))) | None => panic!("closed without a close frame"),
                Some(Ok(_)) => {}
                Some(Err(e)) => panic!("socket error before a close frame: {e}"),
            }
        }
    }

    /// Read (answering pings, as a browser does) for `duration`; true while the socket stayed open.
    pub async fn stays_open_for(&mut self, duration: Duration) -> bool {
        let until = tokio::time::Instant::now() + duration;
        loop {
            match tokio::time::timeout_at(until, self.socket.next()).await {
                Err(_) => return true,
                Ok(Some(Ok(Message::Close(_)))) | Ok(None) | Ok(Some(Err(_))) => return false,
                Ok(Some(Ok(_))) => {}
            }
        }
    }

    pub async fn close(mut self) {
        let _ = self.socket.close(None).await;
    }
}

pub fn chat_config() -> Value {
    json!({ "provider": "claude", "model": { "mode": "default" }, "reasoning": { "mode": "default" } })
}

/// `create_conversation` for a plain chat in `cwd`.
pub fn create_chat(command_id: &str, conversation_id: &str, cwd: &Path, initial_message: Option<&str>) -> Value {
    let mut frame = json!({
        "type": "create_conversation", "commandId": command_id, "conversationId": conversation_id,
        "workingDirectory": cwd, "config": chat_config(), "kind": { "t": "chat" },
    });
    if let Some(message) = initial_message {
        frame["initialMessage"] = json!(message);
    }
    frame
}

// ── A fake `claude` ────────────────────────────────────────────────────────────────────────────

/// One CLI for every scenario, chosen by a `SCENARIO:<name>` marker in the prompt (stdin). Each
/// step leaves a file in `$FAKE_DIR` so a test can tell where the process is. No marker: answer at
/// once (a bootstrap or review turn). Output is the `stream-json` the real CLI prints.
///   holder  one;, midturn, waits for holder.go, during;, result      (a long turn that ends)
///   held    one;, midturn, then holds until killed                    (a turn that never ends)
///   second  queued ran;, result                                       (a turn that must wait its turn)
pub const FAKE_CLAUDE: &str = r#"#!/bin/sh
prompt=$(cat)
scenario=$(printf '%s' "$prompt" | sed -n 's/.*SCENARIO:\([a-z]*\).*/\1/p' | head -1)
say() { printf '%s\n' "$1"; }
text() { say "{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"$1\"}}}"; }
say "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"fake-$scenario-$$\"}"
if [ -z "$scenario" ]; then text ok; say '{"type":"result","subtype":"success"}'; exit 0; fi
echo "$scenario $$" >> "$FAKE_DIR/spawns.log"
echo $$ > "$FAKE_DIR/$scenario.pid"
text 'one;'
echo $$ > "$FAKE_DIR/$scenario.midturn"
case "$scenario" in
  held) while :; do sleep 0.2; done ;;
  second) text 'queued ran;' ;;
  *) while [ ! -e "$FAKE_DIR/$scenario.go" ]; do sleep 0.05; done; text 'during;' ;;
esac
say '{"type":"result","subtype":"success"}'
echo $$ > "$FAKE_DIR/$scenario.exited"
"#;

pub fn spawned(stores: &Stores, scenario: &str) -> usize {
    stores.read_marker("spawns.log").lines().filter(|l| l.starts_with(&format!("{scenario} "))).count()
}

// ── Buddies over the HTTP API ──────────────────────────────────────────────────────────────────

pub fn create_workspace(backend: &Backend, stores: &Stores, name: &str) -> String {
    let (status, body) = backend.api("POST", "/api/buddies/workspaces", Some(json!({ "name": name, "rootPath": stores.workspace() })));
    assert_eq!(status, 201, "{body}");
    body["id"].as_str().expect("workspace id").to_string()
}

pub fn hire(backend: &Backend, workspace: &str, slug: &str) -> String {
    let (status, body) = backend.api(
        "POST",
        "/api/buddies",
        Some(json!({ "workspaceId": workspace, "slug": slug, "name": slug, "role": "test worker", "provider": "claude", "key": format!("hire-{slug}") })),
    );
    assert_eq!(status, 201, "{body}");
    body["id"].as_str().expect("buddy id").to_string()
}

/// A request to `buddy` in its DM; returns the post's id.
pub fn ask(backend: &Backend, buddy: &str, scenario: &str) -> String {
    let (_, dm) = backend.api("POST", &format!("/api/buddies/{buddy}/direct"), Some(json!({})));
    let channel = dm["channelId"].as_str().expect("dm channel").to_string();
    let (status, posted) = backend.api(
        "POST",
        &format!("/api/buddies/channels/{channel}/posts"),
        Some(json!({ "kind": "request", "body": format!("Please work. SCENARIO:{scenario}"), "key": format!("ask-{scenario}") })),
    );
    assert_eq!(status, 201, "{posted}");
    posted["post"]["id"].as_str().or(posted["id"].as_str()).expect("post id").to_string()
}

/// The runs of one Buddy, oldest first.
pub fn runs(backend: &Backend, buddy: &str) -> Vec<Value> {
    let (_, body) = backend.api("GET", &format!("/api/buddies/runs?buddyId={buddy}"), None);
    body["runs"].as_array().or(body.as_array()).cloned().unwrap_or_default()
}

/// The run a post-request started, by attempt number.
pub fn post_run(backend: &Backend, buddy: &str, attempt: u64) -> Option<Value> {
    runs(backend, buddy).into_iter().find(|r| r["input"]["kind"] == "post" && r["attempt"].as_u64() == Some(attempt))
}
