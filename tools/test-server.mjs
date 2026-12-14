// Pattern: fix-guards (docs/patterns.md#fix-guards)
// The TypeScript server suite: every file in server/test is its own process, run from a pool, each
// with its own TMPDIR removed when it exits so no two files share a temp store. What lives there
// is what is still TypeScript: the expedition host and the smoke over the native binary.
// The Rust server's own tests are `pnpm test:rust` (cargo test).
//
// Guard (2026-12-14): the old runner kept a `fast` list and a SHARDS table of file names and never
// checked they existed. After the Node server was deleted `--fast` ran zero tests and exited 0,
// and SHARDS named 12 deleted files. A bare word that names no file now throws, and `--fast` is
// gone (a smaller gate over three files has nothing to skip).
import { spawn } from 'node:child_process';
import { mkdirSync, mkdtempSync, readdirSync, rmSync, symlinkSync } from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';

const require = createRequire(import.meta.url);

const args = process.argv.slice(2);
// Bare words pick files by name (`node tools/test-server.mjs expedition`); flags go to every
// `node --test` (e.g. --test-name-pattern).
const picked = args.filter((arg) => !arg.startsWith('-'));
const forwarded = args.filter((arg) => arg.startsWith('-'));
// Pool size leaves room for whatever else the machine is running. Every unit boots real backends
// and fake CLIs whose wall-clock deadlines (leases, idle and runtime timers) are scaled for an idle
// core each; on 2026-11-03 a full run at load 50+ failed units that all pass alone, because ten
// units on cores already taken by other work starved each other's child processes. The 1-minute
// load average includes our own previous run, so it only ever shrinks the pool (never below 3).
const cores = os.availableParallelism();
const spare = Math.max(3, Math.round(cores - os.loadavg()[0]));
const concurrency = Number(process.env.UNLEASHD_TEST_CONCURRENCY ?? Math.min(cores, spare));
if (!Number.isInteger(concurrency) || concurrency < 1 || concurrency > 64) {
  throw new Error('UNLEASHD_TEST_CONCURRENCY must be an integer from 1 to 64');
}

const all = readdirSync(new URL('../server/test/', import.meta.url))
  .filter((file) => file.endsWith('.test.ts'))
  .map((file) => file.replace('.test.ts', ''))
  .sort();
const unknown = picked.filter((name) => !all.includes(name));
if (unknown.length > 0) {
  throw new Error(`no server/test file named ${unknown.join(', ')}; have ${all.join(', ')}`);
}
const names = picked.length === 0 ? all : picked;
if (names.length === 0) throw new Error('server/test has no *.test.ts files');
const units = names.map((name) => ({ name }));
console.log(`[server tests] ${names.length} files, concurrency ${concurrency}`);

const tsx = require.resolve('tsx/cli');
const UNIT_TIMEOUT_MS = Number(process.env.UNLEASHD_TEST_UNIT_TIMEOUT_MS ?? 600_000);
const TSX_CACHE = path.join(os.tmpdir(), `tsx-${os.userInfo().uid}`);
mkdirSync(TSX_CACHE, { recursive: true, mode: 0o700 });
const started = performance.now();
// Units lead their own process groups (so a hung one can be killed whole); a Ctrl+C of the run
// must still end them.
const live = new Set();
for (const signal of ['SIGINT', 'SIGTERM'])
  process.on(signal, () => {
    for (const child of live)
      try {
        process.kill(-child.pid, 'SIGKILL');
      } catch {}
    process.exit(130);
  });
const results = [];

function run(unit) {
  const label = unit.name;
  const tmp = mkdtempSync(path.join(os.tmpdir(), 'ut-'));
  // tsx keeps its transform cache at $TMPDIR/tsx-<uid>. A private TMPDIR without this link made
  // every unit, and every backend a unit boots, compile the whole server cold (a full run spent
  // most of its CPU in esbuild). The cache is content-keyed and shared safely across processes.
  symlinkSync(TSX_CACHE, path.join(tmp, path.basename(TSX_CACHE)));
  const begun = performance.now();
  return new Promise((resolve) => {
    const child = spawn(
      process.execPath,
      [tsx, '--test', ...forwarded, `server/test/${unit.name}.test.ts`],
      {
        env: { ...process.env, TMPDIR: tmp },
        stdio: ['ignore', 'pipe', 'pipe'],
        detached: true,
      }
    );
    live.add(child);
    // A unit whose test left a handle open (a fixture that threw before returning its close)
    // never exits, and one hung unit held a whole run (2026-11-03). Kill its group, report it.
    const hung = setTimeout(() => {
      output.push(Buffer.from(`\n[server tests] ${label}: killed after ${UNIT_TIMEOUT_MS} ms\n`));
      try {
        process.kill(-child.pid, 'SIGKILL');
      } catch {}
    }, UNIT_TIMEOUT_MS);
    const output = [];
    child.stdout.on('data', (chunk) => output.push(chunk));
    child.stderr.on('data', (chunk) => output.push(chunk));
    child.on('error', (error) => output.push(Buffer.from(String(error.stack))));
    child.on('close', (code, signal) => {
      clearTimeout(hung);
      live.delete(child);
      rmSync(tmp, { recursive: true, force: true });
      const seconds = (performance.now() - begun) / 1000;
      const ok = code === 0;
      results.push({ label, seconds, ok });
      if (!ok) {
        process.stdout.write(`\n----- ${label} (exit ${code ?? signal}) -----\n`);
        process.stdout.write(Buffer.concat(output));
      }
      console.log(`${ok ? 'ok  ' : 'FAIL'} ${seconds.toFixed(1).padStart(6)} s  ${label}`);
      resolve();
    });
  });
}

// A pool of `concurrency` workers draining one queue.
const queue = [...units];
await Promise.all(
  Array.from({ length: Math.min(concurrency, queue.length) }, async () => {
    for (let unit = queue.shift(); unit; unit = queue.shift()) await run(unit);
  })
);

const failed = results.filter((r) => !r.ok);
const slowest = [...results].sort((a, b) => b.seconds - a.seconds).slice(0, 8);
console.log(
  `[server tests] slowest: ${slowest.map((r) => `${r.label} ${r.seconds.toFixed(1)}s`).join(', ')}`
);
console.log(
  `[server tests] wall ${((performance.now() - started) / 1000).toFixed(1)} s, ` +
    `${results.length - failed.length}/${results.length} processes passed`
);
if (failed.length) console.log(`[server tests] FAILED: ${failed.map((r) => r.label).join(', ')}`);
process.exitCode = failed.length ? 1 : 0;
