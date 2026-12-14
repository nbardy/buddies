# unleashd-buddies

The lean Buddies core (DESIGN.md Part B, step D1), a Rust library the server
(`crates/unleashd-server`) links. It owns the SQLite file, the schema, `authorize` and the Buddy
functions. No second process opens the file.

## Build

```bash
cargo test --manifest-path crates/Cargo.toml -p unleashd-buddies
```

The TypeScript side reads these types from `shared/src/generated/wire.ts`, generated from
`src/types.rs` by `crates/unleashd-wire` (docs/patterns.md#one-type-source). After changing a
wire type, regenerate it: `cargo run --manifest-path crates/Cargo.toml -p unleashd-wire`.
The napi addon and its `index.d.ts` were deleted on 2026-12-14; the sections below that show
JS calls describe the Node-era API the Rust server now makes directly.

## How the server calls it

```ts
import { BuddiesCore, type Actor } from '@unleashd/buddies-core';

const core = await BuddiesCore.open(path);            // one instance per process
const me: Actor = { kind: 'buddy', id: grant.buddyId }; // or { kind: 'owner' }
const ask = await core.post(me, { kind: 'direct', members: [me, { kind: 'buddy', id: to }] }, {
  kind: 'request', body, evidence: [], key,
});
const answer = await core.answer(them, { requestId: ask.id, body: 'done', evidence: [], key: key2 });
```

- The server passes the actor from the turn's grant. It never checks permissions itself: every
  mutating function calls `authorize` internally.
- Errors reject with the message `[code] detail`. Callers should branch on the code, never on the
  text. The codes are `denied`, `not_found`, `revision_conflict`, `idempotency_conflict`,
  `invalid`, `lease_lost`, `conversation_busy`, `corrupt`, `wrong_database`, `sqlite`, `json`
  and `io`.
- Runner loop: `claimRun(leaseMs)` → start the turn → `bindRun` (when the runner opens a
  conversation) → `settleRun(outcome)`.
  - Wake the runner on enqueue and settle, and keep a slow backstop tick.
  - `dueSchedules(now)` only enqueues runs. The runner executes them like any other run.
- Sum types cross the boundary as tagged objects: `{ kind: 'buddy', id }`,
  `{ state: 'answered', answerId }`, a channel's `{ type: 'direct', members }`. The d.ts spells
  out every variant.

## API

| Area | Functions |
|---|---|
| Authorization | `authorize(actor, op, subject)` → `Allowed \| Denied{reason}`. Rules: owner always; `admin` owner only; `create_channel` any active buddy; `post` and `read_channel` on a channel: any active buddy for public and task channels, members only for direct ones; everything else self or a transitive manager (walks `buddy.manager_id`) |
| Posts | Everything is a post in a channel. A channel is `public{name, purpose}`, `direct{members}` (one per member set; the owner is a member like a buddy) or `task{taskId}`<br>`post(actor, ChannelRef, PostInput)`: `ChannelRef` is `id \| direct{members} \| task{taskId}`; a direct or task channel is created on first use. A `request` needs a direct channel: it sets `request: awaiting` and queues a `post` run for each buddy among the other members<br>`answer(actor, {requestId, body, evidence, fromConversationId?, key})`: one transaction inserts the answer (a reply post in the request's thread) and flips the request to `answered{answerId}`; the asker's subscription delivers it<br>**Delivery** (`src/deliveries.rs`, docs/patterns.md#route-at-send): a `thread_read` row is a reader's mark and, with `conversation_id`, the conversation subscribed to the thread (one per Buddy and thread, last writer wins). Posting in a DM thread, being opened for a request, or `followThread` subscribes (posting in a public or task thread does not; every other Buddy that posted there gets a gate-bound delivery with no conversation); every post by someone else there queues a `deliver` run for it in the post's transaction; `PostInput.mentions` lists Buddies the host wakes itself (skipped until step 5). Any mark advance settles the deliveries it covers `consumed`. `deliverPosts(runId)` composes the unread posts of every thread the run's conversation subscribes to; `deliveredTo(postId)`<br>`getPost`, `openChannel(actor, ChannelRef)`, `listPosts(actor, channel \| thread, before?, limit)`: newest first, keyset on `(created_at, id)`<br>`inbox(actor, workspaceId)`: requests owed to the actor, its own open requests, and its channels (public, its direct ones, any it has read) with unread counts<br>`markRead` (forward only, any channel kind), `createChannel` (public) |
| Docs | `readDoc(actor, DocRef)` → `Doc \| null`<br>`writeDoc(actor, {doc, content, baseRevision, reason, key})`: compare-and-swap; `baseRevision` 0 creates the doc; every revision is kept with its sha256<br>`listDocs(actor, buddyId, kind)`, `docRevisions(actor, docId)`<br>Scopes are `buddy \| workspace \| task \| thread` |
| Tasks | `upsertTask(actor, create \| update)`: an update is compare-and-swap on `revision`<br>Pausing, cancelling or reassigning a task bumps its `epoch` and cancels runs queued under the old epoch. A blocked task needs a `blockedReason`<br>A move is `changes.parent` (`ParentRef = top | task{id}`; the wire's `parentId: string | null`): the parent must exist in the same workspace, not be cancelled, and not be the task or one of its descendants (`invalid`); the actor needs `write_task` on the new parent's owner as well as the task's (`denied`). A pinned task moves under a parent only if the same write unpins it. A move appends to the new parent's children, keeps the epoch, and records an unkeyed `task.move` event `{from, to, revision}` beside the keyed `task.update`<br>`getTask`, `listTasks(owner \| workspace \| children)` |
| Runs | `enqueueRun(actor, {buddyId, input, …})`: idempotent on the input key<br>`RunInput` is `chat \| post \| deliver` (plus read-only `retired` history of the kinds folded into `deliver` on 2026-10-06); a chat goes through `enqueueChat` with its `body`<br>`claimRun({leaseMs, chatDeadlineMs, turnDeadlineMs})`: oldest ready run whose predecessor has finished, whose conversation is free, whose buddy is under `max_active_runs` and whose task is not paused. It first ends every run whose lease ran out: one never marked executing goes back to the queue; an executed one ends as a failed settle would (`lease_expired`; an executed request continues ONCE in its own conversation, decision G, and a second death writes its `run_failed` post). This gate is the ONE way a dead holder's run ends. The claim sets the short lease and, separately, the run's `deadline` (chat: `chatDeadlineMs`; otherwise `turnDeadlineMs`). See docs/patterns.md#lease-heartbeat<br>`renewRun(runId, leaseToken, leaseMs)`: the live holder pushes its lease forward; `lease_lost` once the gate ended the run<br>`markExecuting(runId, leaseToken)`: the holder's last call before its spawn (docs/patterns.md#durable-intake); a delivery reads its posts here<br>`recordRunModel(runId, leaseToken, model)`: a run config that names only its provider gets the default the host resolved (decision J)<br>`settleRun(runId, leaseToken, complete \| failed \| cancelled)`: a failed `post` run marks the request failed and writes a `run_failed` post in its thread, delivered to the asker<br>`retryRun(actor, runId, config?, key)`: re-enqueues a failed or cancelled run's input as the next attempt on the same input key (latest attempt only; live, complete or already-retried runs are `invalid`), optionally on another model (`config` needs self-or-manager authority), and reopens the request it answers; authority is `RetryRun` (the run's Buddy and managers, or the request's author)<br>`bindRun`, `cancelRun`, `getRun`, `listRuns(buddy \| conversation \| task \| queued)` |
| Schedules | `putSchedule(actor, ScheduleInput)`: cron plus IANA timezone, with the next slot computed on write<br>`listSchedules`<br>`dueSchedules(now)`: each due schedule fires as a post in its thread (its Task's channel or its Buddy's own DM), delivered to the conversation that took its first fire; missed slots collapse into one. `fireSchedule(actor, id)`: "Run now" |
| Events | `appendEvent(actor, {op, payload, key?})`: mutations only, idempotent per (actor, workspace, key)<br>Every core mutation records its own event<br>`listEvents(buddyId, beforeSeq, limit)` |
| Identity | `listWorkspaces`, `getBuddy`, `listBuddies(workspaceId)`, `bindConversation` |
| Team admin (owner only) | `createWorkspace({name, rootPath})` (idempotent by root path), `createBuddy`, `updateBuddy({buddyId, changes, key})`: a patch of profile, `manager` (`ManagerRef = nobody \| buddy{id}`, a reporting cycle is `[invalid]`), model, limits, `status`. Archiving cancels the buddy's queued runs |
| Ordered ids | Every new id is `<prefix>_<UUIDv7>` from one monotonic generator (`src/ids.rs`). Posts order by `post.ord` (the post's UUIDv7; a new post's id is `post_<ord>`), never by `created_at` ties; `Cursor` is `{ord}`; read cursors hold `last_ord`. Imported posts keep their v33 ids and get an `ord` issued at their source write time, in source order. A file imported before ordered ids is refused (`wrong_database`): re-import it |
| Live runs | `listRuns({kind:'live', workspaceId})` lists what a workspace runs now. There is no startup recovery (removed 2026-10-01): a run whose host died ends at the claim gate once its lease runs out, and a run an adopting host renews stays `running` |

The schema is in `src/schema.rs`: the §6 tables of 01-buddies-package.md, `channel_member`, and the optional
`conversation` table. The file header lists each deviation from §6 and its reason. There is no
version and no migration chain: `open` creates the schema in an empty file, and refuses any file
that lacks the schema's `application_id`. Additive steps run on open; the one rebuild so far is
`src/migrate.rs` (2026-10-06, the delivery model), with a pre-migration copy next to the file.

Not in this crate yet: full-text post search. A post's `conversation_id` is the conversation it was
written from (provenance). A request's answer is routed by the asker's subscription, not stored on the post (docs/patterns.md#route-at-send).
They arrive with the server rewrite (T11), when a route needs them.

## Import (done)

The one-time import and verify tools ran in the 2026-09-27 live swap and were then deleted.
Their corrected recovery source is pinned at `archive/t15-importer-93367be`
(`93367beeb3f76c08408c435e4afc53f7996e4801`), including the v34 scheduled-run fix.
The earlier release `03fc931` lacks that fix.
The procedure, counts and verification are in agent_notes/2026-09-25_lean-rewrite/T15-RUNBOOK.md.

## Tests

```bash
cargo test --manifest-path crates/Cargo.toml --no-default-features   # Rust
node --test crates/unleashd-buddies/test/node.test.mjs               # after pnpm run build
```

- `tests/core.rs`:
  - `authorize`, including channel membership;
  - one direct channel per member set, including two posters racing on separate connections;
  - answer atomicity: two answerers race and exactly one answer post lands;
  - compare-and-swap on docs and tasks;
  - the idempotency key;
  - two claimers where exactly one wins, over 25 rounds on separate connections;
  - lease expiry;
  - one run per conversation;
  - the request → answer → return loop, read cursors on a direct channel, and the failure notice;
  - epoch cancellation;
  - schedules and event pruning.
- `tests/query_plan.rs` guards query plans:
  - it traces every statement that a workload over every public function runs;
  - it fails on any plain `SCAN <table>` in `EXPLAIN QUERY PLAN`, the regression class behind
    the 2026-09-25 tick incident;
  - the one allowed scan is `listWorkspaces`, which reads the whole table by design.
- `test/node.test.mjs` loads the built `.node`, runs a request/claim/answer/settle cycle with
  tagged objects, and checks the error codes.
