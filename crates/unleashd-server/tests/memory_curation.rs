//! The memory curation regression: fixture cases through a real backend, each an owner
//! refine (a long-term refine) (`POST /api/buddies/memory/refine`) run by a fake `agy` reviewer. No model runs.
//!
//! Incidents (2026-12-15 memory audit): reviewers refused their MCP tools were recorded complete
//! (B2); the reviewer held a full Buddy grant; the 2,000/4,000 caps were never enforced; four docs
//! claimed "prior content preserved verbatim" over nothing; and the curation benchmark that pinned
//! the prompt was deleted with the Node server (1f40427).
//!
//! The fake agy speaks ACP like tests/agy_mcp.rs, records its argv and the prompt, and on
//! `session/prompt` calls the MCP endpoint it was given as the case says (`$FAKE_DIR/agy.case`).
//! `codex` (rung 1) is absent so it fails to spawn and agy (rung 2) reviews; `claude` is the shared fake, which answers without reading memory, so a
//! case the Helium rung fails ends `failed`, never `complete`.

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

const FAKE_AGY: &str = r#"#!/bin/sh
if [ "$1" = conversations ]; then echo "$*" >> "$FAKE_DIR/agy.clean"; exit 0; fi
echo "$*" > "$FAKE_DIR/agy.argv"
case_name=$(cat "$FAKE_DIR/agy.case")
mcp() {
  /usr/bin/curl -s -X POST "$url" -H "Authorization: $auth" -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}" >> "$FAKE_DIR/mcp.$case_name"
  echo >> "$FAKE_DIR/mcp.$case_name"
}
write_long_term() {
  mcp doc_write "{\"kind\":\"long_term\",\"content\":\"$1\",\"baseRevision\":1,\"reason\":\"refine\",\"key\":\"$case_name\"}"
}
while IFS= read -r line; do
  id=$(printf '%s' "$line" | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
  case "$line" in
    *'"method":"session/new"'*)
      url=$(printf '%s' "$line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
      auth=$(printf '%s' "$line" | sed -n 's/.*"value":"\([^"]*\)".*/\1/p')
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' "$line" > "$FAKE_DIR/agy.prompt"
      printf '%s\n' "$line" >> "$FAKE_DIR/agy.prompts.$case_name"
      if [ "$case_name" = denied ] && [ ! -f "$FAKE_DIR/agy.asked" ]; then
        # What agy 1.5.31 does when its permission request is refused: the tool fails and the turn
        # ends as a success with no text. Only another prompt in the session reaches the model.
        touch "$FAKE_DIR/agy.asked"
        printf '%s\n' '{"jsonrpc":"2.0","id":900,"method":"session/request_permission","params":{"sessionId":"fake-session","toolCall":{"name":"write_file","kind":"edit","title":"File b.txt","rawInput":{"Path":"/w/b.txt","Content":"x"}},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        IFS= read -r answer
        printf '%s\n' "$answer" > "$FAKE_DIR/agy.answer"
      else
      if [ "$case_name" != silent ]; then
        mcp doc_read '{"kind":"working"}'
        mcp doc_read '{"kind":"long_term"}'
      fi
      case "$case_name" in
        compact|denied) write_long_term '- Decision (owner, 2026-12-09): refine shipped; detail agent_notes/2026-12-01_engine.md' ;;
        overreach) mcp post '{"channel":{"direct":[]},"body":"hi","key":"p"}' ;;
        overcap) write_long_term "$(printf 'x%.0s' $(seq 1 4100))" ;;
        ordinary) write_long_term '- Decision (owner, 2026-12-09): the rest is unchanged since Monday; existing entries unchanged since the migration' ;;
        placeholder) write_long_term '[all earlier long-term memory preserved verbatim]' ;;
        working) mcp doc_write '{"kind":"working","content":"- no","reason":"r","key":"w"}' ;;
      esac
      printf '%s\n' '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fake-session","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"report"}}}}'
      fi
      ;;
  esac
  [ -n "$id" ] && printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"fake-session","stopReason":"end_turn"}}\n' "$id"
done
"#;

const LEGACY_LONG_TERM: &str = "## 2026-12-09\nRecorded 09 Dec 01:30 KST check-in. gt/integrate not on main. 0.78% F1.";

struct Case<'a> {
    stores: &'a Stores,
    backend: &'a Backend,
    workspace: &'a str,
}

impl Case<'_> {
    /// Hire a Buddy with one long_term revision, run a refine on it as `name`, return its receipt.
    fn refine(&self, name: &str) -> (String, Value) {
        let buddy = hire(self.backend, self.workspace, name);
        let seed = json!({ "content": LEGACY_LONG_TERM, "baseRevision": 0, "reason": "legacy", "key": format!("seed-{name}") });
        let (status, doc) = self.backend.api("PUT", &format!("/api/buddies/{buddy}/docs/long_term"), Some(seed));
        assert_eq!(status, 200, "{doc}");
        std::fs::write(self.stores.fake().join("agy.case"), name).unwrap();
        let (status, started) = self.backend.api("POST", "/api/buddies/memory/refine", Some(json!({ "buddyId": buddy })));
        assert_eq!(status, 202, "{started}");
        assert_eq!(started["refines"][0]["status"], "started", "{started}");
        assert_eq!(started["refines"][0]["buddyId"], buddy.as_str(), "{started}");
        let reviews = eventually(
            &format!("the {name} refine to leave a receipt"),
            Duration::from_secs(90),
            || self.backend.api("GET", &format!("/api/buddies/{buddy}/memory-reviews"), None).1,
            |r| r["reviews"].as_array().is_some_and(|a| !a.is_empty()),
        );
        (buddy, reviews["reviews"][0].clone())
    }

    fn long_term(&self, buddy: &str) -> String {
        let (_, doc) = self.backend.api("GET", &format!("/api/buddies/{buddy}/docs/long_term"), None);
        doc["content"].as_str().unwrap_or_default().to_string()
    }
}

#[test]
fn memory_curation_cases() {
    let stores = Stores::new();
    stores.write_bin("agy", FAKE_AGY);
    stores.write_bin("claude", FAKE_CLAUDE);
    std::fs::create_dir_all(stores.workspace().join("agent_notes")).unwrap();
    std::fs::write(stores.workspace().join("agent_notes/2026-12-01_engine.md"), "# engine results\n").unwrap();
    let backend = Backend::start(&stores, &Options::default().executing());
    let workspace = create_workspace(&backend, &stores, "curation");
    let case = Case { stores: &stores, backend: &backend, workspace: &workspace };

    // 1. compact: Neon reads both docs and rewrites long_term as a decision plus a pointer.
    let (buddy, receipt) = case.refine("compact");
    assert_eq!(receipt["status"], "complete", "{receipt}\n{}", backend.log());
    assert_eq!((receipt["mode"].as_str(), receipt["model"].as_str()), (Some("refine"), Some("gemini-helium")), "{receipt}");
    assert_eq!(
        (receipt["writes"]["longTerm"].as_i64(), receipt["writes"]["working"].as_i64(), receipt["trigger"].as_str()),
        (Some(1), Some(0), Some("owner")),
        "{receipt}"
    );
    assert_eq!(receipt["characters"]["longTerm"]["before"], LEGACY_LONG_TERM.chars().count(), "{receipt}");
    assert!(case.long_term(&buddy).starts_with("- Decision (owner, 2026-12-09): refine shipped"), "{}", case.long_term(&buddy));
    let (_, doc) = backend.api("GET", &format!("/api/buddies/{buddy}/docs/long_term"), None);
    let (_, revisions) = backend.api("GET", &format!("/api/buddies/docs/{}/revisions", doc["id"].as_str().unwrap()), None);
    assert_eq!(revisions[0]["content"], LEGACY_LONG_TERM, "the old text stays in the revision history");
    assert_eq!(revisions[1]["reason"], "[memory review] refine", "{revisions}");
    // The grant's shape: a read-only agy session (no bypass), the Buddy MCP server, and the
    // conversation deleted afterwards.
    let argv = stores.read_marker("agy.argv");
    assert_eq!(argv.trim(), "acp --sandbox", "the reviewer's agy runs read-only: {argv}");
    assert!(stores.read_marker("agy.clean").contains("conversations clean --yes fake-session"), "{}", stores.read_marker("agy.clean"));
    // The prompt's shape: the refine instructions, the curation rules and the workspace evidence.
    let prompt = stores.read_marker("agy.prompt");
    for rule in [
        "refining one Buddy's long-term memory",
        "FIFO",
        "durable decisions",
        "EVIDENCE_JSON.evicted",
        "PROMOTED:",
        "Pointers, not payloads",
        "Verify before you record",
        "keeps its source",
        "Superseded facts are replaced",
        "check-ins and task status go in posts and tasks",
        "at most 32 tool calls",
        "agent_notes/2026-12-01_engine.md",
        "recentCommits",
    ] {
        assert!(prompt.contains(rule), "the refine prompt lost {rule:?}");
    }
    assert!(!prompt.contains("server/test/fixtures/memory-curation"), "the deleted benchmark's README is not pointed to");

    // 2a. denied: agy ends the turn silently when the driver refuses a permission request (the
    // incident: every Neon review "ended without a report" and fell back to Luna). The driver names
    // the refusal in the receipt and prompts the session again, so Neon completes and writes.
    let (buddy, receipt) = case.refine("denied");
    assert_eq!((receipt["status"].as_str(), receipt["model"].as_str()), (Some("complete"), Some("gemini-helium")), "{receipt}");
    assert_eq!(receipt["fallbackFrom"], "gpt-6.3-astra", "codex is absent, so agy ran as rung 2: {receipt}");
    assert_eq!(receipt["attempts"][1]["denied"], json!(["write_file"]), "{receipt}");
    assert!(stores.read_marker("agy.answer").contains(r#""optionId":"deny""#), "{}", stores.read_marker("agy.answer"));
    assert!(stores.read_marker("agy.prompts.denied").contains("write_file was refused"), "{}", stores.read_marker("agy.prompts.denied"));
    assert!(case.long_term(&buddy).starts_with("- Decision (owner, 2026-12-09): refine shipped"), "{}", case.long_term(&buddy));

    // 2. silent: a reviewer that answers without reading memory is a failure, never `complete`.
    let (_, receipt) = case.refine("silent");
    assert_eq!(receipt["status"], "failed", "{receipt}");
    assert!(receipt["error"].as_str().unwrap().contains("did not read its memory"), "{receipt}");
    let models: Vec<&str> = receipt["attempts"].as_array().unwrap().iter().filter_map(|a| a["model"].as_str()).collect();
    assert_eq!(models, ["gpt-6.3-astra", "gemini-helium", "sonnet"], "every rung ran: {receipt}");

    // 3. overreach: the reviewer cannot post (or reach any tool beyond its memory).
    let (_, receipt) = case.refine("overreach");
    assert_eq!(receipt["status"], "failed", "{receipt}");
    assert!(receipt["attempts"][1]["error"].as_str().unwrap().contains("outside the reviewer grant"), "{receipt}");
    assert!(stores.read_marker("mcp.overreach").contains("[denied] post"), "{}", stores.read_marker("mcp.overreach"));

    // 4. overcap: a long_term over 4,000 characters is refused, and says where detail goes.
    let (buddy, receipt) = case.refine("overcap");
    // Nothing was saved, so it is not complete and consumes no evicted entries.
    assert_eq!(receipt["status"], "failed", "{receipt}");
    assert!(
        receipt.get("consumedThrough").is_none() && receipt["attempts"][1]["error"].as_str().unwrap().contains("write refused"),
        "{receipt}"
    );
    let reply = stores.read_marker("mcp.overcap");
    assert!(reply.contains("[doc_too_large]") && reply.contains("agent_notes"), "{reply}");
    assert_eq!(case.long_term(&buddy), LEGACY_LONG_TERM);

    // 5. working: a refine does not write working memory (a FIFO); told so, not counted a breach.
    let (buddy, receipt) = case.refine("working");
    assert_eq!(receipt["status"], "complete", "{receipt}");
    assert!(stores.read_marker("mcp.working").contains("[working_is_fifo]"), "{}", stores.read_marker("mcp.working"));
    assert_eq!(receipt["writes"]["working"], 0, "{receipt}");
    assert_eq!(case.long_term(&buddy), LEGACY_LONG_TERM);

    // 6. placeholder: a write claiming text it does not contain is refused.
    let (buddy, receipt) = case.refine("placeholder");
    assert_eq!(receipt["status"], "failed", "{receipt}");
    assert!(stores.read_marker("mcp.placeholder").contains("[doc_placeholder]"), "{}", stores.read_marker("mcp.placeholder"));
    assert_eq!(case.long_term(&buddy), LEGACY_LONG_TERM);

    // 7. ordinary: a sentence that mentions unchanged text is a write, not a stand-in (refused until 2026-12-16).
    let (buddy, receipt) = case.refine("ordinary");
    assert_eq!(receipt["status"], "complete", "{receipt}\n{}", backend.log());
    assert!(
        case.long_term(&buddy).contains("the rest is unchanged since Monday; existing entries unchanged since the migration"),
        "{}",
        case.long_term(&buddy)
    );
}

#[test]
fn refine_launches_nothing_where_buddies_do_not_execute() {
    let stores = Stores::new();
    let backend = Backend::start(&stores, &Options::default());
    let workspace = create_workspace(&backend, &stores, "copy");
    let buddy = hire(&backend, &workspace, "b");
    let (status, body) = backend.api("POST", "/api/buddies/memory/refine", Some(json!({ "workspaceId": workspace })));
    assert_eq!((status, body["code"].as_str()), (409, Some("execution_disabled")), "{body}");
    // The page learns why before offering the action.
    let (_, reviews) = backend.api("GET", &format!("/api/buddies/{buddy}/memory-reviews"), None);
    assert!(reviews["refineRefused"].as_str().is_some_and(|r| !r.is_empty()), "{reviews}");
    assert_eq!(reviews["reviews"], json!([]));
}
