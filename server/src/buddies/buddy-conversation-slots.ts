import { createHash } from 'node:crypto';
import type { BuddyContext, ConversationConfig } from '@unleashd/shared';
import type { ConfigProvenance, ConversationRecord } from '../conversations/config-records';
import type { ConversationRuntime } from '../conversations/runtime';

// A Buddy's STABLE conversations (its DM, its seat per channel thread) have an id derived per
// generation; the record of each id is the whole state: absent (the first free generation),
// deleted (unusable forever) or live (reopen it; its config is the seat's remembered pick). A later
// generation exists only because an earlier one was deleted or replaced on another PROVIDER.

export type ConversationSlot =
  | { kind: 'absent' }
  | { kind: 'deleted' }
  | { kind: 'live'; config: ConversationConfig; provenance?: ConfigProvenance };

export const slotOf = (record: ConversationRecord | undefined): ConversationSlot =>
  !record
    ? { kind: 'absent' }
    : record.status === 'deleted'
      ? { kind: 'deleted' }
      : { kind: 'live', config: record.config, provenance: record.provenance };

type Open = { context: BuddyContext; conversationId: string; commandId: string };
type Choice = { config?: ConversationConfig; provenance?: ConfigProvenance };
export interface StableConversationPorts {
  slot(conversationId: string): Promise<ConversationSlot>;
  /** The runtime, built from its stored record when cold (runtimes.ts `materialize`). */
  getConversation(id: string): Promise<ConversationRuntime | undefined>;
  ensureConversationReady(conversation: ConversationRuntime): Promise<ConversationRuntime>;
  /** Omitted config: the Buddy's profile default, resolved by the creation service. */
  createConversation(
    input: Open & Choice & { deferInitialMessage: true }
  ): Promise<ConversationRuntime>;
  /** Run a live one on `config` from its next turn (runtime-config.ts `replaceRuntimeConfig`). */
  reconfigure(
    c: ConversationRuntime,
    config: ConversationConfig,
    provenance?: ConfigProvenance
  ): Promise<void>;
}
type Slots = Pick<StableConversationPorts, 'slot'>;

const MAX_GENERATIONS = 32;
const PROBE_WIDTH = 4;

/** One request's view of the slots (each id read once); never a process cache: picks change them. */
export function memoSlots(ports: Slots) {
  const reads = new Map<string, Promise<ConversationSlot>>();
  return {
    slot(conversationId: string): Promise<ConversationSlot> {
      const read = reads.get(conversationId) ?? ports.slot(conversationId);
      reads.set(conversationId, read);
      return read;
    },
  };
}

/** A UUID-shaped id derived from a seed: a tuple names the same transcript across restarts. */
export function stableConversationId(seed: string): string {
  const hex = createHash('sha256').update(seed).digest('hex');
  const variant = ((Number.parseInt(hex[16], 16) & 0x3) | 0x8).toString(16);
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-5${hex.slice(13, 16)}-${variant}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

export type LiveConversation = Choice & { conversationId: string; config: ConversationConfig };

/** The current generation (null when none lives), every live id oldest first, the first unused. */
export async function scanGenerations(
  ports: Slots,
  idOf: (generation: number) => string
): Promise<{ current: LiveConversation | null; live: string[]; next(): string }> {
  let current: LiveConversation | null = null;
  const live: string[] = [];
  // Fix-guard (2026-10-23 threads request storm, up to 32 serial reads per seat): probe
  // PROBE_WIDTH at a time, applied in order. Guard: server/test/thread-seats-reads.test.ts.
  for (let start = 0; start < MAX_GENERATIONS; start += PROBE_WIDTH) {
    const ids = Array.from({ length: PROBE_WIDTH }, (_, i) => idOf(start + i));
    const slots = await Promise.all(ids.map((id) => ports.slot(id)));
    for (const [i, slot] of slots.entries()) {
      if (slot.kind === 'absent') return { current, live, next: () => ids[i] };
      current = null;
      if (slot.kind !== 'live') continue;
      current = { conversationId: ids[i], config: slot.config, provenance: slot.provenance };
      live.push(ids[i]);
    }
  }
  return {
    current,
    live,
    next: () => {
      throw new Error(`Every conversation generation here is used (${MAX_GENERATIONS})`);
    },
  };
}

// Pattern: lazy-runtimes (docs/patterns.md#lazy-runtimes)
/** Reopen a stored record's runtime, else create it. Replaying the create over a cold record would
 * rebuild the seat from THIS call's config. Guard: server/test/lazy-buddy-runtimes.test.ts. */
export async function openConversation(
  ports: StableConversationPorts,
  input: Open & Choice
): Promise<ConversationRuntime> {
  const existing = await ports.getConversation(input.conversationId);
  if (existing) return ports.ensureConversationReady(existing);
  return ports.createConversation({ ...input, deferInitialMessage: true });
}
