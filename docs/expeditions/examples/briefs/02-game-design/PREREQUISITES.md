# Case 02 (Tidewar): limits and launch prerequisites

Carried forward from `02-game-design.expedition.ts` (the v1 plan this workflow replaces). The
gates typecheck and dry-run declarations; they never execute or establish existence of these tools.
Fill in actual Buddy ids and check their providers; the test providers in the workflow are
explicit assumptions.

## Limits and notes carried forward

- No sub-goals, land, learning ledger, no-retest, write fences or protected grader paths.
- Use explicit `on` bases and a final record; the owner integrates. Concurrency pools are
  expedition-local only.
- `compile` is held for the whole producer plus check, so `dev.sh` must still take the actual
  machine lock for build only; matches run outside it at nice 15.
- `fresh-seeds: 1` is only concurrency; this plan calls confirm once, but retries/rewrites can
  spend it again. Require an external spent-seed receipt before launch.
- Pilot a build explicitly; a measured rejection never suppresses other trials (the old wide-pilot
  NOTES gap is obsolete).
- The median <=20 metric is folded into `targets.py --require-median-at-most 20`; implement that
  exit-code flag.
- Done reads a stored fresh-seed receipt via `verify_confirmation.py` rather than running the
  scarce seed set again; implement it to bind all targets to candidate source.
- No API fence or automatic keep/reject exists despite historical brief wording.

## Before launch (historical prerequisites; verify against the target checkout)

- `game-design` is an invented Buddy id. No Buddy with that id is known to exist.
- `reports/tidewar-balance/spread.py` does not exist. It should run 16 seeds and exit 0 only when
  first blood and first tower fall at different times across seeds.
- `reports/tidewar-balance/ab.sh` does not exist. It should build `keel_cli` at the commit through
  `keel/scripts/dev.sh build keel_cli --release`, run the frozen baseline map and
  `variants/<variant>.json` on seeds 1..48, plain and `--mirror`, under every persona, compare
  them with the existing `compare.py`, keep the raw per-seed lines in the repo's ignored
  `output/`, and print `{ "inTarget": int }` as JSON. Exit 0 means confirmed (shorter by the
  paired sign test, no team bias on the mirrored run, fun proxies not worse), exit 1 means
  refuted with the JSON still printed, and any other failure prints none. `compare.py` exists
  but only prints a table: it has no JSON output and no pass rule today.
- `reports/tidewar-balance/targets.py` does not exist. It should run the map compiled into the
  commit on the given seeds and exit 0 only when every owner target holds. Its `--json` output
  and the `median_minutes` field are invented with it.
- `reports/tidewar-balance/predictions.py` does not exist. It should exit 0 when every log row
  without a verdict has a prediction, a metric, an expected value and a refuted-if condition;
  with `--closed`, when no row is left without a verdict.
- `variants/stack.json` is a name this plan chooses. The existing `variants/r1-stack-confirmed.json`
  is round 1's.
- The pool shape `{ uses: 1 }` and `scope: machine` come from DESIGN.md §4; 01-gtm's contract
  does not show them.
- These exist and are used as they are: `keel_cli tidewar` and its flags, `compare.py`, the
  `pacing` knobs, `keel/scripts/dev.sh`, the compile lock in `keel/scripts/lib/build_gate.sh`,
  `tests/it/fairness.rs`, the theory doc and its sections 11, 14 and 15, and the meta prompt.
