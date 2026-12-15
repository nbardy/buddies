import assert from 'node:assert/strict';
import test from 'node:test';
import {
  CHUNK_RELOAD_WINDOW_MS,
  type ReloadEnv,
  createChunkLoader,
  isChunkLoadError,
} from '../src/pwa/chunk-reload';

/**
 * Regression (journal group cf4a2fa6, 2026-12-15): a page open across a dev-server restart hit
 * "Failed to fetch dynamically imported module .../WorkspaceHome.tsx" and showed the error page.
 * One guarded reload recovers; a second failure within the window must surface, never loop.
 */
function fakeTab() {
  const store = new Map<string, string>();
  let clock = 1_000_000;
  let reloads = 0;
  let serverReady: () => Promise<boolean> = () => Promise.resolve(true);
  const env: ReloadEnv = {
    storage: () => ({
      getItem: (k) => store.get(k) ?? null,
      setItem: (k, v) => void store.set(k, v),
    }),
    now: () => clock,
    reload: () => {
      reloads += 1;
    },
    serverReady: () => serverReady(),
  };
  return {
    /** A fresh page load in the same tab: new module state, same sessionStorage. */
    page: () => createChunkLoader(env),
    env,
    reloads: () => reloads,
    advance: (ms: number) => (clock += ms),
    server: (ready: () => Promise<boolean>) => (serverReady = ready),
  };
}

const stale = () =>
  Promise.reject(
    new TypeError(
      'Failed to fetch dynamically imported module: http://unleashd.localhost/src/components/buddies/WorkspaceHome.tsx'
    )
  );

const tick = () => new Promise((resolve) => setImmediate(resolve));
/** 'waiting' while the Suspense fallback would still be up. */
async function stateOf(promise: Promise<unknown>) {
  let state = 'waiting';
  promise.then(
    () => (state = 'resolved'),
    () => (state = 'rejected')
  );
  await tick();
  return state;
}

test('recognises the stale-chunk failure in each browser wording only', () => {
  assert.ok(isChunkLoadError(new TypeError('Failed to fetch dynamically imported module: x')));
  assert.ok(isChunkLoadError(new TypeError('error loading dynamically imported module: x')));
  assert.ok(isChunkLoadError(new TypeError('Importing a module script failed.')));
  assert.ok(!isChunkLoadError(new Error('boom')));
});

test('a stale chunk reloads once, then surfaces instead of looping', async () => {
  const tab = fakeTab();
  assert.equal(await stateOf(tab.page()(stale)), 'waiting');
  assert.equal(tab.reloads(), 1);

  const reloaded = tab.page();
  await assert.rejects(reloaded(stale), /dynamically imported module/);
  assert.equal(tab.reloads(), 1);

  tab.advance(CHUNK_RELOAD_WINDOW_MS + 1); // a later deploy may reload again, same page
  assert.equal(await stateOf(reloaded(stale)), 'waiting');
  assert.equal(tab.reloads(), 2);
});

test('chunks that fail together share one reload and none shows the error page', async () => {
  const tab = fakeTab();
  const load = tab.page();
  const both = [load(stale), load(stale)];
  assert.deepEqual(await Promise.all(both.map(stateOf)), ['waiting', 'waiting']);
  assert.equal(await stateOf(load(stale)), 'waiting'); // and one that fails during the reload
  assert.equal(tab.reloads(), 1);
});

test('the reload waits for the server, and a server that stays down surfaces the error', async () => {
  const tab = fakeTab();
  let answer: (ready: boolean) => void = () => {};
  tab.server(() => new Promise((resolve) => (answer = resolve)));
  const load = tab.page();
  const first = load(stale);
  assert.equal(await stateOf(first), 'waiting');
  assert.equal(tab.reloads(), 0);
  answer(false);
  await assert.rejects(first, /dynamically imported module/);
  assert.equal(tab.reloads(), 0);

  const second = load(stale);
  await tick();
  answer(true);
  assert.equal(await stateOf(second), 'waiting');
  assert.equal(tab.reloads(), 1);
});

test('other failures and successes pass through, and no storage means no reload', async () => {
  const tab = fakeTab();
  const load = tab.page();
  assert.equal(await load(() => Promise.resolve(7)), 7);
  await assert.rejects(
    load(() => Promise.reject(new Error('render bug'))),
    /render bug/
  );
  const noStorage = createChunkLoader({
    ...tab.env,
    storage: () => {
      throw new Error('SecurityError');
    },
  });
  await assert.rejects(noStorage(stale), /dynamically imported module/);
  assert.equal(tab.reloads(), 0);
});
