# Expedition examples

Runnable flat workflows live in `standalone/`:

- [standalone/01-split-first.workflow.ts](standalone/01-split-first.workflow.ts) — survey → barrierless 4-lane `pipeline` (`code-only` → `verify` with retries) → integrator with `reads` commits → parallel checks.
- [standalone/02-research-review.workflow.ts](standalone/02-research-review.workflow.ts) — cross-provider research (`claude` + `codex`) → opposite-provider review → memo → owner `confirm`.

Run any workflow directly from the target repo with `expedition run <file>`.
