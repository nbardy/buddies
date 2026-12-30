# Expeditions — Self-Modifying Agent Swarms

Multi-harness TypeScript workflow DAGs (`claude`, `codex`, `gemini`) with content-addressed caching, isolated `cambium` worktrees, and live mid-flight graph rewriting.

![Expeditions architecture](architecture.svg)

- [Architecture & Core Setup](DESIGN.md) — authoring API, live DAG rewrite mechanics, multi-harness isolation, CLI, proposals, and owner view.
- [Runnable Workflow Examples](examples/README.md) — standalone and multi-lane `.workflow.ts` plans.
- [Lessons from Five Real Runs](LESSONS.md) — empirical invariants behind sandboxing, pricing, JSON extraction, and conformance probes.
