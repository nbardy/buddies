// Pattern: fix-guards (docs/patterns.md#fix-guards)
// A page open across a dev-server restart or a deploy asks for route chunks that no longer exist
// ("Failed to fetch dynamically imported module .../WorkspaceHome.tsx", journal group cf4a2fa6,
// 2026-12-15). The error page it showed was the whole cost. Recovery is ONE reload per minute: a
// second failure inside the window is a real fault and surfaces as an error, so it can never loop.
// Guard: client/test/chunk-reload.test.ts.

export const CHUNK_RELOAD_KEY = 'unleashd:chunk-reload-at';
export const CHUNK_RELOAD_WINDOW_MS = 60_000;

// Chromium, Firefox and Safari word the same failure differently.
const CHUNK_LOAD_FAILURE =
  /Failed to fetch dynamically imported module|error loading dynamically imported module|Importing a module script failed|Unable to preload CSS/i;

export function isChunkLoadError(error: unknown): boolean {
  const message = error instanceof Error ? error.message : String(error);
  return CHUNK_LOAD_FAILURE.test(message);
}

export interface ReloadEnv {
  storage: Pick<Storage, 'getItem' | 'setItem'>;
  now: () => number;
  reload: () => void;
}

/** Reloads unless this tab already did within the window; true when it reloaded. */
export function reloadOnceForStaleChunk(
  env: ReloadEnv = {
    storage: sessionStorage,
    now: Date.now,
    reload: () => window.location.reload(),
  }
): boolean {
  try {
    const last = Number(env.storage.getItem(CHUNK_RELOAD_KEY) ?? 0);
    if (env.now() - last < CHUNK_RELOAD_WINDOW_MS) return false;
    env.storage.setItem(CHUNK_RELOAD_KEY, String(env.now()));
  } catch {
    return false; // No storage means no loop guard, so no reload.
  }
  env.reload();
  return true;
}

/**
 * Runs a route-chunk import. A stale-chunk failure reloads once and then waits (the Suspense
 * fallback stays up until the page is replaced); anything else, or a second failure, rethrows.
 */
export async function loadRouteChunk<T>(load: () => Promise<T>, env?: ReloadEnv): Promise<T> {
  try {
    return await load();
  } catch (error) {
    if (isChunkLoadError(error) && reloadOnceForStaleChunk(env)) return new Promise<T>(() => {});
    throw error;
  }
}
