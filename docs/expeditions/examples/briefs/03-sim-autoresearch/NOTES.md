# Case 03: v1 limits and launch prerequisites

Carried forward from `03-sim-autoresearch.expedition.ts` when it was ported to
`03-sim-autoresearch.workflow.ts`.

## V1 limits and notes carried forward

- No sub-goals, host land, protected protocol, learning rows or automatic no-retest refusal.
- The measuring-stick repair is a branch of the plan and an explicit base; final records carry the
  trail.
- Pools are concurrency only: `gpu` is local to this expedition, `modal:4` is not a $30 spend pool,
  and `audit:1` (was `confirm:1`) is not two lifetime uses. The loop tries at most two audits; an
  external ledger and launcher must enforce $30 total Modal spend across noise, screens, gates and
  audits, including retries and done. A free GPU slot is not an idle machine: only Modal timings
  count.
- A local screen is its own command so Codex preparation can overlap GPU work. No pilot API: one
  full trial is run before the rest, and a measured no continues the generation.
- The old notes about double keep rows are moot: v1 writes none; the record judges all stages.
- Before launch add `verify_audit.py --max-error-ratio 1.0 --min-speedup 1.15`, which reads the
  stored six-block receipt and binds it to candidate source (no extra scarce/paid audit in done).
- The old contract's `autoApply: { usd: 15 }` has no `workflow()` field; the owner applies
  rewrites by hand.
- `instrument` and `implement` run in `verify` mode without the `build` lock: their tests need no
  GPU, and implementers build side by side.

## Before launch (historical prerequisites; verify against the target checkout)

- `tools/speed_search_v1/` does not exist in wave_sim. The plan assumes four scripts in it, written
  and committed before launch (scripts must exist before live execution):
  - `cases.py --json` prints the frozen case ids from the protocol file;
  - `abba.py` runs an ABBA pair of the checked-out commit against the protocol's pinned baseline
    commit and prints `{ speedup, errorRatio, spread, usd, device, sha }`. Flags assumed: `--aa`,
    `--case`, `--all`, `--device local-m4|modal-l4`, `--blocks`, `--complete-cost`, `--max-usd`,
    and three that turn a number into an exit code: `--require-matched` (error ratio at most 1.0
    on every case), `--require-speedup N` and `--max-spread N`;
  - its own unit tests, discoverable by `python3 -m unittest discover -s tools/speed_search_v1`,
    including a synthetic-noise test of the pairing arithmetic.
- `benchmarks/speed_search_v1/protocol.json` (frozen cases, error metric, reference fields, pinned
  baseline commit, device names) and `benchmarks/speed_search_v1/results/` do not exist.
- The case ids are expected to be a subset of the READY cases in
  `tools/surf_engine_bench_v1/cases.ts` (`dam_break`, `soliton_ridge`, `flat_rest`, …). Which
  ones, and the error metric per case, is the owner's choice and is not made yet.
- `bun test prototypes/surf_engine_v1/src` is assumed to run the engine's existing `*.test.ts`
  files without a GPU. Not verified.
- The `wave-simulation-lead` Buddy id is assumed from "Accountable: Wave Simulation Lead" in
  `goals/2026-10-12_three_engine_goals.md`. Its provider is not known here; the dry run must show
  it is not gemini, or the `speed-claim` review needs another seat.
- The `--device modal-l4` path is assumed to wrap the existing central runner
  (`bun run sim surf_engine_v1 <case>`), which already keeps one scale-to-zero L4 per invocation.
  No ABBA mode exists in that runner today.
- The 15% bar, the 3% A/A spread limit, the $30 Modal pool and the two audit uses are example
  numbers, not owner decisions.

Gates typecheck and dry-run declarations; they never execute or establish existence of these tools.
Fill in actual Buddy ids and check their providers; test providers in the workflow are explicit
assumptions.
