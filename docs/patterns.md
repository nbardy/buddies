# Code patterns

These are the structural patterns this codebase is being rebuilt around (lean rewrite, 2026-09-25). Each one
replaced measured bloat or a measured slowdown. Use them for new code, and keep them intact when you change code.

**Tagging rule.** Code that implements a pattern carries a one-line tag at the definition site:

```ts
// Pattern: one-write-path (docs/patterns.md#one-write-path)
```

(Rust uses `//` or `//!` the same way.) The tag says which invariant the code keeps. A reason comment explains why
this spot exists. Before changing tagged code, read the pattern here. If you must break a pattern, update this file
and the tag in the same commit and give the reason.

Find the implementations with `rg -n "Pattern: <name>"`.

---

## one-store-one-index
**Smell:** many hand-written views, each scanning all the data on every change.
**Pattern:** one normalized store (rows by id) plus ONE derived index, computed in a single pass. The index's
fields keep their identity when their content is unchanged. Per-id cursors (families) serve single-item views.
Updates cost what changed, not n.
**Here:** `client/src/atoms/conversation-index.ts` (about 10 full passes per event became one index);
`server/src/expedition/engine.ts` folds each log entry once on append or boot, and all replay,
admission and view readers use that index.

## sum-types
**Smell:** nullable field bags, and "what kind / which provider is this?" checks inside core logic.
**Pattern:** the kinds are a sum type, fixed once at the boundary. One thin exhaustive dispatcher picks a handler,
and each handler has one clean path with no structural branching (see ~/.claude/CLAUDE.md "One Clean Path").
**Here:** `ConversationKind` (chat | buddy | builder | worker; the records crate's generated type, re-exported by `shared/src/conversation-config.ts`) and its
list projection `RowKind`; crate `types.rs` (`ChannelKind`, `RequestState`, `RunInput`, `RunWaiting`); `McpServerSpec {kind:'stdio'|'http'}` in
agent-cli; the conversation's `TurnPolicy`, chosen once by kind (`policyFor` in `conversations/runtime.ts`:
`ChatTurnPolicy` / `BuddyTurnPolicy` / `BuddyBuilderTurnPolicy`).

## parse-dont-validate
**Smell:** the same validation repeated at every layer.
**Pattern:** canonicalize raw input once at the boundary into canonical types. After that, the core trusts the types,
with no re-checks and no silent fallbacks (a typed error or a typed "unknown" variant instead).

## capability-grants
**Smell:** the same permission check in N places (`send` was checked in 7+).
**Pattern:** authorize once and pass a capability object (e.g. `TurnGrant`) that carries the decision. There is one
`authorize(actor, op, subject)` rule and no second copy of it.
**Here:** crate `store.rs` `authorize`; `server/src/buddies/grants.ts` (T11).
A grant is known by the SHA-256 of its bearer (`buddies_mcp.rs` `GrantStore`, `token_hash`), so a journaled turn's
role can be written to disk (`<execution id>.grant`, mode 0600) without the token (`execution-adoption`).

## table-driven
**Smell:** long if/switch ladders keyed by name (tools, routes, harness features).
**Pattern:** a table of `{name, schema, handler}` rows plus one generic loop. Adding a case means adding a row.
**Here:** the MCP tool table (T11: 47 tools → 12, with task comments and answers folded into `post`); agent-cli `mcp-encoding.ts` (one handler per harness per
kind); `SUB_AGENT_FOLDS` in `server/src/turns/subagents.ts` (codex collab threads vs the generic Task fold).

## pure-core
**Smell:** logic interleaved with I/O and timers, so tests need heavy mocks.
**Pattern:** state machines are pure functions `(state, event) → (state, effects)`. I/O lives at the edges.
Test the core directly and the shell with one integration test.
**Here:** `TurnQueue` in `server/src/turns/queue.ts` (T08): transitions with no I/O, timers or broadcasts; the
conversation applies the effects.

## one-write-path
**Smell:** one mutation method or one table per variant of the same thing.
**Pattern:** one append/write path for a concept, with read models derived from it.
**Here:** crate `posts.rs`, where every DM, channel post, reply, request answer and task comment is a `post` in a channel; the MCP exposes those through one `post` tool; `records/store.rs` `put`, the one write of a conversation record and its session index. Ingest crate
`store.rs` `Writer::apply`: transcripts are parsed once, and the usage/cost numbers (`usage_turn`) and the context
meter (`session.context`) are read models of that one ingest. The server reads them through
`server/src/ingest/instance.ts` (`/api/usage` in `usage-routes.ts`, the meter in `session-context.ts`);
their own transcript parsers (1,209 lines) were deleted in T13b.
The conversation list and every message history are read models of the same store:
`server/src/ingest/conversation-list.ts` joins records with `listSessions` rows and serves pages from
`Ingest.messages` merged with the runtime's live-turn overlay; `onChange` becomes field patches (T13b S1/S2).
The TS transcript parsers, session cache and 5 s poller (`server/src/adapters/*`, ~5,000 lines) were deleted.

## idempotency-keys
**Smell:** ad-hoc dedupe, retry flags, "did we already do this?" queries.
**Pattern:** every externally triggered mutation carries a key, unique per actor and scope, recorded once in the event log.
A replay returns the original result.
**Here:** crate `store.rs` event log (`idem_key`).

## wake-on-write
**Smell:** one timer per entity, or fast polling of state that changes rarely.
**Pattern:** wake the worker when the thing it waits for is written (enqueue, settle, file change), plus ONE slow
backstop tick. Shared clocks run only while someone subscribes.
**Here:** `client/src/hooks/useTimeTick.ts` (8 intervals → 1); Buddy runner (T11); the shared chat-admission tick
(`buddies/turn-policy.ts`); (the swarm observer, one async poller per folder, was deleted 2026-11-12). A Buddy's long-term refine wakes on the
write that makes it due (`buddies_memory::written`), with a boot look (`resume`) as its backstop. Ingest crate `watch.rs` +
`filewatch.rs`: FSEvents for discovery, a kqueue watch on each file that is being written, and a batch that closes
2 ms after its last event (was a fixed 50 ms window: append → onChange p50 68 ms → 4–6 ms). The 10-minute rescan is
the backstop.

## fifo-working-memory
**Smell:** a model curating a small rolling doc by rewriting it. It re-edited working memory every turn, wrote
"preserved verbatim" over text it had dropped, and 44 docs ran 46% over their cap (2026-12-15 audit).
**Pattern:** the half of memory that is just recent history is a plain FIFO the server owns: an append lands as the
newest whole entries and the oldest are evicted in the same transaction; no model decides what leaves. What leaves is
kept on the revision (`doc_revision.provenance`), not in a table, and is the input to the one half a model refines
(long-term), which a write wakes when it is due (wake-on-write) and boot looks for again, so a crash between eviction
and refine loses nothing. The one thing the server checks about the refine is that an open `OWNER:` question survives,
and a lone evicted one wakes the refine by itself; a failed refine is retried on a doubling delay, five times.
**Here:** `crates/unleashd-buddies/src/docs.rs` (`entries`, `append_working`, `working_evictions`),
`crates/unleashd-server/src/buddies_mcp.rs` (`doc_write`, `ReviewMode`), `buddies_memory.rs` (`written`, `pending`,
`resume`). Guards: `working_appends_and_evicts_oldest_entries` (crate tests/core.rs) and
`crates/unleashd-server/tests/memory_fifo.rs`. Doc: `product/buddies/PLANNING_MEMORY.md`.

## patches-not-snapshots
**Smell:** resending whole objects on small changes (5 MB on "mark done").
**Pattern:** send field patches, and apply them with structural sharing so unchanged parts keep their identity.
List payloads carry summary rows; bodies load on demand.
**Here:** `RowPatchSchema` / `applyRowPatch` / `applyDetailPatch` in `shared/src/conversation.ts`;
`handlePatch` in `client/src/atoms/actions.ts`; the tail-only transcript refresh (`refreshTranscript`);
T05's tail-only stream regroup. Guard: `server/test/wire-v3.test.ts`.
A field a patch moves must not also sit in a server-side row cache that a later `hello` re-serves:
the hello then contradicts the patch and nothing corrects it. `ListedRow` in
`server/src/ingest/conversation-list.ts` omits `run` for this reason (stale "running" native
children, 2026-10-01). Guard: `server/test/ingest-list.test.ts` "a hello after the quiet backstop…".

## ordered-ids
**Smell:** ordering rows by a timestamp, with a random id as the tie-break: rows written in the same millisecond read
back shuffled.
**Pattern:** ids are time-ordered UUIDv7 (RFC 9562) from ONE monotonic generator per process (a counter within the
millisecond), and reads order by the id, never by timestamp ties. Timestamps stay the true write time. Rows that must
keep an older id carry the ordered id in a separate column assigned in their original write order.
**Here:** `crates/unleashd-buddies/src/ids.rs`; `post.ord` (threads, pages, read cursors), run ids (claim FIFO).
29 of 50 back-to-back threads came back shuffled before (2026-09-25).

## one-type-source
**Smell:** the same type hand-copied in several layers, drifting apart.
**Pattern:** one definition plus codegen or inference (Rust types -> generated TS + Zod, Zod-inferred TS types).
**Here:** every type the Rust server writes derives `schemars::JsonSchema` beside its serde derives (Buddies
`types.rs`, the ingest records types, the owner API's read envelopes in `buddies_routes.rs`). `crates/unleashd-wire`
prints `shared/src/generated/wire.ts`: an explicit `export interface X` plus `export const XSchema: z.ZodType<X>`
per type (regenerate: `cargo run --manifest-path crates/Cargo.toml -p unleashd-wire`). The client parses Buddy
reads with those schemas at the boundary (`wire()`/`checkWire` in `client/src/hooks/usePolledFetch.ts`: a mismatch
is a `WireError` in the error journal as `client.wire-parse`, never a crash), and the e2e contract
(`test/e2e/contract.mjs`) checks real server JSON with the same schemas, so there is one schema, not two. A `None`
is never null on the wire: an `Option` field carries `skip_serializing_if = "Option::is_none"` (TS `field?: T`) or
declares null as its contract with `#[schemars(extend("nullable" = true))]`; the generator refuses anything else.
Incident: plain serde wrote `None` as `null`, `post.purpose.replaceAll` threw and every channel with a purpose-less
post crashed (2026-12-14). Guards: `wire_ts_is_current` (stale file, prints the command; CI runs it),
`nullable_option_fields_are_refused`. Until 2026-12-14 the source was napi-generated `crates/*/index.d.ts`, built
by addons nothing loaded at run time; the addons are gone. Also generated: the Buddy WS frames (`BuddyFrame`,
`events.rs`), the upstream status route (`upstream.rs`), thread seats, reply retry and media results
(`buddies_routes.rs`). A `#[serde(default = ...)]` field the server always writes becomes a required TS field
with `.default(...)` in zod: the rule that a new server -> client field must tolerate an older backend
mid reload (`channel_changed.threads`). Every Buddy read the client uses is parsed with `wire()`/`checkWire`.
Not generated, on purpose: the conversation frames and read models (`shared/src/conversation.ts`, the
`hello`/`rows`/`patch`/`ack`/`message` frames in `index.ts`), which `conversations.rs`, `turns.rs` and `ws.rs`
still write with `json!`/`Value` (typing them means rewriting those writers); `ExpeditionRow` (the
expedition host is JavaScript, `bin/expedition.mjs`, so TS is its source); `MemoryReview` (buddies_memory.rs
receipts, in flight); the Builder tool-result and transcript parsers in `buddy.ts` (they read old
transcripts, not a route); `clippedFrom` on a Threads card's post (`ClippedPost` in the client's `types.ts`),
which `buddies_mentions.rs` adds to the serialized `Post`; the small mutation envelopes in
`BuddyMutationResults` (`conversationId`, `post`, `ok`, `refines`), written with `json!`; `dependencies.ts` and `mobile-access.ts` (not Buddy routes);
the turn attempt a `patch` carries (`turn-attempt.ts`), the provider catalog (`provider-catalog.ts`), a
conversation's config state (`conversation-config.ts`) and the transcript parts (`content-schema.ts`), all written
with `json!`/`Value`; and every request body (`buddy-api.ts`, the client's own writes).

## one-definition
**Smell:** the same helper, regex or constant pasted inline in many files.
**Pattern:** one named definition, imported everywhere.
**Here:** `shortenHomePath` in `client/src/utils/directories.ts` (it was inline in 13 files).
A post body's references (`[@Name](buddy:id)`, `[Title](task:id)`, exact `@Name`) are read by ONE module,
`shared/src/body-references.ts` (`bodyPieces`, `findNames`, `resolveReferences`), used by the owner composer
(`client/src/components/buddies/composer-draft.ts`: the draft IS the stored Markdown, the textarea shows a
projection), the owner post/answer routes and the Buddy MCP `post` (`server/src/buddies/mentions.ts`
`resolveForWorkspace`). Until 2026-10-08 the composer kept `@Label` text plus hidden `picked` snapshots and only
the Buddy path resolved names, so a pasted `@Name` highlighted and mentioned nobody. Never add a second reader of
mention syntax or a second copy of a mention beside the text. Guards: `client/test/composer-draft.test.ts`,
`client/test/body-references.test.ts`, buddies-v2 "owner and Buddy posts store the same canonical mentions".
An explicit `buddy:<id>` the workspace lacks (removed, archived, another workspace) is never dissolved and re-read
by name — that retargeted a pasted foreign `@Lead` to the local Lead (2026-10-08). It stays as written, the composer
flags it and blocks Send, and `resolveForWorkspace` refuses the write (owner post, answer and Buddy tool alike).
Only an edit changes identity: typing inside a token dissolves it to plain text, which then resolves as a typed name.
Guards: buddies-v2 "an explicit id that is not on the roster is refused", composer-draft "never trusts a foreign id".
The Buddy run queue's `WAITING_REASON_SQL` in `crates/unleashd-buddies/src/runs.rs` is both the
list reason and the claim predicate (`reason IS NULL`), so an observation cannot drift from admission.
Owner-triggered runs bypass only the Buddy pool cap (2026-10-08, task_01a11a6d). A stored typed
`Admission` is classified once at enqueue from the owner chat or triggering post's author; retry
copies it. Existing rows are classified once on upgrade. Conversation serialization and the other
gates still apply. Guard: `an_owner_post_is_claimed_ahead_of_queued_workers_at_the_run_limit`.

## model-family
**Smell:** a stored model id that silently goes stale when the catalog ships a newer member of its
family, or a second copy of "which models belong together" (a picker regex, a prefix filter).
**Pattern:** one family rule, and Buddy selections resolved through it at use time.
**Here:** `catalog::family_of` / `superseded_by` in `crates/unleashd-server/src/catalog.rs` is the
ONE definition: an id's dash segments with each run of numeric segments replaced by `#`
(`gpt-6.2-astra` and `gpt-6-astra` are `gpt-#-astra`, `claude-fable-5-1` is `claude-fable-#`),
newest by numeric version. The wire catalog carries it as `supersededBy` on every older family
member; pickers (`listedModels` in `client/src/views/config/config-options.ts`, Buddy Settings) list
each family's newest plus the provider default and a saved pick, and never re-derive families.
`conversations::effective_config` runs every Buddy conversation (DM, thread seat, run place,
worker, branch) on its model's family's newest unless the selection is `exact`; the effort carries
over, or moves to the nearest level the new model offers (logged at the turn, shown in the
resolution). Nothing is rewritten: the stored selection keeps the name it was given, so a catalog
release moves every Buddy and worker on its next turn with no migration. An owner pin is
`buddy.modelExact` (Buddy Settings, "Pin this exact version"), which the Buddy's profile carries
into its conversations as `{mode:'explicit', modelId, exact: true}`. Chats run their model as named.
The UI shows what runs: `buddyModelLabel` ("GPT-6.3 Astra (auto-latest Astra)", "… (pinned)").
A provider default must be its family's newest, or the picker lists the old one beside it.
A run records what actually ran beside its pick (`run.ran`, `Store::record_run_ran`, written by the runner just before the spawn from `conversations::ran_config`): the pick (`run.config` or the profile) is never rewritten, and `WorkersStarted` shows "Ran <model> <effort>" under it. Guard: crate `a_run_records_what_ran_beside_its_pick`.
Incident: gpt-6.3-astra shipped 2026-12-15 and 36 Buddies pinned to gpt-6.2-astra stayed there
until the owner re-pinned them by hand. Guards: `crates/unleashd-server/tests/model_family.rs`
(profile rolls, exact pin stays, worker pick rolls with effort fallback),
`conversations::tests::a_buddy_runs_the_newest_family_member`, `catalog::tests::families_roll_to_the_newest_member`,
`catalog::tests::every_default_is_its_familys_newest`, `client/test/config-picker.test.tsx`.

## deep-modules
**Smell:** wrappers, relays and adapters that only forward calls.
**Pattern:** few modules with small interfaces that hide real work. Delete pass-through layers.
**Here:** the `owner-mcp.ts` relay and the `ProviderEvent` re-typing layer were deleted (T11/T08).

## quarantine
**Smell:** an optional feature's imports spread through the core, so removing it later means an archaeology dig.
**Pattern:** the feature lives in one folder with ONE entry module. Code outside the folder imports only that
entry, from a fixed list of files that a guard test pins; on the client every entry export is lazy, so core chunks
carry none of its code or CSS. Deleting the feature = delete the folder + the call sites of the entry.
**Here:** nothing at present. Its one user, the swarm/oompa viewer (T10), was deleted 2026-11-12 by exactly
this recipe (delete the folder, then the entry's call sites), which is the pattern's proof.

## delete-and-migrate
**Smell:** compatibility shims, permanent flags, migration chains (33 schema versions).
**Pattern:** a one-time export into a clean shape, with zero-loss verification (counts plus content hashes). Then
delete the old path entirely.
**Here:** the Buddies v33 → v3 importer/verifier (`crates/unleashd-buddies-import`), the config JSON → records
store import (`crates/unleashd-records-tool`) and `record-migration.ts` ran once in the 2026-09-27 swap and were
deleted after it (last at 03fc931; runbook agent_notes/2026-09-25_lean-rewrite/T15-RUNBOOK.md). The server keeps
only a guard: it refuses to start on an unimported legacy data dir instead of creating an empty store over it.

## build-cache
**Smell:** every worktree cold-builds the Rust addons (~30 s each, three cores) though it never touched Rust, and an
edit to a one-time tool rebuilds the shipped addon it happens to live in.
**Pattern:** key each build output by a content hash of exactly its inputs, keep the outputs in one cache shared by
every checkout, and publish into the cache by an atomic rename under a per-key lock. A hit copies files and never
starts the compiler. Code that is not shipped lives in its own build unit, so editing it changes no shipped key.
**Here:** tools still get their own crates (`unleashd-fixtures`, `unleashd-wire`), so a tool edit changes no
library crate's inputs; guard `tools/watch-server.test.mjs` (a tool-crate save builds nothing). The content-keyed
addon cache (`tools/ensure-addons.mjs`, S12 2026-09-26) was deleted with the napi addons on 2026-12-14: nothing
built them any more once the TS types came from `crates/unleashd-wire`.

## tokens-and-shells
**Smell:** per-screen CSS values (45 font sizes, 172 paddings) and a copy of every screen per device.
**Pattern:** design tokens, then a few primitives, then views, then two thin device shells over the same views.
**Here:** `client/src/ui/tokens.css` (layer 1: `--fs-1…9` type, `--sp-1…11` spacing; the only file
allowed a px font-size/padding/gap) and `client/src/ui/primitives.css` (layer 2: `.ui-stack`, `.ui-row`,
`.ui-inline-row`, `.ui-truncate`, `.ui-card`, `.ui-muted`), T21a. Gates G7 (no literal px, breakpoints only
768px/340px) and G8 (total CSS lines never grow) in `tools/check-client-invariants.sh`. Views and shells: T20/T21.

## route-at-send
**Smell:** work is queued first and its kind is discovered after it is claimed ("is the origin a human
chat? then there was nothing to do"). The queue's gates (busy conversation, pool cap) then hold rows that
were never work, and anyone reading the queue sees them as blocked.
**Pattern:** decide where a result goes from stable data stored before it is produced, and let one rule
read that data. Downstream code never re-derives the route; a post that reaches nobody queues nothing.
**Here (per-thread siloed redesign, 2026-12-29; supersedes the 2026-10-06 `thread_read.conversation_id`
multi-thread subscription model):**
Why replaced: overloading `thread_read.conversation_id` as both a read cursor, a cross-thread
subscription, and a worker return route caused single conversations to accumulate up to 210
subscribed threads (190 distinct thread roots delivered into one conversation in live data),
`delivered()` over-fenced across `COVERED` threads when truncated at `SHOWN=20`, and the ephemeral
LLM `<yes>/<no>` follow-up gate spawned 310+ wasted/failing CLIs in 7 days (replaced, not removed: see item 1).
Three orthogonal primitives now own all routing:
1. **Strict per-thread siloing (1 Thread × 1 Buddy = 1 deterministic seat):** `thread_read` is
   purely a read cursor `(reader, root_id, last_ord)` (owner Threads view + Buddy delivery cursor;
   `conversation_id` is cleared on open and never read or written). Every `RunInput::Deliver`
   (`delivery_scope = 'thread'`) composes and fences **strictly ONE thread (`post.root()`)** and
   runs in the Buddy's deterministic thread seat (`buddies_channels::run_conversation`). Explicit
   `@mentions` and owner 1:1 DM posts wake the seat directly. Any other reply in a public or task
   thread, from the owner OR a Buddy (no hop cap, owner 2026-10-03/2026-12-29), is enqueued by
   `deliveries::follow_ups` for every other active Buddy that has posted in the thread (plus the
   task owner in a Task channel), and the runner's relevance gate decides per Buddy
   (`buddies_policy::should_reply_in_channel`): zero-LLM `Respond` for a top-level post, @mention,
   explicit pick, retry, DM, the owner writing in the Buddy's own task, or the owner replying where
   this Buddy is the only Buddy; `Skip` for a post that is not the thread's newest (stale burst);
   otherwise `GATE_MODELS` (Codex `gpt-6-luna` low, then Claude `claude-haiku-5-5`, via
   `Ephemeral::Gate`) answers `<yes>`/`<no>`, the next rung on an error, timeout or unparseable
   answer. All rungs failing: an owner post fails the run with the visible `reply_failed` notice
   (and an error-journal entry); a Buddy post is journaled and skipped, never noticed.
   Fix-guard: the gate once ran on the Buddy's own seat model and `Ephemeral::Gate` has no Gemini
   mode, so every Gemini Buddy's gate failed (310+ in 7 days) while frontier models ran yes/no checks;
   guard `gate_models_all_have_a_one_shot_mode`. Decision:
   `agent_notes/2026-12-29_siloed-thread-followup-relevance-gate.md`. No cross-thread
   `channel_read { follow }` (`follow_thread`/`follow_placement` deleted), and no `COVERED` union. `fence()` and `compose()`
   preserve queued explicit model picks (`config IS NOT NULL`) and retries (`attempt > 1`).
   `channel_read({ threadId })` advances `thread_read` only when called from that thread's own seat.
   `WAKES_NOBODY` (`reply_failed`, `host_command`) wakes nobody. D9 (`owner = all(posts == Owner)`)
   and D10 (`requires_channel_reply` checked across ALL shown posts in a coalesced batch, verified
   by indexed `replied_in_thread`) hold unconditionally.
2. **Explicit request return address (`post.return_conversation_id`) + unified `RunInput::Message`:**
   Every `PostKind::Request` stores `post.return_conversation_id` immutably at creation (the
   spawning seat, or `open_owner_branch` for an owner foreground chat, or `NULL` for hosted
   requests). Answers (`posts::answer`), failure notices (`runs::close_request`), and mid-flight
   parent↔worker messages (`post { channel: { request, to: 'worker'|'parent' } }`) ALL route through
   `messages.rs` (`deliver_return` / `write` → `RunInput::Message`), coalescing per destination
   `conversation_id` without ever subscribing a conversation to foreign DM threads. Closing a
   request cancels queued `to_worker` runs. `from_own_worker` and `deliver_to_spawner` are deleted.
3. **Live thread notifications (`take_steering` + `settle_steering`):**
   Steering leaves the driver and its session running. At each Buddy MCP tool response (`buddies_mcp::live_delivery`),
   `take_pending_messages` delivers addressed messages for `seat.conversation_id`, and `take_steering`
   shows unread posts of THIS thread (`root_id`) past `max(last_ord, steered_through_ord)` unless a
   queued pick exists (`PickQueued`), recording `(steered_through_ord, steered_after_ord = max(ord))`
   without prematurely fencing queued runs. On `Complete`, `settle_steering` advances `last_ord` to
   `steered_through_ord` (fencing them `consumed`) only when the turn replied strictly past
   `steered_after_ord` (monotonic UUIDv7 `ord`) or no shown post was the owner's; unanswered owner
   posts stay `queued` for a clean follow-up turn.
   Gemini also accepts another ACP `session/prompt` during the live turn. Three corrections waited
   behind a single turn with no Buddy tool calls. The driver now listens on the turn's authenticated
   loopback connection. On connect and on owner writes, it selects queued owner deliveries to
   this Buddy, filtering for named or sole recipients before applying the page cap. When the
   owner addresses A then B before either driver wakes, each sees only their own correction.
   The cursor advances through the newest selected post. Later posts stay available at the normal
   tool boundary. Before the first reply a single running Buddy can take an untagged correction.
   `noticed_ord` reserves that page until agy ends the superseded prompt. Only then does
   `finish_steering` record the reply boundary and remove those queued copies from the responding
   indicator. A disconnect releases the reservation. A new driver connection after adoption checks
   the queue again. Explicit picks keep their own turn.
   Direct Gemini Buddy chats share this transport. Only an explicit interrupt uses it.
   The conversation input queue owns the message until acknowledgement, so a rejected
   interrupt can still run before pending follow-ups. See `a_chat_interrupt_keeps_the_queue` in `agy_mcp.rs`.
   Guards: `gemini_steers_without_a_tool`, `a_live_prompt_needs_acknowledgement_before_a_reply_counts`.
Guards: crate `a_burst_in_one_thread_coalesces_while_two_threads_stay_strictly_siloed`,
`through_ord_cap_and_explicit_picks_are_never_swallowed`,
`a_thread_reply_enqueues_every_other_participant`, `a_follow_up_candidate_is_not_an_interrupt_target`,
`live_steering_fences_only_when_answered_after_steer_and_never_drops_owner_posts`,
`pre_silo_live_db_upgrades_non_destructively_and_preserves_awaiting_worker_returns`,
`every_statement_uses_an_index` (`query_plan.rs`); server `deliveries_go_to_their_siloed_thread_seat_and_check_all_shown_posts_for_d10`.

## durable-intake
**Smell:** an input lives only in a process's memory until it runs (a queued owner message, a wake), so
a restart loses it; or an input that may already have run is replayed after a crash.
**Pattern:** every input is a row before it is acknowledged, and the row says whether it has executed.
`executing_at` is stamped as the holder's LAST await before the side-effecting spawn
(`mark_executing`). A dead holder's run with no stamp goes back to the queue (nothing ran); one with
the stamp is adopted from its journal or ends visibly, never replayed.
**Here:** crate `runs.rs` (`enqueue_chat`, `mark_executing`, the requeue in `expire_leases`) and
`schema.rs` `RUN_TABLE` (a queued chat run must carry its `body`). Callers: `buddies/runner.ts`
(`admitChat`, `runJob`). From durable-pending W0a/W0b (95028f0, 745515f), shipped in the 2026-10-06
delivery rebuild (`migrate.rs`, ONE live migration with a pre-migration `VACUUM INTO` copy).
Step 6 (2026-10-07, task_01a11013-bac6): owner messages are rows AT SEND, one carrier per conversation
kind (`server/src/turns/intake.ts`, `InputCarrier`). A Buddy conversation's are crate `chat` runs
(`buddies/turn-policy.ts` carrier; the runner's CLAIM hands the run to the conversation, which rebuilds
the entry from `run.body` after a restart, `runtime.ts admitChatClaim`). Chats and the Builder use the
records store's `conversation_input` (ingest `records/store.rs`, schema v3, pre-migration copy
`*.before-input-v3.records-v2.*`); `hydrateInputs` re-queues unstamped rows at boot. `TurnQueue` stays
the pure machine and wire view, every pending entry backed by a row. The head starts only after its
stamp (`carrier.stamp`), because a turn spawned before it could be adopted AND requeued. Deleted: the
chat ticket, the 1 s admission tick, the runner `chats` map, the reload "wait for empty queues" hold
and the 15-minute `owner_first` bound.
Guards: `execution-adoption.test.ts` "an owner message queued behind a running turn survives a backend
SIGKILL", crate `a_queued_owner_message_survives_a_restart_and_still_goes_first`, ingest
`a_v2_file_is_copied_then_migrated_with_its_records_intact`, crate `a_dead_holder_requeues_an_unexecuted_run_and_fails_an_executed_one`,
`without_the_executing_backfill_a_legacy_running_turn_would_be_replayed` (tests/migration.rs).

## thread-seat-busy
**Smell:** a run is claimed, then fails `conversation_busy` because the seat the HOST picks after the
claim is mid-turn. A public or task thread's seat is unsubscribed on purpose (5d75897: later posts go
through the follow-up gate), so its run is queued with `conversation_id` NULL and the claim gate cannot
know where it will run. The same-root rule only sees a running delivery of the SAME thread; a seat
busy on a delivery from another root (a tool `follow` binds one seat to several threads) slipped
through and posted "Couldn't reply: conversation_busy" (2026-10-07, three launch-thread replies).
**Pattern:** the one gate, made to know. When `bind_run` says `conversation_busy`, the holder calls
`defer_run`: the run goes back to the queue naming the seat, and the existing `conversation_busy` rule
shows it waiting and releases it when the live turn ends. A turn that reads the thread meanwhile
(MCP steering, aa19d5a) fences the posts and the re-claim settles it as already read, with no second
turn. Chosen over computing the seat id in the crate: the id derives from host state (generations,
the thread's decided model), so a crate copy would be a second definition.
**Here:** crate `runs.rs` `defer_run`; caller `buddies/runner.ts` `runJob`.
Guards: crate `a_run_placed_in_a_busy_seat_waits_for_it_instead_of_failing`; buddies-v2 "a follow-up
whose seat is busy on another thread waits, then runs, with no failure notice" and "a follow-up waiting
on a busy seat is consumed when the busy turn reads its thread".

## store-descriptor-isolation
**Smell:** backend code opens a file that happens to be a live SQLite store (or its `-wal`/`-shm`): a
second SQLite library, a directory walk that reads every file, a copy, a hash, a file watcher.
**Pattern:** inside the backend process, only the owning addon's connections hold a descriptor on a
store file. POSIX locks belong to the process, so any other in-process `close()` on the inode silently
drops every lock the store holds; the next opener in any process then believes it is alone, resets the
mapped `-shm` (SIGBUS) and deletes the WAL on close. Work that must read store bytes runs in a child
process, whose descriptors carry its own locks.
**Here:** the uploads GC scans the app data and Buddies directories from a child process
(`server/src/uploads/gc.ts`, `runUploadsGcInChild`). It ran in a worker thread until 2026-09-30,
dropped all four stores' locks at every boot, and two SIGBUS deaths followed. Earlier:
node:sqlite in the parity harness (2026-09-25). Comment at `crates/unleashd-ingest/src/store.rs`.
Guard: `crates/unleashd-server/tests/sqlite_locks.rs` boots the real backend on temp stores, lets it write,
then opens every store from a second process and fails if the WAL or `-shm` is reset or deleted. (Node
era: `server/test/sqlite-locks.test.ts`, which also ran an uploads GC pass; the Rust backend has no GC.)

## lease-heartbeat
**Smell:** one number used both as "how long the holder may stay silent" and as "how long the work may run",
or a startup sweep that ends everything the previous process held.
**Pattern:** a claim carries two separate values. The **lease** is a short heartbeat that the live holder renews.
The **deadline** is the work's absolute budget, which the holder enforces as its own timeout. A dead holder is
noticed in ONE place, the gate that hands out new claims: it ends every run whose lease ran out, exactly as a
failed settle would. Liveness is "the lease was renewed recently", with no separate progress field. Nothing is
swept at boot, so a second live process on the same store keeps what it holds.
**Here:** crate `runs.rs` `claim_run_at` (the gate, `expire_leases`, `end_run`) and `renew_run`; the
`RunBudgets` type. The lease is `BUDDY_RUN_LEASE_MS` (5 min) in `server/src/constants/timeouts.ts`. Renewal is
`BuddyTurnPolicy.bridgeAlive`, called by `TurnRunner` on every event that ticks the watchdog's bridge clock, at
most once a minute. Renewal rides the bridge clock and not provider progress, because a model may think
silently for the 60-min idle budget while agent-cli heartbeats keep ticking. The runner's `start` renews
adopted turns before its first claim. The deadline is the run's `deadline` column, `TURN_MAX_RUNTIME_MS` for a
chat (passed explicitly) and `BUDDY_BACKGROUND_TURN_MS` otherwise. Since 2026-10-08 (owner request), background runs default
to no absolute cutoff: a zero budget stores a NULL deadline; a positive env override opts in.
Their shared watchdog checks bridge/provider idleness only, while the policy enforces any stored
deadline. Since 2026-10-08, a Claude background launch no longer widens provider silence to 13 h:
all child events reset the same 60-minute provider-progress clock, and its `provider_idle_timeout`
reaches the run unchanged (see `turn-lifecycle.md#provider-progress`). A lease proves the holder
is observing, not that the provider is progressing; wrapper-only heartbeats cannot defer this timer. Foreground claims still receive their explicit chat budget.
What the gate does to a dead holder's run depends on `executing_at` (Pattern: durable-intake): unexecuted
→ back to the queue; executed → `lease_expired`, and an executed REQUEST then continues once in its own
conversation (decision G, `runs.rs` `resume`; a second death sends the failure post, a stop is never
undone).
The gate never ends a run its OWN process drives: `claim_run_at(now, budgets, held)` renews the caller's
`held` runs `(run_id, lease_token)` in its own transaction BEFORE `expire_leases`. The runner's `holds` map
(`BuddyTurnPolicy.arm` → `hold`, released at `disarm`) is passed with every `claimRun`. The lease is compared
with the wall clock, so a process frozen longer than the lease (macOS Maintenance Sleep: 306 s against the
300 s lease, 2026-10-06 16:53Z; five live runs ended 9 ms after the wake) finds it lapsed at wake. A renewal
awaited in TypeScript before the claim (f6d3bab) is check-then-act and failed the SIGSTOP guard: the freeze
lands between check and act and the napi threadpool runs the queued claim before any JS. Only the crate
transaction has no gap. Never move it back to the host. Accepted residual: a DIFFERENT backend's gate on the
same store still ends this one's lapsed runs.
Findings: `agent_notes/2026-10-07_live-turn-lease-loss.md`.
History: on 2026-09-10 a 600 s lease used as a chat deadline killed healthy owner chats. The fix made the lease
24 h, and dead holders' runs then stayed `running` until the next boot: a 9.5 h overnight lie on 09-30→10-01,
and 14 and 10 orphaned runs at 12:34Z/14:09Z on 09-30. The boot sweep also ended runs a second live backend held.
Decision: `agent_notes/2026-10-01_return-route-decision.md`, "Successor 14:48Z" and its successor.
Guards: `crates/unleashd-server/tests/run_lease.rs` (real backends on one Buddy store, lease and claim tick
shortened by `UNLEASHD_BUDDY_RUN_LEASE_MS` / `UNLEASHD_BUDDY_RUNNER_BACKSTOP_MS`: a dead holder is cleared within
the lease while the other backend stays up and its live run survives that backend's boot; a silent turn outlives
its lease; a live turn keeps its run across a SIGSTOP of its backend longer than the lease), plus crate tests
`an_expired_lease_ends_its_run_like_a_failed_settle`, `a_renewed_lease_outlives_its_first_term` and
`a_held_run_is_renewed_by_the_gate_before_it_can_expire`. The Node test's fourth case, the provider idle timer
(`provider_idle_timeout`), has a Rust counterpart since 2026-12-16 that is NOT a silence timer: see
[provider-silence](#provider-silence).

## provider-silence
**Smell:** a turn whose provider has written nothing for an hour looks exactly like a hung one and like a
persistent-effort think or a long build. A watchdog that kills on silence ends legitimate work (the Node idle
timer's 60 minutes was a guess); no watchdog leaves a hung CLI holding its seat, its run and its lease for the
whole 24 h deadline, with the owner seeing "Running" and nothing else.
**Pattern:** two thresholds and an evidence rule, never silence alone. After `TURN_SILENCE_NOTICE_MS` (15 min)
of no output the running attempt shows "No output for N min" (`lastActivity` of kind `silence`, rendered by
`turn-diagnostics.ts`) and ONE error-journal entry is written. The turn is ended only after
`TURN_SILENCE_END_MS` (3 h) of silence AND `TURN_SILENCE_QUIET_MS` (30 min) of an idle process tree: no child
process and no CPU use (2 s tolerance) at every look. The end is its own termination,
`provider_idle_timeout`, never `user_stop`. A Codex turn waiting on a build or on `agent-build` has that child,
so it is never ended however long it waits. Gemini (agy) is only ever noticed: its driver always has the `agy`
child. The same holds in practice for Codex: every real `codex exec` keeps helper processes (`codex-code-mode-host`,
`node_repl`) for its whole life (2026-12-16), so a hung one is noticed, not ended. Output is the newest write to the
turn's `.out`/`.err` files, so an adopting backend shows the same silence. The END silence counts only time a backend
watched with the machine awake (`Watch::heard`): neither downtime nor a sleeping laptop ends a live turn.
**Here:** `silence.rs` (`Watch::step` is pure and unit-tested; `sample` reads the process table with an async
`ps`), `turns.rs` `Look` (called from `run_turn`'s lifecycle and `follow_adopted`'s poll), `config.rs`
`turn_silence_*_ms` (test knobs `UNLEASHD_TURN_SILENCE_*_MS`).
Guards: `silence.rs` tests, `crates/unleashd-server/tests/silence.rs` (real backend, fake CLIs: an idle tree is
noticed then ended as `provider_idle_timeout`; a tree with a child is noticed and never ended).
The end kills the CLI alone, not its process group: the evidence is that it has no descendants.
The notice also reaches the channel thread: `Look` publishes `silence::Standing` (minutes, newest descendant's
command line from the same `ps` sample) per conversation while a notice is up and withdraws it on drop;
`GET /api/buddies/channels/:id/responding` copies it into `silence` on a running row, and the thread shows "no output
for N min — waiting on `cmd`" linked to the conversation (2026-12-28: a turn blocked on a macOS privacy prompt sat
silent 2 h behind "replying"). Guard: `tests/silence.rs` `a_silent_thread_reply_says_what_it_waits_on`.

## execution-adoption
**Smell:** a turn that outlives its backend is kept alive but loses what made it a Buddy turn: its tools, its
run, its place in the queue.
**Pattern:** everything a successor needs to treat a live process as the turn it is travels with the journal, and
the successor revives it only for a live, journaled, unexpired execution. The MCP endpoint keeps its address:
it listens on the install's last port (`<data dir>/buddy-mcp.json`) and on every port a `.grant` file names (the
last port moves when a second backend on the same stores finds it taken), so the CLI's configured URL still
answers. It is bound before adoption and served after it: a call made during the boot waits, and is never told 401. A journal written with tools has a
`<id>.grant` file beside it (mode 0600): the bearer's hash, the grant's role and scope, and the run's id, lease
token and owner flag, the endpoint port; no bearer. It is written before the spawn. Adoption checks the file names this journal's execution and conversation, the
pid is alive and not recycled (`find_process`: a process younger than its journal is a stranger) and the deadline has not passed, then `GrantStore::revive`s it. The grant is revoked when the turn
is told to end (Stop, deadline), when its process is found dead, and at settle; the files go with the journal.
The runner holds the adopted run before its first claim (the gate renews held runs before it expires any), renews
at once, and settles the run from the turn's output replayed through the live fold: success, its own error, Stop
or deadline; `process_exit` only for a turn this backend saw alive that left no completion. A turn that died WITH
its backend (`Adopted::Lost`) is not settled: its lease is let go, and the claim gate resumes its request once. A turn from a build before sealing has no
grant file and is adopted as before (busy, then `interrupted`). Replaces the 2026-09 decision that an adopted
turn's grant and lease die with the old backend "visibly".
A Buddy turn never fails for a busy seat: the seat is reserved before the run is marked executed, and a busy one
defers the run (`defer_run`, Pattern: thread-seat-busy) and wakes the runner when it frees.
**Here:** `turns.rs` (`Seal`, `scan_journals`, `follow_adopted`), `conversations.rs` (`adopt_executions`,
`reserve_buddy_seat`), `buddies_runner.rs` (`drive_adopted`, `await_seat`), `buddies_mcp.rs` (`bind_endpoint`,
`GrantStore::revive`). Incident 2026-12-15 (Astra seat d32b84f0): dead URL, `lease_expired` on a live turn, four
replies failed "is running a turn". Guard: `crates/unleashd-server/tests/execution_adoption.rs`.

## persisted-state-machine
**Smell:** one thing's truth is spread over several stores (an in-memory flag, a file, a DB row) that are
updated one after another, so a crash between two writes leaves them disagreeing, and recovery code guesses
which one to believe.
**Pattern:** the thing has ONE persisted state, a sum type. One pure transition function (a thin dispatcher
over a phase × event table, one straight-line handler per cell) returns the next state and the side effects
it licenses. The state is written to disk BEFORE any of those effects runs, and every effect is idempotent,
so a crash at any point resumes from a state that explains it, and recovery redoes the effects. Recovery reads
only that state (plus facts it can observe, like process liveness). An exhaustive small-scope checker injects
a crash at every step, and a mutation check proves it catches a broken rule.
**Here:** `server/src/turns/execution-state.ts` (`Phase = running | stopping(intent) | abandoned |
ended(outcome) | settled`, `TRANSITIONS`, `ADOPTIONS`, `GRANTS`, `applyStep`). The phase lives in the
execution's journal directory (`phase.json`, beside agent-cli's `pid`/`exit.json`; written by
`turns/executions.ts`). `TurnRunner` runs the effects (`EFFECTS`), and boot adoption
(`lifecycle/adopt-executions.ts`) reads the phase and restores grants before the Buddy MCP endpoint attaches to
its relay ([hold-through-outage](#hold-through-outage)).
History: P1 review, 2026-10-01. In 2a, a stop revoked the grant in memory only, so a backend killed inside the
3 s kill grace left a turn the next backend adopted as live, with its tools back. In 2b, the journal was
removed before the run settle landed, so a finished run recovered as interrupted.
Decision: `agent_notes/2026-10-03_p1-single-execution-state-decision.md`.
Guards: `server/test/execution-crash-checker.test.ts` (every crash point, and the mutation check), plus the
real-backend tests in `server/test/execution-adoption.test.ts`: "a Stop survives a backend crash inside the
kill grace", "a timeout survives…" and "a crash between the drain and the run settle".

## hold-through-outage
**Smell:** a client that outlives its server, calling it over a transport that turns "server restarting" into an
immediate error (connection refused, 503), with delivery left to whoever reads the error and decides to retry.
**Pattern:** a small relay that outlives the server owns the address the client was given. It accepts the
call and holds it until a server is attached, then forwards it unchanged. It gives up before the client's own
timeout, with an error that says the call was not delivered. The server attaches over a connection it holds open
for its lifetime, so the relay knows the moment the server dies (the kernel closes the socket, even on SIGKILL)
and never forwards to a stale port. A forward that fails before the response starts is resent, which is safe
only because every write carries an idempotency key ([idempotency-keys](#idempotency-keys)). Authority stays with
the server: the relay passes credentials through and never interprets them.
**Here:** `server/relay/buddy-mcp-relay.mjs` (plain node, spawned detached so a terminal's Ctrl+C does not end it;
`HOLD_MS` = 55 s) and `server/src/buddies/mcp-relay.ts` (find or start the relay, attach, re-attach).
`startMcpEndpoint` in `buddies/mcp.ts` serves on an internal port and attaches after boot has restored adopted
grants. The stable port and attach key are in `<data dir>/buddy-mcp.json`.
History: Ctrl+C proof case 4 (2026-10-01): a Buddy call made during an outage got ECONNREFUSED and was lost,
because neither claude nor codex retries a refused connection or a 503. Both wait on a held request, and claude
gives up at 60 s. Measurements and the alternatives that lost: `agent_notes/2026-10-05_outage-tool-delivery.md`.
Guards: `server/test/ctrl-c-adoption.test.ts`, the three outage cases (lands once and its replay creates nothing;
over the hold, a clear error at ~55 s; a Stopped turn's held call gets 401). All three fail on 3a21efd.

## fix-guards
**Smell:** a fixed slowdown or bug quietly comes back.
**Pattern:** every fix leaves three things:
1. a 1–3 line reason comment (what broke, the measured cost, the guard's name);
2. a regression test that fails on the bad pattern itself;
3. runtime visibility. The event-loop stall monitor records any stall of 100 ms or more, with its cause.
**Here:** `server/src/observability/event-loop-stall.ts`; the "reconcile tick never scans a table" query-plan test;
the crate's query-plan guard; Buddy sigils render in a worker (`sigil/client.ts`, guard
`client/test/sigil-off-main-thread.test.ts`: 12 inline renders blocked "Loading thread…" 0.6–3.5 s). For visual regressions the guard is the screenshot compare loop:
`pnpm screenshots` before, `pnpm screenshots --baseline <run>` after, which exits non-zero when any screen's
changed pixels exceed `--threshold` (`tools/lib/screenshot-compare.mjs`; masks in `tools/lib/headless-chrome.mjs`).

## reader-pool
**Smell:** every crate call locks one `Mutex<Store>`, so reads queue behind each other and behind writes
(30 parallel thread reads plus runner writes: 10 ms requests took 300 ms - 6 s).
**Pattern:** one writer connection plus a small pool of SQLITE_OPEN_READ_ONLY connections on the same WAL
file, all owned by the addon (store-descriptor-isolation still holds). `Database::write` hands a closure
`&mut Store`, `Database::read` hands `&Store`; every mutating method takes `&mut self`, so a read cannot
write by construction (and the pooled connections refuse raw writes). A method that records anything
(read markers, leases, steering takes) is `&mut self` and goes to the writer; a read that must agree with a
following write belongs inside one `write`. No long-lived read transaction: each call sees every commit made
before it started.
**Here:** `crates/unleashd-buddies/src/pool.rs`, lanes chosen in `node.rs` (`read` / `write`).
Guard: `crates/unleashd-buddies/tests/pool.rs` (`reads_proceed_while_the_writer_is_held`).

## lazy-runtimes
**Smell:** boot builds a runtime per stored record (8,176 on 2026-10-23, ~4-5 s, growing with data), because
readers ask the runtime map synchronously and read a cold record as "absent", then replay the create.
**Pattern:** a stored record IS the conversation; its runtime is a cache built on first use. Every by-id
reader awaits `runtimeBuilder.materialize(id)` (registered, else built from the record, one build per id).
A sync reader may only ask "does the record exist"; "absent" never means "re-create" (the replay rebuilds
the seat from the CALLER's config, which moves with the owner's pick, and conflicts with the stored
fingerprint). Boot builds only what runs or has no other row: pinned ids (queued inputs, live runs), adoption
targets, and records with no list row (this includes a pending first message). A runtime that has not started
a session also materializes its fork source (`chatForkSource` reads it synchronously).
**Here:** `ingest/runtimes.ts` (`needsRuntime`, fork source in `build`), `buddy-conversation-slots.ts`
`openConversation`, `buddy-creation-service` `openBranch`, `creation-service` `createOrReuse` (materialize
BEFORE `createOrReplay`: after it every id has a record), the runner host in `server.ts`, WS `create_conversation`.
Sync map reads that remain are correct on a cold id: the list overlay (the list serves the row), stop (a cold
runtime runs nothing), onBuddyArchived (no queue or turn to clear).
Guards: `server/test/lazy-buddy-runtimes.test.ts`, `server/test/ingest-history.test.ts`.

## debounced-change-feed
**Smell:** every post, read mark and "replying" change pushed its own `channel_changed` frame, and each frame
refetched every mounted thread in every channel (2026-10-23 threads request storm: K unread cards = K waves of 30+
thread GETs).
**Pattern:** fold a burst into ONE frame per channel (250 ms, like `buddies_changed`) that names the thread roots the
burst touched (`'all'` absorbs everything, lists union). Clients refresh only the roots a push names.
**Here:** `server/src/buddies/channel-change-feed.ts` (timer labelled `timer channel-change-feed`);
client side `invalidateChannelResources(channelId, threads)` in `client/src/atoms/resources.ts`.
Guards: `server/test/channel-change-feed.test.ts`, `client/test/threads-request-storm.test.ts`.

## batched-reads
**Smell:** N mounted components each fire their own request for a per-id read (each Threads card's composer fetched the
full `/posts/:id/thread`, a 0.09-1.7 s seat scan, on mount).
**Pattern:** one batcher per read kind: every id asked for inside a short window (`SEATS_BATCH_MS` 10 ms for seats,
`READ_BATCH_MS` 50 ms for read marks) goes out as ONE request of at most N ids, and each id keeps its own cache key so a
later invalidation refreshes only that id.
**Here:** `client/src/components/buddies/channel-data.ts` (`SEATS_BATCH_MS`, `READ_BATCH_MS`), served by
`threads/seats?roots=`. Guard: `client/test/threads-request-storm.test.ts`.

## async-liveness
**Smell:** a status check that spawns a process synchronously on the event loop. `isOwnWrapper` ran
`execFileSync('ps')` on every liveness check, once per second per execution: 74% of the server main thread sat in
`SyncProcessRunner::Spawn` (2026-10-23). The boot agent audit did the same with eight serial `which` spawns.
**Pattern:** establish identity ONCE (pid + start time, cached), answer liveness with `process.kill(pid, 0)`, and
re-verify cached identities with ONE async batched `ps` (`verifyExecutions`). Boot lookups use the async twin
(`resolveBinaryAsync`) in parallel and never block startup. No `execFileSync` / `spawnSync` on the server loop.
**Here:** `vendor/agent-cli-tool/src/journal.ts` (`verifyExecutions`; its server caller, the 1 s Buddy Oompa
poll, was retired 2026-11-03), `server/src/audit.ts`, `vendor/agent-cli-tool/src/resolve.ts`.
Guards: `vendor/agent-cli-tool/test/journal-no-sync-spawn.test.ts`, journal.test.ts "liveness never spawns synchronously".

## background-integrity-check
**Smell:** `PRAGMA quick_check` ran serially before the HTTP listener: 1.3 s over a 198 MB store + 45 MB WAL, for a
diagnostics-only journal (2026-10-23 boot profile).
**Pattern:** open usable immediately; a background thread checks a separate read-only connection and, on damage,
swaps a fresh store in under the writer's lock and moves the old files into `corrupt-<unix secs>/`. Because the
quarantine can now land AFTER open, the server polls the cheap `quarantined` getter for a few minutes and logs
`journal_quarantined` when it appears. Authoritative stores (records, buddies) are never auto-replaced.
**Here:** `crates/unleashd-ingest/src/attempts.rs` (`open_fast`, `check_and_replace`),
`server/src/observability/turn-attempt-journal.ts` (`watchBackgroundCheck`).
Guard: `torn_store_is_replaced_after_a_background_check`.

## boot-scans
**Smell:** a boot read that is "one query" but drags a big column through the page cache. `Writer::known()` read every
`source` row, each carrying a fold checkpoint of up to 64 KB (1.6 s cold on 11k sources); `recoverable` filtered
`turn_attempt` by state with no index and read every ~20 KB snapshot (~1 s, 10k rows); `mergedCount` paged 20k messages
through napi to hash them in JS, one queued call per record (2026-10-23).
**Pattern:** boot reads are covered by a narrow index (`source_known`, `turn_attempt_open`: additive
`CREATE INDEX IF NOT EXISTS`, no schema bump, built on the first start after upgrade, ignored by an older build), and a
derived number is computed where the rows live (`Ingest.mergedCounts`: ONE call for all groups, fanned over read-only
connections). Nothing per-record crosses napi at boot.
**Here:** `crates/unleashd-ingest/src/store.rs` (`KNOWN`, `merged_count`), `attempts.rs` (`turn_attempt_open`), `node.rs`
(`merged_counts`), `server/src/ingest/history.ts`, `conversation-list.ts` boot. Sub-phases in boot.jsonl:
`ingest_scan`, `ingest_list_build`. Guards: `reading_every_stamp_never_touches_the_checkpoint_pages`,
`merged_count_counts_an_inherited_prefix_once`, `indexed_latest_and_same_timestamp_retention`, and the TS parity test
in `server/test/ingest-history.test.ts`.

## fix-the-core
**Smell:** a subsystem that gets a new guard for every incident. The event-sourced expeditions ledger reached 8.5k lines
of server code, each incident adding a state, a reconciler or a "just in case" check (a stuck lease, a lost branch, a
half-made crew), until no one could say what a record meant. Every fix was right and the whole was wrong (2026-11-01).
**Pattern:** ask what single model makes the incident impossible, and rewrite to it. The lean rewrite is about 1.6k
lines: one record per expedition, a serialized `step`, typed results for every git/Cambium call, one thin dispatcher per
variant. Shared workspace and branch safety is not re-implemented per feature: it lives in Cambium 0.6 (`remove --safe`
snapshots dirty work to a salvage ref, `archive` tags and verifies before it deletes), and oompa and Buddies both call it.
A later incident is then one more typed refusal in the owner of the rule (launch preflight, retire archiving), not a
branch added to the loop.
**Here:** `server/src/expedition/`: one log replays the plan, while `turns/run-turn.ts`
owns turn identity, adoption and cancellation. Git worktrees still use Cambium's safe removal.
Guards: `server/test/expedition-backend.test.ts`, `expedition-small.test.ts`, and `run-turn.test.ts`.
History: the retry-loop host was replaced by the keyed kernel, which was replaced on 2026-11-12
because it duplicated the turn runtime. No code reads either retired store.
