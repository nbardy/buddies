/**
 * harness.mjs — the one fixture every e2e file shares: a seeded root, the SPA, and ONE native
 * Rust server over them.
 *
 *   const fx = await fixture();   // { url, token, owned, root, manifest, spa }
 *   await fx.spa;                 // the SPA is being served (crawl only; the contract never waits)
 *
 * Source, in order: E2E_URL (+E2E_TOKEN) an already-running server (read-only, `owned: false`);
 * E2E_ROOT a seeded root (copied: the run writes); else fixture/seed.mjs into a temp root.
 *
 * Every store lives under the root (UNLEASHD_DATA_DIR, BUDDIES_HOME, UNLEASHD_BUDDIES_DB, HOME),
 * the checkout root is a non-git dir, PATH holds no agent CLIs, and Buddy execution stays off (a
 * non-default store path disables it; UNLEASHD_BUDDY_EXECUTION is never set). The live
 * ~/.agent-viewer and ~/.buddies are never opened.
 *
 * Env: E2E_SERVER_BINARY, E2E_CLIENT_DIST (skip the cached vite build).
 */
import { spawn } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import * as fs from 'node:fs';
import * as net from 'node:net';
import * as os from 'node:os';
import * as path from 'node:path';
import { fileURLToPath } from 'node:url';
import { gunzipSync } from 'node:zlib';
import { buddyMutations } from '@unleashd/shared';
import { rustServerBinary } from '../../tools/ensure-rust-server.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const DEFAULT_BINARY = rustServerBinary(REPO);
const CACHE = path.join(REPO, 'node_modules/.cache/unleashd-e2e');

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

// ── The SPA: built once per distinct input, reused across runs ─────────────

/** Everything `vite build` reads (the client aliases @unleashd/shared to shared/src). */
const CLIENT_INPUTS = [
  'client/src',
  'client/public',
  'client/index.html',
  'client/vite.config.ts',
  'client/package.json',
  'client/tsconfig.json',
  'client/tsconfig.app.json',
  'client/tsconfig.node.json',
  'shared/src',
  'pnpm-lock.yaml',
];

function hashInputs() {
  const hash = createHash('sha256');
  const visit = (rel) => {
    const abs = path.join(REPO, rel);
    if (!fs.existsSync(abs)) return;
    if (fs.statSync(abs).isDirectory()) {
      for (const name of fs.readdirSync(abs).sort()) visit(path.join(rel, name));
    } else hash.update(rel).update('\0').update(fs.readFileSync(abs)).update('\0');
  };
  for (const rel of CLIENT_INPUTS) visit(rel);
  return hash.digest('hex').slice(0, 16);
}

/**
 * One server WS frame as JSON. A big hello is ONE gzipped binary frame (the Rust server has no
 * permessage-deflate: crates/unleashd-server/src/ws.rs `gzip_if_big`). Readers set
 * `binaryType = 'arraybuffer'` so it inflates synchronously, ahead of the text frames behind it.
 */
export function parseWsFrame(data) {
  return JSON.parse(typeof data === 'string' ? data : gunzipSync(Buffer.from(data)).toString());
}

/**
 * The built SPA for the current client + shared sources: `node_modules/.cache/unleashd-e2e/
 * client-<hash>`. A hit costs one content hash (~50 ms); a miss runs vite into a temp dir and
 * renames it in, so a killed build never leaves a half-written dist under a valid key. Older
 * builds are removed. Returns { dir, ready } — `dir` is final at once (the server reads its
 * client dir per request, so it can boot before the build lands), `ready` settles after.
 */
export function clientDist() {
  if (process.env.E2E_CLIENT_DIST) {
    return { dir: process.env.E2E_CLIENT_DIST, ready: Promise.resolve() };
  }
  const key = hashInputs();
  const dir = path.join(CACHE, `client-${key}`);
  if (fs.existsSync(path.join(dir, 'index.html'))) return { dir, ready: Promise.resolve() };
  fs.mkdirSync(CACHE, { recursive: true });
  const tmp = fs.mkdtempSync(path.join(CACHE, `building-${key}-`));
  const ready = new Promise((resolve, reject) => {
    const child = spawn(
      'pnpm',
      [
        '--dir',
        'client',
        'exec',
        'vite',
        'build',
        '--outDir',
        tmp,
        '--emptyOutDir',
        '--logLevel',
        'warn',
      ],
      { cwd: REPO, stdio: ['ignore', 'pipe', 'pipe'] }
    );
    let log = '';
    child.stdout.on('data', (d) => (log += d));
    child.stderr.on('data', (d) => (log += d));
    child.once('exit', (code) => {
      if (code !== 0) {
        fs.rmSync(tmp, { recursive: true, force: true });
        return reject(new Error(`vite build failed (${code}):\n${log.slice(-3000)}`));
      }
      fs.rmSync(dir, { recursive: true, force: true });
      fs.renameSync(tmp, dir);
      for (const name of fs.readdirSync(CACHE))
        if (name.startsWith('client-') && name !== path.basename(dir))
          fs.rmSync(path.join(CACHE, name), { recursive: true, force: true });
      resolve();
    });
  });
  return { dir, ready };
}

// ── The server ─────────────────────────────────────────────────────────────

export async function startServer({ root, binary = DEFAULT_BINARY, clientDist, readyMs = 60_000 }) {
  if (!fs.existsSync(binary)) {
    throw new Error(
      `No server binary at ${binary}. Build it: (cd crates && cargo build -p unleashd-server)`
    );
  }
  const home = path.join(root, 'home');
  const checkout = path.join(root, 'checkout');
  for (const dir of [home, checkout]) fs.mkdirSync(dir, { recursive: true });
  // The expedition routes run `node bin/expedition.mjs`; PATH holds node and nothing else (no
  // agent CLIs), so node alone is linked into a bin dir of the root.
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin, { recursive: true });
  fs.rmSync(path.join(bin, 'node'), { force: true });
  fs.symlinkSync(process.execPath, path.join(bin, 'node'));
  const port = await freePort();
  const token = randomBytes(24).toString('hex');
  const logFile = path.join(root, 'server.log');
  const log = fs.openSync(logFile, 'a');

  const env = {
    PATH: `${bin}:/usr/bin:/bin`,
    HOME: home,
    TMPDIR: os.tmpdir(),
    UNLEASHD_DATA_DIR: path.join(root, 'agent-viewer'),
    BUDDIES_HOME: path.join(root, 'buddies'),
    UNLEASHD_BUDDIES_DB: path.join(root, 'buddies', 'buddies-v3.sqlite'),
    UNLEASHD_CHECKOUT_ROOT: checkout,
    UNLEASHD_AUTH_TOKEN: token,
    RUST_LOG: 'warn',
  };
  // Seeded stores may already sit at these paths; the server creates what is missing.
  const child = spawn(
    binary,
    ['--host', '127.0.0.1', '--port', String(port), '--client-dist', clientDist],
    { cwd: checkout, env, stdio: ['ignore', log, log] }
  );
  let exited = null;
  const exit = new Promise((resolve) =>
    child.once('exit', (code, signal) => {
      exited = { code, signal };
      resolve(exited);
    })
  );
  // SIGKILL, not SIGTERM: the root is thrown away, and a graceful shutdown after the crawl took
  // the full 5 s grace every run (a third of the smoke tier).
  const stop = async () => {
    if (exited === null) {
      child.kill('SIGKILL');
      await exit;
    }
    fs.closeSync(log);
  };

  const url = `http://127.0.0.1:${port}`;
  const deadline = Date.now() + readyMs;
  for (;;) {
    if (exited) {
      throw new Error(`server exited early (${JSON.stringify(exited)}):\n${tail(logFile)}`);
    }
    try {
      const res = await fetch(`${url}/api/buddies/overview`, {
        headers: { Authorization: `Bearer ${token}` },
      });
      if (res.ok) break;
    } catch {
      // not listening yet
    }
    if (Date.now() > deadline) {
      await stop();
      throw new Error(`server not ready in ${readyMs}ms:\n${tail(logFile)}`);
    }
    await sleep(25);
  }
  return { url, token, stop, logFile };
}

function tail(file) {
  try {
    return fs.readFileSync(file, 'utf8').slice(-2000);
  } catch {
    return '(no log)';
  }
}

// ── Requests ───────────────────────────────────────────────────────────────

/** One API call as the owner: { status, type, text, json } (json undefined when not JSON). */
export async function request(fx, method, pathname, body) {
  const init = { method, headers: fx.token ? { Authorization: `Bearer ${fx.token}` } : {} };
  if (body instanceof FormData) init.body = body;
  else if (body !== undefined) {
    init.headers['content-type'] = 'application/json';
    init.body = JSON.stringify(body);
  }
  const res = await fetch(`${fx.url}${pathname}`, init);
  const text = await res.text();
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    json = undefined;
  }
  return { status: res.status, type: res.headers.get('content-type') ?? '', text, json };
}

/** The client's `buddyWrite`: params into the path, body through the shared schema, key stamped. */
export async function buddyWrite(fx, op, params, input) {
  const { method, path: route, body: schema } = buddyMutations[op];
  const url = route.replace(/:([a-zA-Z]+)/g, (_, name) => encodeURIComponent(params[name]));
  const keyed = 'shape' in schema && 'key' in schema.shape;
  const body = schema.parse(
    keyed ? { ...input, key: input?.key ?? `e2e-${op}-${Math.random()}` } : input
  );
  const res = await request(fx, method, url, body);
  if (res.status >= 300)
    throw new Error(`${op}: ${method} ${url} -> ${res.status} ${res.text.slice(0, 300)}`);
  return res.json;
}

// ── The shared fixture ─────────────────────────────────────────────────────

const cleanups = [];
let shared = null;

/** Stops the server and deletes the root. e2e.test.mjs calls it once, after every test. */
export async function teardown() {
  for (const fn of cleanups.splice(0).reverse()) await fn().catch(() => {});
}

/** The one fixture of this process (memoized): every caller gets the same server. */
export function fixture() {
  shared ??= boot();
  return shared;
}

async function boot() {
  if (process.env.E2E_URL) {
    return {
      url: process.env.E2E_URL.replace(/\/$/, ''),
      token: process.env.E2E_TOKEN ?? null,
      owned: false,
      root: null,
      manifest: null,
      spa: Promise.resolve(),
    };
  }
  // Started first: on a cache miss vite runs while the server seeds, boots and serves the contract.
  const client = clientDist();
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'unleashd-e2e-root-'));
  cleanups.push(async () => fs.rmSync(root, { recursive: true, force: true }));
  let manifest = null;
  if (process.env.E2E_ROOT) {
    fs.cpSync(process.env.E2E_ROOT, root, { recursive: true });
    const file = path.join(root, 'manifest.json');
    if (fs.existsSync(file)) manifest = JSON.parse(fs.readFileSync(file, 'utf8'));
  } else {
    const { seed } = await import('./fixture/seed.mjs');
    manifest = await seed(root);
  }
  const server = await startServer({
    root,
    binary: process.env.E2E_SERVER_BINARY,
    clientDist: client.dir,
  });
  cleanups.push(server.stop);
  // Observed so a failed build cannot become an unhandled rejection before the crawl awaits it.
  client.ready.catch(() => {});
  return {
    url: server.url,
    token: server.token,
    owned: true,
    root,
    manifest,
    spa: client.ready,
  };
}
