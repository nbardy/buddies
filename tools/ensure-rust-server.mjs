#!/usr/bin/env node
// Ensures the native Rust `unleashd-server` binary exists and is fresh relative to its crate
// sources and shared generated catalog. Builds via `agent-build` when available.
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function newestMtimeMs(target) {
  if (!fs.existsSync(target)) return 0;
  const st = fs.statSync(target);
  if (!st.isDirectory()) return st.mtimeMs;
  let newest = 0;
  for (const entry of fs.readdirSync(target, { withFileTypes: true })) {
    if (entry.name === 'target' || entry.name === 'node_modules') continue;
    const child = path.join(target, entry.name);
    if (entry.isDirectory()) {
      newest = Math.max(newest, newestMtimeMs(child));
    } else if (
      entry.name.endsWith('.rs') ||
      entry.name === 'Cargo.toml' ||
      entry.name === 'Cargo.lock'
    ) {
      newest = Math.max(newest, fs.statSync(child).mtimeMs);
    }
  }
  return newest;
}

/** Where cargo puts the binary: `CARGO_TARGET_DIR` (shared worktree target dirs) or crates/target. */
export function rustServerBinary(repositoryRoot = ROOT, { release = false } = {}) {
  const profile = release ? 'release' : 'debug';
  const target = process.env.CARGO_TARGET_DIR
    ? path.resolve(repositoryRoot, process.env.CARGO_TARGET_DIR)
    : path.join(repositoryRoot, 'crates', 'target');
  return path.join(target, profile, 'unleashd-server');
}

/** The binary, whether it is newer than every source, and the command that rebuilds it. */
function plan(repositoryRoot, { release }) {
  const binary = rustServerBinary(repositoryRoot, { release });
  const binMtime = fs.existsSync(binary) ? fs.statSync(binary).mtimeMs : 0;
  const srcMtime = Math.max(
    newestMtimeMs(path.join(repositoryRoot, 'crates')),
    newestMtimeMs(path.join(repositoryRoot, 'shared', 'src', 'generated', 'catalog.ts'))
  );
  const cargoArgs = [
    'build',
    '--manifest-path',
    path.join(repositoryRoot, 'crates', 'Cargo.toml'),
    '-p',
    'unleashd-server',
  ];
  if (release) cargoArgs.push('--release');
  const agentBuild = path.join(os.homedir(), '.local', 'bin', 'agent-build');
  const useScheduler = fs.existsSync(agentBuild) && process.env.UNLEASHD_SKIP_AGENT_BUILD !== '1';
  return {
    binary,
    fresh: binMtime > 0 && binMtime >= srcMtime,
    command: useScheduler ? agentBuild : 'cargo',
    args: useScheduler
      ? ['--light', '--max-wait', '60', '--cpu-cores', '2', '--', 'cargo', ...cargoArgs]
      : cargoArgs,
    useScheduler,
  };
}

/** Blocking build, for one-shot callers (`pnpm start`, the `build` task). */
export function ensureRustServer(
  repositoryRoot = ROOT,
  { release = false, log = console.error } = {}
) {
  const { binary, fresh, command, args, useScheduler } = plan(repositoryRoot, { release });
  if (fresh) return binary;
  log(`[rust-server] building unleashd-server (${release ? 'release' : 'debug'})...`);
  // agent-build queues; exit 69 = it gave up waiting for a slot (not a build failure): retry.
  for (let attempt = 1; ; attempt++) {
    const res = spawnSync(command, args, { cwd: repositoryRoot, stdio: 'inherit' });
    if (res.status === 0) return binary;
    if (!(useScheduler && res.status === 69 && attempt < 3)) {
      throw new Error(`cargo build unleashd-server failed with exit ${res.status ?? res.signal}`);
    }
    log(`[rust-server] agent-build queue busy (exit 69), retrying (${attempt + 1}/3)...`);
  }
}

/**
 * The same build without blocking the event loop: the dev watcher rebuilds inside the supervisor
 * process, which also hosts Vite. Resolves `{ ok: true }` or `{ ok: false, code, message }`.
 */
export function ensureRustServerAsync(repositoryRoot = ROOT, { release = false } = {}) {
  const { fresh, command, args } = plan(repositoryRoot, { release });
  if (fresh) return Promise.resolve({ ok: true });
  return new Promise((resolve) => {
    const child = spawn(command, args, { cwd: repositoryRoot, stdio: 'inherit' });
    child.once('error', (error) => resolve({ ok: false, code: null, message: error.message }));
    child.once('exit', (code, signal) =>
      resolve(
        code === 0
          ? { ok: true }
          : { ok: false, code, message: `cargo build exited ${code ?? signal}` }
      )
    );
  });
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const release = process.argv.includes('--release');
  const bin = ensureRustServer(ROOT, { release });
  process.stdout.write(`${bin}\n`);
}
