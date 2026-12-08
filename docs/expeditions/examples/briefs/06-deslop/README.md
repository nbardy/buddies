# Case 06: deslop — prerequisites and limits

Replace and delete redundant paths toward an 80,000-source-line tree. Wide inventories and
slices; serial type seams, then one integrated commit per wave. Commands judge code; Gemini audits
the assumed Claude lead's retirement claims. The owner's statement is `goal.md`.

## Limits carried forward from v1

- No host land or per-call fences: `on` threads the target and prior waves, a worker integrates
  parallel branches and real checks re-run there. The integration step replaces v1's `x.land`,
  not another feature.
- Writable scopes are instructions; extend `slice-gate.mjs` to verify each actual diff is inside
  its listed fence and graders are unchanged.
- `checks: 2` limits this expedition, not the machine, and is held through the whole
  producer/check pair.
- One judge means the chained bash check still reports one combined verdict.
- The ignored screenshot baseline is not a portable Ref: `shots.mjs` must persist/retrieve
  `output/deslop/base` across isolated command checkouts (and done); this is a launch prerequisite.
- `SourceLines <= 80000` is an explicit assertion over `measure.mjs` JSON. No moving source outside
  the count.
- Owner integration is manual; no main branch is mutated by the plan.
- v2 has no `autoApply` (v1 set `{ usd: 15 }`); spend approval is the budget plus owner checkpoints.

## Before launch (historical prerequisites; verify against the target checkout)

- `tools/deslop/measure.mjs` does not exist. It must print JSON with `sourceLines` and `testLines`
  for the tracked tree (source and tests counted separately, `vendor/` and generated files out).
- `tools/deslop/target-lint.mjs` does not exist. It must check `TARGET.json`: fences are disjoint
  within a wave, every slice names what it retires and what it keeps, budgets are present.
- `tools/deslop/slice-gate.mjs` does not exist. Given `TARGET.json` and a slice id, it must fail a
  commit that deletes a test the slice did not list or adds net source lines. (The fence is
  advisory in v1.)
- `tools/deslop/shots.mjs` does not exist. It would wrap the real `pnpm screenshots` /
  `pnpm screenshots --baseline` so the host can run it: start a throwaway server on a spare port
  against a COPY of the stores (execution disabled), take the shots, compare, stop the server.
- `agent_notes/2026-11-10_deslop/` and its `TARGET.json`, `TARGET.md`, `INVENTORY.md`,
  `CLOSEOUT.md` are written by this expedition; none exists.
- The `product-dev` Buddy id is assumed from the "Product Dev" Buddy the server bootstraps. Its
  provider must not be gemini, or the dry run refuses the closeout's reviewer.
- The 80,000-line bar and the dollar and hour budgets are illustrative, not measured.
- Model ids pass the catalog gate; verify local CLI availability before launch.
- The real commands used as they exist today: `pnpm typecheck`, `pnpm test:server`,
  `pnpm test:client`, `bash tools/check-client-invariants.sh`, `pnpm screenshots`.

Gates typecheck and dry-run declarations; they never execute or establish existence of these
tools. Fill in actual Buddy ids and check their providers; test providers are explicit assumptions.
