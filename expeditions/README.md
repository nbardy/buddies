# Expeditions

> **Self-modifying agent swarms.**
>
> Claude-Workflow-style TypeScript orchestration across every harness (`claude`, `codex`, `gemini`) — where you, a supervising Buddy, or a reflection script can **modify the workflow DAG while it is running** without losing settled or matching in-flight work.

![Expeditions architecture: self-modifying agent swarms](../docs/expeditions/architecture.svg)

## Core Setup

An Expedition is a plain TypeScript file (`*.workflow.ts`) that runs **in-process** inside the runner (`await import(planFile)` via `AsyncLocalStorage` and a `node:module` hook for `'expedition'` and `'zod'`). Control flow is ordinary `async`/`await` TypeScript — branches, loops, fan-outs, and barrierless pipelines — while every agent turn and host command executes in an isolated OS process and ephemeral `cambium` git worktree.

```ts
import { agent, cmd, file, pipeline, workflow } from 'expedition';
import { z } from 'zod';

export default workflow({
  goal: 'Split core crate across lanes, verify, and integrate',
  budget: { hours: 6 }, // time-only by default; usd is optional
  pools: { codex: 6, claude: 2, gemini: 2, build: 1 },
  contextFiles: ['AGENTS.md'],
  async run() {
    const plan = await agent('survey', {
      by: 'gemini:gemini-4-neon:high', // any step can pick any harness (claude, codex, gemini)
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

### How Live Mid-Flight DAG Rewriting Works

Every step is content-addressed by `stepHash(spec, briefSha, contextSha, judgeSha, inputs)` and its receipt is written to `cache/<hash>.json`. Each run binds a single-writer Unix socket (`ctl.sock`, `<1 ms` RPC).

While the swarm is running, a Buddy, the owner, or an external reflection script inspects `state.json` (`expedition status <id> --json`), edits `plan.expedition.ts` (or a referenced `file()` brief), and issues `expedition rewrite <id> plan.v2.ts`. The engine archives `plans/v(N+1).expedition.ts`, re-evaluates `run()`, and reconciles against the live graph:

1. **Settled & unchanged (`cache/<hash>.json` hit)** → replayed instantaneously at **$0**.
2. **In-flight & unchanged** → **joined in place** (`live.version = evalVersion`); the running agent continues uninterrupted.
3. **Dropped (`a.version < ver`)** → **surgically aborted** via `AbortController` + `cancelTurn`.
4. **New or edited** (new lane, swapped harness/model, edited brief) → **dispatched immediately**.

### Key Capabilities

- **Multi-harness seats (`@nbardy/agent-cli`)**: Mix `claude:*`, `codex:*`, and `gemini:*` freely in one DAG — e.g., Claude surveys and integrates, Codex fans out parallel lanes, and opposite-provider judges review exact commits + diffs (`judge: { review, by }`).
- **Ephemeral `cambium` worktrees & salvage recovery**: Isolated linked git worktrees per write step (`read`, `write`, `code-only`, `verify`), `thread` session continuity across turns, and automatic `refs/expedition-salvage/<tk>` (`salvageCommit`) on timeout or error.
- **Crash recovery, detach & adoption**: Every turn runs with a `journalDir` (`turns/<hash>/journal`). Detach on `SIGINT` or crash and re-attach to live OS processes via `expedition run --id <id>`.
- **Shared MCP Board (`expedition-<id>`)**: Concurrent workers lease ephemeral `buddy-<uuid>` MCP grants to post hypotheses/results and read sibling updates.
- **Proposals & Zero-Process Owner View**: Buddies propose plans through a `node --permission` + socket-blocked dry-run (`dry-run.mjs`); only the owner starts them by hash. The Rust server (`unleashd-server`) reads `state.json` directly (mtime+size cached, zero Node spawns per poll) for Web and native iOS/macOS, with a persistent owner↔Buddy chat per run.

### Quick CLI Reference

```bash
expedition run plan.workflow.ts [--id X] [--detach] [--json]
expedition run --id X [--detach]                  # re-attach / adopt journaled turns (omit plan file)
expedition status [id] [--json]
expedition rewrite <id> plan.v2.ts [--why text]   # modify DAG mid-flight
expedition abort <id> <stepKey> [--why text]      # surgical single-branch cancel
expedition pause <id> / expedition resume <id> [--detach]
expedition answer <id> <questionKey> <value>
expedition stop <id> [--keep-worktrees]
```

## Authoring Gotchas & Quick Reference

Verified against `server/src/expedition/{author,call,exec,cli}.ts`:

### 1. `Result<T>` Discriminated Union (use `r.t`, never `r.ok`)

`agent()` and `cmd()` resolve to `Passed<T>` (`{ t: 'passed', out: T, ref }`) or throw `StepError`. Their non-throwing variants `agent.try()` and `cmd.try()` return `Result<T>`, a discriminated union on **`r.t`** — there is **no `r.ok` field**:

| `r.t` | Fields | Meaning |
|---|---|---|
| `'passed'` | `out: T`, `ref: ExpeditionRef` | Succeeded (and judge passed, if configured). |
| `'failed'` | `out: T`, `ref: ExpeditionRef`, `why?: string` | Non-zero `cmd` exit or judge rejected; `out` and `ref` are still present. |
| `'cancelled'` | `partial: ExpeditionRef` | Aborted, paused, stopped, or dropped by rewrite; no `out`. |
| `'errored'` | `why: string`, `salvageCommit?: string`, `conversationId?: string` | Runtime/parse/containment error; no `out` or `ref`. |
| `'refused'` | `reason: string` | Blocked by budget (`usd`) or deadline (`hours`) cap; no `out` or `ref`. |

`reads` expects `Readable` (`Held<unknown> | ExpeditionRef | string`), so narrow on `r.t` before passing `.try()` results downstream:

```ts
import { agent, type Readable } from 'expedition';

const r = await agent.try('probe', {
  by: 'codex:gpt-6.3-astra:high',
  mode: 'write',
  brief: 'Implement prototype and commit.',
});

// Safe Readable extraction: only 'passed' | 'failed' are Held<T>; 'cancelled' exposes partial.
const evidence: Readable[] =
  r.t === 'passed' || r.t === 'failed'
    ? [r]
    : r.t === 'cancelled'
      ? [r.partial]
      : [];

// Resume uncommitted work salvaged from an errored checkout step (refs/expedition-salvage/<tk>):
const baseCommit = r.t === 'errored' ? r.salvageCommit : undefined;
```

### 2. Shell-Free `cmd()` (`argv()` forbids shell syntax)

`cmd()`, `cmd.try()`, and `judge: { check }` parse commands with `argv()` and call `spawn(bin, args)` directly — **never** through `sh -c`.

- **Rejected up front:** unquoted `|`, `&` (including `&&`), `;`, `<`, `>`, `` ` ``, `$`, `*`, `?`, `(`, `)`, `[`, `]`, and newlines throw `Commands run without shell syntax`; double-quoted `$` or `` ` `` (`$VAR`, `$(...)`, `` `...` ``) throw `Shell expansion is not supported`.
- **Supported:** single quotes, double quotes (without `$`/`` ` ``), and backslash escapes for literal arguments.
- **Pattern:** pass direct flags to a single binary (`cargo test --manifest-path crates/core/Cargo.toml --quiet`, `node scripts/eval.mjs`) or invoke a checked-in helper script (`bash scripts/check.sh`) for multi-step pipelines, redirects, globs, or env assignments.

### 3. `out.files` Schema Field Semantics

The default `returns` schema is `z.object({ summary: z.string(), files: z.array(z.string()) }).strict()`, and any custom `returns` schema with a top-level `files` array shares the same post-turn rule:

- **Checkout/write turns (`mode: 'write' | 'code-only' | 'verify'`, `checkout: true`):** Every string entry in `out.files` must be a **relative path** whose `realpath` stays inside the turn worktree (`cwd`) and resolves to an existing regular file (`stat.isFile()`). Absolute paths, `..`/symlink escapes, directories, and nonexistent files fail post-turn with `Answer file outside turn: <f>` (while preserving real turn cost). Non-array `files` values or non-string entries are safely ignored rather than throwing `TypeError`.
- **Read-only turns (`mode: 'read'`, `checkout: false`):** The `out.files` filesystem check is **skipped completely** because read turns run in an empty wrapper directory (`cwd/r/` holds materialized commits). Research/planning schemas with a `files` array can freely list directories (e.g., `crates/core/`) or proposed new file paths that do not exist yet.

### 4. Lock Names, `agent-build` Wrapping, `--max-minutes`, and `TMPDIR`

Every entry in `locks` acquires a cross-process `perl` `flock` slot capped by `pools[name] ?? 1` (lock directory: `$EXPEDITION_LOCK_DIR`, else `$EXPEDITION_HOME/.locks`, else `~/.expedition/locks`). Only explicit **local Mac** locks on `cmd()` / `cmd.try()` wrap host commands in `agent-build` (`judge: { check }` runs `command()` with no locks, so it stays unwrapped):

| Lock name | Wrapping behavior |
|---|---|
| `'build'`, `'local-build'` | Wraps `cmd()` in `agent-build` (default heavy slot, no GPU flag). (`mode: 'verify'` defaults to `locks: ['build']` for the `flock` slot.) |
| `'local-gpu'` | Wraps in `agent-build --gpu` (exclusive local GPU for timing benchmarks; takes precedence if combined with `'local-gpu-share'`). |
| `'local-gpu-share'` | Wraps in `agent-build --gpu-share` (shared local GPU; works even when host policy pauses exclusive GPU). |
| `'local-gpu'` / `'local-gpu-share'` + `'build'` / `'local-build'` | Adds `--heavy` alongside `--gpu` or `--gpu-share`. |
| `'gpu'`, `'cloud-gpu'`, `'rtx'`, `'compile'`, `'sim'`, `'gallery'`, etc. | **Pure `flock` locks** — never wrapped in `agent-build`, so cloud/remote GPU or custom locks never block on local Mac slots. |

Additional `command()` execution guarantees:

- **`--max-minutes` policy clamping:** When wrapping in `agent-build`, `exec.ts` computes `Math.max(1, Math.ceil(minutes))`, clamps it to `max_minutes` from `<HOME>/.config/agent-build/policy.json` if present (so 15–30m steps are not rejected on capped hosts), and passes `--max-minutes <N> "expedition command"` before `env ...`. The Node process timeout still honors the step's full `minutes`.
- **Scrubbed env, ephemeral `HOME`, persistent `TMPDIR`:** Commands inherit only `PATH`, `USER`, `LANG`, `LC_ALL`, and `TZ`, get an ephemeral per-command `HOME` (`<os.tmpdir()>/expedition-check-*`, removed in `finally`), and share a **persistent** `TMPDIR` (`<os.tmpdir()>/expedition-tmp`, mode `0o700`, never deleted on command exit) so long-lived daemons spawned by one step (such as `sccache`) do not inherit a deleted `TMPDIR` and fail with `ENOENT` on the next step.

### 5. Clean Base Ref (`base: 'origin/main'`) & Live Mid-Flight Rewrites

- **Pin `base` explicitly:** When `base` is omitted from `workflow({ ... })`, launch runs `git fetch origin` and resolves `refs/remotes/origin/HEAD` (falling back to the checkout's current `HEAD` if `origin/HEAD` is unset). Set `base: 'origin/main'` (or a concrete branch/tag/SHA) to avoid accidentally branching off a dirty or feature-branch `HEAD`. `base` is locked into `state.json` at launch and stays fixed across rewrites.
- **Live mid-flight rewrite:** Edit your plan (or a `file()`-referenced brief) and run:
  ```bash
  expedition rewrite <id> plan.v2.ts [--why "add lane / swap model"]
  ```
  The CLI copies `plan.v2.ts` to `<run>/plan.expedition.ts`, archives `plans/v(N+1).expedition.ts`, and signals the active runner over `ctl.sock`. Matching settled steps replay from `cache/<hash>.json` at `$0`, matching in-flight steps join in place without restarting, dropped steps abort, and new/edited steps dispatch immediately. (Buddy-initiated rewrites cannot change `budget.usd` or `repo`; owner/CLI rewrites can.)
- **Re-attach / adopt after detach or crash:** Run `expedition run --id <id> [--detach]` **without a plan file path** to adopt live journaled turns or continue a `held` run (passing a plan file attempts a fresh launch and fails with `Expedition <id> already exists`). To restart a `paused` run, use `expedition resume <id> [--detach]`.

## Prior Art & Lineage

Expeditions is the third generation of this research line, building directly on two prior open-source systems by [@nbardy](https://github.com/nbardy):

- **[AI-OS](https://github.com/nbardy/AI-OS)** — *"Abandon vibe coding—embrace AI engineering."* Pioneered lean, code-first agentic macros in a tiny core library (judge-in-the-loop evaluators, TDD loops, test-time search strategies, and interactive human approval gates) instead of monolithic agent frameworks. Expeditions carries forward its code-as-orchestration philosophy, typed judges, and human-in-the-loop steering inside plain TypeScript `async run()` plans.
- **[oompa](https://github.com/nbardy/oompa)** (*Oompa Loompas*) — Multi-harness parallel worker swarms running in ephemeral `cambium` git worktrees with separate reviewer models, salvage refs, and append-only event logs. `oompa` proved parallel worktree swarms at scale and surfaced the failure modes of static queues and text-signal protocols; its swarm runner directly evolved into Buddies Expeditions with schema-validated returns, content-addressed caching, and live mid-flight DAG rewriting.

## Deeper Reading

- **[Full Architecture & Core Setup](../docs/expeditions/DESIGN.md)** — module map, run folder layout, proposals, owner view, and zero-hold authoring rules.
- **[Runnable Workflow Examples](../docs/expeditions/examples/README.md)** — standalone and multi-lane `.workflow.ts` plans.
- **[Lessons from Five Real Runs](../docs/expeditions/LESSONS.md)** — empirical invariants behind sandboxing, pricing, JSON extraction, and conformance probes.
- **[Prior Art Research Notes](../docs/expeditions/research/prior-art.md)** — detailed empirical comparison of `oompa`, `AI-OS`, and Claude Code Workflows.
- **[Workflows vs. Expeditions](workflows-vs-expeditions.md)** — historical design note.
