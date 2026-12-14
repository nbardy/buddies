import assert from 'node:assert/strict';
import test from 'node:test';
import {
  loadConversationDetails,
  loadEarlierMessages,
  loadFullHistory,
  refreshTranscript,
} from '../src/atoms/actions';
import {
  baseOf,
  groupsFamily,
  messagesOf,
  totalOf,
  transcriptFamily,
} from '../src/atoms/conversations';
import { jotaiStore } from '../src/atoms/store';
import { bodiesStep } from '../src/hooks/useConversationBodies';
import { setRows } from './fixtures/client-store';
import {
  syntheticConversation,
  syntheticDetail,
  syntheticId,
} from './fixtures/synthetic-conversations';

/**
 * Perceived speed (2026-12-14): a long chat opens on its NEWEST page and backfills older pages on
 * scroll-up. `messages[i]` is seq `base + i`, so every consumer that used to read "index = seq"
 * must go through `base`: the refresh cursor, the row-count comparison, the group keys.
 */
const TOTAL = 1000;
const TAIL = 200;

function serve(total: number) {
  const urls: string[] = [];
  const fake = (async (input: string) => {
    urls.push(input);
    if (!input.includes('/messages')) {
      const id = input.split('/').pop() as string;
      return new Response(JSON.stringify(syntheticDetail(id)));
    }
    const url = new URL(input, 'http://x');
    const limit = Number(url.searchParams.get('limit') ?? 500);
    let after: number;
    let take = limit;
    if (url.searchParams.has('tail')) {
      take = Number(url.searchParams.get('tail'));
      after = Math.max(total - take - 1, -1);
    } else if (url.searchParams.has('beforeSeq')) {
      const before = Number(url.searchParams.get('beforeSeq'));
      after = Math.max(before - limit - 1, -1);
      take = before - 1 - after;
    } else after = Number(url.searchParams.get('afterSeq'));
    const messages = [];
    for (let seq = after + 1; seq < Math.min(total, after + 1 + take); seq += 1) {
      messages.push({ role: 'user', body: { t: 'text', text: `m${seq}` }, timestamp: 0 });
    }
    return new Response(JSON.stringify({ epoch: 0, total, afterSeq: after, messages }));
  }) as typeof fetch;
  return { fake, urls };
}

async function withFetch<T>(fake: typeof fetch, run: () => Promise<T>): Promise<T> {
  const real = globalThis.fetch;
  globalThis.fetch = fake;
  try {
    return await run();
  } finally {
    globalThis.fetch = real;
  }
}

const texts = (id: string) =>
  messagesOf(jotaiStore.get(transcriptFamily(id))).map((m) =>
    m.body.t === 'text' ? m.body.text : ''
  );

test('open reads only the newest page; older pages prepend with seqs intact', async () => {
  const id = syntheticId(950);
  const { fake, urls } = serve(TOTAL);
  setRows([syntheticConversation(950, { id, messageCount: TOTAL })]);
  await withFetch(fake, async () => {
    await loadConversationDetails(id);
    assert.deepEqual(
      urls.filter((u) => u.includes('/messages')),
      [`/api/conversations/${id}/messages?tail=${TAIL}`]
    );
    let transcript = jotaiStore.get(transcriptFamily(id));
    assert.equal(baseOf(transcript), TOTAL - TAIL);
    assert.equal(totalOf(transcript), TOTAL);
    assert.equal(texts(id)[0], `m${TOTAL - TAIL}`);
    assert.equal(bodiesStep(transcript, TOTAL), 'none', 'row count == base + loaded');
    const firstGroup = jotaiStore.get(groupsFamily(id))[0].firstMessageIndex;
    assert.equal(firstGroup, TOTAL - TAIL, 'group keys are seqs');

    await loadEarlierMessages(id);
    transcript = jotaiStore.get(transcriptFamily(id));
    assert.equal(baseOf(transcript), TOTAL - TAIL - 300);
    const held = texts(id);
    assert.equal(held.length, TAIL + 300);
    for (const [i, text] of held.entries()) assert.equal(text, `m${baseOf(transcript) + i}`);
    assert.equal(bodiesStep(transcript, TOTAL), 'none');

    // A refresh after growth asks for seqs after what we hold, in absolute terms.
    const grown = serve(TOTAL + 2);
    await withFetch(grown.fake, () => refreshTranscript(id));
    const refresh = grown.urls.find((u) => u.includes('afterSeq'));
    assert.match(refresh ?? '', /afterSeq=998&/, 'cursor is the seq before the last held message');
    assert.equal(totalOf(jotaiStore.get(transcriptFamily(id))), TOTAL + 2);
  });
});

test('loadFullHistory walks to seq 0 and returns every message in order', async () => {
  const id = syntheticId(951);
  const { fake } = serve(TOTAL);
  setRows([syntheticConversation(951, { id, messageCount: TOTAL })]);
  await withFetch(fake, async () => {
    await loadConversationDetails(id);
    const all = await loadFullHistory(id);
    assert.equal(all.length, TOTAL);
    assert.equal(baseOf(jotaiStore.get(transcriptFamily(id))), 0);
    for (const [seq, m] of all.entries())
      assert.equal(m.body.t === 'text' && m.body.text, `m${seq}`);
  });
});
