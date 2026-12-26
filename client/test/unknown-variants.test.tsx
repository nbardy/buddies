import assert from 'node:assert/strict';
import { register } from 'node:module';
import test from 'node:test';
import {
  ExpeditionRow,
  MessagePageSchema,
  classifyServerFrame,
  expeditionState,
} from '@unleashd/shared';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';
import { EXPEDITION_STATE, isSettled } from '../src/components/buddies/expedition-data';
import { groupChatMessages } from '../src/utils/chat-message-groups';

register(
  `data:text/javascript,${encodeURIComponent(`
    export async function load(url, context, nextLoad) {
      if (url.endsWith('.css')) return { format: 'module', source: '', shortCircuit: true };
      return nextLoad(url, context);
    }
  `)}`,
  import.meta.url
);
const { TranscriptGroup } = await import('../src/views/transcript/TranscriptGroup');

// A tab stays open across a deploy, so it meets statuses and parts its code has never heard of.
// On 2026-12-16 `proposed` and the `expedition` part each made a loaded tab drop the whole list.

const row = (id: string, status: string) => ({
  id,
  workspaceId: 'w',
  at: 1,
  managerId: 'b',
  status,
  goal: 'g',
  budget: { usd: 1, hours: 1 },
  spend: 0,
  reserved: 0,
  steps: [],
  questions: [],
});

test('an expedition status from a newer server keeps the list and reads as unknown', () => {
  const rows = ExpeditionRow.array().parse([
    row('a', 'running'),
    row('p', 'paused'),
    row('b', 'paused_v9'),
  ]);
  assert.deepEqual(rows.map(expeditionState), ['running', 'paused', 'unknown']);
  assert.equal(isSettled(rows[1]), false, 'a paused run is non-terminal and stays polled');
  assert.equal(EXPEDITION_STATE[expeditionState(rows[1])], 'Paused');
  assert.equal(isSettled(rows[2]), false, 'it is still polled');
  assert.match(EXPEDITION_STATE[expeditionState(rows[2])], /Reload/);
});

const message = (parts: unknown[]) => ({
  role: 'assistant',
  body: { t: 'parts', parts },
  timestamp: '2026-12-16T00:00:00Z',
});

test('a transcript part from a newer server keeps the page and shows a reload line', () => {
  const page = MessagePageSchema.parse({
    epoch: 0,
    afterSeq: -1,
    total: 1,
    messages: [
      message([
        { t: 'text', text: 'before' },
        { t: 'hologram_v9', data: 1 },
      ]),
    ],
  });
  const [group] = groupChatMessages(page.messages);
  const html = renderToStaticMarkup(
    <MemoryRouter>
      <TranscriptGroup
        group={group}
        isLastGroup
        lastMessageRef={{ current: null }}
        workingDirectory="/"
        presentation="hover"
      />
    </MemoryRouter>
  );
  assert.match(html, /before/);
  assert.match(html, /Reload the page to see this \(hologram_v9\)/);
});

test('the socket accepts the unknown part and still rejects a malformed known one', () => {
  const frame = (part: unknown) =>
    classifyServerFrame({
      type: 'message',
      conversationId: 'c1',
      role: 'assistant',
      body: { t: 'parts', parts: [part] },
    }).t;
  assert.equal(frame({ t: 'hologram_v9' }), 'message');
  assert.equal(frame({ t: 'expedition' }), 'invalid');
  assert.equal(frame({ text: 'no tag' }), 'invalid');
});
