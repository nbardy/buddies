import assert from 'node:assert/strict';
import test from 'node:test';
import {
  ConversationListPageSchema,
  PROTOCOL_VERSION,
  type ServerMessage,
  classifyServerFrame,
  encodeRows,
} from '@unleashd/shared';
import {
  handleMessage,
  loadConversationDetails,
  loadMoreConversations,
  retryConversationDetails,
  setTranscriptViewed,
} from '../src/atoms/actions';
import {
  conversationListMetaAtom,
  rowFamily,
  rowsAtom,
  transcriptFamily,
} from '../src/atoms/conversations';
import { jotaiStore } from '../src/atoms/store';
import {
  syntheticConversation,
  syntheticDetail,
  syntheticId,
} from './fixtures/synthetic-conversations';

function sendHello(overrides: Record<string, unknown> = {}): void {
  const frame = classifyServerFrame({
    type: 'hello',
    protocol: { version: PROTOCOL_VERSION },
    defaultCwd: '/',
    loading: false,
    archivedBuddyIds: [],
    ...encodeRows([]),
    ...overrides,
  });
  assert.equal(frame.t, 'message');
  if (frame.t === 'message') handleMessage(frame.message as ServerMessage);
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

test('hello without pagination fields stays backward compatible', () => {
  const row = syntheticConversation(1, { id: syntheticId(1) });
  sendHello({ ...encodeRows([row]) });
  assert.deepEqual(jotaiStore.get(conversationListMetaAtom), {
    totalRows: null,
    hasMore: false,
    nextCursor: null,
    loadingMore: false,
  });
  assert.equal(jotaiStore.get(rowFamily(row.id))?.id, row.id);
});

test('bounded hello + loadMoreConversations pages older rows into rowsAtom', async () => {
  const newer = syntheticConversation(10, { id: syntheticId(10), activityAt: 2000 });
  const older = syntheticConversation(9, { id: syntheticId(9), activityAt: 1000 });
  sendHello({
    ...encodeRows([newer]),
    totalRows: 2,
    hasMore: true,
    nextCursor: { activityAt: newer.activityAt, id: newer.id },
  });
  assert.deepEqual(jotaiStore.get(conversationListMetaAtom), {
    totalRows: 2,
    hasMore: true,
    nextCursor: { activityAt: newer.activityAt, id: newer.id },
    loadingMore: false,
  });

  const seenUrls: string[] = [];
  await withFetch(
    (async (input: string) => {
      seenUrls.push(input);
      return new Response(
        JSON.stringify({
          ...encodeRows([older]),
          totalRows: 2,
          hasMore: false,
          nextCursor: null,
        })
      );
    }) as typeof fetch,
    () => loadMoreConversations(50)
  );

  assert.equal(
    seenUrls[0],
    `/api/conversations?limit=50&beforeActivityAt=${newer.activityAt}&beforeId=${encodeURIComponent(newer.id)}`
  );
  assert.equal(jotaiStore.get(rowsAtom).size, 2);
  assert.equal(jotaiStore.get(rowFamily(older.id))?.id, older.id);
  assert.deepEqual(jotaiStore.get(conversationListMetaAtom), {
    totalRows: 2,
    hasMore: false,
    nextCursor: null,
    loadingMore: false,
  });
});

test('loadConversationDetails hydrates a missing older row from detail.row in 1 RTT', async () => {
  const older = syntheticConversation(20, {
    id: syntheticId(20),
    label: 'Older deep link',
    messageCount: 1,
  });
  sendHello({
    totalRows: 5,
    hasMore: true,
    nextCursor: { activityAt: 9999, id: syntheticId(99) },
  });

  const calls: string[] = [];
  await withFetch(
    (async (input: string) => {
      calls.push(input);
      if (input.includes('/messages')) {
        return new Response(
          JSON.stringify({
            epoch: 0,
            total: 1,
            afterSeq: -1,
            messages: [{ role: 'user', body: { t: 'text', text: 'hi' }, timestamp: 0 }],
          })
        );
      }
      return new Response(JSON.stringify(syntheticDetail(older.id, { row: older })));
    }) as typeof fetch,
    () => loadConversationDetails(older.id)
  );

  assert.equal(calls.length, 2, 'detail and tail messages fetch together in 1 parallel RTT');
  assert.equal(jotaiStore.get(rowFamily(older.id))?.label, 'Older deep link');
  assert.equal(jotaiStore.get(transcriptFamily(older.id)).tag, 'loaded');
});

test('archived Buddy detail.row is rejected as notFound instead of entering rowsAtom', async () => {
  const archived = syntheticConversation(21, {
    id: syntheticId(21),
    kind: { t: 'buddy', buddyId: 'retired', workspaceId: 'work', visibility: 'foreground' },
    messageCount: 1,
  });
  sendHello({
    archivedBuddyIds: ['retired'],
    totalRows: 5,
    hasMore: true,
    nextCursor: { activityAt: 9999, id: syntheticId(99) },
  });

  await withFetch(
    (async (input: string) => {
      if (input.includes('/messages')) {
        return new Response(JSON.stringify({ epoch: 0, total: 0, afterSeq: -1, messages: [] }));
      }
      return new Response(JSON.stringify(syntheticDetail(archived.id, { row: archived })));
    }) as typeof fetch,
    () => loadConversationDetails(archived.id)
  );

  assert.equal(jotaiStore.get(rowFamily(archived.id)), null);
  const transcript = jotaiStore.get(transcriptFamily(archived.id));
  assert.equal(transcript.tag, 'failed');
  assert.equal(transcript.notFound, true);
});

test('transient 503 marks notFound false and retryConversationDetails recovers; 404 marks notFound true', async () => {
  const id503 = syntheticId(30);
  const row503 = syntheticConversation(30, { id: id503, messageCount: 0 });
  const id404 = syntheticId(31);
  sendHello({ totalRows: 5, hasMore: true, nextCursor: { activityAt: 5000, id: id503 } });

  await withFetch((async () => new Response('busy', { status: 503 })) as typeof fetch, () =>
    loadConversationDetails(id503)
  );
  let state = jotaiStore.get(transcriptFamily(id503));
  assert.equal(state.tag, 'failed');
  assert.equal(state.notFound, false);

  await withFetch(
    (async (input: string) => {
      if (input.includes('/messages')) {
        return new Response(JSON.stringify({ epoch: 0, total: 0, afterSeq: -1, messages: [] }));
      }
      return new Response(JSON.stringify(syntheticDetail(id503, { row: row503 })));
    }) as typeof fetch,
    () => retryConversationDetails(id503)
  );
  state = jotaiStore.get(transcriptFamily(id503));
  assert.equal(state.tag, 'loaded');
  assert.equal(jotaiStore.get(rowFamily(id503))?.id, id503);

  await withFetch((async () => new Response('missing', { status: 404 })) as typeof fetch, () =>
    loadConversationDetails(id404)
  );
  const missing = jotaiStore.get(transcriptFamily(id404));
  assert.equal(missing.tag, 'failed');
  assert.equal(missing.notFound, true);
});

test('handleReady preserves a strictly older nextCursor', () => {
  const keep = syntheticConversation(40, { id: syntheticId(40), activityAt: 2000 });
  const olderCursor = { activityAt: 1000, id: 'a' };
  const newerCursor = { activityAt: 2000, id: 'z' };
  sendHello({
    ...encodeRows([keep]),
    totalRows: 10,
    hasMore: true,
    nextCursor: olderCursor,
  });

  const frame = classifyServerFrame({
    type: 'ready',
    conversationIds: [keep.id],
    totalRows: 10,
    hasMore: true,
    nextCursor: newerCursor,
  });
  assert.equal(frame.t, 'message');
  if (frame.t === 'message') handleMessage(frame.message as ServerMessage);

  assert.deepEqual(jotaiStore.get(conversationListMetaAtom).nextCursor, olderCursor);

  const tieOlder = classifyServerFrame({
    type: 'ready',
    conversationIds: [keep.id],
    totalRows: 10,
    hasMore: true,
    nextCursor: { activityAt: 1000, id: '0' },
  });
  assert.equal(tieOlder.t, 'message');
  if (tieOlder.t === 'message') handleMessage(tieOlder.message as ServerMessage);

  assert.deepEqual(jotaiStore.get(conversationListMetaAtom).nextCursor, {
    activityAt: 1000,
    id: '0',
  });
});

test('ConversationListPageSchema accepts final page with omitted or null nextCursor', () => {
  const withNull = ConversationListPageSchema.safeParse({
    ...encodeRows([]),
    totalRows: 0,
    hasMore: false,
    nextCursor: null,
  });
  assert.equal(withNull.success, true);

  const omitted = ConversationListPageSchema.safeParse({
    ...encodeRows([]),
    totalRows: 0,
    hasMore: false,
  });
  assert.equal(omitted.success, true);
});

test('mid-flight deletion does not resurrect detail.row', async () => {
  const stored = new Map<string, string>();
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: {
      getItem: (key: string) => stored.get(key) ?? null,
      setItem: (key: string, value: string) => stored.set(key, value),
      removeItem: (key: string) => stored.delete(key),
    },
  });
  const existing = syntheticConversation(50, { id: syntheticId(50), messageCount: 0 });
  sendHello({ ...encodeRows([existing]), totalRows: 1, hasMore: false, nextCursor: null });

  await withFetch(
    (async (input: string) => {
      if (input.includes('/messages')) {
        handleMessage({ type: 'removed', ids: [existing.id] } as ServerMessage);
        return new Response(JSON.stringify({ epoch: 0, total: 0, afterSeq: -1, messages: [] }));
      }
      return new Response(JSON.stringify(syntheticDetail(existing.id, { row: existing })));
    }) as typeof fetch,
    () => loadConversationDetails(existing.id)
  );

  assert.equal(jotaiStore.get(rowFamily(existing.id)), null);
  assert.equal(jotaiStore.get(transcriptFamily(existing.id)).tag, 'absent');
});

test('omitted detail.row when row is absent settles to notFound instead of spinning', async () => {
  const missingId = syntheticId(51);
  sendHello({
    totalRows: 5,
    hasMore: true,
    nextCursor: { activityAt: 9999, id: syntheticId(99) },
  });

  await withFetch(
    (async (input: string) => {
      if (input.includes('/messages')) {
        return new Response(JSON.stringify({ epoch: 0, total: 0, afterSeq: -1, messages: [] }));
      }
      return new Response(JSON.stringify(syntheticDetail(missingId)));
    }) as typeof fetch,
    () => loadConversationDetails(missingId)
  );

  assert.equal(jotaiStore.get(rowFamily(missingId)), null);
  const transcript = jotaiStore.get(transcriptFamily(missingId));
  assert.equal(transcript.tag, 'failed');
  assert.equal(transcript.notFound, true);
});

test('setTranscriptViewed refcounts nested mounts against eviction', async () => {
  const ids = Array.from({ length: 30 }, (_, index) => syntheticId(600 + index));
  const rows = ids.map((id, index) => syntheticConversation(600 + index, { id, messageCount: 0 }));
  sendHello({ ...encodeRows(rows), totalRows: rows.length, hasMore: false, nextCursor: null });

  const pinned = ids[0] as string;
  const fakeFetch = (async (input: string) => {
    const match = /\/api\/conversations\/([^/]+)/.exec(input);
    const id = match ? decodeURIComponent(match[1]) : pinned;
    if (input.includes('/messages')) {
      return new Response(JSON.stringify({ epoch: 0, total: 0, afterSeq: -1, messages: [] }));
    }
    return new Response(JSON.stringify(syntheticDetail(id)));
  }) as typeof fetch;

  await withFetch(fakeFetch, async () => {
    setTranscriptViewed(pinned, true);
    setTranscriptViewed(pinned, true);
    await loadConversationDetails(pinned);
    setTranscriptViewed(pinned, false);
    for (const id of ids.slice(1)) {
      await loadConversationDetails(id);
    }
    assert.equal(jotaiStore.get(transcriptFamily(pinned)).tag, 'loaded');
    setTranscriptViewed(pinned, false);
  });
});
