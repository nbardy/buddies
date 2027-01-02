//! CLI turn execution: one argv per harness, a JSONL event fold, the deadline/stop race, the
//! execution journal and the attempt journal. Port of `server/src/turns/runner.ts` over the
//! argv rules of `vendor/agent-cli-tool` (harnesses/*.ts, parsers/*.ts, mode-args.ts).
//!
//! Termination is one sum (`Termination`): the deadline ends a turn as `max_runtime_timeout`
//! and only an explicit stop is `user_stop` (CLAUDE.md, incident 2026-09-10).

use crate::buddies_mcp::SealedRole;
use crate::error::{ApiError, ApiResult};
use crate::events::{EventBus, ServerFrame};
use crate::silence;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::oneshot;
use unleashd_ingest::model::Provider;
use unleashd_ingest::parsers::agy::{QUOTA_NOTE, quota_fragment, quota_note, quota_reset};
use unleashd_ingest::records::ProviderTurnUsage;

mod cursor;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnOutcome {
    /// `Termination::as_str`: success | error | out_of_tokens | user_stop | max_runtime_timeout
    /// | provider_idle_timeout | session_gone | spawn_failed | process_exit.
    pub reason: String,
    pub text: String,
    pub session_id: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
    /// The latest request's provider-counted usage (the context meter); server-side only.
    #[serde(skip)]
    pub usage: Option<ProviderTurnUsage>,
    /// The model the provider reported running; server-side only.
    #[serde(skip)]
    pub observed_model: Option<String>,
    /// The provider session this turn tried to resume; server-side only. With `session_gone` it is
    /// the one to clear.
    #[serde(skip)]
    pub resumed: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Termination {
    Success,
    Error,
    OutOfTokens,
    UserStop,
    MaxRuntime,
    /// A provider that wrote nothing for hours, with an idle process tree (`silence.rs`). Never
    /// `UserStop`: the owner did not ask for it.
    ProviderIdle,
    /// The CLI said the stored session it was asked to resume does not exist (and the turn did
    /// nothing else): the host starts a new one once (`conversations::execute`).
    SessionGone,
    SpawnFailed,
    ProcessExit,
}

impl Termination {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Success => "success",
            Self::Error => "error",
            Self::OutOfTokens => "out_of_tokens",
            Self::UserStop => "user_stop",
            Self::MaxRuntime => "max_runtime_timeout",
            Self::ProviderIdle => "provider_idle_timeout",
            Self::SessionGone => "session_gone",
            Self::SpawnFailed => "spawn_failed",
            Self::ProcessExit => "process_exit",
        }
    }

    /// `message_complete.reason` on the wire.
    fn wire_reason(self) -> &'static str {
        match self {
            Self::Success => "success",
            Self::OutOfTokens => "out_of_tokens",
            Self::UserStop | Self::MaxRuntime | Self::ProviderIdle => "killed",
            Self::Error | Self::SessionGone | Self::SpawnFailed | Self::ProcessExit => "error",
        }
    }

    /// Terminal (state, terminalCause) of the attempt snapshot (`shared/src/turn-attempt.ts`).
    fn attempt(self) -> (&'static str, &'static str) {
        match self {
            Self::Success => ("succeeded", "provider_complete"),
            Self::Error => ("failed", "provider_error"),
            Self::OutOfTokens => ("failed", "out_of_tokens"),
            Self::UserStop => ("cancelled", "user_stop"),
            Self::MaxRuntime => ("failed", "max_runtime_timeout"),
            Self::ProviderIdle => ("failed", "provider_idle_timeout"),
            Self::SessionGone => ("failed", "provider_error"),
            Self::SpawnFailed => ("failed", "spawn_failed"),
            Self::ProcessExit => ("failed", "process_exit"),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Harness {
    Claude,
    Codex,
    Cursor,
    Opencode,
    Pi,
    Agy,
}

impl Harness {
    /// The CLI a conversation's provider runs on. Muse has no harness here.
    pub fn for_provider(provider: Provider) -> Option<Self> {
        match provider {
            Provider::Claude => Some(Self::Claude),
            Provider::Codex => Some(Self::Codex),
            // Pattern: fix-guards (docs/patterns.md#fix-guards)
            // Two mentions failed before launch because the catalog advertised Cursor but the
            // native runner rejected it. Guard: tests/cursor_mcp.rs.
            Provider::Cursor => Some(Self::Cursor),
            Provider::Opencode => Some(Self::Opencode),
            Provider::Pi => Some(Self::Pi),
            // agent-cli maps `agy` and the gemini aliases onto one harness.
            Provider::Gemini => Some(Self::Agy),
            Provider::Muse => None,
        }
    }

    pub fn provider(self) -> Provider {
        match self {
            Self::Claude => Provider::Claude,
            Self::Codex => Provider::Codex,
            Self::Cursor => Provider::Cursor,
            Self::Opencode => Provider::Opencode,
            Self::Pi => Provider::Pi,
            Self::Agy => Provider::Gemini,
        }
    }

    fn binary(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Cursor => "agent",
            Self::Opencode => "opencode",
            Self::Pi => "sol-pi",
            Self::Agy => "agy",
        }
    }
}

/// The loopback Buddy MCP endpoint and the turn's grant token.
#[derive(Debug, Clone)]
pub struct McpAccess {
    pub url: String,
    pub bearer: String,
}

/// The run a Buddy turn executes for, as a successor backend needs it to take the run over.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RunSeat {
    pub run_id: String,
    pub lease_token: String,
    /// `TurnPolicyDecision::Turn.owner`: the owner's own words drive this turn.
    pub owner: bool,
}

/// What the caller of a turn lends it: the grant bearer a Buddy runner already issued (`None`: the
/// turn's own policy issues one), and the run it executes for.
#[derive(Debug, Clone, Default)]
pub struct Access {
    pub bearer: Option<String>,
    pub run: Option<RunSeat>,
    /// The prompt for a brand-new provider session, when `prompt` was written for a resumed one (a
    /// Buddy turn sends only what changed since its session was briefed). Used once, if the CLI
    /// rejects the stored session and the turn starts over (`conversations::execute`).
    pub fresh_prompt: Option<String>,
}

/// What a journaled turn leaves for the next backend: its grant's role and its run. Written beside
/// the journal as `<execution id>.grant` (mode 0600) holding the bearer's HASH, never the bearer.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Seal {
    pub role: SealedRole,
    pub run: Option<RunSeat>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct GrantFile {
    execution_id: String,
    conversation_id: String,
    token_hash: String,
    /// The endpoint port in this turn's CLI configuration: the next backend listens there again.
    port: u16,
    seal: Seal,
}

#[derive(Debug, Clone)]
pub struct TurnSpec {
    pub execution_id: String,
    pub conversation_id: String,
    pub queue_message_id: Option<String>,
    pub harness: Harness,
    pub prompt: String,
    pub cwd: PathBuf,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub resume_session_id: Option<String>,
    /// A caller-chosen id for a new session (Claude, Pi); ignored when resuming.
    pub new_session_id: Option<String>,
    pub mcp: Option<McpAccess>,
    /// `Some` with an `mcp`: the turn is adoptable WITH its grant and run (see `Seal`).
    pub seal: Option<Seal>,
    pub max_runtime: Duration,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Invocation {
    pub program: String,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    /// Written to stdin then closed; `None` = stdin is null.
    pub stdin: Option<String>,
}

/// One server name on every harness, the one the briefing's tool guide names (`unleashd_buddy`).
const MCP_SERVER: &str = crate::buddies_mcp::MCP_SERVER_NAME;
/// The bearer rides the env, never argv: argv is visible to every process (`ps`).
pub(crate) const MCP_AUTH_ENV: &str = "UNLEASHD_MCP_AUTHORIZATION";

fn strs(values: &[&str]) -> impl Iterator<Item = String> {
    values.iter().map(|v| (*v).to_string())
}

/// The argv for one turn (agent-cli `build.ts` + `mode-args.ts`, bypass mode).
pub fn invocation(spec: &TurnSpec) -> Invocation {
    let mut args: Vec<String> = Vec::new();
    let mut env: Vec<(String, String)> = Vec::new();
    let mut stdin = Some(spec.prompt.clone());
    let flag = |args: &mut Vec<String>, name: &str, value: &Option<String>| {
        if let Some(value) = value {
            args.extend([name.to_string(), value.clone()]);
        }
    };
    if let Some(mcp) = &spec.mcp {
        env.push((MCP_AUTH_ENV.to_string(), format!("Bearer {}", mcp.bearer)));
    }
    match spec.harness {
        Harness::Claude => {
            args.extend(strs(&["-p", "--verbose", "--output-format", "stream-json"]));
            args.extend(strs(&["--include-partial-messages", "--dangerously-skip-permissions"]));
            flag(&mut args, "--model", &spec.model);
            flag(&mut args, "--effort", &spec.effort);
            flag(&mut args, "--resume", &spec.resume_session_id);
            if spec.resume_session_id.is_none() {
                flag(&mut args, "--session-id", &spec.new_session_id);
            }
            if let Some(mcp) = &spec.mcp {
                // Claude expands `${VAR}` inside an inline --mcp-config (harnesses/claude.ts).
                let config = json!({ "mcpServers": { MCP_SERVER: {
                    "type": "http",
                    "url": mcp.url,
                    "headers": { "Authorization": format!("${{{MCP_AUTH_ENV}}}") },
                }}});
                args.extend(strs(&["--strict-mcp-config", "--mcp-config"]));
                args.push(config.to_string());
            }
        }
        Harness::Codex => {
            args.push("exec".into());
            // Resume changes the subcommand: `exec resume <id> …` (harnesses/codex.ts).
            if let Some(id) = &spec.resume_session_id {
                args.extend(["resume".to_string(), id.clone()]);
            }
            args.extend(strs(&["--json", "--skip-git-repo-check"]));
            args.push("--dangerously-bypass-approvals-and-sandbox".into());
            flag(&mut args, "-m", &spec.model);
            let effort = spec.effort.as_ref().map(|e| format!("model_reasoning_effort={e}"));
            flag(&mut args, "-c", &effort);
            if spec.resume_session_id.is_none() {
                args.extend(["-C".to_string(), spec.cwd.to_string_lossy().into_owned()]);
            }
            if let Some(mcp) = &spec.mcp {
                // JSON string quoting is valid TOML basic-string quoting for these values.
                let url = serde_json::to_string(&mcp.url).unwrap_or_default();
                for setting in [
                    format!("mcp_servers.{MCP_SERVER}.url={url}"),
                    format!("mcp_servers.{MCP_SERVER}.enabled=true"),
                    format!("mcp_servers.{MCP_SERVER}.env_http_headers={{ \"Authorization\" = \"{MCP_AUTH_ENV}\" }}"),
                ] {
                    args.extend(["-c".to_string(), setting]);
                }
            }
            args.push("-".into());
        }
        Harness::Cursor => {
            // Print mode reads stdin without a positional prompt. Keep the briefing out of
            // argv and the journal. Effort and Fast are part of the selected Cursor model id.
            args.extend(strs(&["--print", "--output-format", "stream-json", "--stream-partial-output", "--force"]));
            flag(&mut args, "--model", &spec.model);
            flag(&mut args, "--resume", &spec.resume_session_id);
        }
        Harness::Opencode => {
            args.extend(strs(&["run", "--format", "json", "--auto"]));
            let model = spec.model.as_ref().map(|m| match m.strip_prefix("openai/") {
                Some(rest) => format!("opencode/{rest}"),
                None => m.clone(),
            });
            flag(&mut args, "-m", &model);
            if let Some(id) = spec.resume_session_id.as_ref().filter(|id| id.starts_with("ses_")) {
                args.extend(["--session".to_string(), id.clone(), "--continue".to_string()]);
            }
            args.push(spec.prompt.clone());
            stdin = None;
        }
        Harness::Pi => {
            args.extend(strs(&["--mode", "json"]));
            flag(&mut args, "--model", &spec.model);
            flag(&mut args, "--thinking", &spec.effort);
            flag(&mut args, "--session", &spec.resume_session_id);
            if spec.resume_session_id.is_none() {
                flag(&mut args, "--session-id", &spec.new_session_id);
            }
        }
        Harness::Agy => {
            // Fix-guard (2026-12-15 memory audit B1): this arm passed only `--print=<prompt>`, so
            // every Gemini Buddy turn ran without the Buddy MCP tools (no doc_write, post, inbox:
            // 12 active Buddies wrote no memory) and announced no session, so its transcript never
            // joined the run. agy takes per-session MCP servers only over ACP; the turn runs this
            // binary's ACP driver (agy_acp.rs), which spawns `agy acp`. Guards:
            // `agy_runs_the_acp_driver_with_the_buddy_server` and tests/agy_mcp.rs.
            args.push(crate::agy_acp::SUBCOMMAND.to_string());
            args.push(agy_launch(spec, crate::agy_acp::Permissions::Bypass));
            let program = std::env::current_exe().map_or_else(|_| "unleashd-server".to_string(), |exe| exe.to_string_lossy().into_owned());
            return Invocation { program, args, env, stdin };
        }
    }
    Invocation { program: spec.harness.binary().to_string(), args, env, stdin }
}

/// The agy driver's one argument (JSON `agy_acp::Launch`).
fn agy_launch(spec: &TurnSpec, permissions: crate::agy_acp::Permissions) -> String {
    let launch = crate::agy_acp::Launch {
        binary: crate::http_core::resolve_program(spec.harness.binary()).to_string_lossy().into_owned(),
        model: spec.model.clone(),
        effort: spec.effort.clone(),
        resume: spec.resume_session_id.clone(),
        mcp: spec.mcp.as_ref().map(|mcp| crate::agy_acp::LaunchMcp { name: MCP_SERVER.to_string(), url: mcp.url.clone() }),
        permissions,
        steer: matches!(spec.seal.as_ref().map(|s| &s.role), Some(SealedRole::Buddy { .. })),
    };
    serde_json::to_string(&launch).unwrap_or_default()
}

/// One normalized event of a harness stream (agent-cli `UnifiedAgentEvent`, the subset a turn uses).
#[derive(Debug, Clone, PartialEq)]
pub enum CliEvent {
    Session(String),
    Text(String),
    Tool {
        name: String,
        input: Value,
    },
    /// The agy driver refused a permission request (a read-only session); never published.
    Denied {
        tool: String,
    },
    Complete,
    Failed {
        message: String,
        kind: FailKind,
    },
}

/// Why a provider turn failed, classified once where the stream is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FailKind {
    Other,
    OutOfTokens,
    /// The CLI rejected the session it was asked to resume because it has no such session. Only the
    /// per-harness signals in `Fold::claude`, `agy` and `conclude` say this: a network or auth
    /// error never does, so a transient failure never drops a conversation's history.
    SessionGone,
}

/// The running fold of one turn's stdout.
#[derive(Debug)]
pub struct Fold {
    harness: Harness,
    pending_tool: Option<(String, String)>,
    pi_streamed: bool,
    pi_failure: Option<String>,
    /// Claude repeats a multi-block message's usage under one id: counted once.
    measured: HashSet<String>,
    pub text: String,
    /// Tools the agy driver refused, in order.
    pub denied: Vec<String>,
    pub session_id: Option<String>,
    pub model: Option<String>,
    /// Last write wins; it may go down on compaction (docs/turn-lifecycle.md#provider-usage).
    pub usage: Option<ProviderTurnUsage>,
    /// `None` = the stream never said how the turn ended.
    pub completion: Option<Result<(), (String, FailKind)>>,
    /// Tool calls seen: a turn that ran any tool did something, so its session is never reset.
    pub tools: usize,
}

fn s<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

fn failed(message: impl Into<String>) -> CliEvent {
    let message = message.into();
    let lower = message.to_lowercase();
    let out_of_tokens = lower.contains("prompt is too long") || lower.contains("context_length_exceeded");
    CliEvent::Failed { message, kind: if out_of_tokens { FailKind::OutOfTokens } else { FailKind::Other } }
}

impl Fold {
    /// The turn did something a retry on a new session would repeat or contradict: it spoke or ran a tool.
    pub fn produced(&self) -> bool {
        !self.text.is_empty() || self.tools > 0
    }

    pub fn new(harness: Harness) -> Self {
        Self {
            harness,
            pending_tool: None,
            pi_streamed: false,
            pi_failure: None,
            measured: HashSet::new(),
            text: String::new(),
            denied: Vec::new(),
            session_id: None,
            model: None,
            usage: None,
            completion: None,
            tools: 0,
        }
    }

    /// Parse one stdout line and fold it; returns the events to publish.
    pub fn line(&mut self, line: &str) -> Vec<CliEvent> {
        let line = line.trim();
        if line.is_empty() {
            return Vec::new();
        }
        let events = match serde_json::from_str::<Value>(line) {
            Ok(v) if v.is_object() => self.parse(&v),
            _ => Vec::new(),
        };
        for event in &events {
            match event {
                CliEvent::Session(id) => self.session_id = Some(id.clone()),
                CliEvent::Text(t) => self.text.push_str(t),
                CliEvent::Tool { .. } => self.tools += 1,
                CliEvent::Denied { tool } => self.denied.push(tool.clone()),
                CliEvent::Complete => self.completion = Some(Ok(())),
                CliEvent::Failed { message, kind } => {
                    self.completion = Some(Err((message.clone(), *kind)));
                }
            }
        }
        events
    }

    fn parse(&mut self, v: &Value) -> Vec<CliEvent> {
        let mut out = Vec::new();
        // agent-cli session.ts: each harness names its session id under one of these keys.
        let session = match self.harness {
            Harness::Codex => s(v, "thread_id"),
            Harness::Opencode => s(v, "sessionID").or_else(|| v.get("part").and_then(|p| s(p, "sessionID"))),
            Harness::Agy => s(v, "conversation_id"),
            _ => s(v, "session_id").or_else(|| s(v, "sessionId")),
        };
        if let Some(id) = session.filter(|id| self.session_id.as_deref() != Some(*id)) {
            out.push(CliEvent::Session(id.to_string()));
        }
        match self.harness {
            Harness::Claude => self.claude(v, &mut out),
            Harness::Codex => codex(v, &mut out),
            Harness::Cursor => self.cursor(v, &mut out),
            Harness::Opencode => {
                // Every step_finish is one request, tool_calls steps included (agent-cli
                // parsers/opencode.ts `openCodeUsageEvents`): cache hits are outside `input`.
                if s(v, "type").or_else(|| s(&v["part"], "type")).map(|t| t.replace('-', "_")).as_deref() == Some("step_finish") {
                    let tokens = v["part"].get("tokens").unwrap_or(&v["tokens"]);
                    if let Some(input) = tokens["input"].as_u64() {
                        let cache = &tokens["cache"];
                        let (read, write) = (cache["read"].as_u64(), cache["write"].as_u64());
                        self.note_usage(Some(input), tokens["output"].as_u64(), read, write);
                    }
                }
                opencode(v, &mut out)
            }
            Harness::Pi => self.pi(v, &mut out),
            Harness::Agy => {
                if s(v, "event") == Some("usage") {
                    self.agy_usage(&v["usage"]);
                }
                agy(v, &self.text, &mut out)
            }
        }
        out
    }

    /// agy's own count for a prompt (the `session/prompt` result's `usage`, forwarded by the driver).
    /// Cache is counted beside the input, not inside it, as for Claude: a real multi-request turn
    /// reported `inputTokens` 18824 with `cachedReadTokens` 28710 (2026-12-16), which a subset cannot
    /// be. The counts are the whole prompt's (every model request of its tool loop), so the context
    /// meter over-reads a tool-heavy turn: what agy gives. No `usage` event, no usage: "not
    /// reported", never a zero.
    fn agy_usage(&mut self, usage: &Value) {
        let n = |key: &str| usage.get(key).and_then(Value::as_u64);
        self.note_usage(n("inputTokens"), n("outputTokens"), n("cachedReadTokens"), n("cachedWriteTokens"));
    }

    /// One request's usage (agent-cli `claudeUsageEvents` / pi `request` usage): the context is
    /// the sum of uncached, cache-read and cache-write input.
    fn note_usage(&mut self, input: Option<u64>, output: Option<u64>, cache_read: Option<u64>, cache_write: Option<u64>) {
        if input.is_none() && cache_read.is_none() && cache_write.is_none() {
            return;
        }
        let int = |n: u64| i64::try_from(n).unwrap_or(i64::MAX);
        let total = [input, cache_read, cache_write].into_iter().flatten().fold(0u64, u64::saturating_add);
        self.usage = Some(ProviderTurnUsage {
            context_tokens: int(total),
            output_tokens: int(output.unwrap_or(0)),
            cached_input_tokens: cache_read.map(int),
            cache_write_tokens: cache_write.map(int),
            context_window: None,
            observed_at: now_iso(),
        });
    }

    fn claude(&mut self, v: &Value, out: &mut Vec<CliEvent>) {
        let n = |v: &Value, key: &str| v.get(key).and_then(Value::as_u64);
        match s(v, "type") {
            Some("system") => {
                if let Some(model) = s(v, "model") {
                    self.model = Some(model.to_string());
                }
            }
            // agent-cli parsers/claude.ts: the main thread's requests only, each message id once.
            Some("assistant") => {
                let message = &v["message"];
                if let Some(model) = s(message, "model").filter(|m| !m.starts_with('<')) {
                    self.model = Some(model.to_string());
                }
                let fresh = s(message, "id").is_none_or(|id| self.measured.insert(id.to_string()));
                let usage = &message["usage"];
                if v["parent_tool_use_id"].is_null() && fresh && usage.is_object() {
                    let read = n(usage, "cache_read_input_tokens");
                    let write = n(usage, "cache_creation_input_tokens");
                    self.note_usage(n(usage, "input_tokens"), n(usage, "output_tokens"), read, write);
                }
            }
            Some("stream_event") => {
                let event = &v["event"];
                match s(event, "type") {
                    Some("content_block_delta") => {
                        let delta = &event["delta"];
                        match s(delta, "type") {
                            Some("text_delta") => {
                                if let Some(t) = s(delta, "text").filter(|t| !t.is_empty()) {
                                    out.push(CliEvent::Text(t.to_string()));
                                }
                            }
                            Some("input_json_delta") => {
                                if let Some((_, json)) = &mut self.pending_tool {
                                    json.push_str(s(delta, "partial_json").unwrap_or(""));
                                }
                            }
                            _ => {}
                        }
                    }
                    Some("content_block_start") if s(&event["content_block"], "type") == Some("tool_use") => {
                        let name = s(&event["content_block"], "name").unwrap_or("tool").to_string();
                        self.pending_tool = Some((name, String::new()));
                    }
                    Some("content_block_stop") => {
                        if let Some((name, json)) = self.pending_tool.take() {
                            let input = serde_json::from_str(&json).unwrap_or_else(|_| json!({}));
                            out.push(CliEvent::Tool { name, input });
                        }
                    }
                    _ => {}
                }
            }
            // Claude 2.1.282 reports a 429 as subtype "success" with is_error true (parsers/claude.ts).
            Some("result") => {
                if s(v, "subtype") != Some("success") || v["is_error"] == json!(true) {
                    // `claude --resume <unknown>` ends `error_during_execution` with no `result` text, the
                    // cause in `errors[0]` and `startup_failure_reason: resume_target_not_found` (probed on
                    // claude 2.x, 2026-12-16): the one signal for a session the CLI does not have.
                    let message = s(v, "result").or_else(|| v["errors"][0].as_str()).unwrap_or("Claude returned an error");
                    out.push(match s(v, "startup_failure_reason") {
                        Some("resume_target_not_found") => CliEvent::Failed { message: message.to_string(), kind: FailKind::SessionGone },
                        _ => failed(message),
                    });
                } else {
                    out.push(CliEvent::Complete);
                }
            }
            _ => {}
        }
    }

    fn pi(&mut self, v: &Value, out: &mut Vec<CliEvent>) {
        match s(v, "type") {
            Some("message_start") => self.pi_streamed = false,
            Some("message_update") => {
                let delta = &v["assistantMessageEvent"];
                if s(delta, "type") == Some("text_delta")
                    && let Some(t) = s(delta, "delta")
                {
                    self.pi_streamed = true;
                    out.push(CliEvent::Text(t.to_string()));
                }
            }
            Some("tool_execution_start") => out.push(CliEvent::Tool {
                name: s(v, "toolName").unwrap_or("tool").to_string(),
                input: v.get("args").cloned().unwrap_or_else(|| json!({})),
            }),
            Some("message_end") if s(&v["message"], "role") == Some("assistant") => {
                let message = &v["message"];
                if !self.pi_streamed {
                    for part in message["content"].as_array().into_iter().flatten() {
                        if s(part, "type") == Some("text")
                            && let Some(t) = s(part, "text")
                        {
                            out.push(CliEvent::Text(t.to_string()));
                        }
                    }
                }
                let usage = &message["usage"];
                if let (Some(input), Some(output)) = (usage["input"].as_u64(), usage["output"].as_u64()) {
                    let read = Some(usage["cacheRead"].as_u64().unwrap_or(0));
                    let write = Some(usage["cacheWrite"].as_u64().unwrap_or(0));
                    self.note_usage(Some(input), Some(output), read, write);
                }
                if let Some(model) = s(message, "model") {
                    self.model = Some(model.to_string());
                }
                self.pi_failure = (s(message, "stopReason") == Some("error"))
                    .then(|| s(message, "errorMessage").unwrap_or("Pi provider failed").to_string());
            }
            // SoL-Pi may compact and run again after agent_end; only agent_settled ends the turn.
            Some("agent_settled") => out.push(match self.pi_failure.take() {
                Some(message) => failed(message),
                None => CliEvent::Complete,
            }),
            _ => {}
        }
    }
}

fn codex(v: &Value, out: &mut Vec<CliEvent>) {
    match s(v, "type") {
        Some("turn.completed") => out.push(CliEvent::Complete),
        Some("turn.failed") => {
            let error = &v["error"];
            let message = error.as_str().or_else(|| s(error, "message")).map(str::to_string);
            out.push(failed(message.unwrap_or_else(|| error.to_string())));
        }
        Some("item.completed") => {
            let item = &v["item"];
            match s(item, "type") {
                Some("agent_message") => {
                    if let Some(t) = s(item, "text").filter(|t| !t.is_empty()) {
                        out.push(CliEvent::Text(t.to_string()));
                    }
                }
                Some("command_execution") => out.push(CliEvent::Tool {
                    name: "shell".into(),
                    input: json!({ "command": s(item, "command").unwrap_or(""), "exit_code": item["exit_code"] }),
                }),
                Some("file_change") => out.push(CliEvent::Tool {
                    name: "file_change".into(),
                    input: json!({ "changes": item.get("changes").cloned().unwrap_or_else(|| json!([])) }),
                }),
                Some("mcp_tool_call") => {
                    let name = match (s(item, "server"), s(item, "tool")) {
                        (Some(server), Some(tool)) => format!("mcp__{server}__{tool}"),
                        _ => s(item, "name").unwrap_or("mcp_tool").to_string(),
                    };
                    let input = item.get("arguments").cloned().unwrap_or_else(|| json!({}));
                    out.push(CliEvent::Tool { name, input });
                }
                _ => {}
            }
        }
        // A top-level `error` is a retry notice (agent-cli failureEvents(.., false)): not terminal.
        _ => {}
    }
}

fn opencode(v: &Value, out: &mut Vec<CliEvent>) {
    let part = &v["part"];
    let kind = s(v, "type").or_else(|| s(part, "type")).map(|t| t.replace('-', "_"));
    match kind.as_deref() {
        Some("text") => {
            if let Some(t) = s(part, "text").or_else(|| s(v, "text")).filter(|t| !t.is_empty()) {
                out.push(CliEvent::Text(t.to_string()));
            }
        }
        Some("tool_use" | "tool") => out.push(CliEvent::Tool {
            name: s(part, "tool").unwrap_or("tool").to_string(),
            input: part["state"].get("input").cloned().unwrap_or_else(|| json!({})),
        }),
        Some("step_finish") if s(part, "reason") != Some("tool_calls") => out.push(CliEvent::Complete),
        Some("error") => {
            let error = &v["error"];
            let message = s(error, "message").or_else(|| s(&error["data"], "message"));
            out.push(failed(message.unwrap_or("OpenCode error")));
        }
        _ => {}
    }
}

fn agy(v: &Value, text: &str, out: &mut Vec<CliEvent>) {
    match s(v, "event") {
        Some("acp_update") => {
            let update = &v["update"];
            match s(update, "sessionUpdate") {
                Some("agent_message_chunk") => {
                    if let Some(t) = s(&update["content"], "text") {
                        out.push(CliEvent::Text(t.to_string()));
                    }
                }
                Some("tool_call") => {
                    let name = s(update, "name").or_else(|| s(update, "title")).unwrap_or("tool");
                    // agy 1.5.31 sends a tool's input as `args` (measured 2026-12-15); ACP names it `rawInput`.
                    let input = update.get("rawInput").or_else(|| update.get("args")).cloned().unwrap_or(Value::Null);
                    // agy wraps an MCP call as `call_mcp_tool {ServerName, ToolName, Arguments}`: report it
                    // as every other harness does, `mcp__<server>__<tool>` with the tool's own arguments.
                    out.push(match (name, s(&input, "ServerName"), s(&input, "ToolName")) {
                        ("call_mcp_tool", Some(server), Some(tool)) => CliEvent::Tool {
                            name: format!("mcp__{server}__{tool}"),
                            input: input.get("Arguments").cloned().unwrap_or(Value::Null),
                        },
                        _ => CliEvent::Tool { name: name.to_string(), input },
                    });
                }
                _ => {}
            }
        }
        Some("permission_denied") => out.push(CliEvent::Denied { tool: s(v, "tool").unwrap_or("a tool").to_string() }),
        Some("result") => {
            let result = &v["result"];
            let message = s(result, "error").unwrap_or("Antigravity turn failed");
            out.push(match (s(result, "status"), result["sessionGone"] == json!(true)) {
                // agy 1.6.5 ended a nine-helper run with end_turn and a quota warning. Reporting
                // success hid the cause behind "without a channel post". Guard: agy_quota_ends_the_turn.
                (Some("SUCCESS"), _) => match text.trim_end().lines().next_back().and_then(quota_reset) {
                    Some(time) => failed(quota_note(time, Some(chrono::Utc::now().timestamp_millis()))),
                    None => CliEvent::Complete,
                },
                (_, true) => CliEvent::Failed { message: message.to_string(), kind: FailKind::SessionGone },
                _ => failed(message),
            });
        }
        _ => {}
    }
}

/// What a turn needs from the server: where to publish, journal and record.
#[derive(Clone)]
pub struct TurnContext {
    pub events: Arc<EventBus>,
    pub attempts: Arc<Mutex<rusqlite::Connection>>,
    pub executions_dir: PathBuf,
}

/// One id per server process (`originServerBootId` of every attempt it starts).
pub fn boot_id() -> &'static str {
    static BOOT: OnceLock<String> = OnceLock::new();
    BOOT.get_or_init(|| uuid::Uuid::new_v4().to_string())
}

pub(crate) fn now_iso() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

/// The attempt journal for one turn: snapshot + event, committed together by `attempts::append`,
/// then sent as the conversation's `attempt` patch.
struct Attempt<'a> {
    ctx: &'a TurnContext,
    attempt_id: String,
    conversation_id: String,
    queue_message_id: Option<String>,
    created_at: String,
    stamps: Map<String, Value>,
    /// The `lastActivity` the next snapshot carries (a silence notice, `silence.rs`); `None` is
    /// plain lifecycle and clears a notice the client holds.
    activity: Option<Value>,
}

impl<'a> Attempt<'a> {
    fn new(ctx: &'a TurnContext, attempt_id: &str, conversation_id: &str, queue_message_id: Option<&str>) -> Self {
        Self {
            ctx,
            attempt_id: attempt_id.to_string(),
            conversation_id: conversation_id.to_string(),
            queue_message_id: queue_message_id.map(str::to_owned),
            created_at: now_iso(),
            stamps: Map::new(),
            activity: None,
        }
    }

    /// The attempt a previous backend left open: its timestamps carry on, so the end it records
    /// now sits beside the `running` the dead backend wrote.
    fn resumed(ctx: &'a TurnContext, attempt_id: &str, conversation_id: &str) -> Self {
        let stored = {
            let db = ctx.attempts.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            unleashd_ingest::attempts::get(&db, attempt_id)
        };
        let snapshot = stored.ok().flatten().and_then(|text| serde_json::from_str::<Value>(&text).ok());
        let mut attempt = Self::new(ctx, attempt_id, conversation_id, snapshot.as_ref().and_then(|v| s(v, "queueMessageId")));
        if let Some(snapshot) = snapshot {
            if let Some(stamps) = snapshot["stateTimestamps"].as_object() {
                attempt.stamps = stamps.clone();
            }
            if let Some(created) = s(&snapshot, "createdAt") {
                attempt.created_at = created.to_string();
            }
        }
        attempt
    }

    fn record(&mut self, state: &str, cause: Option<&str>, session: Option<&str>) {
        let now = now_iso();
        // A state's stamp is when it FIRST began: a silence notice records `running` again, and
        // `startedAt` must not move with it.
        self.stamps.entry(state.to_string()).or_insert_with(|| Value::String(now.clone()));
        let mut snapshot = json!({
            "attemptId": self.attempt_id,
            "conversationId": self.conversation_id,
            "originServerBootId": boot_id(),
            "state": state,
            "stateTimestamps": self.stamps,
            "createdAt": self.created_at,
            "updatedAt": now,
        });
        let optional = [
            ("queueMessageId", self.queue_message_id.as_deref()),
            ("providerSessionId", session),
            ("startedAt", self.stamps.get("running").and_then(Value::as_str)),
            ("terminalCause", cause),
            ("terminalAt", cause.map(|_| now.as_str())),
        ];
        for (key, value) in optional {
            if let Some(value) = value {
                snapshot[key] = Value::String(value.to_string());
            }
        }
        if let (Some(activity), None) = (&self.activity, cause) {
            snapshot["lastActivityAt"] = Value::String(now.clone());
            snapshot["lastActivity"] = activity.clone();
        }
        let event = attempt_event(&self.attempt_id, &self.conversation_id, state, cause, &now);
        append_attempt(&self.ctx.attempts, &snapshot, &event);
        // Fix-guard: the port journaled attempts but never patched them, so a failed turn stayed
        // invisible in an open chat until a reload fetched the detail. Guard:
        // conversations::tests::a_failed_turn_is_a_scoped_attempt_not_a_broadcast_error.
        self.ctx.events.broadcast_frame(&attempt_patch(&self.conversation_id, snapshot));
    }
}

/// `{ t: 'attempt', latestAttempt }`: the detail's latest attempt, replaced whole.
pub fn attempt_patch(conversation_id: &str, snapshot: Value) -> ServerFrame {
    ServerFrame::Patch { id: conversation_id.to_string(), patch: json!({ "t": "attempt", "latestAttempt": snapshot }) }
}

fn attempt_event(attempt_id: &str, conversation_id: &str, state: &str, cause: Option<&str>, now: &str) -> Value {
    json!({
        "eventId": uuid::Uuid::new_v4().to_string(),
        "attemptId": attempt_id,
        "conversationId": conversation_id,
        "timestamp": now,
        "type": "state",
        "state": state,
        "terminalCause": cause,
    })
}

/// Short single-row writes; the attempt store is diagnostics, so a failure is logged only.
fn append_attempt(attempts: &Mutex<rusqlite::Connection>, snapshot: &Value, event: &Value) {
    let mut db = attempts.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if let Err(error) = unleashd_ingest::attempts::append(&mut db, Some(&snapshot.to_string()), &event.to_string()) {
        tracing::warn!(%error, attempt = ?event["attemptId"], "attempt journal write failed");
    }
}

/// End an attempt a previous backend left open as `interrupted` / `server_restart` (server.ts
/// `attemptInterrupted`). An unknown or already terminal attempt is left as it is. Returns the
/// new snapshot, for the caller's `attempt` patch.
pub fn interrupt_attempt(attempts: &Mutex<rusqlite::Connection>, attempt_id: &str, conversation_id: &str) -> Option<Value> {
    let stored = {
        let db = attempts.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        unleashd_ingest::attempts::get(&db, attempt_id)
    };
    let mut snapshot = match stored.map(|s| s.and_then(|s| serde_json::from_str::<Value>(&s).ok())) {
        Ok(Some(snapshot)) if snapshot["stateTimestamps"].is_object() => snapshot,
        Ok(_) => return None,
        Err(error) => {
            tracing::warn!(%error, attempt = attempt_id, "attempt journal read failed");
            return None;
        }
    };
    if matches!(snapshot["state"].as_str(), Some("succeeded" | "failed" | "cancelled" | "interrupted")) {
        return None;
    }
    let (state, cause, now) = ("interrupted", "server_restart", now_iso());
    snapshot["stateTimestamps"][state] = json!(now);
    for (key, value) in [("state", state), ("terminalCause", cause), ("terminalAt", now.as_str()), ("updatedAt", now.as_str())] {
        snapshot[key] = json!(value);
    }
    append_attempt(attempts, &snapshot, &attempt_event(attempt_id, conversation_id, state, Some(cause), &now));
    Some(snapshot)
}

fn publish(ctx: &TurnContext, conversation_id: &str, event: &CliEvent, streaming: &mut bool) {
    let frame = match event {
        CliEvent::Text(text) => {
            if !*streaming {
                *streaming = true;
                ctx.events.broadcast_frame(&ServerFrame::Patch {
                    id: conversation_id.to_string(),
                    patch: json!({ "t": "run", "run": "streaming" }),
                });
            }
            ServerFrame::Chunk { conversation_id: conversation_id.to_string(), text: text.clone() }
        }
        // A live AskUserQuestion is a `question` part, as the transcript later reads it.
        CliEvent::Tool { name, input } => ServerFrame::Message {
            conversation_id: conversation_id.to_string(),
            role: "assistant".into(),
            body: json!({ "t": "parts", "parts": [crate::content::tool_part(name, Some(input), None)] }),
        },
        CliEvent::Session(id) => ServerFrame::Patch { id: conversation_id.to_string(), patch: json!({ "t": "session", "sessionId": id }) },
        CliEvent::Complete | CliEvent::Failed { .. } | CliEvent::Denied { .. } => return,
    };
    ctx.events.broadcast_frame(&frame);
}

/// Called with each provider session id the stream announces.
pub type OnSession<'a> = &'a (dyn Fn(&str) + Send + Sync);

/// Read lines as bytes: a provider's invalid UTF-8 must not end the read and stall its pipe.
async fn read_lines(stdout: impl AsyncRead + Unpin, mut on_line: impl FnMut(&str)) {
    let mut reader = BufReader::new(stdout);
    let mut buf = Vec::new();
    while reader.read_until(b'\n', &mut buf).await.is_ok_and(|n| n > 0) {
        on_line(&String::from_utf8_lossy(&buf));
        buf.clear();
    }
}

/// `muted`: the first bytes of the stream are folded but not published. An adopting backend
/// replays the turn's output from byte 0 to rebuild its fold; what happened before it looked was
/// already read by every client from the native transcript, and re-sent as live frames it would
/// be a burst of every delta the turn ever streamed.
async fn pump(
    stdout: impl AsyncRead + Unpin,
    fold: &mut Fold,
    ctx: &TurnContext,
    conversation_id: &str,
    on_session: OnSession<'_>,
    muted: u64,
) {
    let (mut streaming, mut seen) = (false, 0u64);
    let mut pending = String::new();
    read_lines(stdout, |line| {
        seen += line.len() as u64;
        for event in fold.line(line) {
            if let CliEvent::Session(id) = &event {
                on_session(id);
            }
            if seen > muted {
                // ACP may split the terminal warning across chunks. Show its cause once
                // on settlement and keep any actual quoted prose in order.
                // Guard: gemini_dm_failures_survive_reload.
                if fold.harness == Harness::Agy {
                    match &event {
                        CliEvent::Text(chunk) if !pending.is_empty() || chunk.trim_start().starts_with('⚠') => {
                            pending.push_str(chunk);
                            if quota_fragment(pending.trim()) {
                                continue;
                            }
                            publish(ctx, conversation_id, &CliEvent::Text(std::mem::take(&mut pending)), &mut streaming);
                            continue;
                        }
                        CliEvent::Tool { .. } if !pending.is_empty() => {
                            publish(ctx, conversation_id, &CliEvent::Text(std::mem::take(&mut pending)), &mut streaming);
                        }
                        _ => {}
                    }
                }
                publish(ctx, conversation_id, &event, &mut streaming);
            }
        }
    })
    .await;
    if !pending.is_empty() && !matches!(&fold.completion, Some(Err((message, _))) if message.starts_with(QUOTA_NOTE)) {
        publish(ctx, conversation_id, &CliEvent::Text(pending), &mut streaming);
    }
}

/// Run `lifecycle` (a process ending, however it is watched) while its output file is tailed through
/// the fold. The one place a turn's output becomes a `Fold`, for a turn this backend spawned and
/// for one it adopted.
async fn follow<T>(
    ctx: &TurnContext,
    conversation_id: &str,
    harness: Harness,
    out_path: &Path,
    muted: u64,
    on_session: OnSession<'_>,
    lifecycle: impl std::future::Future<Output = T>,
) -> (T, Fold) {
    let process_over = Arc::new(AtomicBool::new(false));
    let (tail_in, tail_out) = tokio::io::duplex(64 * 1024);
    let flagged = async {
        let value = lifecycle.await;
        process_over.store(true, Ordering::Release);
        value
    };
    let mut fold = Fold::new(harness);
    let pumping = pump(tail_out, &mut fold, ctx, conversation_id, on_session, muted);
    let (value, (), ()) = tokio::join!(flagged, tail_file(out_path.to_path_buf(), tail_in, Arc::clone(&process_over)), pumping);
    (value, fold)
}

/// How a turn ended, from what its output and process said (the same rule for both owners).
fn conclude(ended: Ended, fold: &Fold, program: &str, exit: &str, stderr_tail: &str, budget: Duration) -> (Termination, Option<String>) {
    match ended {
        Ended::Deadline => (Termination::MaxRuntime, Some(format!("turn exceeded {} ms", budget.as_millis()))),
        Ended::Stopped => (Termination::UserStop, None),
        Ended::Silent(silent) => (
            Termination::ProviderIdle,
            Some(format!(
                "{program} wrote nothing for {} min, used no CPU and had no child process for {} min: ended as a hung provider (provider_idle_timeout)",
                silent.as_secs() / 60,
                crate::config::turn_silence_quiet_ms() / 60_000
            )),
        ),
        Ended::Exited => match fold.completion.clone() {
            Some(Ok(())) => (Termination::Success, None),
            Some(Err((message, FailKind::OutOfTokens))) => (Termination::OutOfTokens, Some(message)),
            Some(Err((message, FailKind::SessionGone))) if !fold.produced() => (Termination::SessionGone, Some(message)),
            Some(Err((message, FailKind::SessionGone | FailKind::Other))) => (Termination::Error, Some(message)),
            // Codex prints this to stderr alone and exits (probed on codex-cli, 2026-12-16).
            None if fold.harness == Harness::Codex && !fold.produced() && stderr_tail.contains("no rollout found for thread id") => {
                (Termination::SessionGone, Some(stderr_tail.to_string()))
            }
            None => (Termination::ProcessExit, Some(format!("{program} exited ({exit}) without completing: {stderr_tail}"))),
        },
    }
}

enum Ended {
    Exited,
    Deadline,
    Stopped,
    /// `silence::Watch` found strong evidence of a hung provider; the silence it measured.
    Silent(Duration),
}

const STDERR_TAIL: usize = 4096;

/// Run one turn to its end. `stop` firing is the explicit Stop; dropping its sender is not.
pub async fn run_turn(ctx: &TurnContext, spec: TurnSpec, stop: oneshot::Receiver<()>, on_session: OnSession<'_>) -> TurnOutcome {
    let mut attempt = Attempt::new(ctx, &spec.execution_id, &spec.conversation_id, spec.queue_message_id.as_deref());
    attempt.record("starting", None, None);
    let mut call = invocation(&spec);
    if let (Harness::Cursor, Some(mcp)) = (spec.harness, &spec.mcp) {
        match cursor::plugin(&ctx.executions_dir, &spec.execution_id, mcp).await {
            Ok(path) => call.args.extend(["--plugin-dir".into(), path.to_string_lossy().into_owned(), "--approve-mcps".into()]),
            Err(error) => {
                let message = format!("Couldn't start Cursor with {MCP_SERVER}: {error}");
                return settle(&mut attempt, Termination::SpawnFailed, Fold::new(spec.harness), Some(message));
            }
        }
    }
    // Fix-guard (execution adoption, CLAUDE.md "A running turn survives any backend exit"): the
    // provider writes to FILES beside its journal, never to pipes this process holds. With piped
    // stdout a SIGKILLed backend left the CLI writing into a closed pipe (SIGPIPE / EPIPE), so
    // the turn "survived" only until its next line of output. The files outlive this process;
    // `tail_file` below reads them live. Guard: tests/execution_adoption.rs.
    let out_path = ctx.executions_dir.join(format!("{}.out", spec.execution_id));
    let err_path = ctx.executions_dir.join(format!("{}.err", spec.execution_id));
    let (stdout_file, stderr_file) = match (std::fs::File::create(&out_path), std::fs::File::create(&err_path)) {
        (Ok(out), Ok(err)) => (out, err),
        (Err(error), _) | (_, Err(error)) => {
            // Never leave the half that was created: no journal names it, so nothing would remove it.
            remove_execution_files(&ctx.executions_dir, &spec.execution_id).await;
            let message = format!("Couldn't start {}: its output files could not be created: {error}", spec.harness.provider().as_str());
            return settle(&mut attempt, Termination::SpawnFailed, Fold::new(spec.harness), Some(message));
        }
    };
    // The grant file goes BEFORE the spawn: nothing but the journal write may stand between a live
    // process and its journal (a backend that dies there leaves a turn nobody adopts). A grant file
    // without a journal is swept at boot (`scan_journals`).
    let grant_path = ctx.executions_dir.join(format!("{}.grant", spec.execution_id));
    if let (Some(seal), Some(mcp)) = (&spec.seal, &spec.mcp) {
        let sealed = GrantFile {
            execution_id: spec.execution_id.clone(),
            conversation_id: spec.conversation_id.clone(),
            token_hash: crate::buddies_mcp::token_hash(&mcp.bearer),
            port: mcp.url.parse::<axum::http::Uri>().ok().and_then(|url| url.port_u16()).unwrap_or(0),
            seal: seal.clone(),
        };
        if let Err(error) = write_private(&grant_path, &sealed).await {
            tracing::warn!(%error, "grant file write failed: this turn will not be adoptable with its tools");
        }
    }
    let mut command = Command::new(crate::http_core::resolve_program(&call.program));
    command
        .args(&call.args)
        .envs(call.env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
        .current_dir(&spec.cwd)
        .stdin(if call.stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::from(stdout_file))
        .stderr(Stdio::from(stderr_file))
        // Fix-guard (2026-12-16): the turn leads its OWN process group. In the backend's group,
        // `launchctl kickstart -k` (the auto-updater) killed it with the service: the owner's
        // 7-hour codex turn died in the same second. Guard: tests/execution_adoption.rs.
        .process_group(0);
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => {
            remove_execution_files(&ctx.executions_dir, &spec.execution_id).await;
            let message = spawn_failure(&spec, &call.program, &error);
            return settle(&mut attempt, Termination::SpawnFailed, Fold::new(spec.harness), Some(message));
        }
    };
    if let (Some(mut pipe), Some(prompt)) = (child.stdin.take(), call.stdin) {
        tokio::spawn(async move {
            let _ = pipe.write_all(prompt.as_bytes()).await;
            let _ = pipe.shutdown().await;
        });
    }
    let journal = ctx.executions_dir.join(format!("{}.json", spec.execution_id));
    let entry = json!({
        "executionId": spec.execution_id,
        "conversationId": spec.conversation_id,
        "harness": spec.harness,
        "pid": child.id(),
        "cwd": spec.cwd,
        "program": call.program,
        "args": call.args,
        "startedAt": now_iso(),
        "maxRuntimeMs": spec.max_runtime.as_millis() as u64,
    });
    if let Err(error) = tokio::fs::write(&journal, entry.to_string()).await {
        tracing::warn!(%error, path = %journal.display(), "execution journal write failed");
    }
    attempt.record("running", None, None);

    let stopped = async move {
        // A dropped sender (the owner went away) is not a Stop: wait for the deadline instead.
        if stop.await.is_err() {
            std::future::pending::<()>().await;
        }
    };
    // Fix-guard: a background Buddy run has no stored deadline, so its budget is 0 = no absolute
    // cutoff (config.rs BUDDY_BACKGROUND_TURN_MS). Passed to a timer as-is, a zero budget ended
    // every background turn at once as max_runtime_timeout.
    let budget = async {
        match spec.max_runtime.is_zero() {
            true => std::future::pending::<()>().await,
            false => tokio::time::sleep(spec.max_runtime).await,
        }
    };
    // Pattern: provider-silence (docs/patterns.md#provider-silence)
    let pid = child.id();
    let silence = async {
        let (tuning, started) = (silence::Tuning::current(), std::time::SystemTime::now());
        let mut look = Look::new(silence::Watch::new(tuning, spec.harness != Harness::Agy), &[&out_path, &err_path], started, pid);
        loop {
            tokio::time::sleep(tuning.poll).await;
            if let Some(silent) = look.once(&mut attempt, &spec.conversation_id).await {
                return silent;
            }
        }
    };
    let lifecycle = async {
        let (ended, exited) = tokio::select! {
            status = child.wait() => (Ended::Exited, status.ok()),
            () = stopped => (Ended::Stopped, None),
            () = budget => (Ended::Deadline, None),
            silent = silence => (Ended::Silent(silent), None),
        };
        let status = match ended {
            Ended::Exited => exited,
            Ended::Deadline | Ended::Stopped | Ended::Silent(_) => {
                let _ = child.start_kill();
                tokio::time::timeout(Duration::from_secs(10), child.wait()).await.ok().and_then(Result::ok)
            }
        };
        (ended, status)
    };
    let ((ended, status), fold) = follow(ctx, &spec.conversation_id, spec.harness, &out_path, 0, on_session, lifecycle).await;
    let stderr_tail = tail_of(&err_path).await;
    let exit = status.and_then(|s| s.code()).map_or("signal".to_string(), |c| c.to_string());
    let (termination, error) = conclude(ended, &fold, &call.program, &exit, &stderr_tail, spec.max_runtime);
    // The journal names a LIVE process for adoption; a settled turn has none.
    remove_execution_files(&ctx.executions_dir, &spec.execution_id).await;
    settle(&mut attempt, termination, fold, error)
}

/// How often `tail_file` looks for new output. Only the latency of a streamed token.
const TAIL_POLL: Duration = Duration::from_millis(20);

/// Copy a growing file into `sink` until the process that writes it is over and the file is drained.
/// `process_over` is read BEFORE each read: a read that finds nothing after the process ended is
/// the true end of the output, never an early EOF.
async fn tail_file(path: PathBuf, mut sink: tokio::io::DuplexStream, process_over: Arc<AtomicBool>) {
    let Ok(mut file) = tokio::fs::File::open(&path).await else { return };
    let mut buffer = vec![0u8; 16 * 1024];
    loop {
        let over = process_over.load(Ordering::Acquire);
        match file.read(&mut buffer).await {
            Ok(0) if over => return,
            Ok(0) => tokio::time::sleep(TAIL_POLL).await,
            Ok(n) => {
                if sink.write_all(&buffer[..n]).await.is_err() {
                    return;
                }
            }
            Err(_) => return,
        }
    }
}

/// The last `STDERR_TAIL` bytes of a CLI's stderr file.
async fn tail_of(path: &Path) -> String {
    let all = tokio::fs::read(path).await.unwrap_or_default();
    let start = all.len().saturating_sub(STDERR_TAIL);
    String::from_utf8_lossy(&all[start..]).trim().to_string()
}

/// One provider's silence, looked at from the outside: the newest write to its output files, and
/// while it is quiet, its process tree (`silence::Watch` decides). Output files rather than the
/// event fold: they are what an adopting backend also has, and any byte counts as speech.
struct Look {
    watch: silence::Watch,
    files: Vec<PathBuf>,
    started: std::time::SystemTime,
    pid: Option<u32>,
    began: std::time::Instant,
    /// The error-journal entry is written once per turn.
    journaled: bool,
    /// Command line of the newest child at the last sample (`silence::Standing`).
    waiting_on: Option<String>,
    /// The conversation a standing is published under while a notice is up; withdrawn on drop, so
    /// a turn that ends, fails or is stopped never leaves a stale "no output" on its thread.
    published: Option<String>,
}

impl Drop for Look {
    fn drop(&mut self) {
        if let Some(id) = self.published.take() {
            silence::publish(&id, None);
        }
    }
}

impl Look {
    fn new(watch: silence::Watch, files: &[&Path], started: std::time::SystemTime, pid: Option<u32>) -> Self {
        Self {
            watch,
            files: files.iter().map(|f| f.to_path_buf()).collect(),
            started,
            pid,
            began: std::time::Instant::now(),
            journaled: false,
            waiting_on: None,
            published: None,
        }
    }

    async fn silent_for(&self) -> Duration {
        let mut last = self.started;
        for file in &self.files {
            if let Ok(modified) = tokio::fs::metadata(file).await.and_then(|m| m.modified()) {
                last = last.max(modified);
            }
        }
        std::time::SystemTime::now().duration_since(last).unwrap_or_default()
    }

    /// One look. `Some(silence)`: end the turn, the evidence is strong. A notice, or taking one
    /// down, is shown on the attempt (the `running` snapshot's `lastActivity`) as a side effect.
    async fn once(&mut self, attempt: &mut Attempt<'_>, conversation_id: &str) -> Option<Duration> {
        let silent = self.silent_for().await;
        let at = self.began.elapsed();
        let tree = match (self.watch.wants_sample(silent, at), self.pid) {
            (true, Some(pid)) => Some(silence::sample(pid).await),
            (true, None) => Some(None),
            (false, _) => None,
        };
        // The newest child's command, for the channel thread's responding row (`silence::Standing`).
        let (tree, command) = match tree {
            Some(Some((tree, command))) => (Some(Some(tree)), command.map(Some)),
            other => (other.map(|_| None), None),
        };
        if let Some(command) = command {
            self.waiting_on = command;
        }
        let step = self.watch.step(silent, at, tree);
        match step {
            silence::Step::Nothing => {}
            silence::Step::Notice { silent, first } => {
                self.published = Some(conversation_id.to_string());
                attempt.activity = Some(silence::notice_activity(silent));
                attempt.record("running", None, None);
                if first && !std::mem::replace(&mut self.journaled, true) {
                    // One error-journal entry (`ErrorFeed` turns ERROR events into occurrences).
                    tracing::error!(
                        conversation = %conversation_id,
                        attempt = %attempt.attempt_id,
                        silent_minutes = silent.as_secs() / 60,
                        "a provider turn has written no output; it is only noticed, and ended only if its process tree stays idle"
                    );
                }
            }
            silence::Step::Cleared => {
                self.waiting_on = None;
                self.published = None;
                attempt.activity = None;
                attempt.record("running", None, None);
            }
            silence::Step::End { silent } => return Some(silent),
        }
        // While a notice is up the standing is refreshed on every look, so a child that starts
        // late (or ends) is reflected without waiting for the next `notice` of silence. Published
        // before the attempt record of a first notice is read by anyone: both happen in this call.
        match &self.published {
            Some(id) => silence::publish(id, Some(silence::Standing { silent, waiting_on: self.waiting_on.clone() })),
            None => {}
        }
        None
    }
}

/// A turn's journal, output files, grant and any per-turn Cursor plugin.
pub async fn remove_execution_files(dir: &Path, execution_id: &str) {
    for extension in ["json", "out", "err", "grant"] {
        let _ = tokio::fs::remove_file(dir.join(format!("{execution_id}.{extension}"))).await;
    }
    cursor::remove_plugin(dir, execution_id).await;
}

/// Why a process did not start, in words the owner can act on (old runner.ts `missingCommand`).
fn spawn_failure(spec: &TurnSpec, program: &str, error: &std::io::Error) -> String {
    let provider = spec.harness.provider().as_str();
    match (error.kind(), spec.cwd.is_dir()) {
        (std::io::ErrorKind::NotFound, false) => {
            format!("Couldn't start {provider}: the working directory {} does not exist.", spec.cwd.display())
        }
        (std::io::ErrorKind::NotFound, true) => format!(
            "Couldn't start {provider}: the `{program}` command was not found on this server's PATH. Open Setup to install it, then send your message again."
        ),
        _ => format!("Couldn't start {provider}: {program} failed to start: {error}"),
    }
}

/// A turn that failed before any process could start (its conversation or provider cannot run):
/// the same visible end as a failed spawn.
pub fn fail_unstarted(ctx: &TurnContext, conversation_id: &str, queue_message_id: Option<&str>, message: String) -> TurnOutcome {
    let attempt_id = uuid::Uuid::new_v4().to_string();
    let mut attempt = Attempt::new(ctx, &attempt_id, conversation_id, queue_message_id);
    settle(&mut attempt, Termination::SpawnFailed, Fold::new(Harness::Claude), Some(message))
}

/// A turn's end, scoped to its conversation: the attempt patch, `message_complete`, then the
/// failure as a system message (after `message_complete`, which commits only onto a trailing
/// assistant message, so streamed text is kept).
fn settle(attempt: &mut Attempt<'_>, termination: Termination, fold: Fold, error: Option<String>) -> TurnOutcome {
    // Two Gemini DMs ended as successful with only the owner's words visible. Keep an
    // explicit provider error when available. Channel posts and tools can succeed without
    // prose. Guard: gemini_dm_failures_survive_reload.
    let (termination, error) = match (termination, fold.harness) {
        (Termination::Success, Harness::Agy) if attempt.queue_message_id.is_some() && fold.tools == 0 && fold.text.trim().is_empty() => {
            (Termination::Error, Some("Gemini ended the turn without a reply.".into()))
        }
        _ => (termination, error),
    };
    let (state, cause) = termination.attempt();
    attempt.activity = None;
    attempt.record(state, Some(cause), fold.session_id.as_deref());
    let (events, conversation_id) = (&attempt.ctx.events, attempt.conversation_id.clone());
    events.broadcast_frame(&ServerFrame::MessageComplete {
        conversation_id: conversation_id.clone(),
        reason: Some(termination.wire_reason().to_string()),
    });
    // A rejected session may still be started over: `conversations::execute` says so, or `note_failure`
    // says the rejection when nothing starts over.
    if let (Some(message), false) = (&error, termination == Termination::SessionGone) {
        events.broadcast_frame(&ServerFrame::Message {
            conversation_id,
            role: "system".into(),
            body: json!({ "t": "text", "text": message }),
        });
    }
    TurnOutcome {
        reason: termination.as_str().to_string(),
        text: fold.text,
        session_id: fold.session_id,
        error,
        usage: fold.usage,
        observed_model: fold.model,
        resumed: None,
    }
}

// ── Execution journals a previous backend left (adoption) ────────────────────

/// A journal in `executions_dir` that `run_turn` wrote and never removed: its backend died while
/// the turn ran. The process it names may still be running (lifecycle/adopt-executions.ts).
#[derive(Debug, Clone)]
pub struct Journal {
    pub path: PathBuf,
    pub execution_id: String,
    pub conversation_id: String,
    pub pid: Option<u32>,
    pub started: Option<chrono::DateTime<chrono::Utc>>,
    /// The turn's own deadline; `None` = no absolute cutoff.
    pub deadline: Option<chrono::DateTime<chrono::Utc>>,
    pub harness: Option<Harness>,
    pub program: String,
    pub max_runtime: Duration,
    /// `Some`: a build that seals its turns wrote this one, and the grant file agrees with the
    /// journal (same execution, same conversation). `None`: a turn from before sealing, adopted
    /// as it always was (held busy, then retired as interrupted).
    pub sealed: Option<Sealed>,
}

/// The validated contents of a journal's grant file.
#[derive(Debug, Clone)]
pub struct Sealed {
    pub token_hash: String,
    pub seal: Seal,
}

/// How often an adopted process is checked for exit. Only the latency of noticing it.
pub const ADOPT_POLL: Duration = Duration::from_secs(2);
/// An adopted process told to stop that is still there this long after is killed.
const ADOPT_KILL_AFTER: Duration = Duration::from_secs(10);

/// Every journal in `dir`, in path order. An unreadable one names nothing to adopt: it is deleted,
/// and so is a grant file no live journal holds (a crash between the two writes).
pub fn scan_journals(dir: &Path) -> Vec<Journal> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let all: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    for grant in all.iter().filter(|p| p.extension().is_some_and(|x| x == "grant")) {
        if !grant.with_extension("json").exists() {
            tracing::warn!(path = %grant.display(), "[adopt] discarding a grant file with no journal");
            let _ = std::fs::remove_file(grant);
        }
    }
    let mut paths: Vec<PathBuf> = all.into_iter().filter(|p| p.extension().is_some_and(|x| x == "json")).collect();
    paths.sort();
    let mut out = Vec::new();
    for path in paths {
        let entry = std::fs::read(&path).ok().and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
        let Some((v, Some(execution_id), Some(conversation_id))) = entry.as_ref().map(|v| (v, s(v, "executionId"), s(v, "conversationId")))
        else {
            tracing::warn!(path = %path.display(), "[adopt] discarding an unreadable execution journal");
            let _ = std::fs::remove_file(&path);
            continue;
        };
        let started = s(v, "startedAt").and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok()).map(|at| at.with_timezone(&chrono::Utc));
        let budget = v["maxRuntimeMs"].as_i64().filter(|ms| *ms > 0);
        out.push(Journal {
            execution_id: execution_id.to_string(),
            conversation_id: conversation_id.to_string(),
            pid: v["pid"].as_u64().and_then(|pid| u32::try_from(pid).ok()).filter(|pid| *pid > 0),
            started,
            deadline: started.zip(budget).map(|(at, ms)| at + chrono::TimeDelta::milliseconds(ms)),
            harness: serde_json::from_value(v["harness"].clone()).ok(),
            program: s(v, "program").unwrap_or("the CLI").to_string(),
            max_runtime: Duration::from_millis(v["maxRuntimeMs"].as_u64().unwrap_or(0)),
            sealed: read_seal(&path, execution_id, conversation_id),
            path,
        });
    }
    out
}

/// The grant file beside a journal, if it belongs to it. One that names another execution or
/// conversation (a copied or mangled directory) is deleted, never revived.
fn read_seal(journal: &Path, execution_id: &str, conversation_id: &str) -> Option<Sealed> {
    let path = journal.with_extension("grant");
    let bytes = std::fs::read(&path).ok()?;
    let parsed = serde_json::from_slice::<GrantFile>(&bytes).ok().filter(|g| {
        g.execution_id == execution_id && g.conversation_id == conversation_id && g.seal.role.conversation_id() == conversation_id
    });
    if parsed.is_none() {
        tracing::warn!(path = %path.display(), "[adopt] discarding a grant file that is not this journal's");
        let _ = std::fs::remove_file(&path);
    }
    parsed.map(|g| Sealed { token_hash: g.token_hash, seal: g.seal })
}

/// The endpoint ports that grant files in `dir` name: where turns a previous backend left running
/// still call their tools.
pub fn granted_ports(dir: &Path) -> Vec<u16> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut ports: Vec<u16> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "grant"))
        .filter_map(|p| serde_json::from_slice::<GrantFile>(&std::fs::read(p).ok()?).ok())
        .map(|grant| grant.port)
        .filter(|port| *port > 0)
        .collect();
    ports.sort_unstable();
    ports.dedup();
    ports
}

async fn write_private(path: &Path, value: &impl Serialize) -> std::io::Result<()> {
    let mut file = tokio::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path).await?;
    file.write_all(&serde_json::to_vec(value).unwrap_or_default()).await?;
    file.flush().await
}

/// What a journal's pid names when this backend first looks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Found {
    /// The turn's own process: alive, and started no later than its journal says.
    Ours,
    /// No such process, or a younger one that got a recycled pid.
    Gone,
    /// Alive, but `ps` could not say since when: held like `Ours`, never signalled past its deadline.
    Unverified,
}

/// A process this much younger than its journal is a stranger with a recycled pid.
const RECYCLED_AFTER: chrono::TimeDelta = chrono::TimeDelta::seconds(60);

/// A pid alone is not a process: after a reboot it names a stranger, and a background turn (no
/// deadline) then held its conversation, its run and its lease forever, with a Stop signalling
/// the stranger. Guard: tests/execution_adoption.rs `a_dead_turns_request_resumes_...`.
pub async fn find_process(journal: &Journal) -> Found {
    let Some(pid) = journal.pid else { return Found::Gone };
    if process_gone(pid).await {
        return Found::Gone;
    }
    match (journal.started, process_age(pid).await) {
        (Some(started), Some(age)) if chrono::Utc::now() - age > started + RECYCLED_AFTER => Found::Gone,
        (Some(_), Some(_)) => Found::Ours,
        _ => Found::Unverified,
    }
}

/// `ps -o etime=`: how long ago a process started. `None`: ps failed or answered something else.
async fn process_age(pid: u32) -> Option<chrono::TimeDelta> {
    let ps = Command::new("ps").args(["-o", "etime=", "-p", &pid.to_string()]).stdin(Stdio::null()).kill_on_drop(true).output();
    let output = tokio::time::timeout(Duration::from_secs(5), ps).await.ok()?.ok()?;
    parse_etime(&String::from_utf8_lossy(&output.stdout))
}

/// `[[dd-]hh:]mm:ss`.
fn parse_etime(text: &str) -> Option<chrono::TimeDelta> {
    let (days, clock) = match text.trim().split_once('-') {
        Some((days, clock)) => (days.parse::<i64>().ok()?, clock),
        None => (0, text.trim()),
    };
    let parts = clock.split(':').map(|part| part.parse::<i64>().ok()).collect::<Option<Vec<i64>>>()?;
    let seconds = match parts[..] {
        [m, s] => m * 60 + s,
        [h, m, s] => h * 3600 + m * 60 + s,
        _ => return None,
    };
    Some(chrono::TimeDelta::seconds(days * 86_400 + seconds))
}

/// How an adopted turn ended.
#[derive(Debug)]
pub enum Adopted {
    /// The turn's own end, as its output and process tell it.
    Ended(TurnOutcome),
    /// Its process was already gone when this backend looked, and its output holds no completion: it
    /// died with its backend (a reboot, a crash). Not the turn's failure: its run is left to the
    /// claim gate, which continues a request once (crate `resume`, decision G).
    Lost,
}

/// An adopted, sealed turn to its end: its process is watched by pid (it is no child of this
/// backend, so there is no exit status), its output file is replayed through the SAME fold a live
/// turn uses, and the attempt the dead backend opened ends as what the turn actually did:
/// success, its own error, a Stop or the deadline; `process_exit` only when this backend saw it
/// alive and it left no completion. A turn that finished while no backend ran is a success however
/// late this backend looks: the deadline ends only a process that is still running.
/// `revoke` is called the moment the turn is told to end (Stop, deadline): its grant dies with the
/// signal, not with the exit. Stop sends TERM (this backend never started the process group), then
/// KILL after `ADOPT_KILL_AFTER`.
pub async fn follow_adopted(
    ctx: &TurnContext,
    journal: &Journal,
    found: Found,
    harness: Harness,
    stop: oneshot::Receiver<()>,
    revoke: &(dyn Fn() + Send + Sync),
    on_session: OnSession<'_>,
) -> Adopted {
    let out_path = ctx.executions_dir.join(format!("{}.out", journal.execution_id));
    let err_path = ctx.executions_dir.join(format!("{}.err", journal.execution_id));
    // Replayed silently up to what was already there when this backend looked (see `pump`).
    let muted = tokio::fs::metadata(&out_path).await.map_or(0, |m| m.len());
    let overdue = || journal.deadline.is_some_and(|d| chrono::Utc::now() >= d);
    // The attempt the dead backend opened: its silence notices and its end both land on it. A fresh
    // watch: downtime alone never ends a live turn, so the quiet window starts when this backend looks.
    let mut attempt = Attempt::resumed(ctx, &journal.execution_id, &journal.conversation_id);
    let started = journal.started.map_or_else(std::time::SystemTime::now, std::time::SystemTime::from);
    // Only a process known to be this turn's may be ended for silence: an unverified pid may be a stranger's.
    let may_end = harness != Harness::Agy && found == Found::Ours;
    let lifecycle = async {
        let pid = match (journal.pid, found) {
            (None, _) | (_, Found::Gone) => return Ended::Exited,
            // Perhaps a stranger's pid: released, never signalled.
            (Some(_), Found::Unverified) if overdue() => return Ended::Deadline,
            (Some(pid), Found::Ours | Found::Unverified) => pid,
        };
        let (mut stop, mut stopped, mut ended, mut told_at) = (stop, false, Ended::Exited, None::<std::time::Instant>);
        let mut look = Look::new(silence::Watch::new(silence::Tuning::current(), may_end), &[&out_path, &err_path], started, Some(pid));
        loop {
            if process_gone(pid).await {
                return ended;
            }
            if matches!(ended, Ended::Exited)
                && let Some(silent) = look.once(&mut attempt, &journal.conversation_id).await
            {
                (ended, told_at) = (Ended::Silent(silent), Some(std::time::Instant::now()));
                revoke();
                signal_process(pid, "TERM").await;
            }
            if matches!(ended, Ended::Exited) && overdue() {
                (ended, told_at) = (Ended::Deadline, Some(std::time::Instant::now()));
                revoke();
                signal_process(pid, "TERM").await;
            }
            if told_at.is_some_and(|at| at.elapsed() > ADOPT_KILL_AFTER) {
                signal_process(pid, "KILL").await;
            }
            tokio::select! {
                asked = &mut stop, if !stopped => {
                    stopped = true;
                    // A dropped sender is not a Stop; a deleted conversation sends one.
                    if asked.is_ok() {
                        (ended, told_at) = (Ended::Stopped, Some(std::time::Instant::now()));
                        revoke();
                        signal_process(pid, "TERM").await;
                    }
                }
                () = tokio::time::sleep(ADOPT_POLL) => {}
            }
        }
    };
    let (ended, fold) = follow(ctx, &journal.conversation_id, harness, &out_path, muted, on_session, lifecycle).await;
    let stderr_tail = tail_of(&err_path).await;
    remove_execution_files(&ctx.executions_dir, &journal.execution_id).await;
    if found == Found::Gone && fold.completion.is_none() {
        if let Some(snapshot) = interrupt_attempt(&ctx.attempts, &journal.execution_id, &journal.conversation_id) {
            ctx.events.broadcast_frame(&attempt_patch(&journal.conversation_id, snapshot));
        }
        return Adopted::Lost;
    }
    let (termination, error) = conclude(ended, &fold, &journal.program, "unknown", &stderr_tail, journal.max_runtime);
    Adopted::Ended(settle(&mut attempt, termination, fold, error))
}

/// `kill -<signal> <pid>` (this crate links no libc). Async: never spawn synchronously on the
/// event loop (CLAUDE.md, 2026-10-23).
async fn kill(pid: u32, signal: &str) -> std::io::Result<std::process::ExitStatus> {
    Command::new("kill")
        .arg(format!("-{signal}"))
        .arg(pid.to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .await
}

pub async fn signal_process(pid: u32, signal: &str) {
    if let Err(error) = kill(pid, signal).await {
        tracing::warn!(pid, signal, %error, "[adopt] could not signal an adopted turn");
    }
}

/// `kill` itself said the process is not there. A probe that could not run (no process slot on a
/// loaded machine) says nothing: read as an exit, it would free the seat of a live turn and start
/// a second writer on its session.
pub async fn process_gone(pid: u32) -> bool {
    kill(pid, "0").await.is_ok_and(|status| status.code().is_some_and(|code| code != 0))
}

// ── Ephemeral one-shot prompts (reply gate, memory reviewer) ─────────────────

/// What a one-shot CLI run may touch. Neither keeps a session: a persisted transcript would be
/// ingested as a conversation (channel-reply-gate.ts RESTRICTED_FLAGS).
#[derive(Debug, Clone)]
pub enum Ephemeral {
    /// The follow-up gate: no tools and no MCP, in a scratch directory removed afterwards.
    Gate,
    /// The memory reviewer: read-only file tools in the Buddy's workspace plus its MCP doc tools.
    Reviewer { cwd: PathBuf, mcp: McpAccess, usage: Arc<crate::buddies_mcp::ReviewerUsage> },
}

/// The bytes of a one-shot CLI's stderr a failure carries.
const ONE_SHOT_STDERR_TAIL: usize = 2_000;

/// Run one prompt through a bare CLI call and return its reply text. Claude and Codex have
/// restricted (read-only, no-persistence) flags for both scopes; agy only for the reviewer, as a
/// read-only ACP session whose conversation is deleted afterwards. Any other pairing is refused,
/// never run open.
pub async fn run_ephemeral_cli_prompt(
    provider: Provider,
    model: Option<String>,
    effort: Option<String>,
    prompt: String,
    timeout: Duration,
    scope: Ephemeral,
) -> ApiResult<String> {
    let harness = match (Harness::for_provider(provider), &scope) {
        (Some(harness @ (Harness::Claude | Harness::Codex)), _) | (Some(harness @ Harness::Agy), Ephemeral::Reviewer { .. }) => harness,
        _ => return Err(ApiError::bad_request(format!("{} has no restricted one-shot mode", provider.as_str()))),
    };
    let scratch = std::env::temp_dir().join(format!("unleashd-ephemeral-{}", uuid::Uuid::new_v4()));
    tokio::fs::create_dir_all(&scratch).await?;
    let mut denied = None;
    let (cwd, mcp, tools) = match scope {
        Ephemeral::Gate => (scratch.clone(), None, ""),
        Ephemeral::Reviewer { cwd, mcp, usage } => {
            denied = Some(usage);
            (cwd, Some(mcp), "Read,Grep,Glob")
        }
    };
    let spec = TurnSpec {
        execution_id: String::new(),
        conversation_id: String::new(),
        queue_message_id: None,
        harness,
        prompt,
        cwd,
        model,
        effort,
        resume_session_id: None,
        new_session_id: None,
        mcp,
        seal: None,
        max_runtime: timeout,
    };
    let call = restricted(invocation(&spec), &spec, tools);
    let session = Mutex::new(None);
    let ran = tokio::time::timeout(timeout, one_shot(call, &spec.cwd, harness, &session, denied.as_deref())).await;
    let _ = tokio::fs::remove_dir_all(&scratch).await;
    let session = session.lock().unwrap_or_else(|e| e.into_inner()).take();
    if let (Harness::Agy, Some(id)) = (harness, session) {
        forget_agy_conversation(&id).await;
    }
    ran.map_err(|_| ApiError::GatewayTimeout(format!("no answer within {} s", timeout.as_secs())))?
}

/// A turn's argv narrowed to a one-shot: read-only tools, no persisted session.
fn restricted(mut call: Invocation, spec: &TurnSpec, tools: &str) -> Invocation {
    match spec.harness {
        Harness::Claude => {
            call.args.extend(["--tools".to_string(), tools.to_string()]);
            call.args.extend(strs(&["--setting-sources", "", "--no-session-persistence"]));
            // No inline config (the gate) must still not load the user's MCP servers.
            if !call.args.iter().any(|a| a == "--strict-mcp-config") {
                call.args.push("--strict-mcp-config".into());
            }
        }
        Harness::Codex => {
            call.args.retain(|a| a != "--dangerously-bypass-approvals-and-sandbox");
            let mut restrict: Vec<String> = strs(&["--ephemeral", "--ignore-user-config", "--ignore-rules", "-s", "read-only"]).collect();
            // Fix-guard (2026-12-15 memory audit B2, a regression of the 2026-09-10 fix): without
            // approval, headless Codex refuses a custom MCP server's calls, so the reviewer could
            // not read memory and still exited 0. Node passed this setting. Guard:
            // `a_codex_reviewer_approves_its_own_mcp_server`.
            if spec.mcp.is_some() {
                restrict.extend(["-c".to_string(), format!("mcp_servers.{MCP_SERVER}.default_tools_approval_mode=\"approve\"")]);
            }
            let stdin_marker = call.args.len() - 1; // codex's trailing `-`
            call.args.splice(stdin_marker..stdin_marker, restrict);
        }
        // The reviewer's agy session: `--sandbox`, only its MCP server and reads allowed.
        Harness::Agy => {
            if let Some(launch) = call.args.get_mut(1) {
                *launch = agy_launch(spec, crate::agy_acp::Permissions::ReadOnly);
            }
        }
        Harness::Cursor | Harness::Opencode | Harness::Pi => {}
    }
    call
}

/// agy keeps every ACP session as a conversation file, which ingest would list as the owner's
/// chat; a one-shot's is deleted once it ends (a timeout included).
async fn forget_agy_conversation(id: &str) {
    let clean = Command::new(crate::http_core::resolve_program(Harness::Agy.binary()))
        .args(crate::agy_acp::CLEAN_CONVERSATION)
        .arg(id)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .status();
    match tokio::time::timeout(Duration::from_secs(30), clean).await {
        Ok(Ok(status)) if status.success() => {}
        outcome => tracing::warn!(conversation = %id, ?outcome, "[ephemeral] could not delete the reviewer's agy conversation"),
    }
}

/// The child is killed when this future is dropped (the caller's timeout). `session` receives
/// the provider's session id as soon as the stream names it, so a timed-out run still knows it.
async fn one_shot(
    call: Invocation,
    cwd: &Path,
    harness: Harness,
    session: &Mutex<Option<String>>,
    reviewer: Option<&crate::buddies_mcp::ReviewerUsage>,
) -> ApiResult<String> {
    let mut child = Command::new(crate::http_core::resolve_program(&call.program))
        .args(&call.args)
        .envs(call.env.iter().map(|(k, v)| (k.as_str(), v.as_str())))
        .current_dir(cwd)
        .stdin(if call.stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|error| ApiError::Internal(format!("{} failed to start: {error}", call.program)))?;
    if let (Some(mut pipe), Some(prompt)) = (child.stdin.take(), call.stdin) {
        tokio::spawn(async move {
            let _ = pipe.write_all(prompt.as_bytes()).await;
            let _ = pipe.shutdown().await;
        });
    }
    // Fix-guard (2026-12-15 memory audit B3): stderr went to /dev/null, so a refused or broken
    // reviewer left no cause. Its bounded, redacted tail joins the failure.
    let stderr = child.stderr.take().map(|mut pipe| {
        tokio::spawn(async move {
            let mut all = Vec::new();
            let _ = pipe.read_to_end(&mut all).await;
            let start = all.len().saturating_sub(ONE_SHOT_STDERR_TAIL);
            String::from_utf8_lossy(&all[start..]).trim().to_string()
        })
    });
    let mut fold = Fold::new(harness);
    if let Some(stdout) = child.stdout.take() {
        read_lines(stdout, |line| {
            fold.line(line);
            if let Some(id) = &fold.session_id {
                *session.lock().unwrap_or_else(|e| e.into_inner()) = Some(id.clone());
            }
        })
        .await;
    }
    if let Some(reviewer) = reviewer {
        // The receipt names every tool the read-only session refused (see agy_acp `deny`).
        *reviewer.denied.lock().unwrap_or_else(|e| e.into_inner()) = fold.denied.clone();
    }
    let status = child.wait().await?;
    let tail = match stderr {
        Some(task) => task.await.unwrap_or_default(),
        None => String::new(),
    };
    let tail = crate::error_journal::redact_and_bound(&tail, ONE_SHOT_STDERR_TAIL);
    let with_tail = |message: String| match tail.is_empty() {
        true => message,
        false => format!("{message} (stderr: {tail})"),
    };
    match fold.completion {
        Some(Ok(())) => Ok(fold.text),
        Some(Err((message, _))) => Err(ApiError::Internal(with_tail(message))),
        None => Err(ApiError::Internal(with_tail(format!("{} exited ({status}) without completing", call.program)))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn etime_reads_every_shape_ps_prints() {
        let seconds = |text| parse_etime(text).map(|age| age.num_seconds());
        assert_eq!(seconds("   00:07\n"), Some(7));
        assert_eq!(seconds("02:03:04"), Some(7384));
        assert_eq!(seconds("10-02:03:04"), Some(871_384));
        assert_eq!(seconds(""), None);
    }

    pub(super) fn spec(harness: Harness) -> TurnSpec {
        TurnSpec {
            execution_id: "ex1".into(),
            conversation_id: "c1".into(),
            queue_message_id: None,
            harness,
            prompt: "hi".into(),
            cwd: PathBuf::from("/tmp"),
            model: Some("m1".into()),
            effort: Some("high".into()),
            resume_session_id: Some("s1".into()),
            new_session_id: Some("new".into()),
            mcp: Some(McpAccess { url: "http://127.0.0.1:9/mcp".into(), bearer: "tok".into() }),
            seal: None,
            max_runtime: Duration::from_secs(1),
        }
    }

    /// What each harness really printed for a stored session it does not have (probed 2026-12-16).
    fn ended_as(harness: Harness, lines: &[&str], stderr: &str) -> Termination {
        let mut fold = Fold::new(harness);
        lines.iter().for_each(|line| drop(fold.line(line)));
        conclude(Ended::Exited, &fold, "cli", "1", stderr, Duration::ZERO).0
    }

    #[test]
    fn only_the_named_session_errors_reset_a_session() {
        let claude_gone = r#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: x"],"startup_failure_reason":"resume_target_not_found"}"#;
        assert_eq!(ended_as(Harness::Claude, &[claude_gone], ""), Termination::SessionGone);
        // The same subtype for any other cause (a 429, a network error) keeps the session.
        let claude_other = r#"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["429 rate limited"]}"#;
        assert_eq!(ended_as(Harness::Claude, &[claude_other], ""), Termination::Error);
        let codex_stderr = "Error: thread/resume: thread/resume failed: no rollout found for thread id 0742 (code -32600)";
        assert_eq!(ended_as(Harness::Codex, &[], codex_stderr), Termination::SessionGone);
        assert_eq!(ended_as(Harness::Codex, &[], "Error: 401 Unauthorized"), Termination::ProcessExit);
        let agy_gone = r#"{"event":"result","result":{"status":"ERROR","error":"Failed to read session 0000","sessionGone":true}}"#;
        let agy_other = r#"{"event":"result","result":{"status":"ERROR","error":"agy acp exited during session/prompt"}}"#;
        assert_eq!(ended_as(Harness::Agy, &[agy_gone], ""), Termination::SessionGone);
        assert_eq!(ended_as(Harness::Agy, &[agy_other], ""), Termination::Error);
        // A turn that already said or did something is never started over: that would repeat it.
        let spoke = r#"{"event":"acp_update","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"partial"}}}"#;
        assert_eq!(ended_as(Harness::Agy, &[spoke, agy_gone], ""), Termination::Error);
    }

    #[test]
    fn a_hung_provider_ends_as_its_own_cause_never_a_stop() {
        let fold = Fold::new(Harness::Claude);
        let (termination, error) = conclude(Ended::Silent(Duration::from_secs(4 * 3600)), &fold, "claude", "?", "", Duration::ZERO);
        assert_eq!((termination, termination.attempt()), (Termination::ProviderIdle, ("failed", "provider_idle_timeout")));
        assert_eq!(termination.as_str(), "provider_idle_timeout");
        assert!(error.is_some_and(|e| e.contains("240 min")));
    }

    #[test]
    fn agy_quota_ends_the_turn() {
        let quota = r#"{"event":"acp_update","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h31m27s.\n"}}}"#;
        let done = r#"{"event":"result","result":{"status":"SUCCESS"}}"#;
        let mut fold = Fold::new(Harness::Agy);
        fold.line(quota);
        fold.line(done);
        let (reason, message) = conclude(Ended::Exited, &fold, "agy", "0", "", Duration::ZERO);
        assert_eq!(reason, Termination::Error);
        assert!(message.unwrap().starts_with("Gemini individual quota reached. Reset time: "));
        let more =
            r#"{"event":"acp_update","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"That was an earlier warning."}}}"#;
        assert_eq!(ended_as(Harness::Agy, &[quota, more, done], ""), Termination::Success);
    }

    #[test]
    fn agy_reports_usage_from_its_prompt_result_and_otherwise_none() {
        // The driver forwards `session/prompt`'s `usage` (agy 1.5.31, real turn 2026-12-16).
        let usage = r#"{"event":"usage","usage":{"inputTokens":12129,"outputTokens":23,"cachedReadTokens":0,"cachedWriteTokens":0,"thoughtTokens":21,"totalTokens":12152}}"#;
        let mut fold = Fold::new(Harness::Agy);
        fold.line(usage);
        let got = fold.usage.expect("usage");
        assert_eq!((got.context_tokens, got.output_tokens, got.cached_input_tokens), (12129, 23, Some(0)));
        let mut silent = Fold::new(Harness::Agy);
        silent.line(r#"{"event":"result","result":{"status":"SUCCESS"}}"#);
        assert!(silent.usage.is_none(), "an agy that says nothing is not reported, never a zero");
    }

    #[test]
    fn claude_argv_keeps_the_bearer_out_of_argv() {
        let call = invocation(&spec(Harness::Claude));
        assert_eq!(call.program, "claude");
        assert!(call.args.windows(2).any(|w| w == ["--resume", "s1"]));
        assert!(call.args.windows(2).any(|w| w == ["--effort", "high"]));
        assert!(!call.args.contains(&"--session-id".to_string()), "a resumed turn names no new session");
        assert!(!call.args.iter().any(|a| a.contains("tok")));
        assert!(call.args.iter().any(|a| a.contains("${UNLEASHD_MCP_AUTHORIZATION}")));
        assert_eq!(call.env, vec![(MCP_AUTH_ENV.to_string(), "Bearer tok".to_string())]);
        assert_eq!(call.stdin.as_deref(), Some("hi"));
    }

    #[test]
    fn codex_resume_is_a_subcommand_and_omits_cwd() {
        let call = invocation(&spec(Harness::Codex));
        assert_eq!(&call.args[..3], ["exec", "resume", "s1"]);
        assert!(!call.args.contains(&"-C".to_string()));
        assert_eq!(call.args.last().map(String::as_str), Some("-"));
        assert!(call.args.contains(&"mcp_servers.unleashd_buddy.url=\"http://127.0.0.1:9/mcp\"".to_string()));
    }

    #[test]
    fn a_codex_reviewer_approves_its_own_mcp_server() {
        let mut codex = spec(Harness::Codex);
        codex.resume_session_id = None;
        let call = restricted(invocation(&codex), &codex, "Read,Grep,Glob");
        let approve = "mcp_servers.unleashd_buddy.default_tools_approval_mode=\"approve\"";
        assert!(call.args.windows(2).any(|w| w[0] == "-c" && w[1] == approve), "{:?}", call.args);
        assert!(call.args.windows(2).any(|w| w[0] == "-s" && w[1] == "read-only"), "{:?}", call.args);
        assert!(!call.args.iter().any(|a| a == "--dangerously-bypass-approvals-and-sandbox"), "{:?}", call.args);
        assert_eq!(call.args.last().map(String::as_str), Some("-"), "the prompt still comes on stdin");
        // The gate has no MCP server, so nothing to approve.
        let mut gate = codex.clone();
        gate.mcp = None;
        let call = restricted(invocation(&gate), &gate, "");
        assert!(!call.args.iter().any(|a| a.contains("default_tools_approval_mode")), "{:?}", call.args);
    }

    #[test]
    fn an_agy_reviewer_runs_read_only_and_a_buddy_turn_does_not() {
        let agy = spec(Harness::Agy);
        let launch = |call: &Invocation| serde_json::from_str::<crate::agy_acp::Launch>(&call.args[1]).unwrap().permissions;
        assert_eq!(launch(&invocation(&agy)), crate::agy_acp::Permissions::Bypass);
        assert_eq!(launch(&restricted(invocation(&agy), &agy, "Read,Grep,Glob")), crate::agy_acp::Permissions::ReadOnly);
    }

    #[tokio::test]
    async fn agy_has_no_one_shot_gate() {
        let refused = run_ephemeral_cli_prompt(Provider::Gemini, None, None, "x".into(), Duration::from_secs(1), Ephemeral::Gate).await;
        assert!(refused.is_err_and(|e| e.to_string().contains("no restricted one-shot mode")));
    }

    #[test]
    fn agy_runs_the_acp_driver_with_the_buddy_server() {
        let call = invocation(&spec(Harness::Agy));
        assert_eq!(call.program, std::env::current_exe().unwrap().to_string_lossy(), "the driver is this binary");
        assert_eq!(call.args[0], crate::agy_acp::SUBCOMMAND);
        let launch: crate::agy_acp::Launch = serde_json::from_str(&call.args[1]).unwrap();
        let mcp = launch.mcp.expect("the Buddy MCP server reaches the agy session");
        assert_eq!((mcp.name.as_str(), mcp.url.as_str()), ("unleashd_buddy", "http://127.0.0.1:9/mcp"));
        assert_eq!((launch.model.as_deref(), launch.effort.as_deref(), launch.resume.as_deref()), (Some("m1"), Some("high"), Some("s1")));
        assert!(!call.args.iter().any(|a| a.contains("Bearer") || a.contains("tok")), "no bearer in argv: {:?}", call.args);
        assert!(!call.args.contains(&"hi".to_string()) && !call.args.iter().any(|a| a.starts_with("--print")), "no prompt in argv");
        assert_eq!(call.env, vec![(MCP_AUTH_ENV.to_string(), "Bearer tok".to_string())]);
        assert_eq!(call.stdin.as_deref(), Some("hi"));
    }

    #[test]
    fn agy_driver_stream_folds_session_text_tool_and_result() {
        let mut fold = Fold::new(Harness::Agy);
        let lines = [
            r#"{"event":"init","conversation_id":"conv-1"}"#,
            r#"{"event":"acp_update","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Saved."}}}"#,
            r#"{"event":"acp_update","update":{"sessionUpdate":"tool_call","name":"mcp__unleashd_buddy__doc_write","args":{"kind":"working"}}}"#,
            r#"{"event":"result","result":{"status":"SUCCESS"}}"#,
        ];
        let events: Vec<CliEvent> = lines.iter().flat_map(|l| fold.line(l)).collect();
        assert_eq!(events[0], CliEvent::Session("conv-1".into()));
        assert_eq!(events[2], CliEvent::Tool { name: "mcp__unleashd_buddy__doc_write".into(), input: json!({ "kind": "working" }) });
        assert_eq!((fold.text.as_str(), fold.session_id.as_deref(), fold.completion.clone()), ("Saved.", Some("conv-1"), Some(Ok(()))));
        // agy's MCP wrapper reads as the real tool, and a driver refusal is kept, never published.
        let mut wrapped = Fold::new(Harness::Agy);
        let events = wrapped.line(r#"{"event":"acp_update","update":{"sessionUpdate":"tool_call","name":"call_mcp_tool","args":{"ServerName":"unleashd_buddy","ToolName":"doc_read","Arguments":{"kind":"working"}}}}"#);
        assert_eq!(events, vec![CliEvent::Tool { name: "mcp__unleashd_buddy__doc_read".into(), input: json!({ "kind": "working" }) }]);
        wrapped.line(r#"{"event":"permission_denied","tool":"write_file","kind":"edit"}"#);
        assert_eq!(wrapped.denied, ["write_file"]);
        let mut failed = Fold::new(Harness::Agy);
        failed.line("not json from an old print-mode turn");
        failed.line(r#"{"event":"result","result":{"status":"ERROR","error":"agy acp exited"}}"#);
        assert_eq!((failed.text.as_str(), failed.completion), ("", Some(Err(("agy acp exited".into(), FailKind::Other)))));
    }

    #[test]
    fn claude_stream_folds_text_tool_and_result() {
        let mut fold = Fold::new(Harness::Claude);
        let lines = [
            r#"{"type":"system","subtype":"init","session_id":"sess-1"}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hel"}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"lo"}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","name":"Bash"}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\"command\":\"ls\"}"}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_stop"}}"#,
            r#"{"type":"result","subtype":"success","session_id":"sess-1"}"#,
        ];
        let events: Vec<CliEvent> = lines.iter().flat_map(|l| fold.line(l)).collect();
        assert_eq!(events[0], CliEvent::Session("sess-1".into()));
        assert!(events.contains(&CliEvent::Tool { name: "Bash".into(), input: json!({"command": "ls"}) }));
        assert_eq!(fold.text, "Hello");
        assert_eq!(fold.session_id.as_deref(), Some("sess-1"));
        assert_eq!(fold.completion, Some(Ok(())));
        // The session id is announced once, not on every line that repeats it.
        assert_eq!(events.iter().filter(|e| matches!(e, CliEvent::Session(_))).count(), 1);
    }

    #[test]
    fn claude_error_result_with_success_subtype_fails() {
        let mut fold = Fold::new(Harness::Claude);
        fold.line(r#"{"type":"result","subtype":"success","is_error":true,"result":"429 limit"}"#);
        assert_eq!(fold.completion, Some(Err(("429 limit".into(), FailKind::Other))));
    }

    #[test]
    fn codex_stream_folds_thread_message_and_completion() {
        let mut fold = Fold::new(Harness::Codex);
        fold.line(r#"{"type":"thread.started","thread_id":"th-9"}"#);
        fold.line(r#"{"type":"error","message":"reconnecting"}"#);
        assert_eq!(fold.completion, None, "a codex `error` is a retry notice, not the end");
        fold.line(r#"{"type":"item.completed","item":{"type":"agent_message","text":"done"}}"#);
        fold.line(r#"{"type":"turn.completed","usage":{}}"#);
        assert_eq!((fold.session_id.as_deref(), fold.text.as_str()), (Some("th-9"), "done"));
        assert_eq!(fold.completion, Some(Ok(())));
    }

    #[test]
    fn claude_and_pi_usage_is_the_latest_main_thread_request() {
        let mut fold = Fold::new(Harness::Claude);
        fold.line(r#"{"type":"system","subtype":"init","model":"claude-opus-5-5","session_id":"s"}"#);
        let assistant = |id: &str, parent: &str, input: u64| {
            format!(
                r#"{{"type":"assistant","parent_tool_use_id":{parent},"message":{{"id":"{id}","model":"claude-opus-5-5","usage":{{"input_tokens":{input},"cache_read_input_tokens":100,"cache_creation_input_tokens":10,"output_tokens":5}}}}}}"#
            )
        };
        fold.line(&assistant("m1", "null", 2));
        fold.line(&assistant("m1", "null", 999));
        fold.line(&assistant("m2", "\"tool\"", 777));
        let usage = fold.usage.clone().expect("usage");
        assert_eq!((usage.context_tokens, usage.output_tokens, usage.cached_input_tokens), (112, 5, Some(100)));
        assert!(usage.observed_at.ends_with('Z'), "zod .datetime() rejects offsets");
        assert_eq!(fold.model.as_deref(), Some("claude-opus-5-5"));
        let mut pi = Fold::new(Harness::Pi);
        pi.line(r#"{"type":"message_end","message":{"role":"assistant","model":"m","usage":{"input":7,"output":3}}}"#);
        assert_eq!(pi.usage.map(|u| (u.context_tokens, u.cache_write_tokens)), Some((7, Some(0))));
        // Fix-guard: OpenCode usage was dropped, so its context meter never moved.
        let mut opencode = Fold::new(Harness::Opencode);
        opencode.line(
            r#"{"type":"step_finish","part":{"reason":"tool_calls","tokens":{"input":40,"output":2,"cache":{"read":60,"write":0}}}}"#,
        );
        let usage = opencode.usage.expect("opencode usage");
        assert_eq!((usage.context_tokens, usage.output_tokens, usage.cached_input_tokens), (100, 2, Some(60)));
        assert!(opencode.completion.is_none(), "a tool_calls step ends no turn");
    }

    #[test]
    fn a_live_ask_user_question_is_a_question_part() {
        let ctx = TurnContext {
            events: Arc::new(EventBus::new()),
            attempts: Arc::new(Mutex::new(rusqlite::Connection::open_in_memory().unwrap())),
            executions_dir: PathBuf::from("/nonexistent"),
        };
        let mut bus = ctx.events.subscribe_ws();
        let input = json!({ "questions": [{ "question": "Q?", "options": [{ "label": "A" }] }] });
        publish(&ctx, "c1", &CliEvent::Tool { name: "AskUserQuestion".into(), input }, &mut false);
        let frame: Value = serde_json::from_str(&bus.try_recv().unwrap()).unwrap();
        assert_eq!(frame["body"]["parts"][0]["t"], "question");
    }

    /// Fix-guard: a failed turn broadcast an `error` frame that rejected every client's pending
    /// sends. It now ends as its own attempt, `message_complete` and a system message.
    #[tokio::test]
    async fn a_spawn_failure_is_scoped_to_its_conversation() {
        let dir = tempfile::tempdir().unwrap();
        let attempts = unleashd_ingest::attempts::open(&dir.path().join("a.sqlite")).unwrap().db;
        let ctx = TurnContext {
            events: Arc::new(EventBus::new()),
            attempts: Arc::new(Mutex::new(attempts)),
            executions_dir: dir.path().to_path_buf(),
        };
        let mut bus = ctx.events.subscribe_ws();
        let mut turn = spec(Harness::Claude);
        turn.mcp = None;
        // A missing working directory fails the spawn before any CLI runs.
        turn.cwd = dir.path().join("missing");
        let (_tx, stop) = oneshot::channel();
        let outcome = run_turn(&ctx, turn, stop, &|_: &str| {}).await;
        assert_eq!(outcome.reason, "spawn_failed");
        let mut frames = Vec::new();
        while let Ok(text) = bus.try_recv() {
            frames.push(serde_json::from_str::<Value>(&text).unwrap());
        }
        assert!(!frames.iter().any(|f| f["type"] == "error"), "{frames:?}");
        let states: Vec<&Value> = frames.iter().map(|f| &f["patch"]["latestAttempt"]["state"]).filter(|s| !s.is_null()).collect();
        assert_eq!(states, [&json!("starting"), &json!("failed")]);
        let system = frames.iter().find(|f| f["role"] == "system").expect("system message");
        assert_eq!(system["conversationId"], "c1");
        assert!(system["body"]["text"].as_str().unwrap().contains("does not exist"));
    }

    #[test]
    fn terminations_never_conflate_deadline_and_stop() {
        assert_eq!(Termination::MaxRuntime.as_str(), "max_runtime_timeout");
        assert_eq!(Termination::MaxRuntime.attempt().1, "max_runtime_timeout");
        assert_eq!(Termination::UserStop.attempt(), ("cancelled", "user_stop"));
    }
}
