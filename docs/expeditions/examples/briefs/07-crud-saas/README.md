# Case 07: CRUD SaaS — prerequisites and limits

A repair-workshop CRUD app with one schema and four consistent features. Serial foundation and
exemplar; remaining features wide, then integration and walkthrough. Acceptance tests judge
builders; Gemini checks the Claude walkthrough against real screens. The owner's statement is
`goal.md`.

## Limits carried forward from v1

- No host land: the exemplar explicitly starts on foundation, later slices start on exemplar, and
  integration carries all commits into one checkout. Input refs include source information, but
  imports/merges are the integrating worker's job.
- No write fences or protect API: acceptance tests created by foundation cannot be frozen from the
  launch base. Before launch add a check to the acceptance runner that verifies schema, shared
  pieces and tests against the foundation/exemplar source, and validates feature diffs against
  their scopes; otherwise those protections remain advisory.
- The pilot is explicit, with no review wake in this fixed pipeline.
- No flag tool is provided: a missing shared piece must be reported as a failed requirement in the
  answer; the leader handles the resulting gap.
- v2 has no `autoApply` (v1 set `{ usd: 5 }`); spend approval is the budget plus owner checkpoints.

## Before launch (historical prerequisites; verify against the target checkout)

- `~/git/shop-desk` does not exist. The use-case brief names no target repo; the workshop app is
  invented so that the example has concrete entities.
- The run assumes a scaffold is already committed at the launch base: a pnpm workspace with
  `server/`, `client/`, `shared/`, `db/`, `test/` and `tools/`, and the scripts `pnpm typecheck`,
  `pnpm test`, `pnpm build` and `pnpm accept`. None of them exists. The scaffold comes before live
  execution.
- `pnpm accept <feature>` is invented. It should run `test/acceptance/<feature>.test.ts`. With
  `--all` it should run every acceptance test and fail when a feature folder is missing.
- `tools/` holds that runner. It must exist before live execution; v1 has no protect API.
- `docs/CONVENTIONS.md`, `db/schema.ts`, `test/acceptance/` and the feature loader are written by
  the `foundation` step. They do not exist before it.
- `product-dev` is an invented Buddy id (the buddies repo mentions a "Product Dev" Buddy; its id
  was not checked).

Gates typecheck and dry-run declarations; they never execute or establish existence of these
tools. Fill in actual Buddy ids and check their providers; test providers are explicit assumptions.
