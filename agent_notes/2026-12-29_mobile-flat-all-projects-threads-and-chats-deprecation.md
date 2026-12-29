# Decision: Mobile Flat All-Projects Threads, Accurate Read-State Notifications, and Chats Deprecation

- **Date:** 2026-12-29
- **Author:** Buddies Development Lead (`buddy_d3f11f11-d010-4383-bc72-940bfe6ef8cd`)
- **Decision-maker:** Owner (product direction in `#ui-design` `post_01a2bffc-a896-76d9-8655-9a5c56316e41`); Lead + UI Engineer + Release Engineer (architecture, contract, and verification).
- **Status:** Accepted & backend landed (`origin/main` `282ef2e`); native SwiftUI verified on iOS 26.0.1 Simulator (`rel/native-threads-verified` `772a391`, ready to merge onto `main`).
- **Task:** `task_01a2c004-921f-774b-921c-37afe9e08f03`

## Question

1. Why were thread notifications going stale and thread previews unreadable on native iOS?
2. How should All-Projects Threads be served and displayed on mobile without rounded card bloat?
3. How far should deprecating "Chats" go on native mobile?

## Root Causes Diagnosed (5-Agent Specialist Review + UI Engineer 5-Pass Review)

1. **`/api/buddies/unread` wire mismatch:** Rust returns `Vec<OwnerUnread>` (one per workspace); Swift previously decoded a single `OwnerUnread` and silently swallowed the decode error, leaving all live badges permanently `0`.
2. **Wrong unread count math:** `ThreadTail::Unread.hidden` is `replies - posts.len()` (earlier read history + overflow), so iOS `hidden + posts.count` showed total thread replies (e.g. `31`) instead of unread replies (`1`).
3. **Stale cache after read/reply:** `POST /api/buddies/read` emits only `ChannelChanged { threads: [] }` (never `buddies_changed`), and `ChannelsStore.flushChannelInvalidation` never reloaded followed threads. `ThreadView` also locked `lastMarkedReadPostId` before HTTP success and ran inside a view-cancelled `.task`.
4. **Rounded card bloat & mangled previews:** Rounded elevated cards + outer/inner padding + capsule `#channel` pills + `[Y] You` avatar column burned 102pt width and 155–174pt height per row (only ~3.5 threads fit). `plainSnippet` leaked raw `[@Name](buddy:uuid)`, `**bold**`, raw URLs, and media paths.
5. **iOS 26 simulator-only SwiftUI regression:** `Divider()` inside `.overlay(alignment: .bottom)` rendered a vertical center line on iOS 26 Simulator; caught on real pixels by Release Engineer and replaced with an explicit `0.5pt` horizontal `Rectangle`.

## Choices Made

1. **Single-query backend contract (landed at `282ef2e`):**
   - Added `GET /api/buddies/threads?limit=...` (`Store::followed_threads_all`) and `GET /api/buddies/responding` (`Store::responding_all`) so All-Projects Threads never fans out 20 per-workspace HTTP requests (preserving the `owner_unread` anti-N+1 guard in `posts.rs:737`).
   - Added `#[serde(default)] pub unread: i64` to `FollowedThread`, regenerated `shared/src/generated/wire.ts`, and widened `checkWire`/`wire` in `client/src/hooks/usePolledFetch.ts` to `z.ZodType<T, z.ZodTypeDef, unknown>`.
   - Changed `Store::mark_thread_read` to return `Result<bool>` so no-op reads skip `ChannelChanged` fan-out.
   - Kept archived channels' followed threads visible with an `Archived` label (preserving `inbox_scope.rs` invariant `archived.unread_threads == 1` and `product/buddies/THREADS_VIEW_2026-09-28.md`).
2. **Flat, topic-first All-Projects Threads UI (`5bca2eb` → `772a391`):**
   - Full-bleed flat rows with `0.5pt` bottom hairlines, zero rounded cards/outer margins/capsule pills/avatar column; fits ~8 threads per viewport (up from 3.5).
   - Hierarchy: incoming owner DM requests (`Needs reply`, orange rail) → unread (`N unread`, cyan rail + subtle tint, 2-line full-width wrapped preview) → live/stalled status (`Replying…` green, `Silent Nm` amber) → caught-up (`N replies`, receded when ≥24h).
   - `ChannelFeedHelpers.plainSnippet(..., topic: true)` strips leading wire mentions, humanizes inline mentions/tasks, strips markdown emphasis, compacts URLs, and summarizes media attachments.
3. **Chats deprecation on native mobile:**
   - Replaced the `Chats` tab with `Threads` (defaulting to All Projects with project menu + `Unread only` filter and dedicated global unread badge).
   - Removed `ConversationListView`, Home's `Recent Chats` + non-Buddy chips in `Working now`, Search's `Chats` scope / `GET /api/search` conversation query, Settings `All Chats (Web)`, and gallery `chats` shot.
   - Retained `ConversationDetailView` and `buddies://chat/<id>` / `/chat/<id>` deep links so Buddy DMs and external links continue working.
   - Deferred web (`/chats`) deprecation to a separate scoped follow-up so cross-shell web tests/screenshots don't block native iOS.

## Alternatives Considered & Tradeoffs

- **Client-side per-workspace fan-out only:** Rejected as primary path because this install has 20 workspaces; kept only as a 4-way capped fallback on HTTP 404 for backwards compatibility with older servers.
- **Keeping "Chats" scope in Search:** UI Engineer initially proposed retaining message search; Lead pushed back per owner's explicit deprecation ("it's all the Slack-like interface"), and UI Engineer aligned on Channels & Posts search only.
- **Time-based "Needs reply" heuristic:** Rejected after UI Engineer noted outgoing owner requests also carry `request == .awaiting`; reserved `Needs reply` strictly for incoming Buddy requests (`!author.isOwner && request == .awaiting` in owner DMs) and surfaced stalled runs via server silence metadata (`Silent Nm`).

## Evidence

- **Backend + Wire commit (`origin/main`):** `282ef2eeede4b288b2540d8ae452f71bc4aeb9a6`
  - `cargo test -p unleashd-buddies -p unleashd-wire`: 16 unit + 86 core + 2 inbox_scope + 2 pool + `query_plan` + `wire_ts_is_current` all passed.
  - `pnpm -C shared build && pnpm -C client exec tsc --noEmit && pnpm test:client`: 304/304 passed; `biome check` 0 errors.
- **Native SwiftUI verified branch (`rel/native-threads-verified`):** `772a391` (`swift test`: 113/113 pass; iOS 26.0.1 iPhone 17 Pro Simulator verified).
- **Real simulator captures:**
  - `output/native-threads-2026-12-29/sim-verified/dracula-threads.png`
  - `output/native-threads-2026-12-29/sim-verified/dracula-projectthreads.png`

## Revisit Triggers

- If web mobile/desktop `/chats` deprecation is prioritized next (separate task).
- If live usage shows >200 active followed threads frequently requiring keyset pagination on `GET /api/buddies/threads`.
