import { z } from 'zod';
import { BuddyBuilderEventSchema, BuddyWorkerThreadSchema } from './buddy.js';

export const AskUserQuestionSchema = z.object({
  questions: z.array(
    z.object({
      question: z.string(),
      header: z.string().optional(),
      options: z.array(z.object({ label: z.string(), description: z.string().optional() })),
      multiSelect: z.boolean().optional(),
    })
  ),
});
export type AskUserQuestion = z.infer<typeof AskUserQuestionSchema>;

// Pattern: sum-types (docs/patterns.md#sum-types)
// Ordered transcript content. The text projection is for search/copy; widgets and tools
// remain facts from provider ingress, never markers that the renderer must rediscover.
const KnownContentPartSchema = z.discriminatedUnion('t', [
  z.object({ t: z.literal('text'), text: z.string() }),
  z.object({
    t: z.literal('tool'),
    name: z.string(),
    input: z.unknown().optional(),
    displayText: z.string().optional(),
    status: z.string().optional(),
  }),
  z.object({ t: z.literal('question'), question: AskUserQuestionSchema }),
  z.object({ t: z.literal('buddy_builder_result'), event: BuddyBuilderEventSchema }),
  z.object({ t: z.literal('buddy_worker_thread'), thread: BuddyWorkerThreadSchema }),
  // A Buddy's expedition proposal (the `expedition` tool's receipt): the owner's chip for run `id`.
  z.object({ t: z.literal('expedition'), id: z.string() }),
  // Legacy: stored parts of old `oompa run` launches (ingest parts_json). Never produced now.
  z.object({ t: z.literal('swarm_launch'), command: z.string() }),
  // A part a newer server wrote that this client has no variant for; `kind` is its `t`.
  z.object({ t: z.literal('unknown'), kind: z.string() }),
]);

// Fix-guard: the `expedition` part (2026-12-16) made every tab loaded before that deploy reject the
// whole message page. Only a `t` outside the union becomes `unknown`; a malformed known part is
// still an error. Guard: client/test/unknown-variants.test.tsx.
export const ContentPartSchema = z.preprocess((value) => {
  const kind = (value as { t?: unknown } | null | undefined)?.t;
  return typeof kind === 'string' && !KnownContentPartSchema.optionsMap.has(kind)
    ? { t: 'unknown', kind }
    : value;
}, KnownContentPartSchema);
export type ContentPart = z.infer<typeof ContentPartSchema>;

export const MessageBodySchema = z.discriminatedUnion('t', [
  z.object({ t: z.literal('text'), text: z.string() }),
  z.object({ t: z.literal('parts'), parts: z.array(ContentPartSchema).min(1) }),
]);
export type MessageBody = z.infer<typeof MessageBodySchema>;

/** Visible prose in order; structured tool and receipt parts have no prose projection. */
export function bodyText(body: MessageBody): string {
  return body.t === 'text'
    ? body.text
    : body.parts.map((part) => (part.t === 'text' ? part.text : '')).join('');
}
