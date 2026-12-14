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
test('history pages after the first are requested concurrently and joined in order', async () => {
  const id = syntheticId(900);
  setLoaded(id, []);
  const total = 1700;
  let inFlight = 0;
  let peak = 0;
  const realFetch = globalThis.fetch;
  globalThis.fetch = (async (input: string) => {
    const url = new URL(input, 'http://x');
    const after = Number(url.searchParams.get('afterSeq'));
    const limit = Number(url.searchParams.get('limit'));
    inFlight += 1;
    peak = Math.max(peak, inFlight);
    await new Promise((resolve) => setTimeout(resolve, 5));
    inFlight -= 1;
    const messages = [];
    for (let seq = after + 1; seq < Math.min(total, after + 1 + limit); seq += 1) {
      messages.push({ role: 'user', body: { t: 'text', text: `m${seq}` }, timestamp: 0 });
    }
    return new Response(JSON.stringify({ epoch: 0, total, afterSeq: after, messages }));
  }) as typeof fetch;
  try {
    await refreshTranscript(id);
  } finally {
    globalThis.fetch = realFetch;
  }
  const messages = readConversationMessages(id);
  assert.equal(messages.length, total);
  const probe = messages[1234] as { body: { text: string } };
  assert.equal(probe.body.text, 'm1234');
  assert.ok(peak >= 3, `later pages overlapped (peak in flight ${peak})`);
});
