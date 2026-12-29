# Expeditions

Multi-harness, multi-mode Claude-Workflow-style TypeScript orchestration with live graph tracking, surgical step abort, retries, crash recovery, and mid-flight plan rewrite.

## Architecture (6 files, in-process plans, zero IPC sandbox)

Plans run **in-process** inside the runner (`await import(planFile)` via `AsyncLocalStorage` and a `node:module` import hook for `'expedition'` and `'zod'`). Agents (`claude`, `codex`, `gemini`) and host commands (`cmd`) still execute in isolated OS processes and ephemeral `cambium` git worktrees.

| File | Responsibility |
|---|---|
| `server/src/expedition/author.ts` | Flat authoring API: `workflow`, `agent`, `cmd`, `parallel`, barrierless `pipeline`, `ask`, `confirm`, `file`, `StepError`, `mode: 'read' \| 'code-only' \| 'verify'` |
| `server/src/expedition/engine.ts` | Single-run in-process runner (`cache/<hash>.json`, atomic `state.json`, `events.jsonl`): budget admission, retries, surgical `abort`, live `rewrite` (reuses cache, joins matching in-flight work, cancels dropped steps), crash recovery |
| `server/src/expedition/call.ts` | Turn execution: `cambium` write checkouts, base-pinned static `reads`, materialized `Held` commit checkouts + diffs (`READS:`), detached exact-commit `judge` (`check` / opposite-model `review`), canonical `priceUsd`, `capabilitiesOf`, `prompt`, `readAnswer`, `releaseRun` |
| `server/src/expedition/exec.ts` | Proven final-JSON extraction, shell-free scrubbed-env commands + `agent-build` wrapping, scrubbed git + `resolveBase`, abortable `memoryLocks` and `perl` `flockLocks` |
| `server/src/expedition/cli.ts` + `bin/expedition.mjs` | Standalone runner over `@nbardy/agent-cli` (`executeCommand` / `attachExecution` with journaled detach & adoption) and 6-command CLI (`run`, `status`, `abort`, `rewrite`, `answer`, `stop`) |
| `server/src/expedition/propose.ts` | `expedition check`: snapshot a plan, load it, resolve its start, dry-run `run()` to list its first wave (what a proposal shows the owner) |

## Standalone CLI

Run home defaults to `$EXPEDITION_HOME ?? ~/.expedition/runs/<id>/` (one flat folder per run, single-writer Unix socket `ctl.sock` for lock + sub-millisecond RPC):

```bash
expedition run plan.workflow.ts [--id X] [--detach] [--json]
expedition run --id X --proposal <dir>         # start an approved proposal: its snapshot, its base, its workspace
expedition check plan.ts --repo R --out <dir> [--at base]   # validate + snapshot + first wave; starts nothing
expedition run --id X                          # resume / re-attach to journaled turns
expedition status [id] [--json]                # file-only (no lock, no process scan)
expedition abort <id> <stepKey> [--why text]   # kill one branch without holding siblings
expedition rewrite <id> plan.v2.ts [--why text]
expedition answer <id> <questionKey> <value>
expedition stop <id> [--keep-worktrees]
```

Reflection lives **outside** the engine (or inline inside `run()`): any model, Buddy, or script can poll `expedition status <id> --json` and issue `expedition abort` or `expedition rewrite`.

## Owner view

The server reads run folders itself (`crates/unleashd-server/src/expedition.rs`): `GET /api/expeditions`
(list) and `GET /api/expeditions/:id` parse `state.json` in Rust, cached by size and mtime, so a poll costs
one directory listing and a `stat` per run and spawns no process (the Activity panel used to start `node`
twice per open panel every 10 s). The Rust projection is the twin of `viewOfState` in `engine.ts`, which
stays the CLI's own `status`; the e2e contract seeds run folders and checks the server's rows against the
client's schema. Actions still go through the CLI: `POST /api/expeditions/:id/answer {key, value}` runs
`expedition answer`, and the question's kind decides the type (a text answer that spells `true` stays text).
The client shows a run at `/expeditions/:id` and lists unfinished runs in the workspace Activity panel. A
standalone run has workspace `local`; the panel places it in the workspace whose folder holds its repo, or
the main checkout of the git worktree it ran in (`mainRepo`, read from the worktree's `.git` file).

Every expedition's detail (the workspace view, `/expeditions`, the chip's modal, both shells) has a chat
with the Buddy that answers for it: its manager, or, for a run started from the CLI (no manager), a Buddy
of the workspace the owner picks, who may read and act on the run (pause, resume, continue, rewrite, stop,
abort; unapproved proposals stay owner-only and managed runs stay strictly manager-only). The owner's first message calls
`POST /api/expeditions/:id/chat {buddyId?}`, which posts one root in the owner's DM with that Buddy (the
brief: the run's id, folder and tool actions; an `expedition:<id>` chip; no mention, so it wakes nobody)
and records the thread in `<home>/.chats/<id>.json`, beside the runs so it never races the host's
`state.json`. The row carries it as `chat`, the owner's message is a reply that wakes the Buddy, and the
same thread serves every later visit, a restart, a finished run and a proposal that became its run.

A step's `conversationId` is the harness session id of its turn (the `session.started` event), which is the
id the owner's list gives that transcript, so the modal links it once the list holds it.

## Proposals: a Buddy proposes, only the owner starts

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

## Verification

- `pnpm test:server expedition-call expedition`
- `pnpm probe:expeditions --harness all` (real CLI conformance probes)
- Examples: [examples/standalone/01-split-first.workflow.ts](examples/standalone/01-split-first.workflow.ts), [examples/standalone/02-research-review.workflow.ts](examples/standalone/02-research-review.workflow.ts)
