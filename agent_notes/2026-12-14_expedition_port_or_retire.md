# Expeditions after the Rust cutover: port or retire (decision note, 2026-12-14)

Status: decision for the owner. Nothing was ported or deleted. Facts below were read from source at
origin/main 013343e (plus this branch); the standalone CLI was not run live for this note.

## What still works today

- `bin/expedition.mjs` -> `server/src/expedition/{cli,engine,call,exec,author}.ts` (2.4k lines) is a
  standalone host: `run | status | abort | rewrite | answer | stop`, a per-run `ctl.sock` Unix socket
  that is both the runner lock and the RPC channel, runs under `~/.expedition/runs`. It needs no
  server (agents go through agent-cli). Tests: `server/test/expedition{,-call}.test.ts`, the
  example/brief checks, and `pnpm probe:expeditions`.
- The Rust Buddy tool `expedition` (`crates/unleashd-server/src/buddies_mcp.rs`, "expedition" section)
  shells out to that CLI: `list`, `status` (read, filtered to the caller's workspace) and, for the
  run's manager Buddy only, `continue`, `stop`, `rewrite`, `abort`. `continue`/`rewrite` leave the CLI
  hosting the run and report its pid and log.
- Owner-side answers work from a terminal (`expedition answer <id> <key> <value>`).

## What is dead

- Owner routes `POST /api/buddies/expeditions/{launch, :id/answer, :id/discussion, :id/abort}` and
  `GET .../expeditions[/:id[/graph]]` (Node `server/src/expedition/buddies.ts`, deleted in 1f40427).
  No Rust route, no caller: `shared/src/buddy-api.ts` already says so.
- Buddy `propose` (type-loads the plan, posts the owner's Launch card): refused with "unavailable".
  The tool description is still sent on every Buddy turn and spends tokens on actions a Buddy
  cannot use end to end (the card, the owner's approval).
- No client view: no proposal card, rail or run view (AGENTS.md still names
  `client/src/components/buddies/Expedition*.tsx`; they do not exist). `x.ask`/`x.checkin` cannot
  reach the owner in the app, only through the CLI.
- Leftovers that only made sense with the host: `shared/src/expedition.ts` (58 lines of proposal and
  view types, exported from `index.ts`, no consumer), `expedition*` post kinds in `channel-data.ts`,
  `host_command` deliveries in `unleashd-buddies/src/deliveries.rs`.

## Cost of each option

Port (in-app expeditions again):
- Plans are TypeScript loaded at run time, so the engine cannot become Rust without an embedded JS
  runtime. The honest port keeps the Node CLI as the host and puts Rust in front of it:
  5 owner routes proxying `ctl.sock`/run folders, the crew conversations and discussion channel the
  old host created through the server's own API, propose (check the plan, post the card), plus the
  proposal card, rail and run view in both client shells (see the old components in git history
  before 1f40427). Rough size: 500-700 Rust lines, 1,000+ client lines, the probes rerun, and a
  Node runtime stays a hard dependency of the app, which the cutover set out to remove.
- Risk: two writers of run state (host and server) was the source of the old lock/outbox rewrites
  (8811bda).

Retire (from the app):
- Delete the Buddy tool entry (shorter per-turn description), `propose`/refusal code, the
  `host_command` and expedition post-kind leftovers, `shared/src/expedition.ts`, the AGENTS.md rows.
  About 150 Rust lines, 60 shared lines, a few client strings. No data loss: runs live in
  `~/.expedition/runs`.
- Then choose separately: keep `bin/expedition.mjs` + `server/src/expedition` as a standalone
  terminal tool (zero cost, it works today), or delete it too (about 5,500 lines with docs, tests,
  probes). Deleting loses the only way to run a multi-agent plan.

## Recommendation

Retire the in-app surface now; keep the standalone CLI until the owner says it is unused.
Reasons: nobody can launch, approve or watch an expedition inside the app today, so the Buddy tool
advertises a workflow it cannot complete and costs tokens every turn; a port needs Node back as a
host plus a large client build for a feature with no current user path; the CLI already covers
launch, answer and stop. Port later only on a concrete need ("the owner wants launch cards in the
app"), as thin proxies to the CLI, not as an engine port.
