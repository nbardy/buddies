import assert from 'node:assert/strict';
import test from 'node:test';
import type { BuddiesCore } from '../src/buddies/core';
import { composeBriefing } from '../src/buddies/briefing';

// Regression 2026-12-07: the memory generation included the working-memory revision, so every
// memory-reviewer write made each live session re-send the whole ~5k-token briefing (15 of 16
// re-briefs in 3 days). Only identity, soul and long-term memory may change it.
test('working memory edits do not change the briefing generation', async () => {
  const docs = { soul: 1, working: 1, long_term: 1 };
  const doc = (kind: keyof typeof docs) => ({
    revision: docs[kind],
    content: `${kind} v${docs[kind]}`,
  });
  const core = {
    getBuddy: async () => ({ id: 'b1', name: 'Ada', role: 'lead', status: 'active' }),
    listWorkspaces: async () => [{ id: 'w1', name: 'W', rootPath: '/tmp' }],
    readDoc: async (_actor: unknown, query: { kind: keyof typeof docs }) => doc(query.kind),
    listTasks: async () => [],
  } as unknown as BuddiesCore;
  const generation = async () =>
    (
      await composeBriefing(core, { buddyId: 'b1', workspaceId: 'w1' }, {
        kind: 'agent',
        provider: 'codex',
      } as never)
    ).memoryGeneration;

  const before = await generation();
  docs.working += 1;
  assert.equal(await generation(), before, 'a working-memory write keeps the generation');
  docs.long_term += 1;
  assert.notEqual(await generation(), before, 'a long-term memory write changes it');
});
