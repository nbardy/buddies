/**
 * Fix-guard (perf audit 2026-12-14): the sidebar mounted every folder group with a conversation
 * in the last week (hundreds of throwaway worktree dirs, ~17K DOM nodes). Only the newest
 * VISIBLE_FOLDER_GROUPS may render until the owner asks for the rest.
 */
import assert from 'node:assert/strict';
import { register } from 'node:module';
import test from 'node:test';
import { Provider, createStore } from 'jotai';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';
import { rowsAtom } from '../src/atoms/conversations';
import { syntheticConversation } from './fixtures/synthetic-conversations';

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
const { Sidebar, VISIBLE_FOLDER_GROUPS } = await import('../src/components/Sidebar');

function renderSidebar(total: number, path = '/') {
  const store = createStore();
  const rows = Array.from({ length: total }, (_, i) => {
    const index = 1000 + i * 10; // never a buddy/child row (index % 10 === 0)
    return syntheticConversation(index, {
      cwd: `/Users/dev/git/folder-${i}`,
      activityAt: Date.now() - i * 1000,
      done: false,
    });
  });
  store.set(rowsAtom, new Map(rows.map((row) => [row.id, row])));
  const html = renderToStaticMarkup(
    <Provider store={store}>
      <MemoryRouter initialEntries={[path]}>
        <Sidebar />
      </MemoryRouter>
    </Provider>
  );
  const folders = [
    ...html.matchAll(/folder-group-name ui-truncate" title="\/Users\/dev\/git\/(folder-\d+)"/g),
  ].map((m) => m[1]);
  return { html, folders, rows };
}

test('folder groups past the window render only behind a show-more button', () => {
  const { html, folders } = renderSidebar(VISIBLE_FOLDER_GROUPS + 20);
  assert.equal(folders.length, VISIBLE_FOLDER_GROUPS);
  assert.ok(html.includes('show 20 more folders'));
});

test("the open chat's folder stays mounted past the window", () => {
  const total = VISIBLE_FOLDER_GROUPS + 20;
  const last = `folder-${total - 1}`;
  const { rows } = renderSidebar(total);
  const open = rows[total - 1];
  assert.ok(open);
  const { html, folders } = renderSidebar(total, `/chat/${open.id}`);
  assert.equal(folders.length, VISIBLE_FOLDER_GROUPS + 1);
  assert.equal(folders.at(-1), last);
  assert.ok(html.includes('show 19 more folders'));
});
