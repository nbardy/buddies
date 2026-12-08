# Case 08 notes: limits and before-launch prerequisites

## Limits carried forward

- No counted pool or machine-wide lock: `replay: 1` is only concurrency, not one lifetime use.
  The plan calls `replay` once; before launch require an external one-use authorization receipt
  and forbid retrying that key after a guard stop. `guard.py` supplies actual process caps;
  checkout turns can still run tests, so the prohibition remains advisory.
- No protected grader paths or write fences; verify frozen test/guard bytes independently before
  execution.
- No learning/no-retest API: probe outcomes and prior attempts are supplied as evidence and
  recorded in WORK.md. derive → implement → receipt each run `on:` the previous commit, which
  also continues that conversation, so one engineer holds one context.
- Done reads a receipt, never replays the suite: a logged outcome cannot be named as a done
  criterion. A judge's grants cannot be configured; package replay output in receipt inputs.
- Unlike the old NOTES assumption, dry-run gates do not require `derived.test.ts` to exist at
  launch; the first implementation creates it. Do not commit an empty fake test.
- The old leader `checkin` before the replay is an owner `confirm`: answering no stops the run
  with the replay unspent.

## Before launch (historical prerequisites; verify against the target checkout)

- `studio/design_kernel/native_geometry/derived.test.ts` is created by the first round:
  closed-form known answers and allocation bounds that never realize the full D2 boundary.
  The preview does not execute it, so it need not exist before launch.
- `tools/geometry/verify_receipt.py` does not exist. It should check that the committed receipt
  names the candidate commit and the exact guarded command, that peak RSS and elapsed time are
  under the caps, that every test completed and passed, and that it matches the host's stored
  output of the `replay` call. It reads a receipt; it does not run the suite.
- `agent_notes/2026-10-30_own_geometry/G0_RECEIPT.json` and `DERIVATIONS.md` do not exist; the
  plan's steps write them.
- The `document-model-lead` Buddy id is assumed from "Document Model Lead" in the repo's notes.
- Real and used as they are: `python3 oompa/geometry/guard.py -- <command>` and
  `bun test ./studio/design_kernel/native_geometry/boundary.test.ts`. The use-case brief says the
  suite covers four radii; the test file was not run or audited for this example.

Gates typecheck and dry-run declarations; they never execute or establish existence of these
tools. Fill in actual Buddy ids and check their providers; test providers in the workflow are
explicit assumptions.
