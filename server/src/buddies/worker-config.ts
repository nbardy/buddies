import { harnessMcpCapability } from '@nbardy/agent-cli';
import type { RunConfig } from '@unleashd/buddies-core';
import {
  type ConversationConfig,
  ProviderSchema,
  configFromProviderPreferences,
} from '@unleashd/shared';
import { z } from 'zod';
import { resolveConfigAgainstProviderCatalog } from '../providers/catalog-service';

// A worker: a Buddy run on the spawner's model, never the profile (untracked `codex exec`, 09-28).
export const WorkerSchema = z
  .object({
    provider: z.string().min(1).describe('Harness id, e.g. codex'),
    model: z.string().min(1).optional().describe("Catalog model id; absent: the harness's default"),
    reasoningEffort: z.string().min(1).optional().describe('Absent: default'),
  })
  .strict();
export const workerConversationConfig = (config: RunConfig): ConversationConfig =>
  configFromProviderPreferences({
    provider: ProviderSchema.parse(config.provider),
    model: config.model ?? undefined,
    reasoningEffort: config.reasoningEffort,
  });
/** A mention-chip pick as its `deliver` run's config; unnamed or disabled = default (decision J). */
export const runConfigOfPick = ({ provider, model, reasoning }: ConversationConfig): RunConfig => ({
  provider,
  model: model.mode === 'explicit' ? model.modelId : undefined,
  reasoningEffort: reasoning.mode === 'explicit' ? reasoning.effort : undefined,
});
/** Decision J: a provider-only run gets the catalog's default, recorded on the run at claim. */
export function providerDefaultModel(provider: string): string {
  const config = workerConversationConfig({ provider, model: undefined });
  const resolution = resolveConfigAgainstProviderCatalog(config);
  if (resolution.status !== 'resolved')
    throw new Error(`worker provider "${provider}": ${resolution.error.message}`);
  return resolution.value.modelId;
}
// κ at the tool boundary: an error naming the valid values, never a fallback to the profile.
export function checkedRunConfig(input: z.infer<typeof WorkerSchema>): RunConfig {
  const provider = ProviderSchema.safeParse(input.provider);
  const fail = (why: string) => new Error(`worker provider "${input.provider}" ${why}`);
  if (!provider.success) throw fail(`is unknown; one of ${ProviderSchema.options.join(', ')}`);
  if (harnessMcpCapability(provider.data) !== 'required')
    throw fail('cannot guarantee the Buddy tools');
  const resolution = resolveConfigAgainstProviderCatalog(workerConversationConfig(input));
  if (resolution.status === 'resolved') return input;
  const valid = resolution.error.validValues?.join(', ');
  throw new Error(`worker config: ${resolution.error.message}${valid ? ` (valid: ${valid})` : ''}`);
}
