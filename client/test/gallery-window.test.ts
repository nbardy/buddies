/**
 * Fix-guard (perf audit 2026-12-14): the Gallery mounted every project group. The window keeps
 * the newest GALLERY_GROUP_WINDOW and reports how many are held back.
 */
import assert from 'node:assert/strict';
import { register } from 'node:module';
import test from 'node:test';

register(
  `data:text/javascript,${encodeURIComponent(`
    export async function load(url, context, nextLoad) {
      if (url.endsWith('.css')) return { format: 'module', source: '', shortCircuit: true };
      return nextLoad(url, context);
    }
  `)}`,
  import.meta.url
);
Object.assign(globalThis, {
  document: { documentElement: {} },
  getComputedStyle: () => ({ getPropertyValue: () => '' }),
});
const { GALLERY_GROUP_WINDOW, windowGroups } = await import('../src/components/Gallery');

test('a long list draws one window and counts the rest', () => {
  const groups = Array.from({ length: 100 }, (_, i) => i);
  const { shown, hidden } = windowGroups(groups, GALLERY_GROUP_WINDOW);
  assert.equal(shown.length, GALLERY_GROUP_WINDOW);
  assert.equal(shown[0], 0);
  assert.equal(hidden, 100 - GALLERY_GROUP_WINDOW);
  assert.equal(windowGroups(groups, 500).hidden, 0);
});
