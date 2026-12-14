/**
 * The phone's Home tab is the current page on every route it owns, not only `/`.
 *
 * NavLink replaced the shell's own `aria-current` with its route match, so on /chats (Home's
 * conversation list) no tab was current for a screen reader while Home still looked active.
 */
import assert from 'node:assert/strict';
import { register } from 'node:module';
import test from 'node:test';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter, Route, Routes } from 'react-router-dom';

register(
  `data:text/javascript,${encodeURIComponent(`
    export async function load(url, context, nextLoad) {
      if (url.endsWith('.css')) return { format: 'module', source: '', shortCircuit: true };
      return nextLoad(url, context);
    }
  `)}`,
  import.meta.url
);
const { Provider } = await import('jotai');
const { jotaiStore } = await import('../src/atoms/store');
const { ShellMobile } = await import('../src/mobile/components/ShellMobile');

const shell = (path: string) =>
  renderToStaticMarkup(
    <MemoryRouter initialEntries={[path]}>
      <Provider store={jotaiStore}>
        <Routes>
          <Route element={<ShellMobile />}>
            <Route path="*" element={null} />
          </Route>
        </Routes>
      </Provider>
    </MemoryRouter>
  );

test('the Home tab carries aria-current on /chats as well as /', () => {
  for (const path of ['/', '/chats']) {
    const current = shell(path).match(/<a [^>]*aria-current="page"[^>]*>/g) ?? [];
    assert.equal(current.length, 1, `${path}: one current tab`);
    assert.match(current[0], /aria-label="Home"/, `${path}: Home is current`);
  }
});
