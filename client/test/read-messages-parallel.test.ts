import assert from 'node:assert/strict';
import test from 'node:test';
import { readConversationMessages, refreshTranscript } from '../src/atoms/actions';
import { setLoaded } from './fixtures/client-store';
import { syntheticId } from './fixtures/synthetic-conversations';

/**
 * Regression (perf audit 2026-12-14): opening a 4877-message chat awaited ten 500-message pages
 * one after another. Once the first page names `total`, the rest must be in flight together, and
 * the result must still be every message in order.
 */
function serve(total: number, cap: number, onFetch: () => void = () => {}) {
  let inFlight = 0;
  const stats = { peak: 0 };
  const fake = (async (input: string) => {
    const url = new URL(input, 'http://x');
    const after = Number(url.searchParams.get('afterSeq'));
    const limit = Math.min(cap, Number(url.searchParams.get('limit')));
    onFetch();
    inFlight += 1;
    stats.peak = Math.max(stats.peak, inFlight);
    await new Promise((resolve) => setTimeout(resolve, 5));
    inFlight -= 1;
    const messages = [];
    for (let seq = after + 1; seq < Math.min(total, after + 1 + limit); seq += 1) {
      messages.push({ role: 'user', body: { t: 'text', text: `m${seq}` }, timestamp: 0 });
    }
    return new Response(JSON.stringify({ epoch: 0, total, afterSeq: after, messages }));
  }) as typeof fetch;
  return { fake, stats };
}

async function load(index: number, fake: typeof fetch) {
  const id = syntheticId(index);
  setLoaded(id, []);
  const realFetch = globalThis.fetch;
  globalThis.fetch = fake;
  try {
    await refreshTranscript(id);
  } finally {
    globalThis.fetch = realFetch;
  }
  return readConversationMessages(id) as readonly { body: { text: string } }[];
}

function assertInOrder(messages: readonly { body: { text: string } }[], total: number) {
  assert.equal(messages.length, total);
  for (const [seq, message] of messages.entries()) assert.equal(message.body.text, `m${seq}`);
}

test('history pages after the first are requested concurrently and joined in order', async () => {
  const total = 1700;
  const { fake, stats } = serve(total, Number.POSITIVE_INFINITY);
  assertInOrder(await load(900, fake), total);
  assert.ok(stats.peak >= 3, `later pages overlapped (peak in flight ${stats.peak})`);
});

test('a short page is read on sequentially, never left as a gap', async () => {
  // A server capping pages below the client's limit: parallel cursors would skip seqs.
  const total = 1700;
  const { fake } = serve(total, 300);
  assertInOrder(await load(901, fake), total);
});
