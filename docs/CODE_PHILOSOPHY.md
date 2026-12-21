# Code Philosophy Guidebook

Short rules for every engineer and agent working in this repository. Structural implementations
live in [`docs/patterns.md`](patterns.md); hard incident guards live in [`AGENTS.md`](../AGENTS.md).
Read this before designing, writing, or reviewing code.

---

## 1. Subtract before you add

Every line of code is a permanent tax on human comprehension, review, compile time, bundle size,
and agent context. A 200-line solution that reuses an existing boundary beats a 1,200-line
parallel pipeline every time.

Before writing a new module, route, store, hook, or helper, ask:
- **Which existing mechanism already does 80% of this?** Extend or generalize it; do not build a
  second pipeline beside it.
- **What code can this change delete?** If a refactor adds machinery without deleting the old
  machinery or collapsing duplication, stop and rethink.

## 2. A new name must buy a new capability

Do not introduce a new type, endpoint, atom, hook, or wrapper unless callers genuinely cannot
express the behavior with existing primitives.

- Bad: adding `/api/conversations/:id/row` + `rowLookupStore` + `useEnsureConversationRow` when
  `GET /api/conversations/:id` + `useConversationBodies` already fetch and track per-conversation
  load/error state.
- Good: returning optional `row` inside the existing `ConversationDetail` response so one pipeline
  handles both recent and older conversations in 1 RTT instead of 2.

## 3. One authority, one pipeline, one definition

- **One definition (`one-definition`):** Never copy-paste a predicate, regex, formatting rule, or
  UI block across files or across Rust and TypeScript. Pick one owner and derive from it.
- **One pipeline (`one-write-path`):** Never maintain two fetchers, two caches, two retry state
  machines, or two event handlers for the same lifecycle.
- **One store, one index (`one-store-one-index`):** Derived views live in the shared index, not
  duplicated across components.
- **One type source (`one-type-source`):** Wire shapes come from one canonical definition; avoid
  stringly-typed `serde_json::json!` DOM assembly on hot paths when a borrowed `#[derive(Serialize)]`
  struct is shorter, faster, and compiler-checked.

## 4. Make the data shape do the work

Complexity usually compensates for a weak representation.

- Use **sum types (`sum-types`)** instead of correlated booleans, sentinel strings, or nullable
  field bags.
- **Parse, don't validate (`parse-dont-validate`):** Canonicalize once at the boundary so core code
  contains zero defensive re-checks.
- **Prefer trivial invariants over clever heuristics.** If taking `sorted[..limit]` makes
  `nextCursor = sorted[limit - 1]` gap-free by construction, do not write a 150-line multi-pass
  bitmap with `contiguous_end` math.
- **Prefer deep modules (`deep-modules`):** Small, clear interfaces hiding real work. Delete thin
  pass-through wrappers and trivial one-caller indirections.

## 5. Never weaken an invariant to paper over a design flaw

If a new optimization breaks an existing guarantee (e.g., making dead conversation links clickable
when they used to be hidden, or hiding transient failures behind a sticky `'failed'` flag), the
abstraction boundary is wrong. Fix the boundary; do not scatter workarounds across 11 components.

## 6. Keep changes orthogonal and surgical

Do not mix unrelated optimizations, cleanups, and architectural shifts into one tangled diff.
Every commit should have one clear thesis that a reviewer can verify in minutes.

## 7. Test the real boundary, not mock theater

One integration test across a real socket, router, or Jotai store beats twenty brittle unit tests
mocking internals. Every bug fix leaves a fix-guard (1–3 line reason comment + regression test that
fails on the bad pattern itself).

---

## The 5× Chop Checklist (for reviews and refactors)

When reviewing a diff or auditing a subsystem, apply these five cuts in order — **preserving 100%
of user-visible features and invariants**:

1. **Collapse parallel pipelines:** Are two endpoints, hooks, stores, or code paths doing nearly
   the same job? Merge them into one.
2. **Delete dead & redundant code:** Unused exports, stale compatibility shims, thin wrappers,
   duplicated desktop/mobile helpers, repeated JSX/Rust boilerplate.
3. **Flatten state & control flow:** Replace multi-flag state machines and nested loops with
   direct data transforms, lookup tables (`table-driven`), or sum types.
4. **Shrink hot-path allocations & wire bytes:** Borrowed serialization over `Value` DOMs,
   off-worker compression, lazy-loaded cold UI modals, no redundant polling bursts.
5. **Measure before & after:** Report exact file count, LOC delta, deleted concepts, and test
   proof that every feature stayed intact.
