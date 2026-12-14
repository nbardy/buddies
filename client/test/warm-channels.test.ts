import assert from 'node:assert/strict';
import test from 'node:test';
import { channelsToWarm } from '../src/components/buddies/channel-data';
import type { ChannelUnread } from '../src/components/buddies/types';

/** Fix-guard (perf audit 2026-12-14): a cold channel page fetched all 16 channel feeds. */
const entry = (id: string, unread = 0) => ({ channel: { id }, unread }) as unknown as ChannelUnread;

test('warms unread channels and the first few, never all 16', () => {
  const entries = Array.from({ length: 16 }, (_, i) => entry(`c${i}`, i === 12 ? 3 : 0));
  assert.deepEqual(channelsToWarm(entries), ['c12', 'c0', 'c1', 'c2', 'c3', 'c4']);
});

test('caps a long unread list', () => {
  const entries = Array.from({ length: 30 }, (_, i) => entry(`c${i}`, 1));
  assert.equal(channelsToWarm(entries).length, 8);
});
