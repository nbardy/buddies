// Pattern: fix-guards (docs/patterns.md#fix-guards)
// A page open across a dev-server restart or a deploy asks for route chunks that no longer exist
// ("Failed to fetch dynamically imported module .../WorkspaceHome.tsx", journal group cf4a2fa6,
// 2026-12-15), and React.lazy's rejection put the error page up. Recovery is ONE reload per
// minute: a second failure inside the window is a real fault and surfaces, so it can never loop.
// Guard: client/test/chunk-reload.test.ts.
//
// This is the only handler: Vite's `vite:preloadError` must stay unhandled. Its preventDefault()
// makes the failed import resolve to `undefined`, so `m.WorkspaceHome` threw a TypeError and the
// error page showed anyway while the reload was starting.

export const CHUNK_RELOAD_KEY = 'unleashd:chunk-reload-at';
export const CHUNK_RELOAD_WINDOW_MS = 60_000;
const SERVER_POLL_MS = 1_000;
const SERVER_WAIT_MS = 120_000;

// Chromium, Firefox and Safari word the same failure differently; the last is Vite's CSS preload.
const CHUNK_LOAD_FAILURE =
  /Failed to fetch dynamically imported module|error loading dynamically imported module|Importing a module script failed|Unable to preload CSS/i;

export function isChunkLoadError(error: unknown): boolean {
  const message = error instanceof Error ? error.message : String(error);
  return CHUNK_LOAD_FAILURE.test(message);
}

export interface ReloadEnv {
  storage: () => Pick<Storage, 'getItem' | 'setItem'>;
  now: () => number;
  reload: () => void;
  /** Resolves true once the server serves the page again, false when it gave up waiting. */
  serverReady: () => Promise<boolean>;
}

/** Reloads unless this tab already did within the window; true when it reloaded. */
function reloadOnce(env: ReloadEnv): boolean {
  try {
    const storage = env.storage();
    const last = Number(storage.getItem(CHUNK_RELOAD_KEY) ?? 0);
    if (env.now() - last < CHUNK_RELOAD_WINDOW_MS) return false;
    storage.setItem(CHUNK_RELOAD_KEY, String(env.now()));
  } catch {
    return false; // No storage means no loop guard, so no reload.
  }
  env.reload();
  return true;
}

/**
 * Runs route-chunk imports. A stale-chunk failure waits for the server (reloading while it is down
 * would swap the app for the browser's own error page), reloads once, and stays pending so the
 * Suspense fallback holds until the page is replaced. Anything else, or a second failure, rethrows.
 */
export function createChunkLoader(env: ReloadEnv) {
  // Chunks that fail together share one recovery: alone, the second would find the first's stamp
  // and show the error page under a page that is already reloading.
  let recovery: Promise<boolean> | null = null;
  return async function loadRouteChunk<T>(load: () => Promise<T>): Promise<T> {
    try {
      return await load();
    } catch (error) {
      if (!isChunkLoadError(error)) throw error;
      recovery ??= env.serverReady().then((ready) => ready && reloadOnce(env));
      if (await recovery) return new Promise<T>(() => {});
      recovery = null;
      throw error;
    }
  };
}

async function serverReady(): Promise<boolean> {
  const deadline = Date.now() + SERVER_WAIT_MS;
  while (Date.now() < deadline) {
    try {
      if ((await fetch('/', { cache: 'no-store', signal: AbortSignal.timeout(10_000) })).ok) {
        return true;
      }
    } catch {
      // Still down: keep polling until the deadline.
    }
    await new Promise((resolve) => setTimeout(resolve, SERVER_POLL_MS));
  }
  return false;
}

export const loadRouteChunk = createChunkLoader({
  storage: () => sessionStorage,
  now: Date.now,
  reload: () => window.location.reload(),
  serverReady,
});
