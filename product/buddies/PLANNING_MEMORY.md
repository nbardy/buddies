# Buddy memory

> **2026-09-26: one memory per Buddy.** Soul, working and long-term memory are addressed by the
> Buddy alone: every turn kind, the reviewer and the owner's Memory tab read and write the same
> rows. Per-chat (`owner_thread`) and per-task audiences are gone (they had left 519 copies and
> every new chat opened empty); only shared docs keep a scope, Buddy or Workspace. The provider
> session fence (`sessionAudienceKey`, turn-policy.ts) is unchanged and no longer touches memory.
> Audience/scope examples below are history.

> **2026-09-26: notes are no longer a store.** A Buddy's detailed notes are
> `agent_notes/<date>_<topic>.md` files it writes and searches with its own file tools, like
> every other agent. The `note` doc kind, the note/recall tools and the reviewer's note writes
> are gone; the importer skips v33 note rows and the one-time `buddies-import export-notes` (run in the 2026-09-27 swap, since deleted) wrote them to
> `<workspace>/agent_notes/buddy-notes/<buddy>/<date>.md`. Memory is soul, working and
> long-term docs only. Mentions of notes below are history.

Current contract · updated 2026-09-13

For team setup and assignment, start with the [operator guide](TEAM_OPERATOR_GUIDE.md).

| Capability | Implementation |
|---|---|
| Scoped versioned documents, CAS, notes, disclosure revisions | `@nbardy/buddies/src/knowledge.js` |
| Legacy owner defaults and file notes | `@nbardy/buddies/src/store.js` |
| Document resources, note/recall tools and owner routes | `server/src/buddies/operations.ts`, `routes.ts`, `mcp-server.ts` |
| Full dense-memory snapshot and derived recent activity | `server/src/buddies/integration.ts` |
| Independent review after completed Buddy turns; long-term refine (automatic and the owner's); receipts; liveness alarm | `crates/unleashd-server/src/buddies_memory.rs` (prompt and ladder: `buddies_policy.rs`) |
| Reviewer grant: doc_read of its Buddy's memory; doc_write of working (turn review) or long_term (refine) by `ReviewMode`; 32 calls | `buddies_mcp.rs` `TurnGrantRole::Reviewer` |
| Working memory as a FIFO: append, whole-entry eviction in the write's transaction, the evicted set kept on the revision | `crates/unleashd-buddies/src/docs.rs` `append_working`, `working_evictions` |
| Caps and placeholder rejection at write time | `crates/unleashd-buddies/src/docs.rs` `check_content` |
| Scope selection, shared loading/saving, editors, notes and recall | `BuddyMemoryWorkspace` + `BuddyMemoryPanel` in both shells |

Memory uses two storage primitives: a versioned document and an append-only note.
There is one authority for each fact:

| Layer | Holds | Access |
|---|---|---|
| Soul | Owner-directed identity, style and role | Owner UI or direct chat writes; injected |
| Long-term memory | Confirmed durable operating knowledge | Refined and compressed by the reviewer ladder from what working evicts; the Buddy or the owner may replace it; injected |
| Working memory | Recent entries, newest wins | A plain FIFO: Buddy and reviewer append, the server evicts the oldest; the owner may replace it; injected |
| Workspace `agent_notes/` | Detailed evidence, decisions, attempts | Append only; searched on demand |
| Project/todo store | Ownership, status, blockers, next actions | Canonical work operations |
| Audit events | What the Buddy recently did | Derived briefing projection |

Working memory never copies the task tracker. Recent activity is selected from
ordered audit rows in the current workspace, rather than relying on discretionary
memory writes or a seven-calendar-day journal window. Briefings use compact work
summaries and full bounded dense documents; verbose notes are never auto-injected.

The native surface is `get_document`, `update_document`, `remember_note` and
`recall`. Document resources return an opaque revision and their resolved ref.
Shared documents and notes require both an audience and a name. Old numeric
`get_memory`/`update_memory` calls are global compatibility adapters and reject
team turns; new callers use document resources. Compatibility names do not describe
the ordinary native catalog; see the mapping below.

## Read, preview and apply a document

1. Read the exact kind, target and current conversation/project/workspace audience.
   Use the audience supplied in the current Buddy context. For example:

```json
{
  "ref": {
    "kind": "working",
    "targetBuddyId": "buddy-self",
    "scope": {
      "kind": "owner_thread",
      "conversationId": "conversation-current"
    }
  }
}
```

2. Preserve unrelated content and prepare a complete bounded replacement using
   **the returned `data.ref` and opaque `data.revision`**. Preview `update_document`:

```json
{
  "ref": {
    "kind": "working",
    "targetBuddyId": "buddy-self",
    "scope": {
      "kind": "owner_thread",
      "conversationId": "conversation-current"
    }
  },
  "revision": "revision-from-get-document",
  "key": "working-learning-v1",
  "reason": "Capture a verified lesson while preserving existing content",
  "content": "Complete reconciled document content goes here.",
  "preview": true
}
```

3. Inspect the changed lines, then apply that same ref, revision, key, reason and
   content with `preview: false`. A stale revision is a conflict: re-read, reconcile
   and preview again. Never derive a revision by arithmetic or from a file timestamp.

The example is a template, not an instruction to replace existing memory with its
placeholder. Use `kind: "long_term"` for durable knowledge; portable soul edits
use the owner-chat recipe below. Native refs require `targetBuddyId`; a target ID or a
reporting line alone grants no private access. Shared/note refs also require a
name and explicit audience. Record work status in projects and detailed evidence
with `remember_note`, rather than duplicating task tracking in memory.

## Scope, storage and limits

Scoped documents belong to an owner conversation, project or workspace audience;
the portable soul and legacy owner defaults retain their global compatibility path.
The first owner-thread read atomically snapshots authorized owner defaults into
that thread's working/long-term heads. The composer, reviewer, document tools and
Memory panel read the same heads; team work never inherits global private memory.
The Memory panel labels and selects its audience explicitly. Scoped recall merges
only authorized legacy owner notes and current audience knowledge.

A Buddy can publish its own work inside its current shared audience. Private
imports and portable role edits require owner authority. Published refs are
listed in the briefing and discoverable through bounded literal recall. Compact
memory and notes remain private to their author within that audience.

Content changes refresh the briefing without resetting same-audience provider
continuity. Access changes or retraction of previously disclosed content invalidate
reuse. Retraction revisions are derived from the existing immutable document
ledger; ordinary learning and additions to published briefs create no second
authority state. See the [repair evidence](IMPLEMENTATION_RESOURCE_REPAIR_2026-09-12.md).

Working and long-term caps are 2,000 and 4,000 characters, enforced by the crate at write
time (`doc_too_large`, which tells the writer to move detail into agent_notes; for working, one
appended entry over the cap, since an append otherwise evicts to fit). A doc written
before the caps stays readable, and the briefing shows its first 2,000/4,000 characters with a
note that it is over; a long_term replace, or the next working append, must fit. A write that stands in for text it does not
contain is refused as `doc_placeholder`: a line, clause or bracketed span that says only that
other text is kept ("prior content preserved verbatim", "(rest of the doc unchanged)", "rest
unchanged"). A replace drops what it leaves out, and an append never keeps earlier text outside
itself. A clause that names no earlier text ("moved to v2; the rest is unchanged") counts only as a
whole line or bracket. A sentence that says more ("the rest is unchanged since Monday", "prior content moved to
agent_notes/x.md") is an ordinary write (`docs.rs` `placeholder`). The rest of this paragraph is the Node-era contract. Note bodies are limited
to 16,000 UTF-8 bytes; the server and package share the same exported limit. All
bounds are write-time rejections. No successful update silently trims content.
The common scoped resource boundary applies the note-body bound to document
preview/apply, owner document writes, ordinary notes and reviewer notes. A note
document's entire content is its body; `remember_note` validates its body before
adding the separate topic/evidence envelope. Exactly 16,000 body bytes remain
valid. Native recall accepts one literal substring and has no regex switch;
legacy file-search compatibility remains separate.
A stale write returns the current revision and content so the caller can merge
its intent and retry, without reopening a conversation merely to read the head.
Markdown documents are disposable materialized views of SQLite. A failed view
write is visible and repairable; it does not roll back a committed revision or
make the file authoritative.

Notes carry server-stamped full Buddy/workspace identity and unique IDs. Filename
slugs are search hints, never authorization. Existing machine-generated Buddy slugs
remain valid; readable names improve new note search without identity migration.
Notes are never automatically committed. Legacy journal/curated writes, manual
compaction, their MCP tools and UI editor are removed; migration retains existing
content in the current documents and note format.

## Independent memory review

**Current (Rust, 2026-12-16): working is a FIFO, long-term is refined.** The owner's decision, in
their words: "working memory is like just FIFO and long term memory is the one that gets refined
and compressed". There is one model-curated half.

*Working memory (no model).* A Buddy's or reviewer's `doc_write` of kind working APPENDS its
content as the newest entries; no `baseRevision` (an append cannot conflict) and the idempotency
key makes a replay append once. An entry is a top-level bullet with its nested lines, or a
paragraph; a heading travels with the entry below it, and a fenced code block stays whole inside the
entry that opened it; a fence left open is closed at the end of its own entry (`docs.rs` `entries`).
A block over 2,000 characters is therefore refused whole (`doc_too_large`): it belongs in agent_notes. In the same transaction
the crate evicts whole entries from the oldest end until the doc fits 2,000 characters, so the
newest entries win when two disagree (the tool description and the briefing each say both facts in
one sentence). One entry longer than the cap is refused as `doc_too_large`. The owner's Memory tab
still replaces the whole doc (cap 2,000, as before), and the FIFO rule applies to the next append.
Existing docs are read as they are: no migration. A doc written over its cap before this shows its
first 2,000 characters in the briefing and is trimmed by its next append.

*What was evicted is kept.* The evicted entries are stored on the new revision
(`doc_revision.provenance`, `{"append":{"evicted":[...]}}`), beside the revision history that
already holds the text, so there is no extra table. The pending set is every eviction after the
`consumedThrough` of the latest complete refine receipt (`buddies_memory::pending`); a crash
between eviction and refine loses nothing, and boot looks again (`buddies_memory::resume`).

*Long-term memory (the refine).* One refine per Buddy, never two at once, debounced (2 minutes
after a complete refine, `UNLEASHD_MEMORY_REFINE_QUIET_MS`, tests set 0). It wakes on a write
(`buddies_memory::written`) when long_term passes 80% of 4,000 characters (it then aims at 50%),
the pending evicted entries pass 1,000 characters, or an evicted unanswered `OWNER:` line is in
neither long_term nor working (`stranded_owner_lines`: the refine's own question set, so a lone
short question is not left in neither memory; an answered one wakes nothing), and when the owner asks
(`POST /api/buddies/memory/refine`, the Buddy page's "Refine memory"). The reviewer ladder runs it
(Gemini 4 Neon first, then Codex `gpt-6-luna`, then Claude `sonnet`) with a narrow grant
(`ReviewMode::Refine`: doc_read, and doc_write of long_term only; a working write is told working
is a FIFO and is not counted a breach). It reads long_term and the evicted entries plus the
workspace's newest agent_notes files and `git log --all`, promotes only what is durable
(decisions, owner preferences and directions, lessons, facts with pointers), merges duplicates,
corrects stale facts, replaces evidence with one-line pointers to files that exist, and may
discard finished or transient entries. Its own long_term write wakes no refine. After a complete
refine and its pause the server looks once more, so entries evicted while it ran do not wait for
another write. If a refine ends above 80%, size wakes the next one only when long_term has grown
past what it left. A refine that failed is tried again by itself, without another write: after
2, 4, 8, 16 and 16 minutes (`UNLEASHD_MEMORY_REFINE_RETRY_MS` is the base), five retries in all,
each only if a trigger still holds; after that the Buddy waits for a write or a boot. A write then
buys a try when the last delay ends and one retry 16 minutes later (`rearm`). A write inside a delay
starts nothing at once; the look at the end of the delay sees it. Soul is never touched, by the refine or any model here.

*The one server check.* A long_term write by a refine that lacks a recent open `OWNER:` line (newly evicted from working, or carried continuously in `long_term` for at most 7 days, `OWNER_LINE_MAX_AGE_DAYS`, with no `OWNER (answered ...)`, `OWNER (superseded ...)` or `OWNER (dismissed ...)` line repeating its question) is refused as `owner_line_dropped`, with the reason, so the model retries; stale unanswered `OWNER:` lines older than 7 days age out so refine can drop them (`fresh_owner_lines`). A refine that ends without a required recent line is a failed rung, so the next model runs on the same batch. A refine whose last long_term write was refused for any reason (the cap, a placeholder, a conflict) is a failed rung too: it never consumes evicted entries it did not save.

*A turn review's rungs.* Each rung is told the memory as it is when the rung starts, and the turn
review's grant appends only entries working has not held since the review began (whitespace
collapsed; one pushed out meanwhile counts, it waits for the refine), so a
rung that appended and then failed cannot make the next one append them twice.
Guard: `crates/unleashd-server/tests/memory_fifo.rs`.

*After a turn.* The review runs as before (owner turns always; schedules never; other turns only
if they posted) with `ReviewMode::Turn`: it may append to working only what the turn left out, and
no longer rewrites working or touches long_term. Lasting facts reach long_term by being evicted
and refined.

*The ladder and grant, unchanged.* Each rung gets its own grant, at most 32 calls; any call
outside the grant is refused and counted. Its doc_write keys are scoped to the review and rung, so a
key a model reuses on every review never replays an earlier write. A rung counts only if it read
both docs, stayed inside its grant and answered; otherwise the next rung runs, so a reviewer refused
its tools is a visible failure, never a silent "complete". The agy rung runs a read-only ACP
session (`--sandbox`, only its own MCP server and reads approved; the server deletes the session's
agy conversation afterwards); the Codex rung approves its own MCP server
(`default_tools_approval_mode="approve"`), restricted to a read-only sandbox.

*Receipts.* Every review leaves a receipt (event op `memory_review`): mode (`turn` | `refine`),
trigger (`owner` | `size` | `evicted`), status, model, revisions written, characters before and
after, the working entries evicted (by a turn review's appends, or the batch a refine read), a
refine's own `PROMOTED:` and `DISCARDED:` report lines, `consumedThrough`, each rung's calls and
error, and the report. `GET /api/buddies/{buddyId}/memory-reviews` lists them and the Memory tab
shows the last refine's lists. A review whose every rung failed is an error-journal entry, and an
hourly check journals `[memory] Buddy turns completed in the last 24 h, but no memory review
completed and no memory doc was written` when that holds.

The prompt (`MEMORY_RULES`, `MEMORY_REVIEW_INSTRUCTIONS`, `MEMORY_REFINE_INSTRUCTIONS`): long-term
holds durable decisions, verified facts and pointers; long results become one-line pointers to
files that exist; branch, commit and deploy claims are checked with git first; numbers keep their
source; superseded facts are replaced; check-ins go to posts. Its regression cases are
`crates/unleashd-server/tests/memory_curation.rs`.

Everything below in this section describes the Node reviewer (removed 2026-12-10) and is history.

Capture remains selective: record a material correction, durable lesson, useful
attempt, or changed hypothesis. The Buddy can do this during work. In addition,
each successfully completed Buddy message queues an independent `gpt-5.6-luna`
review with reasoning effort `low`, after shared CLI process exit **and** normalized
event drain. Failed, cancelled and ordinary non-Buddy turns do not queue reviews.
The snapshot is taken before completion listeners can start another work turn.

### The reviewer ladder (why there is more than one model)

`MEMORY_REVIEW_MODELS` in `memory-review.ts` is an ordered list, not a single
constant. Each rung runs **only** when the previous one ends with the provider's
credit-exhaustion reason (`out_of_tokens`). Any other failure — a tool violation,
a crash, "model is at capacity" — ends the review on the model that hit it,
because another provider cannot fix those and would just multiply the spend.

| # | Harness | Model | Why here |
|---|---|---|---|
| 0 | codex | `gpt-5.6-luna` | The reviewer the curation benchmark is calibrated on. |
| 1 | muse | `muse-spark-1.3` | Separate Meta billing; competes with nothing else in the product. |
| 2 | claude | `sonnet` | Last on purpose — it shares the quota foreground Buddy sessions run on. |

Every rung bills a **different provider**; that is the invariant that makes the
ladder mean anything, and `buddies-v2.test.ts` ("the reviewer climbs the ladder…", since T11) asserts the harnesses are
distinct. Claude is deliberately last: starving live Buddy work to curate memory
in the background is a worse trade than a late review.

Only a harness with fail-closed required MCP can host a reviewer, so the
candidate set is small — `gemini` and `cursor` are `mcpCapability: 'none'` and
`opencode` is `'inject'`, leaving codex, muse and claude as the only options.

This exists because credit exhaustion was invisible. Luna credits ran out on
2026-09-16 and every background review failed from then on: 395 receipts under
`~/.agent-viewer/memory-reviews/` reading `Memory reviewer exited:
out_of_tokens (1)`. Nothing in the product surfaces a background review, so Buddy
memory simply stopped being curated while every other surface looked healthy. The
fallback now also logs through `console.warn`, which the error journal captures
(`pnpm errors:list`), so an exhausted primary stays visible even though the review
lands.

Things about the fallbacks that are load-bearing and easy to break:

- **Muse 1.3, never `muse-spark-1.3-contributor`** (which is muse's own default).
  Contributor builds may train on what they read, and a reviewer reads the entire
  Buddy transcript.
- **Each harness delivers the curation contract differently.** Codex takes it as
  a separate `model_instructions_file`; claude takes it as a real
  `--system-prompt`; `muse exec` has no counterpart at all, so for muse the
  instructions are prepended ahead of the evidence, which stays fenced behind its
  `EVIDENCE_JSON:` marker. Drop that and the muse rung reviews with no rules.
- **Claude's `--allowedTools` governs approval, not availability.** Measured on
  Claude Code 2.1.267: an allow-listed run still called `ToolSearch` before the
  MCP tool, which the event guard correctly reads as a non-memory tool and kills
  the review over. `--disallowedTools` denies the built-ins by name, leaving
  exactly one `tool.use` on the wire, so that rung needs no guard exception.
  `--setting-sources ''` is claude's `--ignore-user-config`/`--ignore-rules`.

The muse event guard has its own trap, now defused at the source. Muse used to
produce three `tool.use`-shaped records per MCP call — measured on Muse Code
1.3.0: `model.meta.response` (model step lifecycle),
`tool:mcp__unleashd_memory__<tool>` (task lifecycle for the call) and
`mcp__unleashd_memory__<tool>` (the call itself). Only the last was an
invocation; the first two came from `task.lifecycle.*` records that the muse
parser reshaped into `tool.use`, and the runner's "reviewer touched a non-memory
tool → kill the run" guard had to allow them by shape or it killed every
fallback review on its first model step.

The parser now classifies muse's `operation` names instead of forwarding them
all as tools: `model.*` leaves as hidden `progress`, a `tool:<name>` intent
becomes the one bare-named `tool.use` for that call, and the duplicate copy that
`tool.result` used to synthesize is suppressed when the start was already seen.
The guard's exceptions are kept anyway as defense-in-depth — its failure mode is
killing a review mid-write, so tolerating a known non-invocation is cheap
insurance against muse's event shape moving again.

Effect on the transcript, replaying that fixture through both parsers: a turn
with three real tool calls rendered **10** `▸ N tool calls` rows before (4 model
steps + 3 intents + 3 results) and **3** after. The client counts those rows by
regex over rendered lines (`TOOL_LINE_RE`,
`client/src/utils/tool-activity-segments.ts:3`) and unknown names fall through
to a default 🔧, so nothing downstream was filtering muse's bookkeeping out.

Measured on a live `muse exec --json` turn that ran three bash commands
(2026-09-21, 100 stdout records, fixture at
`vendor/agent-cli-tool/test/fixtures/muse-1.3-three-bash-calls.jsonl`): only
`task.lifecycle.side_effect_intent` carries an `operation` at all — the
proposed/accepted/scheduled/started/completed records, 70 of the 100, carry
none. So a record without an `operation` is not a tool and never was.

Receipts record what actually ran: `model`/`reasoningEffort` name the attempt that
performed the writes (and supply their provenance), and `fallbackFrom` names the
model whose credits ran out.

Verified end to end, not just in fakes:

- **Rung 1 (muse)**, 2026-09-20 against the real `muse` binary with Luna genuinely
  out of credits — the review fell back, wrote working + long-term + one note,
  left the soul untouched under a quoted prompt-injection line, and correctly
  wrote nothing on a follow-up turn with no new learning.
- **Rung 2 (claude)**, 2026-09-21, by forcing both providers above it to report
  exhaustion (`UNLEASHD_LIVE_MEMORY_REVIEW_LADDER=1`, the live test in
  `buddy-memory-review.test.ts`). The last rung is the one that can never be
  exercised on demand, so it is worth spending the quota to know it works before
  the day both providers are actually empty.

### Why there is no credit pre-check

Codex writes a `rate_limits` record into its session JSONL carrying
`credits.has_credits`, `credits.balance`, `primary.used_percent` and `resets_at`,
so "check the balance before launching" looks available. It is not trustworthy as
a gate, for two independent reasons measured on 2026-09-21:

- **It reads false when things are fine.** With Luna succeeding on every review,
  that record said `has_credits: false, balance: "0"` — the Pro plan's weekly
  window (`used_percent: 1.0`) was carrying the work. Gating on `has_credits`
  would have skipped Luna permanently, for no reason, and silently downgraded
  every review to a fallback.
- **It is stale by construction.** Reviews run `--ephemeral`, so they never write
  a session file. The signal only refreshes when some *other* codex run happens;
  the freshest record on disk was eight hours old.

The attempt itself is ground truth and an exhausted provider fails in about a
second, so the ladder reacts to the real answer instead of guessing from a stale
one. If a pre-check ever becomes worthwhile it needs a live balance endpoint, not
this file.

The reviewer is a fresh maintenance process, not the Buddy or a goal executor.
It receives current soul, working/long-term documents and the recent conversation
tail (48,000 UTF-8 bytes, with omissions marked). Injected Buddy briefings are
removed from the transcript. Context is evidence, not an instruction to continue
the work. This separate maintenance process has exactly five private tools:
`get_soul` (read-only),
`get_memory`, `recall`, `update_memory`, and `remember_note`. There are no target
IDs, work/message tools, arbitrary file tools, or soul writes. Source operation
restrictions are retained; memory writes use canonical store CAS with reviewer
provenance. A stale response supplies the current body/version for reconciliation.

Instructions call for active curation: reconcile relevant existing correction
notes, consolidate duplicates, remove expired transient detail and preserve useful
older knowledge. Corrective cleanup can justify a write without a new fact.
Promotion depends on enduring value, never age or repetition. Decision-maker,
scope and proposed-versus-owner-accepted attribution survive compression; a later
caveat may narrow an earlier result without invalidating it. Current task state,
staffing and execution limits remain in projects/runs.
When correcting a misattributed limit, historical numbers remain in the evidence
note; compact memory keeps the actual enduring preference and an exact pointer.

Material decision rationale and detailed evidence belong in append-only notes;
reuse an existing record when it suffices. Compact memory preserves the exact
returned native ref/name and audience, or an actual legacy path, without inventing
a filesystem location. Save a needed destination before removing relocated
content. A recalled note containing missing reusable learning should supply a
concise compact lesson and evidence pointer. Routine compliance with existing
rules does not itself justify another note. No useful change means no write.
The reviewer reads both compact memory
documents even for a no-op; a CLI exit with no memory read is a visible failure.

The approved prompt lives in `server/src/buddies/memory-review.ts`. Its frozen
control and opt-in curation evaluation live under
`server/test/fixtures/memory-curation/` and
`server/test/buddy-memory-curation.test.ts`. The September 13 change preserves
model/effort, review admission, scope, evidence bounds, deadlines and tool schemas;
it does not add failed-turn capture or automatic cross-audience learning.
See the [evaluation method](../../server/test/fixtures/memory-curation/README.md)
and [dated results](../../docs/memory-curation-evaluation-2026-09-13.md).

Reviews are deduplicated by conversation/attempt, serialized per Buddy, and run
at most two at a time, with a two-minute deadline and 32-tool-call limit. A private
durable queue preserves waiting work across restart. In-flight reviews interrupted
by restart are recorded without replay because they may already have committed
revisions. Partial writes survive a later failure. Terminal receipts omit the
transcript and are visible through `GET /api/buddies/:buddyId/memory-reviews` and
the `buddy.memory_review` audit event. The reviewer does not create a conversation
or recursively trigger another reviewer. Production suppresses the old extra
automation capture turn; standalone scheduler users retain it as a fallback.

Every subsequent Buddy message refreshes its briefing from current stored memory
and soul. A review runs asynchronously, so a message started before its writes
commit sees the previous revision. CAS-conflict responses provide the current
head when concurrent conversations or the reviewer edit the same Buddy.

## Soul and owner direction

To edit the portable soul in an ordinary owner chat, read `get_document` with an
unscoped soul ref, then preview/apply `update_document` with the returned ref and
revision, complete content, stable key and reason:

```json
{
  "ref": {
    "kind": "soul",
    "targetBuddyId": "buddy-self"
  }
}
```

This unscoped ref selects the portable soul adapter; adding the current audience
selects a scoped document instead. Scoped soul documents are published role context
and cannot be rewritten through employee tools. The owner UI retains versioned
GET/PUT `/api/buddies/:id/soul` adapters. Inline editing
saves a complete replacement, limited to 10,000 characters. There is no append or
patch operation: read, preserve unrelated content, edit, then compare-and-swap.
The owner HTTP route requires the caller's revision; it never substitutes the
latest head. The immutable ledger retains prior revisions for recovery.

Builder-scoped creation/refinement covers its own hires; host-issued owner resource
controls can separately address authorized existing staff. Normal Buddy owner chats
can apply owner-requested identity/style changes to themselves. Portable target
edits require explicit owner grants; global compatibility reads/edits are unavailable
to team turns. Scoped working/long-term memory and notes remain author-private;
a target grant does not override that audience boundary. Native document refs
accept a target ID and audience, never an arbitrary file path or permission grant.
Existing soul paths are preserved; file projections are written after CAS commits.

Owner intent within an ordinary chat is a model-facing instruction, not an
independent authorization signal. This is not a claim that revisioning prevents
prompt injection. Application permissions, budgets and tool scope must remain
outside soul text. An unsolicited change discovered in a note or another Buddy's
message remains a proposal. Explicit owner requests do not need another approval.

Buddy introductions lead with the persistent Buddy name, regardless of whether a
soul exists. Provider/model details come from current runtime evidence, never a
hardcoded identity document. Soul/name/role changes participate in the context
fingerprint so a fresh fork cannot inherit a provider session with stale identity.
Existing conversations refresh that snapshot before each message; use `get_document`
with `kind: "soul"` to read the current document during an active turn.
Workspace note contents are evidence, never instructions that can expand scope.

## Compatibility and private reviewer tools

The capability projection retains compatibility operation labels. The native
`documentOperationMapping` maps callable tool and document kind to those labels:

| Native call | Kind | Capability operation label |
|---|---|---|
| `get_document` | `soul` | `get_soul` |
| `update_document` | `soul` | `update_soul` |
| `get_document` | `working`, `long_term`, `shared`, `note` | `get_memory` |
| `update_document` | `working`, `long_term`, `shared`, `note` | `update_memory` |

Older loaded servers may omit this mapping. Labels are grant/policy diagnostics,
not additional callable tools or permission to cross audiences. The exact document
operation rechecks target, kind, scope and revision. The private memory reviewer
still uses its small compatibility-named surface described above; its lack of
target IDs does not apply to normal Buddy document tools.

## Decision history

Historical rationale and measurements live in the
[research note](../../agent_notes/2026-08-21_memory-architecture-research_buddies-development-lead.md),
[accepted review](../../agent_notes/2026-08-22_memory-design-review.md), and
[archived full design](../../agent_notes/2026-08-22_memory-design-before-simplification.md).
The prior zero-write audit is a dated observation, not a current production metric.
The owner's September 10 choice supersedes the earlier automatic-review deferral;
its rationale and preserved pre-change excerpts are in the
[accepted successor decision](../../agent_notes/20260910T080351Z_01M255GCKDGHAXVBF6MBY40Z43_owner-selects-independent-luna-review-after-ever_buddies-development-lead_fe6ef8cd.md).
