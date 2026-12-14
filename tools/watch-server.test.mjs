import assert from 'node:assert/strict';
import {
  chmodSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { createBackendRunner, isRustInput } from './watch-server.mjs';

// The stand-in "binary" is a script the fixture's build writes from crates/demo/src/lib.rs (a
// number), the way cargo links a binary from sources. It records each boot.
function serverScript(value) {
  return `#!/usr/bin/env node
require('node:fs').appendFileSync('boots.log', JSON.stringify({ pid: process.pid, value: ${value} }) + '\\n');
setInterval(() => {}, 1000);
`;
}

// Writes the binary only when its content changes, like cargo: an unchanged build keeps its mtime.
function buildDemo(root, binary, builds) {
  return async () => {
    builds.push(Date.now());
    const source = readFileSync(path.join(root, 'crates', 'demo', 'src', 'lib.rs'), 'utf8').trim();
    if (!/^\d+$/.test(source)) return { ok: false, message: `bad source: ${source}` };
    const script = serverScript(source);
    let current = '';
    try {
      current = readFileSync(binary, 'utf8');
    } catch {}
    if (current !== script) {
      writeFileSync(binary, script);
      chmodSync(binary, 0o755);
    }
    return { ok: true };
  };
}

function fixture(t) {
  const root = realpathSync(mkdtempSync(path.join(os.tmpdir(), 'watch-server-')));
  mkdirSync(path.join(root, 'crates', 'demo', 'src'), { recursive: true });
  mkdirSync(path.join(root, 'crates', 'target', 'debug'), { recursive: true });
  writeFileSync(path.join(root, 'crates', 'demo', 'src', 'lib.rs'), '1\n');
  const binary = path.join(root, 'crates', 'target', 'debug', 'server');
  writeFileSync(binary, serverScript(1));
  chmodSync(binary, 0o755);
  const builds = [];
  const logs = [];
  const runner = createBackendRunner({
    command: binary,
    args: [],
    cwd: root,
    watchRoot: root,
    build: buildDemo(root, binary, builds),
    settleMs: 100,
    initialBackoffMs: 100,
    log: (line) => logs.push(line),
    logError: (line) => logs.push(line),
  });
  t.after(async () => {
    runner.stop('SIGTERM');
    await runner.stopped;
    rmSync(root, { recursive: true, force: true });
  });
  const boots = () =>
    readFileSync(path.join(root, 'boots.log'), 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line));
  return { root, runner, boots, builds, logs };
}

async function until(predicate, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    try {
      const value = predicate();
      if (value) return value;
    } catch {}
    if (Date.now() > deadline) throw new Error(`condition not met within ${timeoutMs}ms`);
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

// macOS starts a recursive fs.watch stream asynchronously and drops writes made
// in its first few milliseconds (measured: 1 in 10 at 0ms, none after 50ms).
// FSEvents also replays the fixture's own just-created files as changes, so the first builds are
// let through and forgotten.
async function firstBoot(boots, builds) {
  await until(() => boots().length === 1);
  await new Promise((resolve) => setTimeout(resolve, 1200));
  builds.length = 0;
}

test('saving a Rust source rebuilds the binary and restarts the backend', async (t) => {
  // Regression, 2026-12-14: after the Node-to-Rust cutover the runner still rebuilt napi addons,
  // so a saved .rs never reached the running unleashd-server.
  const { root, runner, boots, builds } = fixture(t);
  runner.start();
  await firstBoot(boots, builds);
  writeFileSync(path.join(root, 'crates', 'demo', 'src', 'lib.rs'), '2\n');
  const [first, second] = await until(() => boots().length === 2 && boots());
  assert.equal(second.value, 2);
  assert.notEqual(second.pid, first.pid);
  assert.equal(builds.length, 1);
});

test('a build that does not compile keeps the running backend until it is fixed', async (t) => {
  const { root, runner, boots, builds } = fixture(t);
  runner.start();
  await firstBoot(boots, builds);
  writeFileSync(path.join(root, 'crates', 'demo', 'src', 'lib.rs'), 'syntax error\n');
  await until(() => builds.length === 1);
  await new Promise((resolve) => setTimeout(resolve, 400));
  assert.equal(boots().length, 1);
  process.kill(boots()[0].pid, 0);
  writeFileSync(path.join(root, 'crates', 'demo', 'src', 'lib.rs'), '3\n');
  const [, second] = await until(() => boots().length === 2 && boots());
  assert.equal(second.value, 3);
});

test('a save that leaves the binary unchanged restarts nothing', async (t) => {
  const { root, runner, boots, builds } = fixture(t);
  runner.start();
  await firstBoot(boots, builds);
  writeFileSync(path.join(root, 'crates', 'demo', 'src', 'lib.rs'), '1\n');
  await until(() => builds.length === 1);
  await new Promise((resolve) => setTimeout(resolve, 400));
  assert.equal(boots().length, 1);
});

test('files that are not binary inputs build nothing', async (t) => {
  const { root, runner, boots, builds } = fixture(t);
  runner.start();
  await firstBoot(boots, builds);
  writeFileSync(path.join(root, 'crates', 'target', 'debug', 'out.rs'), '1\n');
  writeFileSync(path.join(root, 'notes.md'), 'x\n');
  await new Promise((resolve) => setTimeout(resolve, 500));
  assert.deepEqual(builds, []);
});

test('a backend killed from outside is restarted', async (t) => {
  // Regression, 2026-08-20: `kill <backend-pid>` escalated to fatal and took
  // the whole dev runtime down.
  const { runner, boots } = fixture(t);
  runner.start();
  const [first] = await until(() => boots().length === 1 && boots());
  process.kill(first.pid, 'SIGKILL');
  const [, second] = await until(() => boots().length === 2 && boots());
  assert.notEqual(second.pid, first.pid);
});

test('isRustInput maps build inputs, not build outputs', () => {
  assert.equal(isRustInput('crates/unleashd-server/src/ws.rs'), true);
  assert.equal(isRustInput('crates/unleashd-ingest/Cargo.toml'), true);
  assert.equal(isRustInput('crates/Cargo.lock'), true);
  assert.equal(isRustInput('shared/src/generated/catalog.ts'), true);
  // cargo writes .rs under target/ (build scripts); matching it would loop builds forever.
  assert.equal(isRustInput('crates/target/release/build/x/out/bindings.rs'), false);
  assert.equal(isRustInput('crates/unleashd-buddies/buddies-core.node'), false);
  assert.equal(isRustInput('client/src/App.tsx'), false);
});
