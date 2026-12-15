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
| `server/src/expedition/buddies.ts` | Optional thin Buddies app shell (`EXPEDITION_TOOL`, HTTP routes, Buddy DM/wakeups) |

## Standalone CLI

Run home defaults to `$EXPEDITION_HOME ?? ~/.expedition/runs/<id>/` (one flat folder per run, single-writer Unix socket `ctl.sock` for lock + sub-millisecond RPC):

```bash
expedition run plan.workflow.ts [--id X] [--detach] [--json]
expedition run --id X                          # resume / re-attach to journaled turns
expedition status [id] [--json]                # file-only (no lock, no process scan)
expedition abort <id> <stepKey> [--why text]   # kill one branch without holding siblings
expedition rewrite <id> plan.v2.ts [--why text]
expedition answer <id> <questionKey> <value>
expedition stop <id> [--keep-worktrees]
```

Reflection lives **outside** the engine (or inline inside `run()`): any model, Buddy, or script can poll `expedition status <id> --json` and issue `expedition abort` or `expedition rewrite`.

## Owner view

`GET /api/expeditions` (list), `GET /api/expeditions/:id` and `POST /api/expeditions/:id/answer {key, value}`
(`crates/unleashd-server/src/expedition.rs`) read the same `expedition status` the Buddy tool reads and answer
through the same `expedition answer`. The client shows a run at `/expeditions/:id` and lists unfinished
runs in the workspace Activity panel. A standalone run has workspace `local`; the panel places it in the
workspace whose folder holds its repo.

## Verification

- `pnpm test:server expedition-call expedition`
- `pnpm probe:expeditions --harness all` (real CLI conformance probes)
- Examples: [examples/standalone/01-split-first.workflow.ts](examples/standalone/01-split-first.workflow.ts), [examples/standalone/02-research-review.workflow.ts](examples/standalone/02-research-review.workflow.ts)
