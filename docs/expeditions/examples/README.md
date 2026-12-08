# Runnable expedition examples

Every example is one `*.workflow.ts` file. Run it from the target repo with
`expedition run <file>` (see [the design](../DESIGN.md) for `status`, `rewrite` and `answer`).

## Standalone flat workflows (`workflow()` API)

- [standalone/01-split-first.workflow.ts](standalone/01-split-first.workflow.ts) — survey → barrierless 4-lane `pipeline` (`code-only` → `verify` with retries) → integrator with `reads` commits → parallel checks.
- [standalone/02-research-review.workflow.ts](standalone/02-research-review.workflow.ts) — cross-provider research (`claude` + `codex`) → opposite-provider review → memo → owner `confirm`.

## Real-world domain cases

| Case / file | What the owner wants | Shape | What makes it different |
|---|---|---|---|
| 01 [GTM](01-gtm.workflow.ts), [leader rewrite](01-gtm-rewrite.workflow.ts) | Traceable sales hypotheses and a buyer test | Wide collection → synthesis → three adversarial rounds → packet | Source anchoring; the rewrite adds practitioner voices without losing finished work |
| 02 [Game design](02-game-design.workflow.ts) | Fun, fair 12–20 minute Tidewar matches | Repair measuring stick → hunt exploits → wide levers → stack → one confirmation → playtest | Paired seeds, censored matches, one-use reserved seeds and human feel |
| 03 [Simulation autoresearch](03-sim-autoresearch.workflow.ts) | At least 15% more speed at matched error | A/A noise gate → three generations → local screen → Modal score → audit | Population search; preparation overlaps serialized GPU work; every reject stays |
| 04 [Frontier mathematics](04-frontier-math.workflow.ts) | A 10×–200× true-3D representation, or a precise no-go | Four blind discoveries → census → at most two serial falsifiers → hostile review | Blind invention, independent re-derivation, complete-cost accounting |
| 05 [Simulation capabilities](05-sim-capabilities.workflow.ts) | Forces, moving bodies and wind in one Engine E source | Wide rows, each serial diagnose → repair → local replay → paid strike; integrate → matrix | Two strikes per row; combined-source interference is measured |
| 06 [Deslop](06-deslop.workflow.ts) | One owner per fact, fewer than 80,001 source lines, behavior preserved | Wide inventory → target → waves of serial seams and wide slices → integrate → remeasure | Replace and delete; source/test deltas and screenshot baseline |
| 07 [CRUD SaaS](07-crud-saas.workflow.ts) | One consistent repair-workshop app | Foundation → exemplar → wide features → integration → walkthrough | Fixed pipeline; one schema, real HTTP acceptance and screens the owner can judge |
| 08 [Geometry engine](08-geometry-engine.workflow.ts) | Finite D2 analytic boundary passing unchanged caps | Derive → at most three continued probe rounds → owner `confirm` → one replay → receipt | One scarce suite replay, 256 MiB/60 s guard, memory proved before execution |
| 09 [Document model](09-document-model.workflow.ts) | A ratified model and a plan that retires what runs | Ledger → design → critique/referee → owner rulings alongside spikes → revise → ratify → retirement | Design argument across three providers; owner waits consume no seat |

## Briefs and rubrics: `briefs/<case>/`

Each case keeps its long prose beside the plan, in `briefs/<case>/`:

- `<step>.md` — a step's brief, passed as `brief: B('<step>.md')`.
- `rubric-<name>.md` — a review rubric, used in `judge: { review: B('rubric-….md'), by }` and in
  `done: [{ review: B('rubric-….md'), by }]`.
- For a per-item step (one call per organization, lever or spike), the reusable instructions
  live in `<step>.md` and go in as `contextFiles: [BPATH('<step>.md')]`; the inline `brief:` is
  one or two lines naming the item's fields.
- `NOTES.md` (where present) — the case's limits and **before launch** prerequisites. Resolve
  them, and replace assumed Buddy ids and providers with real ones, before running.

Every file opens with the same two helpers:

```ts
const BPATH = (name: string) => `docs/expeditions/examples/briefs/<case>/${name}`;
const B = (name: string) => file(BPATH(name));
```

An edited brief takes effect on `expedition rewrite`, never a restart.

## Authoring in one paragraph

Import only from `'expedition'` and `'zod'`. `export default workflow({ goal, run, ... })`,
where `run()` is plain async code over `agent(key, spec)`, `cmd(key, command, opts)`,
`ask(question)` and `confirm(question)`. A normal call requires a pass and throws otherwise;
`agent.try` / `cmd.try` return the result union (`passed | failed | errored | cancelled |
refused`) so the plan can branch on it. `parallel(...)` settles every branch before returning;
`pipeline(items, ...stages)` streams each item through its stages barrierlessly and drops a
failed item to `undefined`. `mode: 'write' | 'code-only' | 'verify'` gives a step a checkout, `on:` builds
on (and continues) a previous step, `reads:` passes paths or earlier results as evidence, and
`locks:` takes named pool slots. Names are `buddy:<full-id>` or `harness:model[:effort]`, checked
against agent-cli's catalog (no invented aliases).

Loading a file (`loadWorkflow`) checks its declarations, not the existence or execution of
target-repo tools. Concurrency pools do not enforce machine locks, dollar sub-budgets or
lifetime-use counts; write scopes and frozen graders need the independent checks each case's
notes state. A useful no-go record can still leave numerical done criteria unmet; only the host
declares done.

Briefs describe the runtime directly: workers integrate only inside their supplied private
checkout, the owner merges; repo records are written from supplied call evidence. No rule
supplies a missing host feature.
