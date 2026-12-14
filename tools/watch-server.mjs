// Keeps exactly one dev backend running the code that is on disk: the native Rust
// `unleashd-server` binary.
//
// A saved Rust source (or the generated catalog the binary embeds) rebuilds the binary; a build
// that produced a new binary restarts the backend, and a build that fails keeps the running one.
// Restarting is safe at any moment: a running turn survives any backend exit because every
// provider runs from an on-disk journal that the next backend adopts at boot (AGENTS.md, "A
// running turn survives any backend exit"), so SIGTERM needs no drain handshake.
//
// Until the cutover (1f40427) this runner fed a Node backend: it watched the files the backend
// loaded and rebuilt napi addons. The cutover left both hooks pointed at the Node era, so saving
// a `.rs` rebuilt a napi addon nothing loads and the Rust server kept running stale code
// (2026-12-14: the owner's fix never went live). Guard: tools/watch-server.test.mjs, "saving a
// Rust source rebuilds the binary and restarts the backend".
//
// State = Running(child) ⊕ Restarting(child) ⊕ Down(retry timer) ⊕ Stopping(child) ⊕ Stopped
//   Rust source change → build; if the binary changed:
//                   Running:  stop it → Restarting
//                   Down:     start now
//   backend exit  → Restarting: start the replacement
//                   Running:  it crashed or was killed → Down, retry with backoff (never gives up)
//                   Stopping: done
import { spawn } from 'node:child_process';
import { existsSync, realpathSync, statSync, watch } from 'node:fs';
import path from 'node:path';

const SETTLE_MS = 300;
const INITIAL_BACKOFF_MS = 1_000;
const MAX_BACKOFF_MS = 30_000;
const HEALTHY_UPTIME_MS = 30_000;

function describeExit(code, signal) {
  return signal ? `signal ${signal}` : `exit ${code}`;
}

// What the binary is built from: each crate's sources, the workspace manifest and lockfile, and
// the generated catalog the provider catalog `include_str!`s (tools/ensure-rust-server.mjs).
const RUST_INPUT =
  /^(?:crates\/(?:[^/]+\/(?:src\/.+\.rs|build\.rs|Cargo\.toml)|Cargo\.toml|Cargo\.lock)|shared\/src\/generated\/catalog\.ts)$/;

/** True when a repository-relative path is an input of the server binary. */
export function isRustInput(relativePath) {
  const normalized = relativePath.split(path.sep).join('/');
  // cargo writes .rs files under target/ (build scripts); matching them would loop builds forever.
  return !normalized.startsWith('crates/target/') && RUST_INPUT.test(normalized);
}

function mtimeOf(file) {
  return existsSync(file) ? statSync(file).mtimeMs : 0;
}

export function createBackendRunner({
  command,
  args,
  cwd,
  env = {},
  watchRoot,
  // () => Promise<{ ok: true } | { ok: false, message, code? }>: rebuilds `command`.
  build,
  // (chunk) => void. Given, the backend's stdout and stderr are piped through
  // it (the one-process dev runtime prefixes them); absent, they are inherited.
  output,
  // (pid) => void, called at every (re)spawn so the supervisor's lock names the live backend.
  onSpawn = () => {},
  settleMs = SETTLE_MS,
  initialBackoffMs = INITIAL_BACKOFF_MS,
  log = (line) => console.log(`[server-watch] ${line}`),
  logError = (line) => console.error(`[server-watch] ${line}`),
}) {
  const root = realpathSync(watchRoot);
  const backendEnv = { ...process.env, ...env };
  let state = { kind: 'down', timer: undefined };
  let backoffMs = initialBackoffMs;
  let settleTimer;
  // A source saved since the last build started; builds run one at a time (cargo holds a lock).
  let dirty = false;
  let building = false;
  let watcher;
  let resolveStopped;
  const stopped = new Promise((resolve) => {
    resolveStopped = resolve;
  });

  function spawnBackend() {
    const child = spawn(command, args, {
      cwd,
      env: backendEnv,
      stdio: output ? ['inherit', 'pipe', 'pipe'] : 'inherit',
    });
    if (output) {
      child.stdout.setEncoding('utf8').on('data', output);
      child.stderr.setEncoding('utf8').on('data', output);
    }
    const startedAt = Date.now();
    child.once('error', (error) => logError(`could not start ${command}: ${error.message}`));
    child.once('exit', (code, signal) => onExit(code, signal, Date.now() - startedAt));
    state = { kind: 'running', child };
    onSpawn(child.pid);
  }

  function onExit(code, signal, uptimeMs) {
    switch (state.kind) {
      case 'restarting':
        log('Backend stopped; starting the rebuilt backend');
        backoffMs = initialBackoffMs;
        spawnBackend();
        return;
      case 'running': {
        const delayMs = uptimeMs >= HEALTHY_UPTIME_MS ? initialBackoffMs : backoffMs;
        backoffMs = Math.min(delayMs * 2, MAX_BACKOFF_MS);
        logError(
          `Backend exited (${describeExit(code, signal)}) after ${uptimeMs}ms; restarting in ${delayMs}ms (or on the next source change)`
        );
        state = { kind: 'down', timer: setTimeout(spawnBackend, delayMs) };
        return;
      }
      case 'stopping':
        // A second Ctrl+C escalates to SIGKILL; the signal (logged) shows which stop won.
        log(`Backend stopped (${describeExit(code, signal)})`);
        finish();
        return;
    }
  }

  function restart() {
    switch (state.kind) {
      case 'running':
        state.child.kill('SIGTERM');
        state = { kind: 'restarting', child: state.child };
        log('Rebuilt; restarting the backend');
        return;
      case 'down':
        clearTimeout(state.timer);
        log('Rebuilt; starting the backend');
        spawnBackend();
        return;
      case 'restarting':
      case 'stopping':
      case 'stopped':
        return;
    }
  }

  async function rebuild() {
    if (building) return;
    building = true;
    while (dirty && state.kind !== 'stopping' && state.kind !== 'stopped') {
      dirty = false;
      log('Rust source changed; building unleashd-server');
      const before = mtimeOf(command);
      const result = await build();
      if (!result.ok) {
        if (result.code === 69 || result.code === 75) {
          // The scheduler refused or stopped the build: the next save retries.
          logError(
            `Scheduler stopped the build (exit ${result.code}). Keeping the current backend.\n${result.message}`
          );
        } else {
          logError(`Rust does not build; keeping the current backend.\n${result.message}`);
        }
        continue;
      }
      if (mtimeOf(command) !== before) restart();
    }
    building = false;
  }

  function finish() {
    clearTimeout(settleTimer);
    watcher.close();
    state = { kind: 'stopped' };
    resolveStopped();
  }

  function start() {
    watcher = watch(root, { recursive: true }, (_event, filename) => {
      if (!filename || !isRustInput(filename)) return;
      dirty = true;
      clearTimeout(settleTimer);
      settleTimer = setTimeout(() => void rebuild(), settleMs);
    });
    spawnBackend();
  }

  function stop(signal) {
    switch (state.kind) {
      case 'running':
      case 'restarting':
        state.child.kill(signal);
        state = { kind: 'stopping', child: state.child };
        return;
      case 'down':
        clearTimeout(state.timer);
        finish();
        return;
      case 'stopping':
        state.child.kill('SIGKILL');
        return;
      case 'stopped':
        return;
    }
  }

  return { start, stop, stopped };
}
