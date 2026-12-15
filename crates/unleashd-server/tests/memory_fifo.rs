//! Working memory is a FIFO and long-term memory is refined from what it evicts, through a real
//! backend and a fake `agy` that plays the Buddy, its after-turn reviewer and the refine. No model
//! runs.
//!
//! Owner, 2026-12-16: "working memory is like just FIFO and long term memory is the one that gets
//! refined and compressed".
//!
//! One fake `agy` tells the three apart by their prompts. The Buddy's own turn (case `fill`) appends
//! eight 440-character entries to working through MCP (entry 1 carries an open `OWNER:` question,
//! and its key is replayed once); the turn reviewer reads and writes nothing; the refine does what
//! `$FAKE_DIR/agy.refine` says (`owner`: first writes a long_term without the OWNER line, which is
//! refused, then one with it; `fail`: reads nothing, so every rung fails; `big`: writes 3,500
//! characters, over the size trigger; `slow`: the Buddy evicts five more entries while the first
//! refine runs, each side waiting for the other through files). `$FAKE_DIR/agy.fill` picks what the
//! Buddy's own turn appends: `owner_short` and `owner_answered` (a short OWNER entry pushed out),
//! `fence` (a fenced block pushed out) and `review_dup` (nothing; its reviewer appends and fails).

mod common;

use common::*;
use serde_json::{Value, json};
use std::time::Duration;

const FAKE_AGY: &str = r#"#!/bin/sh
if [ "$1" = conversations ]; then echo "$*" >> "$FAKE_DIR/agy.clean"; exit 0; fi
pad=$(printf 'x%.0s' $(seq 1 400))
mcp() {
  last=$(/usr/bin/curl -s -X POST "$url" -H "Authorization: $auth" -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}")
  printf '%s\n' "$last" >> "$FAKE_DIR/mcp.$kind"
}
rev_of() { r=$(printf '%s' "$last" | grep -o 'revision[^0-9]*[0-9]*' | head -1 | grep -o '[0-9]*$'); echo "${r:-0}"; }
append() { mcp doc_write "{\"kind\":\"working\",\"content\":\"$1\",\"reason\":\"fill\",\"key\":\"$2\"}"; }
long_term() { mcp doc_write "{\"kind\":\"long_term\",\"content\":\"$1\",\"baseRevision\":$2,\"reason\":\"refine\",\"key\":\"$3\"}"; }
while IFS= read -r line; do
  id=$(printf '%s' "$line" | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
  case "$line" in
    *'"method":"session/new"'*)
      url=$(printf '%s' "$line" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
      auth=$(printf '%s' "$line" | sed -n 's/.*"value":"\([^"]*\)".*/\1/p')
      ;;
    *'"method":"session/prompt"'*)
      case "$line" in
        *"refining one Buddy's long-term memory"*) kind=refine ;;
        *"independent memory reviewer"*) kind=review ;;
        *) kind=buddy ;;
      esac
      printf '%s\n' "$line" >> "$FAKE_DIR/agy.prompts.$kind"
      refine_case=$(cat "$FAKE_DIR/agy.refine" 2>/dev/null)
      fill_case=$(cat "$FAKE_DIR/agy.fill" 2>/dev/null)
      if [ "$kind" = buddy ]; then
        case "$fill_case" in
          owner_short|owner_answered)
            # One short OWNER entry, then enough to push it out of working, far under the size trigger.
            append "- OWNER: should we ship the v2 engine?" o-1
            for i in 2 3 4 5; do append "- entry $i $pad" o-$i; done
            [ "$fill_case" = owner_answered ] && append "- OWNER (answered 2026-12-16): should we ship the v2 engine? yes" o-answer
            append "- entry 6 $pad" o-6 ;;
          fence)
            append '- build notes '"$pad$pad"'\n```sh\nmake\n\n- run\n# comment\n```' f-1
            for i in 2 3 4 5 6; do append "- entry $i $pad" f-$i; done ;;
          review_dup)
            # A turn that answers the owner's mention, so its review is owed.
            trigger=$(printf '%s' "$line" | grep -o 'post_[0-9a-zA-Z-]*' | head -1)
            channel=$(printf '%s' "$line" | grep -o 'list_[0-9a-zA-Z-]*' | head -1)
            mcp post "{\"channel\":{\"id\":\"$channel\"},\"replyToId\":\"$trigger\",\"body\":\"noted\",\"key\":\"reply-1\"}" ;;
          *)
            append "- OWNER: should we ship the v2 engine?\\n  - entry 1 $pad" fill-1
            for i in 2 3 4 5 6 7 8; do append "- entry $i $pad" fill-$i; done
            append "- OWNER: should we ship the v2 engine?\\n  - entry 1 $pad" fill-1
            if [ "$refine_case" = slow ]; then
              until [ -s "$FAKE_DIR/agy.prompts.refine" ]; do sleep 0.1; done
              for i in 9 10 11 12 13; do append "- entry $i $pad" fill-$i; done
              touch "$FAKE_DIR/agy.filled"
            fi ;;
        esac
      elif [ "$kind" = review ] && [ "$fill_case" = review_dup ]; then
        # Appends, then ends without reading its memory: this rung fails after writing.
        append "- reviewer note: the v2 engine ships first" rv-1
      elif [ "$kind" = review ] || [ "$refine_case" != fail ]; then
        mcp doc_read '{"kind":"working"}'
        mcp doc_read '{"kind":"long_term"}'; rev=$(rev_of)
        if [ "$kind" = refine ]; then
          case "$refine_case" in
            owner)
              long_term '- Decision (owner, 2026-12-16): engine v2 ships first; detail agent_notes/engine.md' "$rev" a
              long_term '- OWNER: should we ship the v2 engine?\n- Decision (owner, 2026-12-16): engine v2 ships first; detail agent_notes/engine.md' "$rev" b ;;
            slow)
              until [ -f "$FAKE_DIR/agy.filled" ]; do sleep 0.1; done
              long_term '- OWNER: should we ship the v2 engine?' "$rev" s ;;
            big) long_term "$(printf 'y%.0s' $(seq 1 3500))" "$rev" big ;;
          esac
        fi
      fi
      if [ "$kind" = refine ]; then
        text='PROMOTED: OWNER: should we ship -> kept as an open question\nDISCARDED: entry 2 (transient)'
      else
        text=report
      fi
      printf '%s\n' "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"fake-session\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"$text\"}}}}"
      ;;
  esac
  [ -n "$id" ] && printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"fake-session","stopReason":"end_turn"}}\n' "$id"
done
"#;

const OWNER_LINE: &str = "OWNER: should we ship the v2 engine?";
const SOUL: &str = "I am a careful engineer.";

struct World<'a> {
    stores: &'a Stores,
    backend: &'a Backend,
}

impl World<'_> {
    fn doc(&self, buddy: &str, kind: &str) -> Value {
        self.backend.api("GET", &format!("/api/buddies/{buddy}/docs/{kind}"), None).1
    }

    fn put(&self, buddy: &str, kind: &str, content: &str, base: i64, key: &str) {
        let body = json!({ "content": content, "baseRevision": base, "reason": "test", "key": key });
        let (status, doc) = self.backend.api("PUT", &format!("/api/buddies/{buddy}/docs/{kind}"), Some(body));
        assert_eq!(status, 200, "{doc}");
    }

    fn reviews(&self, buddy: &str, mode: &str) -> Vec<Value> {
        let (_, list) = self.backend.api("GET", &format!("/api/buddies/{buddy}/memory-reviews?limit=100"), None);
        list["reviews"].as_array().cloned().unwrap_or_default().into_iter().filter(|r| r["mode"] == mode).collect()
    }

    /// The first refine receipt that is `status`.
    fn refine(&self, buddy: &str, status: &str) -> Value {
        let found = eventually(
            &format!("a {status} refine receipt"),
            Duration::from_secs(90),
            || self.reviews(buddy, "refine"),
            |r| r.iter().any(|v| v["status"] == status),
        );
        found.into_iter().find(|v| v["status"] == status).unwrap()
    }

    fn prompts(&self, kind: &str) -> usize {
        std::fs::read_to_string(self.stores.fake().join(format!("agy.prompts.{kind}"))).map_or(0, |t| t.lines().count())
    }

    fn refine_case(&self, name: &str) {
        std::fs::write(self.stores.fake().join("agy.refine"), name).unwrap();
    }

    /// What the Buddy's own turn appends (the fake agy's `fill_case`).
    fn fill_case(&self, name: &str) {
        std::fs::write(self.stores.fake().join("agy.fill"), name).unwrap();
    }

    /// Wait until the Buddy's last append of a short fill (entry 6) has landed.
    fn filled_six(&self, buddy: &str) -> Value {
        eventually(
            "the Buddy's appends",
            Duration::from_secs(90),
            || self.doc(buddy, "working"),
            |d| d["content"].as_str().is_some_and(|c| c.contains("- entry 6 ")),
        )
    }

    /// A Gemini Buddy whose first turn is the fake agy's `buddy` branch.
    fn gemini_buddy(&self, workspace: &str, slug: &str) -> String {
        let (status, hired) = self.backend.api(
            "POST",
            "/api/buddies",
            Some(json!({ "workspaceId": workspace, "slug": slug, "name": slug, "role": "r", "provider": "gemini", "key": format!("hire-{slug}") })),
        );
        assert_eq!(status, 201, "{hired}");
        hired["id"].as_str().unwrap().to_string()
    }

    fn wake(&self, workspace: &str, buddy: &str) {
        let (status, channel) = self.backend.api(
            "POST",
            &format!("/api/buddies/workspaces/{workspace}/channels"),
            Some(json!({ "name": "mem", "purpose": "p", "key": "ch" })),
        );
        assert_eq!(status, 201, "{channel}");
        let posts = format!("/api/buddies/channels/{}/posts", channel["id"].as_str().unwrap());
        let body = json!({ "body": format!("[@x](buddy:{buddy}) remember this"), "key": "p1" });
        assert_eq!(self.backend.api("POST", &posts, Some(body)).0, 201);
    }

    /// Wait until the Buddy's eight appends have all landed (the last entry is in working).
    fn filled(&self, buddy: &str) -> Value {
        eventually(
            "the Buddy's appends",
            Duration::from_secs(90),
            || self.doc(buddy, "working"),
            |d| d["content"].as_str().is_some_and(|c| c.contains("- entry 8 ")),
        )
    }
}

fn start(stores: &Stores) -> Backend {
    Backend::start(
        stores,
        &Options::default().executing().env("UNLEASHD_MEMORY_REFINE_QUIET_MS", "0").env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"),
    )
}

fn start_with_retry(stores: &Stores, retry_ms: u64) -> Backend {
    Backend::start(
        stores,
        &Options::default()
            .executing()
            .env("UNLEASHD_MEMORY_REFINE_QUIET_MS", "0")
            .env("UNLEASHD_MEMORY_REFINE_RETRY_MS", &retry_ms.to_string())
            .env("UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS", "100"),
    )
}

fn stores_with_agy() -> Stores {
    let stores = Stores::new();
    stores.write_bin("agy", FAKE_AGY);
    stores.write_bin("claude", FAKE_CLAUDE);
    stores
}

#[test]
fn working_is_a_fifo_and_its_evictions_wake_one_refine_that_keeps_the_owner_question() {
    let stores = stores_with_agy();
    let backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "fifo");
    let w = World { stores: &stores, backend: &backend };
    w.refine_case("owner");
    let buddy = w.gemini_buddy(&workspace, "fifo");
    w.put(&buddy, "soul", SOUL, 0, "soul");
    w.wake(&workspace, &buddy);

    // Append order and the cap: entries 5-8 are the newest four that fit 2,000 characters; the
    // oldest four (1-4) were evicted whole, nested line and all.
    let working = w.filled(&buddy);
    let content = working["content"].as_str().unwrap();
    assert!(content.chars().count() <= 2_000, "{}", content.chars().count());
    let at = |n: u32| content.find(&format!("- entry {n} ")).unwrap_or_else(|| panic!("entry {n} missing from {content}"));
    assert!(at(5) < at(6) && at(6) < at(7) && at(7) < at(8), "newest last");
    assert!(!content.contains("entry 1 ") && !content.contains("OWNER"), "the oldest entries were evicted whole: {content}");

    // The replayed key appended once: eight appends, eight revisions.
    let (_, revisions) = backend.api("GET", &format!("/api/buddies/docs/{}/revisions", working["id"].as_str().unwrap()), None);
    assert_eq!(revisions.as_array().unwrap().len(), 8, "{revisions}");

    // The evicted OWNER question woke a refine; it was refused its first write for dropping the
    // question, which only the evicted batch held, and its second landed. The question is evicted at
    // the fifth append, so a fast refine reads only that and leaves entries 2-4 (over 1,000
    // characters) to a second one; each has its own batch, and nothing runs after them.
    w.refine(&buddy, "complete");
    std::thread::sleep(Duration::from_secs(3));
    let mut refines = w.reviews(&buddy, "refine");
    refines.reverse(); // oldest first
    assert!(refines.len() <= 2, "{refines:?}");
    assert_eq!(w.prompts("refine"), refines.len(), "one session per refine: {refines:?}");
    let through: Vec<i64> = refines.iter().map(|r| r["consumedThrough"].as_i64().unwrap()).collect();
    assert!(through[0] >= 5 && through.is_sorted_by(|a, b| a < b), "{refines:?}");
    let refine = refines.remove(0);
    assert_eq!(
        (refine["trigger"].as_str(), refine["model"].as_str()),
        (Some("evicted"), Some("gemini-4-neon")),
        "{refine}\n{}",
        backend.log()
    );
    assert!(stores.read_marker("mcp.refine").contains("[owner_line_dropped]"), "{}", stores.read_marker("mcp.refine"));
    let long_term = w.doc(&buddy, "long_term");
    assert!(long_term["content"].as_str().unwrap().contains(OWNER_LINE), "{long_term}");
    assert_eq!((refine["writes"]["longTerm"].as_i64(), refine["writes"]["working"].as_i64()), (Some(1), Some(0)), "{refine}");
    // The receipt shows what left working, what the refine says it kept and let go, and the sizes.
    assert!(refine["evicted"].as_array().unwrap().iter().any(|e| e.as_str().unwrap().contains(OWNER_LINE)), "{refine}");
    assert_eq!(refine["promoted"].as_array().unwrap().len(), 1, "{refine}");
    assert_eq!(refine["discarded"].as_array().unwrap().len(), 1, "{refine}");
    assert_eq!(refine["characters"]["longTerm"]["before"], 0, "{refine}");
    // The refine's prompt carries the evicted entries and the long-term rules.
    let prompt = stores.read_marker("agy.prompts.refine");
    assert!(prompt.contains("entry 1 ") && prompt.contains("EVIDENCE_JSON") && prompt.contains("PROMOTED:"), "{prompt}");

    // Soul is never touched, and the turn reviewer (which read and wrote nothing) left working alone.
    let soul = w.doc(&buddy, "soul");
    assert_eq!((soul["content"].as_str(), soul["revision"].as_i64()), (Some(SOUL), Some(1)), "{soul}");
    assert_eq!(w.doc(&buddy, "working")["revision"], 8);
    // The reviewer's session was read-only and its conversation deleted.
    assert!(stores.read_marker("agy.clean").contains("conversations clean --yes fake-session"));
}

#[test]
fn evicted_entries_wait_through_a_failed_refine_and_a_restart() {
    let stores = stores_with_agy();
    let mut backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "restart");
    let w = World { stores: &stores, backend: &backend };
    w.refine_case("fail");
    let buddy = w.gemini_buddy(&workspace, "keeper");
    w.wake(&workspace, &buddy);
    w.filled(&buddy);
    // Every rung failed, so nothing was consumed: the evicted entries are still pending.
    let failed = w.refine(&buddy, "failed");
    assert!(failed.get("consumedThrough").is_none(), "{failed}");
    assert_eq!(w.doc(&buddy, "long_term"), Value::Null);
    backend.kill();

    // The next backend finds them in the revision history at boot and refines, with no new write.
    std::fs::write(stores.fake().join("agy.refine"), "owner").unwrap();
    let backend = start(&stores);
    let w = World { stores: &stores, backend: &backend };
    let done = w.refine(&buddy, "complete");
    assert!(done["consumedThrough"].as_i64().unwrap() >= 7 && done["trigger"] == "evicted", "{done}\n{}", backend.log());
    assert!(w.doc(&buddy, "long_term")["content"].as_str().unwrap().contains(OWNER_LINE));
}

// 2026-12-16 review: a write during a refine starts nothing, and nothing looked again after it.
#[test]
fn entries_evicted_during_a_refine_wake_the_next_one() {
    let stores = stores_with_agy();
    let backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "during");
    let w = World { stores: &stores, backend: &backend };
    w.refine_case("slow");
    let buddy = w.gemini_buddy(&workspace, "during");
    w.wake(&workspace, &buddy);
    let complete = || w.reviews(&buddy, "refine").into_iter().filter(|r| r["status"] == "complete").collect::<Vec<_>>();
    // Thirteen appends and no write after them: the second refine comes from the first one's look.
    let refines = eventually("a second refine", Duration::from_secs(90), complete, |r| r.len() >= 2);
    assert_eq!(w.doc(&buddy, "working")["revision"], 13);
    assert!(refines[1]["consumedThrough"].as_i64().unwrap() <= 8, "the first read only what was evicted before it: {refines:?}");
    assert_eq!(refines[0]["consumedThrough"], 13, "the second consumed the rest: {refines:?}");
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(complete().len(), 2, "and then nothing is due");
}

#[test]
fn a_refines_own_write_wakes_no_refine_even_over_the_size_trigger() {
    let stores = stores_with_agy();
    let backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "self");
    let w = World { stores: &stores, backend: &backend };
    w.refine_case("big");
    let buddy = hire(&backend, &workspace, "self");
    // 3,000 characters is under the 80% trigger (3,200): the owner's own write wakes nothing.
    w.put(&buddy, "long_term", &"z".repeat(3_000), 0, "seed");
    std::thread::sleep(Duration::from_secs(2));
    assert!(w.reviews(&buddy, "refine").is_empty());
    let (status, started) = backend.api("POST", "/api/buddies/memory/refine", Some(json!({ "buddyId": buddy })));
    assert_eq!(status, 202, "{started}");
    let refine = w.refine(&buddy, "complete");
    assert_eq!((refine["trigger"].as_str(), refine["characters"]["longTerm"]["after"].as_i64()), (Some("owner"), Some(3_500)), "{refine}");
    // Left at 3,500 (over the size trigger) its own write woke nothing, and neither does a later
    // working write: long_term has not grown since. The pause is 0 here, so nothing hides a loop.
    w.put(&buddy, "working", "- a later entry", 0, "later");
    std::thread::sleep(Duration::from_secs(4));
    assert_eq!(w.reviews(&buddy, "refine").len(), 1, "{:?}", w.reviews(&buddy, "refine"));
    assert_eq!(w.prompts("refine"), 1);
    // Growth past what the refine left is due again.
    let revision = w.doc(&buddy, "long_term")["revision"].as_i64().unwrap();
    w.put(&buddy, "long_term", &"z".repeat(3_900), revision, "grown");
    eventually("a size refine", Duration::from_secs(90), || w.reviews(&buddy, "refine"), |r| r.iter().any(|v| v["trigger"] == "size"));
}

/// A `claude` that keeps the prompt it was given, answers, and reads and writes nothing.
const RECORDING_CLAUDE: &str = r#"#!/bin/sh
cat > "$FAKE_DIR/claude.prompt"
printf '%s\n' '{"type":"system","subtype":"init","session_id":"fake-recording"}'
printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"ok"}}}'
printf '%s\n' '{"type":"result","subtype":"success"}'
"#;

// 2026-12-16 follow-up: a lone short OWNER entry evicted from working was far under both size
// triggers, so it sat in neither memory until some later write pushed 1,000 characters out.
#[test]
fn an_evicted_owner_question_wakes_a_refine_and_an_answered_one_does_not() {
    let stores = stores_with_agy();
    let backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "owner-line");
    let w = World { stores: &stores, backend: &backend };
    w.refine_case("owner");
    w.fill_case("owner_short");
    let buddy = w.gemini_buddy(&workspace, "asker");
    w.wake(&workspace, &buddy);
    let working = w.filled_six(&buddy);
    assert!(!working["content"].as_str().unwrap().contains("OWNER"), "the question left working: {working}");

    let refine = w.refine(&buddy, "complete");
    assert_eq!(refine["trigger"], "evicted", "{refine}");
    let evicted: usize = refine["evicted"].as_array().unwrap().iter().map(|e| e.as_str().unwrap().chars().count()).sum();
    assert!(evicted < 1_000, "far under the size trigger, so the question alone woke it: {refine}");
    assert!(w.doc(&buddy, "long_term")["content"].as_str().unwrap().contains(OWNER_LINE), "{}", w.doc(&buddy, "long_term"));
    std::thread::sleep(Duration::from_secs(3));
    assert_eq!(w.reviews(&buddy, "refine").len(), 1, "consumed, so nothing is pending: {:?}", w.reviews(&buddy, "refine"));

    // The same eviction with the question answered in working wakes nothing.
    let stores = stores_with_agy();
    let backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "owner-answered");
    let w = World { stores: &stores, backend: &backend };
    w.fill_case("owner_answered");
    let buddy = w.gemini_buddy(&workspace, "answered");
    w.wake(&workspace, &buddy);
    let working = w.filled_six(&buddy);
    let content = working["content"].as_str().unwrap();
    assert!(content.contains("OWNER (answered") && !content.contains("OWNER: should"), "{content}");
    std::thread::sleep(Duration::from_secs(4));
    assert_eq!((w.reviews(&buddy, "refine").len(), w.prompts("refine")), (0, 0), "an answered question triggers nothing");
}

// 2026-12-16 follow-up: a failed refine waited for the next write or a boot, behind a 30-minute pause.
#[test]
fn a_failed_refine_is_retried_without_another_write() {
    let stores = stores_with_agy();
    let backend = start_with_retry(&stores, 300);
    let workspace = create_workspace(&backend, &stores, "retry");
    let w = World { stores: &stores, backend: &backend };
    w.refine_case("fail");
    let buddy = w.gemini_buddy(&workspace, "retrier");
    w.wake(&workspace, &buddy);
    w.filled(&buddy);
    w.refine(&buddy, "failed");
    let revision = w.doc(&buddy, "working")["revision"].clone();
    // The ladder recovers; nothing writes memory; the next try finds the entries still pending.
    w.refine_case("owner");
    let done = w.refine(&buddy, "complete");
    assert!(done["consumedThrough"].as_i64().unwrap() >= 6, "{done}\n{}", backend.log());
    assert_eq!(w.doc(&buddy, "working")["revision"], revision, "no write woke it");
    assert!(w.doc(&buddy, "long_term")["content"].as_str().unwrap().contains(OWNER_LINE));
}

#[test]
fn a_refine_that_keeps_failing_is_retried_five_times_and_then_waits_for_a_write() {
    let stores = stores_with_agy();
    let backend = start_with_retry(&stores, 300);
    let workspace = create_workspace(&backend, &stores, "bounded");
    let w = World { stores: &stores, backend: &backend };
    w.refine_case("fail");
    let buddy = w.gemini_buddy(&workspace, "doomed");
    w.wake(&workspace, &buddy);
    w.filled(&buddy);
    let failed = || w.reviews(&buddy, "refine").into_iter().filter(|r| r["status"] == "failed").count();
    // The first try and five retries, 0.3, 0.6, 1.2, 2.4 and 2.4 seconds apart (doubling, capped at 8x).
    eventually("six failed refines", Duration::from_secs(90), failed, |n| *n >= 6);
    std::thread::sleep(Duration::from_secs(5));
    assert_eq!(failed(), 6, "no hot loop and no seventh try without a write: {:?}", w.reviews(&buddy, "refine"));

    // A write buys a try and one retry, whether it comes after the last delay or inside it.
    for (inside, total) in [(false, 8), (true, 10)] {
        let revision = w.doc(&buddy, "working")["revision"].as_i64().unwrap();
        w.put(&buddy, "working", "- a later entry", revision, &format!("later-{total}"));
        eventually("two more failed refines", Duration::from_secs(60), failed, |n| *n >= total);
        if inside {
            std::thread::sleep(Duration::from_secs(5));
        } else {
            std::thread::sleep(Duration::from_millis(500)); // the retry settled; its 2.4 s delay runs
        }
        assert_eq!(failed(), total, "{:?}", w.reviews(&buddy, "refine"));
    }
}

// 2026-12-16 follow-up: a fenced code block was cut at its first blank line or `- ` line, and
// eviction pushed out half of it.
#[test]
fn a_fenced_block_is_evicted_whole() {
    let stores = stores_with_agy();
    let backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "fence");
    let w = World { stores: &stores, backend: &backend };
    w.fill_case("fence");
    let buddy = w.gemini_buddy(&workspace, "fencer");
    w.wake(&workspace, &buddy);
    let working = w.filled_six(&buddy);
    let (_, revisions) = backend.api("GET", &format!("/api/buddies/docs/{}/revisions", working["id"].as_str().unwrap()), None);
    let evicted: Vec<String> = revisions
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|r| serde_json::from_str::<Value>(r["provenance"].as_str()?).ok())
        .flat_map(|p| p["append"]["evicted"].as_array().cloned().unwrap_or_default())
        .filter_map(|e| e.as_str().map(str::to_string))
        .collect();
    let block = "```sh\nmake\n\n- run\n# comment\n```";
    assert!(evicted.iter().any(|e| e.starts_with("- build notes ") && e.ends_with(block)), "the block left in pieces: {evicted:?}");
    assert_eq!(evicted.len(), 2, "the block and the next entry: {evicted:?}");
}

// 2026-12-16 follow-up: a turn reviewer whose rung appended and then failed left the next rung a
// prompt without its entries.
#[test]
fn a_rung_after_a_failed_one_is_told_what_it_appended() {
    let stores = stores_with_agy();
    stores.write_bin("claude", RECORDING_CLAUDE);
    let backend = start(&stores);
    let workspace = create_workspace(&backend, &stores, "rung");
    let w = World { stores: &stores, backend: &backend };
    w.fill_case("review_dup");
    let buddy = w.gemini_buddy(&workspace, "rungs");
    w.wake(&workspace, &buddy);
    // Rung 1 (agy) appends and ends without reading; rung 2 (codex) is not installed; rung 3
    // (claude) is the recording one.
    let started = std::time::Instant::now();
    let prompt = loop {
        let prompt = stores.read_marker("claude.prompt");
        if !prompt.is_empty() {
            break prompt;
        }
        assert!(
            started.elapsed() < Duration::from_secs(60),
            "no prompt reached the last rung\n{}\n{}",
            stores.read_marker("mcp.buddy"),
            backend.log()
        );
        std::thread::sleep(Duration::from_millis(100));
    };
    assert!(
        prompt.contains("reviewer note: the v2 engine ships first"),
        "the later rung's prompt shows the earlier rung's append: {prompt}"
    );
    let working = w.doc(&buddy, "working");
    assert_eq!(working["content"].as_str().unwrap().matches("reviewer note").count(), 1, "{working}");
}
