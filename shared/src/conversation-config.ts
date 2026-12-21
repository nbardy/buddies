import { z } from 'zod';
import {
  type ConversationConfig,
  ConversationConfigSchema,
  ModelSelectionSchema,
  ReasoningSelectionSchema,
  ResolvedExecutionConfigSchema,
} from './generated/wire.js';
import { type Provider, ProviderSchema } from './provider-catalog.js';

export const ModelIdSchema = z.string().min(1);
export type ModelId = z.infer<typeof ModelIdSchema>;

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

const ConfigErrorCodeSchema = z.enum([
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

export function createDefaultConversationConfig(provider: Provider = 'claude'): ConversationConfig {
  return {
    provider,
    model: { mode: 'default' },
    reasoning: { mode: 'default' },
  };
}
