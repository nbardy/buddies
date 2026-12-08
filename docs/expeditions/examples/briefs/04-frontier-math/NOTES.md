# Case 04: v1 limits and launch prerequisites

Carried forward from `04-frontier-math.expedition.ts` when it was ported to
`04-frontier-math.workflow.ts`.

## V1 limits and notes carried forward

- No counted or machine-wide pools: `falsifiers:1` serializes, and `slice(0, 2)` caps plan calls
  only; an external durable receipt must prohibit repeats after retries/rewrites.
- No land, learning rows or no-retest gate: the keeper records lineage and all rejections
  explicitly. The lineage family is not sent to builders, but cannot trigger a host no-retest
  refusal.
- Checkout reads cannot be restricted: builder blindness remains advisory. Discovery uses no
  checkout and only BLIND reads; verify the harness access report before live launch.
- Review has no configurable grant and only pass/fail, so SURVIVES vs REVISE/KILL stays in rubric
  prose; judges need evidence packaged in supplied refs.
- Contract rules reach blind workers and therefore must not name earlier architecture. For the
  same reason the workflow sets no contract-wide `contextFiles`: each brief file is attached to its
  own call only.
- No per-call write fences or protected evaluator paths; scripts must independently verify frozen
  bytes.
- The >=10 metric is an explicit exit-code assertion over `receipt.py` output, not a new metric API.
- The old contract's `autoApply: { usd: 40 }` has no `workflow()` field; the owner applies rewrites
  by hand.
- `build` runs in `verify` mode without the `build` lock: its known-answer check is CPU-only and
  never touches the GPU. `claim` adds a ledger only, so it runs `code-only`.
- The second owner check-in is an `ask`: the owner's comparison of receipts to predictions is
  passed to the keeper as a read for the record.

## Before launch (historical prerequisites; verify against the target checkout)

- `tools/astra/known_answer.py`, `tools/astra/falsify.py`, `tools/astra/audit_run.py` and
  `tools/astra/receipt.py` do not exist in wave_sim. They are four small scripts to write and
  review before launch; the scripts must exist before live execution. `falsify.py` must
  print one JSON object with `speedup` and write the full receipt the packet's `01_build.md` asks
  for, including the physical error of both sides.
- `auto_research/experiments/astra_wave_sim_restart_2026-11-10/` does not exist. The packet's
  README says to create the dated run folder and copy the frozen campaign files into it at launch.
- The `simulation-research` Buddy id is assumed. It must not run on gemini, or the `record` review
  is refused at the dry run.
- The freeze step (`! rg -q TBD_AT_LAUNCH` over the two contracts) uses only real paths, and it
  fails today, as it should: `MODEL_AND_HARDWARE_CONTRACT.md` and
  `REFERENCE_AND_ACCOUNTING_CONTRACT.md` still carry `TBD_AT_LAUNCH` fields. The status lines that
  mention the token must be rewritten when the fields are frozen.
- The blind allowlist names `MODEL_AND_HARDWARE_CONTRACT.md` for the hardware facts. The packet
  also lists "solver-neutral scene and observation schemas" without a path; that file has to be
  named and added to the allowlist before launch.
- Seat names (`gpt-6-astra`, `claude-opus-5-5`, `gemini-3.1-pro-preview`) are the ones the repo's
  own charters use; the packet leaves model identity `TBD_AT_LAUNCH`.
- No falsifier against "the best admissible baseline" exists as one command today. The retained
  reference class is a field of the unfrozen reference contract.

Gates typecheck and dry-run declarations; they never execute or establish existence of these tools.
Fill in actual Buddy ids and check their providers; test providers in the workflow are explicit
assumptions.
