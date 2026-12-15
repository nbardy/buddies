//! Guard: the agy ACP driver (`unleashd-server agy-acp`) against a fake `agy`.
//!
//! 1. A conversation the driver created and could not configure is deleted (it was never announced
//!    by `init`, so nothing else would): 2026-12-16, a failed `session/set_model` left one agy
//!    conversation behind per failed turn. A resumed one is the owner's history and stays.
//! 2. The prompt result's `usage` is forwarded as a `usage` row (agy reports it over ACP: `turnUsage`).
//! 3. A `session/resume` agy answers "Failed to read session" ends the turn with `sessionGone` only when
//!    agy's store really has no such conversation: agy says the same for one it cannot read.

use serde_json::{Value, json};
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::process::{Command, Stdio};

/// `FAKE_MODE`: `bad_model` (set_model errors), `ok` (a prompt with usage), `no_session` (resume errors).
const FAKE_AGY: &str = r#"#!/bin/sh
if [ "$1" = "conversations" ]; then echo "$*" >> "$FAKE_DIR/clean.log"; exit 0; fi
while IFS= read -r line; do
  id=$(printf '%s' "$line" | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
  case "$line" in
    *'"method":"session/resume"'*)
      if [ "$FAKE_MODE" = no_session ]; then
        printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32603,"message":"Failed to read session s0; retry, or load it with session/load"}}\n' "$id"; continue
      fi ;;
    *'"method":"session/set_model"'*)
      if [ "$FAKE_MODE" = bad_model ]; then
        printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32602,"message":"unknown model"}}\n' "$id"; continue
      fi ;;
    *'"method":"session/prompt"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn","usage":{"inputTokens":120,"outputTokens":7,"cachedReadTokens":100,"cachedWriteTokens":0,"totalTokens":127}}}\n' "$id"; continue ;;
  esac
  printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"fake-conv"}}\n' "$id"
done
"#;

struct Ran {
    rows: Vec<Value>,
    cleaned: String,
}

fn drive(mode: &str, model: Option<&str>, resume: Option<&str>) -> Ran {
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    std::fs::write(&agy, FAKE_AGY).unwrap();
    let store = dir.path().join(".gemini/antigravity-cli/conversations");
    std::fs::create_dir_all(&store).unwrap();
    std::fs::write(store.join("held.db"), "damaged").unwrap();
    std::fs::write(store.join("s0.db-wal"), "").unwrap();
    std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
    let launch = json!({ "binary": agy, "model": model, "effort": null, "resume": resume, "mcp": null });
    let mut child = Command::new(env!("CARGO_BIN_EXE_unleashd-server"))
        .args(["agy-acp", &launch.to_string()])
        .env("FAKE_DIR", dir.path())
        .env("FAKE_MODE", mode)
        .env("HOME", dir.path())
        .current_dir(dir.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"hello").unwrap();
    let out = child.wait_with_output().unwrap();
    let rows = String::from_utf8_lossy(&out.stdout).lines().filter_map(|l| serde_json::from_str(l).ok()).collect();
    Ran { rows, cleaned: std::fs::read_to_string(dir.path().join("clean.log")).unwrap_or_default() }
}

fn result(ran: &Ran) -> &Value {
    &ran.rows.iter().find(|r| r["event"] == "result").expect("a result row")["result"]
}

#[test]
fn a_failed_set_model_deletes_the_conversation_it_created() {
    let ran = drive("bad_model", Some("gemini-nope"), None);
    assert_eq!(result(&ran)["status"], "ERROR");
    assert!(result(&ran)["error"].as_str().unwrap().contains("unknown model"), "{:?}", ran.rows);
    assert!(ran.rows.iter().all(|r| r["event"] != "init"), "the session was never announced: {:?}", ran.rows);
    assert_eq!(ran.cleaned.trim(), "conversations clean --yes fake-conv");
}

#[test]
fn a_failed_set_model_keeps_a_conversation_it_resumed() {
    let ran = drive("bad_model", Some("gemini-nope"), Some("owners-history"));
    assert_eq!(result(&ran)["status"], "ERROR");
    assert_eq!(ran.cleaned, "", "a resumed conversation is history, never deleted");
}

#[test]
fn the_prompt_result_usage_is_forwarded() {
    let ran = drive("ok", Some("gemini-4-neon"), None);
    assert_eq!(result(&ran)["status"], "SUCCESS", "{:?}", ran.rows);
    let usage = ran.rows.iter().find(|r| r["event"] == "usage").expect("a usage row");
    assert_eq!((usage["usage"]["inputTokens"].as_i64(), usage["usage"]["cachedReadTokens"].as_i64()), (Some(120), Some(100)));
}

#[test]
fn a_session_agy_does_not_hold_is_reported_gone() {
    let ran = drive("no_session", None, Some("s0"));
    assert_eq!(result(&ran)["status"], "ERROR");
    assert_eq!(result(&ran)["sessionGone"], true, "{:?}", ran.rows);
}

#[test]
fn a_session_agy_holds_but_cannot_read_is_never_reported_gone() {
    let ran = drive("no_session", None, Some("held"));
    assert_eq!(result(&ran)["status"], "ERROR");
    assert!(result(&ran)["sessionGone"].is_null(), "its history would be dropped: {:?}", ran.rows);
}
