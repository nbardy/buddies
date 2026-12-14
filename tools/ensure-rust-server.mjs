#!/usr/bin/env node
// Ensures the native Rust `unleashd-server` binary exists and is fresh relative to its crate
// sources and shared generated catalog. Builds via `agent-build` when available.
import { spawnSync } from 'node:child_process';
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

export function rustServerBinary(repositoryRoot = ROOT, { release = false } = {}) {
  const profile = release ? 'release' : 'debug';
  return path.join(repositoryRoot, 'crates', 'target', profile, 'unleashd-server');
}

export function ensureRustServer(
  repositoryRoot = ROOT,
  { release = false, log = console.error } = {}
) {
  const binary = rustServerBinary(repositoryRoot, { release });
  const binMtime = fs.existsSync(binary) ? fs.statSync(binary).mtimeMs : 0;
  const srcMtime = Math.max(
    newestMtimeMs(path.join(repositoryRoot, 'crates')),
    newestMtimeMs(path.join(repositoryRoot, 'shared', 'src', 'generated', 'catalog.ts'))
  );
  if (binMtime > 0 && binMtime >= srcMtime) return binary;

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
  const cmd = useScheduler ? agentBuild : 'cargo';
  // agent-build queues; exit 69 = it gave up waiting for a slot (not a build failure): retry.
  const args = useScheduler
    ? ['--light', '--max-wait', '60', '--cpu-cores', '2', '--', 'cargo', ...cargoArgs]
    : cargoArgs;
  log(`[rust-server] building unleashd-server (${release ? 'release' : 'debug'})...`);
  for (let attempt = 1; ; attempt++) {
    const res = spawnSync(cmd, args, { cwd: repositoryRoot, stdio: 'inherit' });
    if (res.status === 0) return binary;
    if (!(useScheduler && res.status === 69 && attempt < 3)) {
      throw new Error(`cargo build unleashd-server failed with exit ${res.status ?? res.signal}`);
    }
    log(`[rust-server] agent-build queue busy (exit 69), retrying (${attempt + 1}/3)...`);
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const release = process.argv.includes('--release');
  const bin = ensureRustServer(ROOT, { release });
  process.stdout.write(`${bin}\n`);
}
