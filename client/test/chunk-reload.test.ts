import assert from 'node:assert/strict';
import test from 'node:test';
import {
  CHUNK_RELOAD_WINDOW_MS,
  type ReloadEnv,
  isChunkLoadError,
  loadRouteChunk,
} from '../src/pwa/chunk-reload';

/**
 * Regression (journal group cf4a2fa6, 2026-12-15): a page open across a dev-server restart hit
 * "Failed to fetch dynamically imported module .../WorkspaceHome.tsx" and showed the error page.
 * One guarded reload recovers; a second failure within the window must surface, never loop.
 */
function fakeEnv(startAt = 1_000_000) {
  const store = new Map<string, string>();
  let clock = startAt;
  let reloads = 0;
  const env: ReloadEnv = {
    storage: { getItem: (k) => store.get(k) ?? null, setItem: (k, v) => void store.set(k, v) },
    now: () => clock,
    reload: () => {
      reloads += 1;
    },
  };
  return { env, reloads: () => reloads, advance: (ms: number) => (clock += ms) };
}

const stale = () =>
  Promise.reject(
    new TypeError(
      'Failed to fetch dynamically imported module: http://unleashd.localhost/src/components/buddies/WorkspaceHome.tsx'
    )
  );

test('recognises the stale-chunk failure in each browser wording only', () => {
  assert.ok(isChunkLoadError(new TypeError('Failed to fetch dynamically imported module: x')));
  assert.ok(isChunkLoadError(new TypeError('error loading dynamically imported module: x')));
  assert.ok(isChunkLoadError(new TypeError('Importing a module script failed.')));
  assert.ok(!isChunkLoadError(new Error('boom')));
});

test('a stale chunk reloads once, then surfaces instead of looping', async () => {
  const { env, reloads, advance } = fakeEnv();
  const first = loadRouteChunk(stale, env);
  const settled = await Promise.race([first.then(() => 'resolved'), Promise.resolve('waiting')]);
  assert.equal(settled, 'waiting'); // Suspense fallback stays up while the page reloads
  assert.equal(reloads(), 1);

  await assert.rejects(loadRouteChunk(stale, env), /dynamically imported module/);
  assert.equal(reloads(), 1);

  advance(CHUNK_RELOAD_WINDOW_MS + 1); // a later deploy may reload again
  void loadRouteChunk(stale, env);
  await Promise.resolve();
  assert.equal(reloads(), 2);
});

test('other failures and successes pass through untouched', async () => {
  const { env, reloads } = fakeEnv();
  assert.equal(await loadRouteChunk(() => Promise.resolve(7), env), 7);
  await assert.rejects(
    loadRouteChunk(() => Promise.reject(new Error('render bug')), env),
    /render bug/
  );
  assert.equal(reloads(), 0);
});
