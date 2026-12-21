import { PROVIDER_MODEL_CATALOG } from './generated/catalog.js';
import type { CatalogProvider, Provider } from './provider-catalog.js';

// =============================================================================
// The generated catalog (vendor/agent-cli-tool/catalog.jsonc → generated/catalog.ts)
// =============================================================================

// Pattern: one-type-source (docs/patterns.md#one-type-source)
// Every model list, label, alias and effort level derives from the generated
// catalog. This replaced a runtime jsonc loader in agent-cli, per-provider
// generated constants and zod enums, a hand-kept label table and two server-side
// overrides of the data (Codex default model, medium effort) — 2026-09-28.
// The generator checks every Provider appears exactly once, so this index is total.
const CATALOG_BY_PROVIDER = Object.fromEntries(
  PROVIDER_MODEL_CATALOG.map((entry) => [entry.id, entry])
) as Record<Provider, CatalogProvider>;

export function catalogEntryForProvider(provider: Provider): CatalogProvider {
  return CATALOG_BY_PROVIDER[provider];
}

/** Collapse a retired/shorthand id onto the current catalog id. */
export function normalizeModelId(provider: Provider, model?: string): string | undefined {
  if (model === undefined) return undefined;
  return catalogEntryForProvider(provider).aliases[model] ?? model;
}
