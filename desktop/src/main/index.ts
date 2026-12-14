import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { homedir } from 'node:os';
import { join } from 'node:path';
// Buddies desktop main process (Cottontail). It does not run Buddies itself: it
// starts the native `unleashd-server` binary (server/unleashd-server in the payload) as a
// child process, waits for its HTTP port, and points a CEF window at it.
//
// State lives in BUDDIES_DESKTOP_HOME (default ~/Library/Application Support/Buddies),
// never in the CLI's ~/.agent-viewer or ~/.buddies, so the app and a source checkout
// can run side by side without sharing SQLite stores.
import Electrobun, { BrowserWindow, PATHS } from 'electrobun/main';
import { selectedRuntime, serverBinary } from '../../../tools/desktop-selection.mjs';
import { readSourceStatus } from '../../../tools/desktop-source-status.mjs';
import { resolveLoginPath } from './login-path';
import { serverEnv } from './server-env';
import { installSourceUpdatesMenu } from './source-updates';

const startedAt = Date.now();
const payload = join(PATHS.RESOURCES_FOLDER, 'app', 'payload');
const home =
  process.env.BUDDIES_DESKTOP_HOME ?? join(homedir(), 'Library', 'Application Support', 'Buddies');
mkdirSync(home, { recursive: true });
const logFile = join(home, 'desktop.log');

function log(message: string) {
  appendFileSync(logFile, `${new Date().toISOString()} +${Date.now() - startedAt}ms ${message}\n`);
}

/** The server refuses tokens under 16 chars; the file is the auth policy's default location. */
function authToken(dataDir: string): string {
  const file = join(dataDir, 'auth-token');
  if (existsSync(file)) return readFileSync(file, 'utf8').trim();
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  const token = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
  writeFileSync(file, token, { mode: 0o600 });
  return token;
}

function sparePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const probe = createServer();
    probe.once('error', reject);
    probe.listen(0, '127.0.0.1', () => {
      const address = probe.address();
      if (address === null || typeof address === 'string') return reject(new Error('no port'));
      probe.close(() => resolve(address.port));
    });
  });
}

async function waitForServer(origin: string, token: string, server: { exited: Promise<number> }) {
  let exitCode: number | null = null;
  void server.exited.then((code) => {
    exitCode = code;
  });
  for (let attempt = 0; attempt < 600; attempt++) {
    if (exitCode !== null)
      throw new Error(`server exited ${exitCode} before listening; see server.log`);
    try {
      const response = await fetch(`${origin}/api/provider-catalog`, {
        headers: { authorization: `Bearer ${token}` },
      });
      if (response.ok) return;
    } catch {
      // Not listening yet.
    }
    await Bun.sleep(100);
  }
  throw new Error('server did not answer within 60s; see server.log');
}

const dataDir = join(home, 'agent-viewer');
const buddiesHome = join(home, 'buddies');
mkdirSync(dataDir, { recursive: true });
mkdirSync(buddiesHome, { recursive: true });
const token = authToken(dataDir);
const port = Number(process.env.BUDDIES_DESKTOP_PORT ?? (await sparePort()));
const origin = `http://127.0.0.1:${port}`;
const nodeBin = join(payload, 'node', 'bin');

// The bundled node goes first so `#!/usr/bin/env node` agent shims resolve to it; the rest
// is the user's login-shell PATH (see login-path.ts for why not a list of directories).
const login = await resolveLoginPath(process.env, homedir());
log(
  login.kind === 'login-shell'
    ? `PATH from ${login.shell}: ${login.path}`
    : `PATH FALLBACK (${login.reason}): ${login.path}`
);

const selected = selectedRuntime(home, payload);
const runtime = selected.runtime;
const environment = serverEnv({
  inherited: process.env,
  nodeBin,
  loginPath: login.path,
  port,
  dataDir,
  buddiesHome,
  managed: { home, bundle: payload, source: selected.source },
});
// Packaged installations do not run pnpm preinstall on the user's machine.
const scheduler = Bun.spawnSync(
  [join(nodeBin, 'node'), join(payload, 'tools', 'agent-build.mjs')],
  {
    env: environment,
    stderr: 'pipe',
  }
);
if (scheduler.exitCode !== 0) {
  const message = `Could not install agent-build for Buddy workers: ${scheduler.stderr.toString().trim()}`;
  log(message);
  throw new Error(message);
}
const server = Bun.spawn(
  [serverBinary(runtime), '--client-dist', join(runtime, 'client', 'dist')],
  {
    cwd: runtime,
    env: environment,
    stdout: Bun.file(join(home, 'server.log')),
    stderr: Bun.file(join(home, 'server.err.log')),
  }
);
log(`spawned server pid=${server.pid} port=${port} runtime=${runtime}`);

let stopping = false;
function stopServer() {
  if (stopping) return;
  stopping = true;
  log(`stopping server pid=${server.pid}`);
  server.kill('SIGTERM');
}
Electrobun.events.on('before-quit', () => stopServer());
process.on('exit', () => stopServer());

// The window opens on a bundled page while the server boots (~250ms warm).
const window = new BrowserWindow({
  title: 'Buddies',
  url: 'views://loading/index.html',
  renderer: 'cef',
  frame: { width: 1280, height: 840, x: 120, y: 80 },
});
window.webview.on('dom-ready', () => log('dom-ready'));
window.on('close', () => {
  stopServer();
  Electrobun.Utils.quit();
});
log('window opened');

await waitForServer(origin, token, server);
log(`server ready ${origin}`);

// `?token=` sets the HttpOnly auth cookie and redirects to the same path without it,
// so the WebSocket handshake is authorized by the cookie like any browser session.
// The gate reads a cookie BEFORE the query, and cookies ignore the port: a cookie
// left by an earlier server on 127.0.0.1 with another token (fresh data dir, other
// port) is rejected and the valid ?token= is never read, so the window showed the
// login page on every launch after the first. Electrobun's Session cookie API does
// not reach the window's (global CEF) jar — remove() returned false, get() saw 0 —
// so the server's own public /__auth/logout clears it, then ?token= signs in.
// TODO(desktop): a valid ?token= should win over a stale cookie in the gate itself.
const signIn =
  process.env.BUDDIES_DESKTOP_TABS === '1'
    ? `views://tabs/index.html?origin=${encodeURIComponent(origin)}&token=${token}`
    : `${origin}/?token=${token}`;
let signedOut = false;
window.webview.on('dom-ready', () => {
  if (signedOut) return;
  signedOut = true; // the logout redirect landed on the login page
  window.webview.loadURL(signIn);
});
window.webview.loadURL(`${origin}/__auth/logout`);

// Setup never blocks offline launch or rewrites the selected runtime. Native status
// remains available when the bundled server cannot bootstrap an upstream workspace.
let setupRunning = false;
function startSetup() {
  if (setupRunning || stopping) return;
  setupRunning = true;
  const setup = Bun.spawn([join(nodeBin, 'node'), join(payload, 'tools', 'desktop-source.mjs')], {
    cwd: home,
    env: environment,
    stdout: Bun.file(join(home, 'source-update.log')),
    stderr: Bun.file(join(home, 'source-update.err.log')),
  });
  log(`managed source setup pid=${setup.pid}; see source-update.log`);
  setup.exited.then((code) => {
    setupRunning = false;
    log(`managed source setup finished code=${code}; reopen to activate`);
  });
}
installSourceUpdatesMenu({
  home,
  runtime,
  startSetup,
  bundleRevision: JSON.parse(readFileSync(join(payload, 'source.json'), 'utf8')).revision,
});
if (
  !selected.source &&
  readSourceStatus(home).kind === 'idle' &&
  process.env.BUDDIES_DESKTOP_SOURCE_SETUP !== '0'
)
  startSetup();
