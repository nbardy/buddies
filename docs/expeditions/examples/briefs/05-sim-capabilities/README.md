# Case 05: sim capabilities — prerequisites and limits

One Engine E source must pass forces, moving bodies and wind together. Rows are wide; each row
has a serial diagnosis/repair/replay/paid-strike loop. Tests judge Codex repairs; Gemini judges
diagnoses and the assumed Claude lead's matrix. The owner's statement is `goal.md`.

## Limits carried forward from v1

- No counted pools, per-row counters or machine-wide locks: `strikes: 3` is concurrency only.
- The two-round loop caps each row in this plan; validate exactly one E cell per R6/R7/R9 to avoid
  duplicate rows buying extra strikes. A rewrite/retry still needs an external durable per-row
  counter and a $40 Modal ledger; the per-invocation `--max-usd` caps each invocation only.
- Stopping at two strikes is reported as an owner decision, not a kernel state.
- No wide pilot primitive: baseline cells are piloted explicitly; deep independent rows start
  together, since a failure to close one row must not suppress the others.
- No learning rows or no-retest gate; full evidence is handed to record. Integration is a worker
  checkout, not host land. Frozen graders and scopes are review obligations.
- The local replay must have a faithful CPU/WebGPU twin for CUDA; that prerequisite is unresolved.
- Done converts `failing <= 0` to an exit-code assertion; it re-scores the integrated source with
  `--max-usd 6.00`, which also counts toward the $40 cap.
- v2 has no `autoApply` (v1 set `{ usd: 15 }`); spend approval is the budget plus owner checkpoints.

## Before launch (historical prerequisites; verify against the target checkout)

- `tools/capability_matrix_v1/` does not exist in wave_sim. The plan assumes four scripts in it,
  written and committed before launch:
  - `cells.py --json` prints the cells `{ id, row, engine }` from the matrix file;
  - `score.py --row R --engine E|A --max-usd N --json` runs that row's frozen case through the
    central runner on Modal and prints `{ pass, error, bound, usd, sha, device }`; with
    `--require-pass` it exits non-zero when the row is outside its gate;
  - `replay.py --row R --require-fixed` replays every saved failure of the row against the
    checked-out source on the local M4 and exits 0 only if all of them now pass;
  - `matrix.py --max-usd N --json` scores every cell and prints `{ failing, cells: [...] }`, where
    `failing` counts Engine E rows outside their gate.
- `benchmarks/capability_matrix_v1/matrix.json` (rows, engines, case ids, gates, references) and
  `benchmarks/capability_matrix_v1/saved_failures/` do not exist. The saved failures of the
  earlier foil, draft and wind runs are scattered across `output/` and `agent_notes/`; collecting
  them into replayable form is work that must happen before launch.
- A local M4 replay of a CUDA engine's saved failure does not exist. Engine E is CUDA and the M4
  has no CUDA. `replay.py` is assumed to run the repaired operator on the saved state through a
  CPU or WebGPU twin. Whether such a twin can be faithful for each row is not established.
- The central runner (`bun run sim <engine> <case>`) has no foil, floating-box or wind-setup case
  today; its case list is still water, sloshing, solitary wave, dam break and four others. The
  per-row tools that exist (`tools/sim_runner_v1/e_foil_score_v3.py`, `wind_campaign_v3d.ts`,
  `rocks_campaign_v2.ts`, …) are separate scripts with their own launchers.
- `python3 -m unittest discover -s prototypes/eulerian_mac_mg_v0/cuda_body_forces_v1 -p 'test_*.py'`
  is assumed to run that directory's existing Python tests without a GPU. Not verified.
- `agent_notes/2026-11-10_capabilities/` is a new directory the plan writes failure-class
  documents into. `goals/2026-11-10_capability_matrix.md` is a new file the record step writes.
- The `wave-simulation-lead` Buddy id is assumed from "Accountable: Wave Simulation Lead" in the
  goals file. Its provider is assumed to be claude; the dry run must show it is not gemini.
- The dollar figures, the three Modal slots and the 72 hours are example numbers.

Gates typecheck and dry-run declarations; they never execute or establish existence of these
tools. Fill in actual Buddy ids and check their providers; test providers are explicit assumptions.
