# Error journal and bounded autonomous triage

> **Node era.** The server is now the native Rust `unleashd-server` (cutover 1f40427, which deleted
> the Node implementation). The Rust server keeps its own error journal behind
> `GET /api/diagnostics/errors` (`crates/unleashd-server/src/http_core.rs`), so `pnpm errors:list`
> still works. Sections below that describe Node files (`console.error` capture, `uncaughtException`
> monitor, `backend-exits`, event-loop stalls, perf telemetry) describe code that no longer exists;
> they are kept as the record of the incidents and of what the Rust server has not yet replaced.
> The Rust server journals every `tracing::error!` event (the `ErrorFeed` layer in
> `error_journal.rs`; its fields are folded into the message, so `conversation=<uuid>` fills the
> context), and folds the journal files on a background thread at boot (phase
> `error_journal_fold`). Until that fold lands, the list answers with `"loading": true` and holds
> only this boot's errors.

Unleashd persists server `console.error` and `console.warn` calls after observability startup, plus
high-signal browser and React failures, to `<data-dir>/observability/errors.jsonl`. The data directory
is `UNLEASHD_DATA_DIR` when configured and otherwise defaults to `~/.agent-viewer`. Uncaught server
exceptions are captured through `uncaughtExceptionMonitor` without changing Node's crash behavior.

Operational catch boundaries must log the original error at `error` or `warn` level before they
recover, return a degraded result, or send a 5xx response. This includes top-level HTTP handlers,
Buddy execution and settlement, background review, and durable state/cache failures. Expected
control flow stays quiet: validation/authorization failures, cancellation, absent optional files,
racy file deletion, and intentionally tolerated malformed third-party transcript lines are not
journal events.

Each occurrence records its severity, inferred component, bounded message, stack trace, server boot
ID, timestamp and recognized conversation/attempt identifiers. Arbitrary objects are not serialized.
Common bearer credentials and token, secret, password, authorization and API-key assignments are
redacted. Files are mode `0600`, rotate at 5 MiB and retain four rotated files by default.

The client reports uncaught browser errors, unhandled promise rejections, React error-boundary
failures, and React root failures through an authenticated same-origin endpoint. Reports contain a
bounded message, stack, source and pathname only; arbitrary rejection objects are not serialized.
Duplicate delivery paths are suppressed briefly, each page sends at most five reports per minute,
and the server accepts at most twenty reports per minute per remote address. Expected UI validation,
WebSocket reconnects, caught request failures and general `console.warn`/`console.error` output are
deliberately not forwarded.

When the React boundary catches, the crash screen names the crash: the thrown message renders under
the heading and the full message plus stack (including the React component stack) sits behind a
`<details>` disclosure with a Copy button. Both come from `describeClientError`, the same
canonicalization the report uses, so the screen and `pnpm errors:list` show identical text. Keep it
that way — the boundary state used to be `{ failed: boolean }`, which discarded the error and left
`ReferenceError: useComposerSubmission is not defined` (2026-09-20, a half-applied HMR edit)
indistinguishable from every other crash without leaving the broken app. Guarded by
`client/test/client-error-fallback.test.tsx`.

Memory-review failures include a bounded CLI diagnostic summary: harness/model, provider session,
exit reason/code/signal, elapsed time, observed tool names/counts and tool-error count, the last
4,000 characters of stderr and 1,000 of the reviewer report. Credentials are redacted, including
the attempt's own grant token. No tool arguments, tool outputs or input transcript are included.
The existing memory-review receipt retains its bounded error; `pnpm errors:list` exposes the fuller
failure and stack. A successful process exit does not prove that memory tools ran: on 2026-10-03
the locally installed Codex fork was missing `codex-code-mode-host`, but still exited 0 after
reporting the tool host unavailable. Required MCP startup probes reached the endpoint independently
and could not detect the missing CLI host. Guard: the no-memory-reads test in `buddies-v2.test.ts`.

## Backend crashes

A dying backend cannot journal its own death. The Node-era dev runner appended every exit to
`<data-dir>/observability/backend-exits.jsonl` and the next Node backend journaled it (2026-09-30:
a SIGBUS during a drain was logged as a finished drain). The Rust-era runner
(`tools/watch-server.mjs`) restarts the server on a rebuilt binary or a crash and logs each exit
to the dev console only; nothing writes or reads `backend-exits.jsonl` any more. `pnpm start` runs
no dev runner, so it records nothing either.

## Event-loop stalls (Node era, deleted with the Node server)

Any pause of the server's event loop of 100 ms or more is journaled as a `warn` with component
`event-loop` (`server/src/observability/event-loop-stall.ts`). Detection is
`perf_hooks.monitorEventLoopDelay` at 10 ms resolution, read by a 100 ms check. The message gives
the stall duration and the last noted activity: `GET /api/...` for HTTP requests, `ws <type>` for
WebSocket commands, and `timer buddy-scheduler` / `timer session-poll` for the known timers. The
activity is also stored as `context.route`. Treat the label as the prime suspect, not proof: a stall
in a later async continuation is attributed to whatever was noted last. A new hot timer or request
path should call `noteActivity(label)` at its top. The call is two variable writes. Each label
writes at most one occurrence a minute, and the next occurrence summarizes the repeats. Measured
cost: about 21 ns per `noteActivity` and 0.23% of one core while idle.

Volatile UUIDs, numeric values and stack locations are normalized into a stable fingerprint. Repeats
increment one group's count. Acknowledgement hides the group from the default unresolved view; a
later occurrence automatically reopens it.

## Inspect and acknowledge

From the repository:

```sh
pnpm errors:list
pnpm errors:list --all --limit=20
pnpm errors:list --ack=<fingerprint> --note='Fixed by <commit or test evidence>'
```

The authenticated local API exposes the same state:

- `GET /api/diagnostics/errors?status=unresolved&limit=100`
- `GET /api/diagnostics/errors?status=all&since=<ISO timestamp>`
- `POST /api/diagnostics/errors/client` with a bounded client failure payload
- `POST /api/diagnostics/errors/:fingerprint/acknowledge` with `{ "note": "..." }`

## Autonomous review contract

A recurring Buddy automation may inspect the journal and repair one unresolved group per run. It
must reproduce the failure, inspect current Tasks and repository state, make only local in-scope
changes, run focused tests plus the relevant typecheck, and acknowledge the group with concrete
evidence. It must leave uncertain or non-reproducible groups unresolved and record the blocker on the
Task. Deployment, external actions, destructive Git operations and widening permissions remain
outside this workflow.

The automation reuses existing Buddy execution, Tasks and source files. Enabling its schedule and
background admission remains an explicit owner-controlled operation.

## Performance telemetry (Node era: `server/src/observability/perf*.ts`, deleted in 1f40427)

`pnpm perf:audit` and `pnpm perf:profile` were removed with it; only the dev supervisor's `boot.jsonl` (`tools/boot-phases.mjs`) is still written.

Separate from the error journal, and never fed back into it: small JSONL files under
`<data-dir>/observability/perf/`, mode `0600`, rotated at 5 MiB x 4 like the journal. Writes are fire-and-forget on
one queue, and a failed write goes to stderr (not `console.error`, which the journal captures).

- `perf-log.ts`: storage, rotation, `perfBootId()` (the supervisor's `UNLEASHD_BOOT_ID`, so supervisor and backend
  phases share one boot).
- `perf.ts`: `bootPhase` / `timeBootPhase(Async)` (boot.jsonl, phase names are short and stable: `initialize`,
  `error_journal`, `ingest_start`, `mcp_endpoint`, `recovery`, `adoption`, `listen`, `mark_ready`, `runner_start`, ...),
  `routeLatencyMiddleware` (routes.jsonl: per-minute p50/p90/max per normalized route, mounted right after the auth
  gate and flushed at shutdown).
- `event-loop-stall.ts`: every stall of 100 ms or more also lands in `stalls.jsonl` (the journal keeps one per label
  per minute). Labels live in AsyncLocalStorage: `labelled(name, fn)` (every recurring timer, each HTTP request) and
  `noteActivity(name)` (WS commands, watcher callbacks) name the work AND the async work it starts. Every labelled
  synchronous slice of 100 ms or more is remembered (promise continuations are timed through `v8.promiseHooks`), and
  the stall takes its label: `timer example-poll` for the tick's own body, `timer example-poll (async)` for an awaited
  continuation of it, `unlabelled` for work started under no label or in an untimed non-promise callback (a stream
  event, an fs callback). Name those with `labelled`.
  Each stall row has a `kind`: `busy` (the process burned at least 10% of the stall in CPU) or `descheduled` (it did not run: machine sleep or CPU starvation). Only busy stalls are profiled and journaled, and `perf:audit` counts descheduled ones separately; before 2026-11-03 macOS DarkWake cycles showed up as 15-minute stalls blamed on `timer oompa-poll`.
- `cpu-profiler.ts`: the one owner of the V8 profiler. It samples continuously at 10 ms and rotates every 30 s; a
  window that held a busy stall of `UNLEASHD_STALL_PROFILE_MS` (default 500) or more is saved into `profiles/` as
  `stall-<ms>ms-<label>-<window start>.cpuprofile` and indexed in `profiles.jsonl` (its stalls, sample count and
  `rotateMs`, what rotating cost the main thread); other windows are dropped. At most 50 files / 256 MiB, oldest deleted
  first. `UNLEASHD_CONTINUOUS_PROFILE=0` turns it off (`tools/test-server.mjs` does, for every unit). Until 2026-11-03
  profiles were captured after the stall ended and sampled only the idle aftermath. Rotation starts the next titled
  profile (`inspector.console.profile`) before ending the last, so V8's profiler never stops: a stop + start rebuilds
  its code map, which cost 55-594 ms per rotation in a real backend, against 0.75-3.2 ms now (330 ms once at boot).
- `server/src/http/debug-profile-routes.ts`: gated `POST /api/debug/profile?ms=` (`pnpm perf:profile`): one more
  titled profile in the same session, beside the continuous window (10 ms sampling, no handoff, no collision).

Read them with `pnpm perf:audit` (`tools/perf-audit.ts`), which writes `output/perf-audit/<ts>.md` and lists each
stall profile with its stalls and top self-time functions. Never add boot
work without a boot phase.

