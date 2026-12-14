import { z } from 'zod';
import {
  type BuddyContext,
  type BuddyVisibility,
  type ConversationConfig,
  ConversationConfigSchema,
  type ConversationKind,
  ModelSelectionSchema,
  ReasoningSelectionSchema,
  type ResolvedExecutionConfig,
  ResolvedExecutionConfigSchema,
} from './generated/wire.js';
import {
  type Provider,
  type ProviderCatalog,
  ProviderSchema,
  findModelDefinition,
  findProviderCatalogEntry,
} from './provider-catalog.js';

export const ModelIdSchema = z.string().min(1);
export type ModelId = z.infer<typeof ModelIdSchema>;

export const ReasoningEffortSchema = z.string().min(1);

// Pattern: one-type-source (docs/patterns.md#one-type-source)
// Model and reasoning selection, the conversation config, its resolved form, provider usage, the
// Buddy context and the conversation kind are the records store's Rust types
// (crates/unleashd-ingest/src/records/types.rs), generated into ./generated/wire.ts.
export type {
  BuddyContext,
  BuddyVisibility,
  ConversationConfig,
  ConversationKind,
  ModelSelection,
  ProviderTurnUsage,
  ReasoningSelection,
  ResolvedExecutionConfig,
} from './generated/wire.js';
export {
  BuddyContextSchema,
  BuddyVisibilitySchema,
  ConversationConfigSchema,
  ModelSelectionSchema,
  ProviderTurnUsageSchema,
  ReasoningSelectionSchema,
  ResolvedExecutionConfigSchema,
  WorkerRoleSchema,
} from './generated/wire.js';

export const ConversationConfigPatchSchema = z.discriminatedUnion('kind', [
  z.object({ kind: z.literal('replace'), config: ConversationConfigSchema }),
  z.object({ kind: z.literal('set_provider'), provider: ProviderSchema }),
  z.object({ kind: z.literal('set_model'), model: ModelSelectionSchema }),
  z.object({
    kind: z.literal('set_reasoning'),
    reasoning: ReasoningSelectionSchema,
  }),
]);
export type ConversationConfigPatch = z.infer<typeof ConversationConfigPatchSchema>;

export const ConfigErrorCodeSchema = z.enum([
  'provider_unavailable',
  'model_unavailable',
  'reasoning_unsupported',
  'reasoning_unavailable',
  'provider_locked',
  'conversation_busy',
  'revision_conflict',
]);

export const ConfigErrorSchema = z.object({
  code: ConfigErrorCodeSchema,
  message: z.string().min(1),
  provider: ProviderSchema.optional(),
  modelId: ModelIdSchema.optional(),
  validValues: z.array(z.string()).optional(),
});
export type ConfigError = z.infer<typeof ConfigErrorSchema>;

export type Result<T, E> = { ok: true; value: T } | { ok: false; error: E };

export const ConfigResolutionSchema = z.discriminatedUnion('status', [
  z.object({
    status: z.literal('resolved'),
    catalogRevision: z.string().min(1),
    value: ResolvedExecutionConfigSchema,
  }),
  z.object({
    status: z.literal('unavailable'),
    catalogRevision: z.string().min(1),
    error: ConfigErrorSchema,
    lastResolved: ResolvedExecutionConfigSchema.optional(),
  }),
]);
export type ConfigResolution = z.infer<typeof ConfigResolutionSchema>;

export const ConversationConfigStateSchema = z.object({
  config: ConversationConfigSchema,
  revision: z.number().int().nonnegative(),
  resolution: ConfigResolutionSchema,
});
export type ConversationConfigState = z.infer<typeof ConversationConfigStateSchema>;

// Conversation IDs are opaque: Buddy runs use deterministic prefixed IDs and
// older provider imports can be non-UUIDs. Use the same contract on disk and
// across the wire.
export const ConversationIdSchema = z.string().min(1);

// Pattern: sum-types (docs/patterns.md#sum-types)
// The ONE encoding of "what is this thread", fixed at creation and stored in
// the record. Until T09 (2026-09-25) kind was encoded four ways (`kind`,
// `creation.buddyContext`, `purpose`, a transcript text marker) next to
// `placement` and five nullable worker fields, and hydration picked "the first
// specific candidate" among them. Records were migrated once
// (the one-time record migration, deleted after the 2026-09-27 swap (last at 03fc931)); nothing else derives kind.
// The type is the records store's own (crates/unleashd-ingest `ConversationKind`): Rust stores and
// validates it, so TS no longer re-declares it (core review §3). The legacy `worker` variant (old
// oompa transcripts) is classified once from the oompa tag; null ids mean an untagged `[oompa]`, a
// null role that the first message did not say.
export type BuddyKind = Extract<ConversationKind, { t: 'buddy' }>;
export type WorkerKind = Extract<ConversationKind, { t: 'worker' }>;

export const CHAT_KIND: ConversationKind = Object.freeze({ t: 'chat' });

/** Thin exhaustive dispatcher over the kind: the one structural switch on it. */
export function matchConversationKind<T>(
  kind: ConversationKind,
  handlers: {
    chat: () => T;
    buddy: (kind: BuddyKind) => T;
    builder: () => T;
    worker: (kind: WorkerKind) => T;
  }
): T {
  switch (kind.t) {
    case 'chat':
      return handlers.chat();
    case 'buddy':
      return handlers.buddy(kind);
    case 'builder':
      return handlers.builder();
    case 'worker':
      return handlers.worker(kind);
  }
}

/**
 * Visibility of a new Buddy thread: runs a Buddy starts on its own
 * (automation, delegation, coordination) are background work, owner chats are
 * foreground. Decided once at creation and stored in the kind.
 */
export function defaultBuddyVisibility(context: BuddyContext): BuddyVisibility {
  return context.automationRunId || context.coordinationRunId || context.delegatedByBuddyId
    ? 'background'
    : 'foreground';
}

/** A new Buddy thread's kind, with its visibility decided from the context. */
export function buddyKind(context: BuddyContext, visibility?: BuddyVisibility): BuddyKind {
  return { t: 'buddy', context, visibility: visibility ?? defaultBuddyVisibility(context) };
}

export function createDefaultConversationConfig(provider: Provider = 'claude'): ConversationConfig {
  return {
    provider,
    model: { mode: 'default' },
    reasoning: { mode: 'default' },
  };
}

/**
 * Applies selection intent only. Relational validation and resolution are a
 * separate step so hydration can retain explicit values retired by a catalog.
 */
export function applyConversationConfigPatch(
  current: ConversationConfig,
  patch: ConversationConfigPatch
): ConversationConfig {
  switch (patch.kind) {
    case 'replace':
      return patch.config;
    case 'set_provider':
      return {
        provider: patch.provider,
        model: { mode: 'default' },
        reasoning: { mode: 'default' },
      };
    case 'set_model':
      return { ...current, model: patch.model };
    case 'set_reasoning':
      return { ...current, reasoning: patch.reasoning };
  }
}

function unavailable(
  catalogRevision: string,
  error: ConfigError,
  lastResolved?: ResolvedExecutionConfig
): ConfigResolution {
  return {
    status: 'unavailable',
    catalogRevision,
    error,
    ...(lastResolved ? { lastResolved } : {}),
  };
}

/**
 * Resolves durable selection intent into provider-native execution strings.
 * No value is translated or silently substituted.
 */
export function resolveConversationConfig(
  config: ConversationConfig,
  catalog: ProviderCatalog,
  lastResolved?: ResolvedExecutionConfig
): ConfigResolution {
  const provider = findProviderCatalogEntry(catalog, config.provider);
  if (!provider) {
    return unavailable(
      catalog.revision,
      {
        code: 'provider_unavailable',
        message: `Provider is unavailable: ${config.provider}`,
        provider: config.provider,
      },
      lastResolved
    );
  }

  const modelId = config.model.mode === 'default' ? provider.defaultModelId : config.model.modelId;
  const model = findModelDefinition(provider, modelId);
  if (!model) {
    return unavailable(
      catalog.revision,
      {
        code: 'model_unavailable',
        message: `Model is unavailable for ${config.provider}: ${modelId}`,
        provider: config.provider,
        modelId,
        validValues: provider.models.map((candidate) => candidate.id),
      },
      lastResolved
    );
  }

  let reasoningEffort: string | undefined;
  if (config.reasoning.mode === 'explicit') {
    if (!model.reasoning) {
      return unavailable(
        catalog.revision,
        {
          code: 'reasoning_unsupported',
          message: `Reasoning is not supported by ${config.provider}/${modelId}`,
          provider: config.provider,
          modelId,
        },
        lastResolved
      );
    }
    if (!model.reasoning.levels.includes(config.reasoning.effort)) {
      return unavailable(
        catalog.revision,
        {
          code: 'reasoning_unavailable',
          message: `Reasoning effort is unavailable for ${config.provider}/${modelId}: ${config.reasoning.effort}`,
          provider: config.provider,
          modelId,
          validValues: model.reasoning.levels,
        },
        lastResolved
      );
    }
    reasoningEffort = config.reasoning.effort;
  } else if (config.reasoning.mode === 'default') {
    reasoningEffort = model.reasoning?.defaultEffort;
  }

  return {
    status: 'resolved',
    catalogRevision: catalog.revision,
    value: {
      provider: config.provider,
      modelId,
      ...(reasoningEffort === undefined ? {} : { reasoningEffort }),
    },
  };
}
