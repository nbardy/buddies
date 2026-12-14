/**
 * e2e.test.mjs — the whole end-to-end suite in one process over ONE seeded server.
 *
 * The contract runs first: node:test runs these top-level suites in import order, so its writes
 * and non-GET probes finish before any page opens. The crawl then renders every page against the
 * same server (its data plus the contract's). Either file also runs alone:
 * `node --test test/e2e/contract.mjs`.
 *
 * Tiers: `pnpm test:e2e:fast` (contract + smoke crawl, pre-push), `pnpm test:e2e` (contract +
 * one page per kind), `E2E_CRAWL=full pnpm test:e2e` (every id; nightly CI). See crawl.mjs.
 */
import './contract.mjs';
import './crawl.mjs';
