# Expeditions

One TypeScript plan runs a chain of agent turns, host commands and questions. A Buddy proposes
it; the owner launches its card. Its manager is the Buddy in `contract.leader`, with that Buddy's
normal tools and memory. The [ten examples](examples/README.md) are the authoring contract.

Open an expedition from the workspace Channels rail to chat with its manager. The first send or
attachment creates one private thread in the owner's DM with the manager and records its reference
in the expedition log. Follow-ups use the same thread after completion or a server restart.
Owner decisions appear above the composer. Attempts opens a step transcript inside the workspace.
Goal shows the full brief, and Details shows spend, budget, plan versions and the run's status reason.

The base is `origin/HEAD` after a bounded fetch (or `HEAD`, explicitly disclosed, if absent), overridden by `contract.base`; the Launch card pins its commit and reports the ref and fetch result in the launch log too.
`propose {file:'repo/path',at:'base'}` gates a temporary copy from the workspace repository's base commit and carries that exact source and hash on the card, without writing into the shared checkout.

The server runs the plan in a permission-limited child with no inherited environment, writes or
process spawning. Each call is keyed by its name and rendered inputs. A settled answer comes
from `log.jsonl`; otherwise its cap is reserved, its harness slot is acquired, and `runTurn` executes
it. Its durable key joins an adopted turn after restart. Re-evaluation supplies finished answers
from the same log after a restart or rewrite. When the plan returns, the server evaluates `done`.
The child uses native TypeScript loading, verified on Node 24; older declared Node versions
were not checked. Its permission model does not block sockets, so it is not network isolation.

A checkout gets its own branch, Git commit metadata and private temp directory. Its commit remains
when the worktree is removed. Host checks run in detached checkouts with scrubbed environments;
reviews receive the exact judged commit and diff. Answers use the proven final-message JSON
reader and schemas. Reported usage uses canonical pricing; unavailable usage charges the cap.
Manager requests use ordinary Buddy admission and conservatively charge their wake cap;
`leaderWake` sets only a dollar reservation; the normal Buddy request owns its deadline.

The folder is `<APP_DATA_DIR>/expedition-runs/<id>/`: `plan.expedition.ts`, immutable
`plans/vN.expedition.ts`, and the server-written `log.jsonl`, with inline results and per-step work
folders. The log is the only expedition store. The Buddy execution gate refuses every write on
disabled stores; their views remain readable. Owner questions have one answer route. The manager
edits the live plan file and calls `rewrite`: typecheck and dry evaluation pin the exact revision. The existing run can adopt a changed goal, rules,
completion criteria or `autoApply` after an owner confirmation. A completed run can receive a follow-up until its original deadline. Reopening always requires the owner to approve that specific revision. Stopped runs stay closed. The manager submits it once; the
owner can answer after a restart. Approval keeps the original ID, accumulated spend, base, manager,
total budget and launch-time deadline. It retires obsolete questions and replays completed calls.
Ordinary revisions inside the accepted allowance run automatically. A first wave over that allowance
shows its steps, booked and reserved amounts, and the existing ceiling in the owner's question. Dropped running
steps are cancelled. Manager wakes tell it to record lessons in its ordinary Buddy memory.

Measured source (`wc -l`, formatted); predictions are the owner's original budget. This candidate
is over the server budget and must not be represented as meeting it. No minification is used.

| Group | Prediction | Actual |
|---|---:|---:|
| author + child (including sandbox host) | 300 | 412 |
| engine | 220 | 447 |
| call + answer + worktree + command helpers | 300 | 522 |
| gates | 130 | 139 |
| manager | 70 | 23 |
| routes + tool | 200 | 145 |
| shared view/proposal | 80 | 52 |
| server + shared | **1,300 max** | **1,740** |
| client | **700 max** | 298 |
| expedition tests | **1,000 max** | 489 |

Deliberately absent: a separate run record store; versioned wire entry schemas; per-call
enforced/advisory grant reports (the card states Codex's advisory limits once); extra proposal
digests; draining or pending-approval states; a separate read-only shelf. Phase grouping is cut.
(v2 below added the ports seam, the owner-led standalone run and rewrite `keep`; the measured
table above predates v2.) Owner Stop cancels a step conversation through the ordinary turn stop path, holds a required call and wakes its manager with the cancelled result.
`x.phase` executes its body so the unchanged examples remain valid. Named `needs` resources share the same slot admission as harnesses; a waiting owner holds no slot.

The [lessons](LESSONS.md) preserve the five real runs' evidence. Proof commands:
`pnpm test:server expedition-small expedition-backend expedition-golden expedition-v2-fuzz`, then `pnpm probe:expeditions --harness all`.
The real manager is exercised through its Buddy tool in the integrated test; there is no separate
manager prompt/CLI probe. Runtime and budget limitations must be reported with the final checks.

The cost/Stop follow-up removed repeated log scans (one append/boot fold now owns the index),
the Cambium add/remove forwarding wrappers, duplicate judge checkout cleanup, repeated option/cap definitions,
and the ignored wake-minute option. It removes 22 formatted source lines; the 1,300 cap is still
missed by 440. No behavior was moved outside this count to meet the cap. Remaining blocks:

| File | Lines | Capability retained |
|---|---:|---|
| answer.ts | 56 | Final JSON extraction without accepting nested fragments of truncated answers |
| author.ts | 278 | Inferred item/output types, strict definitions, defaults, keyed promises and questions |
| call.ts | 335 | Native turn grants, exact-commit checks/reviews, pricing, file containment and safe worktree release |
| cambium.ts | 39 | Bounded async Git capture, scrubbed environment and hooks disabled |
| checks.ts | 92 | Shell-free argv, scrubbed environment, process-group cancellation and output tails |
| child.mjs | 40 | Restricted imports and exclusive host IPC authority |
| child.ts | 94 | Permission-limited plan child, execution timeout, process cleanup |
| engine.ts | 447 | Durable replay index, resource/budget admission, owner answers, completion criteria, manager rewrites |
| gates.ts | 139 | Real TypeScript check, dry evaluation, contract parsing and first-wave reservation preview |
| manager.ts | 23 | Idempotent wake through ordinary Buddy mail |
| routes.ts | 35 | Owner launch/answer and read routes behind the existing auth gate |
| tool.ts | 110 | Workspace/manager authority, proposal cards, action parsing and authoring tool description |
| shared expedition.ts | 52 | Proposal wire parsing and shared result/view types |

Owner Stop writes the cancelled receipt, ends that plan evaluation and holds at the cancelled
call, even for `.try`. The normal manager wake names the cancelled step. A rewrite dropping
work or a manager stopping a run carries the engine's aborted signal and does not trigger
another manager wake. The backend guard is `owner Stop cancels a step and wakes its manager`.

Git's bounded output (16 MiB, error on overflow) and a host check's retained stdout tail
(1 MiB, successful exit preserved) are distinct policies. They retain their native process
implementations; merging them required more code than it removed. The real-process guard in
`expedition-gates.test.ts` keeps both behaviors.

## v2: standalone runs, flat workflows, surgical control

One engine, two front ends over the same `log.jsonl`. The port set decides who leads: the app
wakes a Buddy (`leader: 'buddy:<id>'`, required there), the standalone runner has the owner
(`leader: 'owner'`, the `workflow()` default, required there). The engine's core modules load no
Buddies, turns, conversations, transport or observability code; the app injects its stall
labeller with `setLabelled`.

**CLI** (`bin/expedition.mjs`; run home `$EXPEDITION_HOME ?? ~/.expedition/runs/<id>/`):
`run <plan.ts> [--id X] [--detach]` gates, launches and stays in the foreground as the runner;
`run --id X` resumes, adopting journaled turns; SIGINT/SIGTERM detaches and leaves turns running.
`status [id] [--json]` folds the log and beat files, takes no lock and scans no process table.
`abort <id> <stepKey> [--why]`, `rewrite <id> <plan.ts> [--why]` (the command is the owner's
consent; every contract field but `repo`, `base` and `leader` may change), `answer <id> <key>
<value>` (`true`/`false` answer a confirm) and `stop <id> [--keep-worktrees]`. Only the process
holding `<id>/runner.lock` (flock) appends; every other command drops a file in the run's
`inbox/` and waits for its reply in `outbox/`.

**Flat API.** `import { agent, cmd, ask, confirm, parallel, pipeline, file, workflow } from
'expedition'`, examples in [examples/standalone/](examples/standalone/). `agent(key, {by, brief,
mode, reads, on, locks, retries, judge, returns, …})` throws `StepError` unless it passes;
`.try` returns the result. `mode` is `read` (default), `code-only` (checkout, "commit code only,
do not build") or `verify` (checkout, "build and run the checks", locks `build`). `parallel` and
`pipeline` settle every branch before returning; `pipeline` moves each item to its next stage
as soon as its own stage passes and drops an item whose step fails. Legacy `expedition()` plans
are unchanged: both compile to the same call wire, new fields are omitted when unused, and a
legacy step keeps its exact hash (guard: `expedition-golden`).

**Files are pinned per plan version.** `brief: file('briefs/x.md')` and `contextFiles` are read
from the live tree the first time a plan version references them, stored in `<run>/blobs/` and
recorded as a `pin`; their content is part of the step key. `unkeyedContext` keys by path only.
An edited brief takes effect on the next `rewrite`, never on a restart.

**Surgical control.** `abort` cancels exactly one running step: it logs the intent, aborts that
step and cancels its turn, and never holds the run, kills the plan or touches a sibling. The
owner aborts from the CLI or `POST /api/buddies/expeditions/:id/abort {key, why}`; the manager
Buddy through the tool's `abort`. Each step attempt is numbered in the log with its own run-turn
key, work folder and branch. A failure to start or reach the turn (`transport`) or an unusable
answer (`answer`) retries up to `retries` (0–5) with backoff min(30 s·2^(n−1), 5 min) inside the
budget and deadline; a transport failure past that is re-run by the next evaluation, every other
failure is final. Work a rewrite or stop drops is booked but never memoized, so restoring the
step re-runs it. Live telemetry is `work/<sid>/beat.json`, never the log; `GET …/:id/graph`
returns steps and their data edges. `reflect: {by, every}` runs an engine-owned step every
`every` minutes that may abort stuck steps or escalate to the owner.

**Locks and politeness.** `locks` name machine resources shared by every runner on the host:
flock pools under `$EXPEDITION_LOCK_DIR ?? ~/.expedition/locks`, freed by the kernel when a
runner dies. The app uses them only on its default stores, so a copied or test store never queues
behind the live runtime. A `cmd` holding `build`/`gpu` runs through `agent-build` when it is on
PATH (agent-build is then the queue; its exit 69 is a retryable queue timeout). New work starts
only at normal memory pressure with no recorded stall.

**Reads resolve at base.** A string read (`reads`, a legacy step's `reads`) resolves inside one
detached checkout of the run's base commit (`<run>/base`); a step passed in `reads` gets its exact
commit and diff. Behavior change: a read of a file that is uncommitted or absent at base used to
see the live checkout (possibly another session's branch); it is now a cost-free final error.
Commit the file or pass the step that wrote it. Legacy plans whose reads name uncommitted files
(example 02's `reports/…`) must change; re-run the read probes after changing what a turn reads.

**`continues` is a deprecated alias of `on`**: the same tree, not a resumed session (sessions key
by cwd, attempts change cwd, and a resumed session reports usage that would bill earlier turns
again). The flat API omits it; pass the earlier step in `reads` for continuity.

Guards: `expedition-v2-fuzz` checks the ten engine invariants (budget, replay, one turn per
attempt, log grammar, abort vs settle, surgical abort, rewrite vs start, retry bound, no leaks,
stop is total) after every one of 60 random actions for each of 500 seeds, including mid-flight
crashes; `EXPEDITION_FUZZ_SEED=<n>` replays a failure. `expedition-golden` pins legacy and example
hashes, gates the standalone examples, and loads the standalone core to prove the boundary.
