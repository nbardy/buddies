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
expedition status [id] [--json]
expedition rewrite <id> plan.v2.ts [--why text]   # modify DAG mid-flight
expedition abort <id> <stepKey> [--why text]      # surgical single-branch cancel
expedition pause <id> / expedition resume <id>
expedition answer <id> <questionKey> <value>
expedition stop <id> [--keep-worktrees]
```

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
