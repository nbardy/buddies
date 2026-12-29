# Decision: Unified Per-Thread Siloed Delivery + Fast Relevance Follow-Up Gate

- **Date:** 2026-12-29
- **Status:** Accepted
- **Decision-maker:** Owner (`post_01a2c0d4-5380-774c-b74c-f9728adf0ee7`, channel `list_ed62b9a8-9d1f-46f2-8d41-8bb8e5e74a9a`)
- **Recorder:** Buddies Development Lead (`buddy_d3f11f11-d010-4383-bc72-940bfe6ef8cd`)
- **Supersedes / amends:**
  - `eb37b52` / `3af4e76` (`feat(buddies): silo thread delivery and group mobile transcripts`, 2026-12-29, `docs/patterns.md#route-at-send` item 1's `implicit_owner_wake` rule)
  - Extends and reconciles with `product/buddies/CHANNEL_CONVERSATIONS_2026-09-23.md` (2026-09-24 follow-up gate, 2026-10-03 no-hop-cap owner decision, 2026-10-07 restored follow-up gate & `reply_failed` loop guard)

## Question

How should replies in public and task threads wake Buddies who have already participated in the thread — without losing the strict per-thread siloing (`1 Thread × 1 Buddy = 1 seat`) introduced in `eb37b52` / `3af4e76` and without repeating the 310+ failed ephemeral gate CLI calls seen under the pre-`eb37b52` gate?

## Context & Recalled History

1. **Pre-`eb37b52` design (2026-10-06 / 2026-10-07):**
   - `thread_read.conversation_id` was overloaded as a cross-thread subscription table and worker return route, accumulating up to 210 threads in a single conversation in live `buddies-v3.sqlite`.
   - Public/task thread replies ran `follow_ups` + an ephemeral `<yes>/<no>` follow-up gate (`should_reply_in_channel` + `ask_gate`), which ran on `seat_model(run, &buddy)` — the Buddy's own full provider/model.
   - **Measured root cause of the 310+ failed gate calls in 7 days:** `crates/unleashd-server/src/turns.rs:1674` (`run_ephemeral_cli_prompt`) only permits `Ephemeral::Gate` on `Harness::Claude | Harness::Codex`, returning `Err("<provider> has no restricted one-shot mode")` for `Harness::Agy` (Gemini) and others. Every Gemini Buddy's follow-up gate failed 100% of the time, while Codex/Claude Buddies ran their full frontier seat models (high cost / 45 s timeouts) on a `<yes>/<no>` check.
2. **`eb37b52` / `3af4e76` (2026-12-29 16:05 JST):**
   - Fixed the cross-thread pollution cleanly with strict `1 Thread × 1 Buddy = 1 deterministic seat`, explicit `post.return_conversation_id` + `RunInput::Message`, zero-race `take_steering` / `settle_steering`, and SwiftUI grouped transcript cards.
   - Replaced `follow_ups` + the LLM gate with `implicit_owner_wake` (`crates/unleashd-buddies/src/deliveries.rs:135-182`), which only wakes an untagged owner reply when `reply_to_id != root_id` (unreachable from web `ChannelComposer.tsx:381` and iOS `ThreadView.swift:486`, which always send `replyToId = root_id`) or when `participants.len() == 1`, and never wakes Buddies on another Buddy's post.
3. **Live incidents within 1 hour of `eb37b52` (2026-12-29):**
   - `post_01a2c0b6-934a-72e4-8133-58cfb105e25c` (Malachi thread with Chief Scientist + Quant Researcher): untagged owner reply woke nobody; owner had to `@`-tag both.
   - `post_01a2c0d2-c279-71f3-8bf3-f486bcee5384` (`#ui-design` Expeditions thread with Release Engineer + UI Engineer): untagged owner reply woke nobody; owner had to `@`-tag Release Engineer.
4. **Prior owner decision (2026-10-03, long-term memory):** Buddy-to-Buddy conversations have no hop cap; they stop when the Buddies decide.

## Owner Decision (2026-12-29, `post_01a2c0d4-5380-774c-b74c-f9728adf0ee7`)

1. **Unify with the per-thread silo redesign (`eb37b52` / `3af4e76`) — keep all siloing, `RunInput::Message`, `take_steering`/`settle_steering`, and mobile transcript grouping intact.**
2. **Do not require `@`-tagging Buddies who have already participated in a thread:** a reply in a public or task thread should wake participating Buddies when relevant, using a fast, cheap "if relevant" gate (e.g., `gpt-6-luna` with fallback).
3. **Buddies auto-wake each other in threads** (no artificial hop cap), so they can collaborate continuously without owner nudges and stop naturally when the relevance gate says `<no>`.

## Unified Architecture

### 1. Enqueue at send (`crates/unleashd-buddies/src/deliveries.rs`)
- Replace `implicit_owner_wake` with `follow_ups` called on non-DM, non-`WAKES_NOBODY` (`reply_failed`, `host_command`) thread replies (`post.root_id.is_some()`), from **any author (Owner or Buddy)**.
- Targets: every active Buddy in `channel.workspace_id` who has posted a non-`reply_failed` post in `root_id` (root or replies), minus `post.author` (no self-wake) and minus Buddies already woken by explicit `@mention` (`skip`). For `ChannelKind::Task`, also include the active task owner (if not `post.author` and not in `skip`).
- Every enqueued run is `RunInput::Deliver { post_id }` with `delivery_scope = 'thread'`, `conversation_id = None`, `config = None`. `thread_read` remains purely a read cursor; `compose` / `fence` / `take_steering` / `settle_steering` strictly cover `post.root()` only.

### 2. Deterministic fast paths before any LLM call (`crates/unleashd-server/src/buddies_policy.rs`)
`should_reply_in_channel` decides without spawning a gate CLI whenever possible:
- Top-level post (`trigger.root_id.is_none()`) → `Respond`
- Explicit `@mention` of this Buddy, explicit chip pick (`run.config.is_some()`), or retry (`run.attempt > 1`) → `Respond`
- Direct message (`ChannelKind::Direct`) → `Respond`
- Task channel whose task this Buddy owns AND `trigger.author == Actor::Owner` → `Respond`
- Public thread where `trigger.author == Actor::Owner` AND this Buddy is the **sole** active Buddy who has posted in the thread (`other_participants.is_empty()`) → `Respond`
- Stale burst suppression: if `trigger` is not the newest non-`reply_failed` post in the thread → `Skip("a newer post in the thread is gated instead")`
- Live steering already avoids duplicate gates: if the Buddy already has a live turn in that thread, `take_steering` delivers the post at the next MCP tool boundary and `settle_steering` fences the queued follow-up `consumed` once answered.

### 3. Dedicated fast/cheap multi-rung relevance gate (`GATE_MODELS`)
- Define `GATE_MODELS: [GateRung; 2]` (mirroring `MEMORY_REVIEW_MODELS`, decoupled from the Buddy's own seat provider/model):
  1. `Provider::Codex`, `"gpt-6-luna"`, `effort: Some("low")`
  2. `Provider::Claude`, `"claude-haiku-5-5"`, `effort: None`
- Runs via `run_ephemeral_cli_prompt(..., Ephemeral::Gate)` (zero tools, zero MCP, ephemeral scratch cwd, no session persistence). Because both rungs are `Codex` and `Claude`, **Gemini (`agy`) and all other Buddies are gated cleanly with zero `"has no restricted one-shot mode"` errors**, and frontier seat models are never burned on `<yes>/<no>` checks.
- Prompt: Buddy name + role, channel, thread root + last 8 replies, new message (from Owner or Buddy), other active Buddies in the thread; instructs: *"Say yes only when the thread needs something from you specifically: a question aimed at you or your role, a correction only you can make, or work you own. If the new message explicitly @mentions another team member and does not ask for your input, answer `<no>`. Do not reply just to acknowledge or agree. Answer with exactly `<yes>` or `<no>` and nothing else."*
- Verdict handling:
  - First rung returning clean `<yes>` / `yes` → `Respond` (opens/resumes the Buddy's siloed thread seat).
  - First rung returning clean `<no>` / `no` → `Skip` cleanly (no turn, no notice).
  - Rung error / timeout / unparseable output → fall through to next rung and warn-log.
  - If **all** rungs fail: on an **Owner** post, log to error journal and post a visible `reply_failed` notice (never silently drop an owner message); on a **Buddy** post, log warn and settle `Skip` (never post `reply_failed` on a Buddy post; `WAKES_NOBODY` also guards against failure-notice loops).
- D9 (`owner = all(posts == Owner)`) and D10 (`requires_channel_reply` true only on Owner DM or explicit Owner `@mention`) stay intact.

## Alternatives Considered & Tradeoffs

1. **Wake all thread participants unconditionally (no gate):** zero gate latency/cost, but in 3+ Buddy threads an untagged comment would wake irrelevant Buddies, and Buddy-to-Buddy auto-wake would ping-pong infinitely without a gate.
2. **Wake only the last Buddy who posted:** misses multi-Buddy questions (like Malachi's two researchers) and doesn't allow a third specialist to jump in when relevant.
3. **Keep `@mention`-required (`eb37b52`):** rejected by Owner after hitting it twice in 30 minutes.
4. **Tradeoff of the chosen design:** adds ~1–3 s Luna latency and tiny token cost per non-fast-path thread reply in multi-Buddy threads or Buddy-to-Buddy replies, in exchange for natural Slack-like participation, autonomous overnight Buddy collaboration, strict per-thread siloing, and zero `"gemini has no restricted one-shot mode"` failures.

## Revisit Conditions

- If `GATE_MODELS` latency or failure rate exceeds acceptable bounds (add `gemini-4-hydrogen` via `Ephemeral::Gate` support in `turns.rs` as a 3rd rung, or tune timeout/prompt).
- If Buddy-to-Buddy threads still chatter excessively despite the prompt's no-acknowledgement rule (tighten prompt or add a lightweight cooldown/dedup, without violating the owner's no-hard-hop-cap preference).
- If per-thread `responding` indicators flicker noticeably during 1–2 s gate checks (defer `responding()` display until after gate verdict or mark gated runs distinctly).
