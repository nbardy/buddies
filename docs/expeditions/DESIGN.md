# Expeditions

> **Self-modifying agent swarms.**
>
> Claude-Workflow-style TypeScript orchestration across every harness (`claude`, `codex`, `gemini`) — where you, a Buddy, or a reflection script can **modify the workflow DAG while it is running** without losing settled or matching in-flight work.

![Expeditions architecture: self-modifying agent swarms](architecture.svg)

## Core Setup

An Expedition is a plain TypeScript file (`*.workflow.ts`) that runs **in-process** inside the runner (`await import(planFile)` via `AsyncLocalStorage` and a `node:module` hook for `'expedition'` and `'zod'`). Because control flow is ordinary `async`/`await` JavaScript/TypeScript, you write branches, loops, fan-outs, and barrierless pipelines directly — while every agent turn and host command executes in an isolated OS process and ephemeral `cambium` git worktree.

### 1. One-Import Authoring API (`author.ts`)

```ts
import { agent, cmd, file, parallel, pipeline, workflow } from 'expedition';
import { z } from 'zod';

export default workflow({
  goal: 'Split core crate across lanes, verify, and integrate',
  budget: { hours: 6 }, // time-only by default; usd is optional
  pools: { codex: 6, claude: 2, build: 1 },
  contextFiles: ['AGENTS.md'],
  async run() {
    const plan = await agent('survey', {
      by: 'claude:claude-opus-5-5:high',
      reads: ['crates/core/'],
      brief: 'Identify independent seams to split along.',
      returns: z.object({ seams: z.array(z.string()) }),
    });

    // Barrierless pipeline: each lane verifies as soon as its own code lands.
    const landed = await pipeline(
      ['alpha', 'beta', 'gamma'],
      (lane) =>
        agent(`code/${lane}`, {
          by: 'codex:gpt-6.3-astra:high',
          mode: 'code-only',
          brief: file(`briefs/${lane}.md`), // hashed into stepKey; edits take effect on rewrite
          reads: [plan],
          retries: 2,
        }),
      (code, lane) =>
        agent(`verify/${lane}`, {
          by: 'codex:gpt-6.3-astra:high',
          mode: 'verify',
          on: code,
          brief: 'Build, run lane tests, fix failures, and commit.',
          judge: { check: 'cargo test -p core --quiet' },
        })
    );

    const merged = await agent('integrate', {
      by: 'claude:claude-opus-5-5:high',
      mode: 'verify',
      reads: landed.filter((h) => h !== undefined),
      brief: 'Merge every READS commit onto your branch and make the suite green.',
    });
    await cmd('test', 'cargo test --workspace --quiet', { on: merged, locks: ['build'] });
    return merged;
  },
});
```

Core primitives:
- **`agent(key, spec)` / `agent.try(...)`**: Runs a concrete multi-harness seat (`claude:*`, `codex:*`, `gemini:*`) with Zod-validated `returns`, explicit capability `mode` (`read` | `write` | `code-only` | `verify`), optional `thread` session continuity (reusing one worktree + harness session across turns), opt-in subagent `agents`, and an optional detached `judge` (`{ check }` shell command or opposite-model `{ review, by }` reading the exact commit + diff).
- **`cmd(key, text, opts)` / `cmd.try(...)`**: Runs a shell-free, scrubbed-env host command against a detached checkout of `on` (or base).
- **`parallel(...)` & `pipeline(items, ...stages)`**: Native concurrent fan-out and barrierless per-item pipelines where an aborted or failed branch drops out without blocking siblings.
- **`ask(q)` / `confirm(q)`**: Persists typed owner questions (`text` | `confirm`) and pauses only the awaiting branch until answered.
- **`file(path)`**: References an external brief or review rubric file whose SHA-256 is folded into the step's content hash.

### 2. Live Mid-Flight DAG Rewriting (`engine.ts`, `ctl.sock`)

Every step is content-addressed by `stepHash(call, briefSha, contextSha, judgeSha, inputs)` and its settled receipt is written to `cache/<hash>.json`. Each run exposes a single-writer Unix domain socket (`ctl.sock`, `<1 ms` RPC; hashed under `/tmp` when `EXPEDITION_HOME` exceeds macOS's 104-byte `sun_path` cap).

While the swarm is running, a Buddy, the owner, or an external reflection loop reads `state.json` (`expedition status <id> --json`), edits `plan.expedition.ts` (or a referenced `file()` brief), and sends `expedition rewrite <id> plan.v2.ts`. The engine archives `plans/v(N+1).expedition.ts`, increments `version`, re-evaluates `run()`, and reconciles against the live graph:

1. **Settled & unchanged (`cache/<hash>.json` hit)** → replayed instantaneously at **$0**; no agent re-runs.
2. **In-flight & unchanged (`r.active.get(hash)`)** → **joined in place** (`live.version = evalVersion`); the running agent continues uninterrupted.
3. **Dropped (`a.version < ver`)** → **surgically aborted** via `AbortController` + `cancelTurn`.
4. **New or modified** (added lane, changed model, edited brief/context file) → **dispatched immediately** against the latest upstream refs.

Reflection lives **outside** the engine (or inline inside `run()`): any model, Buddy, or script can poll `expedition status <id> --json` and issue `expedition abort`, `expedition rewrite`, `expedition pause`, or `expedition answer`.

### 3. Multi-Harness Isolation, Recovery & Shared Board (`call.ts`, `exec.ts`, `cli.ts`)

- **Unified multi-harness runtime (`@nbardy/agent-cli`)**: Dispatches `claude`, `codex`, and `gemini` through `executeCommand` / `attachExecution` with a per-turn `journalDir` (`turns/<hash>/journal`). `SIGINT`, crashes, or restarts detach cleanly; `expedition run --id <id>` adopts live OS processes and replays cached steps.
- **Ephemeral `cambium` worktrees & salvage recovery**: Every write turn receives its own linked git worktree, private `$TMPDIR`, and scoped worktree git metadata. On timeout or error, uncommitted work is committed to `refs/expedition-salvage/<tk>` and surfaced as `salvageCommit` so a follow-up step can resume via `baseCommit`.
- **Pools, `flock`, and `agent-build`**: Concurrency is enforced per provider (`pools: { claude, codex, gemini, ... }`) and per named lock via cross-process `perl` `flock` files (`$EXPEDITION_LOCK_DIR`, `$EXPEDITION_HOME/.locks`, or `~/.expedition/locks`). Only explicit local Mac locks (`'build'`, `'local-build'`, `'local-gpu'` for exclusive `--gpu`, and `'local-gpu-share'` for shared `--gpu-share`, adding `--heavy` when combined with build) wrap host commands in `agent-build`; `'gpu'`, `'cloud-gpu'`, `'rtx'`, `'compile'`, `'sim'`, `'gallery'`, etc. stay pure `flock` locks so remote/cloud GPU and custom steps never block on local Mac slots. Wrapped calls clamp `--max-minutes` to `<HOME>/.config/agent-build/policy.json` (passing `'expedition command'` as the required reason) and use an ephemeral per-command `HOME` paired with a persistent `<os.tmpdir()>/expedition-tmp` `TMPDIR` so background daemons like `sccache` survive across steps.
- **Shared MCP Board (`expedition-<id>`)**: When hosted under `unleashd-server` with loopback MCP bound, each worker turn leases an ephemeral `buddy-<uuid>` grant on an isolated `expedition-<id>` channel so concurrent agents can post hypotheses/results and read sibling updates. Non-terminal `pause` preserves the channel, DAG cache, and pending questions until `resume`.

## Module Map (6 TypeScript Files + Rust Projection)

| File | Responsibility |
|---|---|
| `server/src/expedition/author.ts` | Flat authoring API: `workflow`, `agent`, `cmd`, `parallel`, barrierless `pipeline`, `ask`, `confirm`, `file`, `StepError`, `mode: 'read' \| 'write' \| 'code-only' \| 'verify'` |
| `server/src/expedition/engine.ts` | Single-run in-process runner (`cache/<hash>.json`, atomic `state.json`, `events.jsonl`): budget/deadline admission, retries, surgical `abort`, `pause`/`resume`, live `rewrite` (reuses cache, joins matching in-flight work, cancels dropped steps), crash recovery |
| `server/src/expedition/call.ts` | Turn execution: `cambium` write checkouts, checkout-only `out.files` containment verification, thread-pinned lanes, `salvageCommit` recovery, base-pinned static `reads`, materialized `Held` commit checkouts + diffs (`READS:`), detached exact-commit `judge` (`check` / opposite-model `review`), canonical `priceUsd`, `capabilitiesOf`, `withBoardPrompt` / `withBoardCapabilities`, `releaseRun` |
| `server/src/expedition/exec.ts` | Proven final-JSON extraction, shell-free scrubbed-env commands (ephemeral `HOME`, persistent `TMPDIR`) + local `agent-build` wrapping (`build`/`local-build`/`local-gpu`/`local-gpu-share` with policy `--max-minutes` clamping; `'gpu'`/`'cloud-gpu'`/`'rtx'`/`'compile'`/`'sim'`/`'gallery'` stay pure flock locks), scrubbed git + `resolveBase`, abortable `memoryLocks` and `perl` `flockLocks` |
| `server/src/expedition/cli.ts` + `bin/expedition.mjs` | Standalone runner over `@nbardy/agent-cli` (`executeCommand` / `attachExecution` with journaled detach & adoption), board lease client, and CLI (`run`, `check`, `status`, `pause`, `resume`, `abort`, `rewrite`, `answer`, `stop`) |
| `server/src/expedition/propose.ts` + `dry-run.mjs` | `expedition check`: snapshot a plan, load it inside a `node --permission` + socket-blocked child, resolve its start, dry-run `run()` to list its first wave |
| `crates/unleashd-server/src/expedition.rs` | Zero-process Rust reader over run folders (`GET /api/expeditions`, `GET /api/expeditions/:id`), owner REST actions (`approve`, `decline`, `answer`, `pause`, `resume`, `chat`), and Buddy MCP bridge |

## Run Folder Layout & Standalone CLI

Run home defaults to `$EXPEDITION_HOME ?? ~/.expedition/runs/<id>/`:

```text
~/.expedition/runs/<id>/
  ctl.sock                 # single-writer lock + <1 ms Unix RPC (falls back to /tmp/exp-<h>.sock if path >= 100B)
  state.json               # atomic-rename live snapshot (steps, spend, questions, threads, versions)
  events.jsonl             # append-only lifecycle audit log
  plan.expedition.ts       # current editable plan source
  plans/v1..vN.expedition.ts # immutable version archive for every rewrite
  cache/<hash>.json        # content-addressed settled receipts
  turns/<hash>/journal/    # @nbardy/agent-cli PID + event journal for detach & adoption
  base/ & work/            # detached base tree + ephemeral cambium worktrees
```

Commands:

```bash
expedition run plan.workflow.ts [--id X] [--detach] [--json]
expedition run --id X --proposal <dir>            # start an approved proposal: its snapshot, base, workspace
expedition check plan.ts --repo R --out <dir> [--at base]  # validate + snapshot + first wave; starts nothing
expedition run --id X                             # resume / re-attach to journaled turns
expedition status [id] [--json]                   # file-only (no lock, no process scan)
expedition pause <id> [--why text] [--cleanup-worktrees]
expedition resume <id> [--detach] [--why text]
expedition abort <id> <stepKey> [--why text]      # kill one branch without holding siblings
expedition rewrite <id> plan.v2.ts [--why text]   # live DAG rewrite (cache reuse + in-flight join + drop abort)
expedition answer <id> <questionKey> <value>
expedition stop <id> [--keep-worktrees]
```

## Owner View & Persistent Buddy Chat

The server reads run folders itself (`crates/unleashd-server/src/expedition.rs`): `GET /api/expeditions`
(list) and `GET /api/expeditions/:id` parse `state.json` in Rust, cached by size and mtime, so a poll costs
one directory listing and a `stat` per run and spawns no process (the Activity panel used to start `node`
twice per open panel every 10 s). The Rust projection is the twin of `viewOfState` in `engine.ts`, which
stays the CLI's own `status`; the e2e contract seeds run folders and checks the server's rows against the
client's schema. Actions still go through the CLI: `POST /api/expeditions/:id/answer {key, value}` runs
`expedition answer`, and the question's kind decides the type (a text answer that spells `true` stays text).
The client (web and native iOS/macOS) shows a run at `/expeditions/:id` and lists unfinished runs in the
workspace Activity panel. A standalone run has workspace `local`; the panel places it in the workspace whose
folder holds its repo, or the main checkout of the git worktree it ran in (`mainRepo`, read from the
worktree's `.git` file).

Every expedition's detail (the workspace view, `/expeditions`, the chip's modal, both shells, and native mobile)
has a chat with the Buddy that answers for it: its manager, or, for a run started from the CLI (no manager),
a Buddy of the workspace the owner picks, who may read and act on the run (pause, resume, continue, rewrite,
stop, abort; unapproved proposals stay owner-only and managed runs stay strictly manager-only). The owner's
first message calls `POST /api/expeditions/:id/chat {buddyId?}`, which posts one root in the owner's DM with
that Buddy (the brief: the run's id, folder and tool actions; an `expedition:<id>` chip; no mention, so it
wakes nobody) and records the thread in `<home>/.chats/<id>.json`, beside the runs so it never races the
host's `state.json`. The row carries it as `chat`, the owner's message is a reply that wakes the Buddy, and
the same thread serves every later visit, a restart, a finished run and a proposal that became its run.

A step's `conversationId` is the harness session id of its turn (the `session.started` event), which is the
id the owner's list gives that transcript, so the modal links it once the list holds it.

## Proposals: A Buddy Proposes, Only the Owner Starts

The Buddy tool's `propose {file, at?: 'base'}` runs `expedition check` (loads the plan, resolves its start,
dry-runs `run()` with a dispatcher that records the calls it makes before it first waits: the first wave),
snapshots the file under `<home>/.proposals/<id>/` with `proposal.json`, and posts an `expedition:<id>` chip
in the channel (thread) the Buddy was working in, or a DM with the owner. The tool's result carries
`buddyExpedition: {id}`, which the transcript turns into the same chip in the Buddy's own conversation
(`content.rs` `receipt_parts`, part `expedition`). The id is a hash of the plan, the workspace and the start,
so proposing the same plan again is the same proposal and the same card. Nothing runs.

`POST /api/expeditions/:id/approve {hash}` (owner gate; refused where Buddy execution is disabled) starts
`expedition run --id <id> --proposal <dir>`: the snapshot, the base and the workspace the owner saw. The
body names the plan's hash, and the host re-hashes the snapshot at launch, so a plan changed after the
proposal is refused (`plan_changed`, 409), not started. Approvals are serialised and the run folder is the
record, so a double click or a retry answers with the one run. `POST .../decline` is final for that plan.
While a proposal is open the row has `status: 'proposed'` and `proposal: {hash, preview}`; once the run
exists the same id is the run's row, so the chip shows live progress.

`check` loads the plan and dry-runs `run()` before the owner decides, so it does that in a child
(`dry-run.mjs`) under node's permission model: reads only this install and the snapshot's folder, no file
writes, no processes, no inherited environment, killed after 20 s. A plan that throws before its first
wait is an issue for the Buddy, not a proposal. Node's model does not cover the network, so the
child refuses every socket itself before it loads the plan. Approval also
re-reads the file the Buddy proposed: edited since (or the snapshot edited) is `plan_changed`; a deleted
file runs the snapshot. The tool's `continue`, `rewrite`, `stop` and `abort` refuse a proposal.

Deciding wakes nobody: the Buddy sees the result through `status`.

## Authoring Rules (Zero-Hold Discipline & Gotchas)

- **Time-only budget by default:** `budget.usd` is optional; default to `budget: { hours: 24 }` (or e.g. `budget: { hours: 8 }`). Spend is still tracked via canonical provider pricing; set `usd` only when enforcing a hard dollar cap.
- **Current models only:** Use `gemini:gemini-4-neon:high`, `gemini:gemini-helium:high`, and `codex:gpt-6.3-astra:high` / `ultra` (or current Claude seats) — never `gpt-6.1-sol`.
- **`Result<T>` uses `r.t`, never `r.ok`:** `agent.try()` / `cmd.try()` return `{ t: 'passed' | 'failed', out, ref }` | `{ t: 'cancelled', partial }` | `{ t: 'errored', why, salvageCommit? }` | `{ t: 'refused', reason }`. Narrow on `r.t === 'passed' || r.t === 'failed'` (or `r.t === 'cancelled'` → `r.partial`) before passing into `reads`, and use `r.salvageCommit` via `baseCommit` when resuming an errored checkout step.
- **Shell-free `cmd()`:** `argv()` rejects shell syntax (`&&`, `|`, `;`, `>`, `<`, `$VAR`, backticks, globs, newlines). Invoke a single binary with direct flags or a checked-in helper script for multi-step commands.
- **`out.files` containment is checkout-only:** On checkout/write turns (`mode: 'write' | 'code-only' | 'verify'`), every string entry in an array `out.files` must resolve via `realpath` to an existing regular file inside the turn worktree (non-array `files` / non-string entries are ignored). On `mode: 'read'` turns, the `out.files` filesystem check is skipped completely so schemas may list directories or proposed new paths.
- **Local vs. pure `flock` locks, `--max-minutes`, and `TMPDIR`:** Reserve `'build'`, `'local-build'`, `'local-gpu'` (exclusive `--gpu`), and `'local-gpu-share'` (shared `--gpu-share`, safe when host policy pauses exclusive GPU) for local Mac commands that must enter `agent-build` (which clamps `--max-minutes` to `<HOME>/.config/agent-build/policy.json` and passes `'expedition command'` as the required reason). Use pure `flock` locks (`'cloud-gpu'`, `'rtx'`, `'gpu'`, `'compile'`, `'sim'`, `'gallery'`, etc.) for remote/cloud GPUs and custom concurrency pools, and use `cmd.try` instead of LLM launch votes or operational `throw new Error(...)` holds on transient infra. Commands receive an ephemeral `HOME` (`expedition-check-*`) and a persistent `TMPDIR` (`<os.tmpdir()>/expedition-tmp`) so background daemons such as `sccache` never crash with `ENOENT`.
- **Pin a clean base ref & live rewrite / re-attach:** Set `base: 'origin/main'` (or a concrete branch/tag/SHA) in `workflow({ ... })` so runs do not inherit a dirty or feature-branch `HEAD` when `origin/HEAD` is unset (`base` is locked at launch). Modify live DAGs with `expedition rewrite <id> <plan.ts>`, and re-attach/adopt journaled turns with `expedition run --id <id>` (omitting the plan file path; use `expedition resume <id>` for `paused` runs). See [expeditions/README.md](../../expeditions/README.md#authoring-gotchas--quick-reference) for examples and quick-reference tables.

## Prior Art & Lineage

Expeditions synthesizes lessons from two prior open-source projects by [@nbardy](https://github.com/nbardy):

- **[AI-OS](https://github.com/nbardy/AI-OS)** — lean, code-first agentic macros (judge-in-the-loop, TDD workflows, test-time search, and human approval gates) instead of monolithic frameworks.
- **[oompa](https://github.com/nbardy/oompa)** (*Oompa Loompas*) — multi-harness parallel worker swarms in ephemeral `cambium` git worktrees with separate reviewer models, salvage refs, and append-only event logs; its swarm runner directly evolved into Buddies Expeditions (see also [research/prior-art.md](research/prior-art.md)).

## Verification

- `pnpm test:server expedition-call expedition`
- `pnpm test:client` (`client/test/expeditions-view.test.tsx`)
- `cargo test --manifest-path crates/Cargo.toml -p unleashd-server expedition`
- `mobile/scripts/build-ios.sh --filter ExpeditionsStoreTests`
- `pnpm probe:expeditions --harness all` (real CLI conformance probes)
- Examples: [examples/standalone/01-split-first.workflow.ts](examples/standalone/01-split-first.workflow.ts), [examples/standalone/02-research-review.workflow.ts](examples/standalone/02-research-review.workflow.ts), and [examples/README.md](examples/README.md)
