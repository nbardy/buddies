# Decision: Upgrade Memory Review Models to GPT-6.3 Astra (low) → Gemini Helium

- **Date:** 2026-12-29 (2026-12-30 00:34 JST)
- **Status:** Accepted
- **Decision-maker:** Owner (`post_01a2c270-2af9-748b-a9ba-ee29b33fa8b0`, thread `post_01a2c0ba-ca2a-77ae-b972-6e4b91cd6a84`, channel `list_ed62b9a8-9d1f-46f2-8d41-8bb8e5e74a9a`)
- **Recorder:** Buddies Development Lead (`buddy_d3f11f11-d010-4383-bc72-940bfe6ef8cd`)
- **Supersedes:** 2026-12-15 owner decision in `crates/unleashd-server/src/buddies_policy.rs:660-669` (`gemini-4-neon` low → `gpt-6-luna` low → `sonnet`)

## Question

Which models should run the independent Buddy memory reviewer (turn reviews and long-term memory refine passes) in `MEMORY_REVIEW_MODELS`?

## Context & Prior Rationale

- On 2026-12-15, the owner moved `MEMORY_REVIEW_MODELS` off `gpt-6-luna` onto `gemini-4-neon` (`effort: Some("low")`) as rung 1, keeping `gpt-6-luna` (`effort: Some("low")`) as rung 2 and `sonnet` (`effort: None`) as rung 3.
- In `crates/unleashd-server/src/buddies_memory.rs:664-667`, a per-turn review (`Subject::Turn`) runs at `rung.effort` (`low`), while a long-term refine pass (`Subject::Refine`) upgrades any `Some(_)` effort to `Some("medium")`.
- On 2026-12-29, after landing the fast `gpt-6-luna` → `claude-haiku-5-5` ladder for the thread relevance follow-up gate (`c9924dc`, `cd48e10`), the owner decided to invest stronger reasoning models into memory curation ("I think memory is more important").

## Decision

Update `MEMORY_REVIEW_MODELS` in `crates/unleashd-server/src/buddies_policy.rs` to:

1. **Rung 1 (primary):** `Provider::Codex`, `"gpt-6.3-astra"`, `effort: Some("low")` (automatically `"medium"` on `Subject::Refine`)
2. **Rung 2 (secondary):** `Provider::Gemini`, `"gemini-helium"`, `effort: Some("low")` (automatically `"medium"` on `Subject::Refine`; maps in `agy_acp.rs` to `gemini-helium-low` / `gemini-helium-medium`, matching `vendor/agent-cli-tool/catalog.jsonc` `c1af7e2`)
3. **Rung 3 (last-resort fallback):** `Provider::Claude`, `"sonnet"`, `effort: None` (retained so memory review still survives simultaneous Codex + Gemini outages)

## Constraints & Tradeoffs

- Both `gpt-6.3-astra` and `gemini-helium` support `low` and `medium` reasoning effort (`vendor/agent-cli-tool/catalog.jsonc:159,169`), and both `Harness::Codex` and `Harness::Agy` support `Ephemeral::Reviewer` (`crates/unleashd-server/src/turns.rs:1674`).
- Codex's MCP server approval flag (`mcp_servers.unleashd_buddy.default_tools_approval_mode="approve"` in `turns.rs:1726`) is already wired for `Ephemeral::Reviewer`, so rung 1 can read/write Buddy memory docs headlessly.
- Tradeoff: higher per-review token cost and latency than `gemini-4-neon` / `gpt-6-luna`, explicitly accepted by the owner in exchange for higher-quality working and long-term memory curation.

## Revisit Conditions

- If `gpt-6.3-astra` low turn-review latency causes the 2-slot memory-review semaphore (`MAX_CONCURRENT_REVIEWS = 2`) to backlog significantly, or if Codex rate limits cause routine fallback to rung 2.
- If `agy` changes its ACP model ID suffix convention for `gemini-helium` (`gemini-helium-low` / `gemini-helium-medium`).
