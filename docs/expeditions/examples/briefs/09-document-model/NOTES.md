# Case 09 notes: provenance, limits and before-launch prerequisites

## Provenance

Base: wave_sim `origin/main:agent_notes/2026-11-11_document_model_review/document-model-next.expedition.ts`
(read-only, 2026-11-11). Its one-file steps table and its checkout → independent review → owner
handoff structure are adapted here. Its three implementation tasks are a later phase and cannot
replace this case's no-app-code contract.

## Limits carried forward

- No host land or write fences: carry source through `on`, keep spike scope advisory, and leave
  manual integration to the owner.
- No typed `ask` answer: ask for a text ratification note and use `confirm` for the decision.
  This is separate from the host's final owner criterion for the whole package including
  retirement. Refusal leaves a gap and preserves disagreement.
- A failed attack still ambiguously means no real defect or a poorly supported critique; the
  real-defect rubric is the guard, and the ratification question states how the last round ended.
- Coverage is third-provider judgment, not mechanical counts; no coverage checker exists.
- Named Buddy independence depends on the actual id/provider at preview.
- Owner questions and short spikes run side by side under `parallel`; an `ask` waits without
  holding a seat. Owner defaults are options, never assumed answers.
- The old leader `checkin` after each revised round is an owner `confirm`: answering no stops the
  rounds and goes straight to ratification, so the owner rules on the model as it stands.
- Historical flag calls mean report the gap; no flag API exists.
- The base file's old `UNLEASHD_EXPEDITIONS_V1` launch toggle is obsolete and intentionally omitted.

## Before launch (historical prerequisites; verify against the target checkout)

- The `document-model-lead` Buddy id is assumed from the "Document Model Lead" owner named in
  `product/MASTER_TASKS.md` §7. Its provider must not be gemini, or the dry run refuses the
  ledger's reviewer.
- `agent_notes/2026-11-10_document_model/` and everything in it (`LEDGER.md`, `MODEL.md`,
  `COVERAGE.md`, `ROUNDS.md`, `RETIREMENT.md`, `spikes/`) is written by this expedition; none exists.
- There is no command that checks ledger coverage. Coverage is judged by a reviewer against the
  `rubric-covers-ledger.md` rubric, which is weaker than a script.
- Spike commands are whatever each spike writes. No benchmark for Z5 (column evaluation within 3×
  of plain JS) or Z9 (agent productivity) exists as a runnable command today.
- Model ids pass the catalog gate; verify local CLI availability before launch. The budget
  figures are illustrative.
- Real paths this expedition reads, as they exist today: `studio/DOCUMENT_MODEL.md`,
  `studio/design_kernel/09_ADJUDICATION.md`, `product/MASTER_TASKS.md`,
  `agent_notes/2026-10-09_document_model_parity/REQUIREMENT_CONTRACTS.md`,
  `agent_notes/2026-10-11_model_comparison/` (`DESIGN_GOALS_AND_USE_CASES.md`, `COMPARISON.md`,
  `design_v1/`), `agent_notes/2026-10-12_reset/PLAN.md`,
  `agent_notes/2026-10-14_document_model_owner_decisions.md`.

Gates typecheck and dry-run declarations; they never execute or establish existence of these
tools. Fill in actual Buddy ids and check their providers; test providers in the workflow are
explicit assumptions.
