#!/usr/bin/env node
// `pnpm test:rust`: every crate's tests, on the same footing as CI (`--no-default-features`: the
// napi bindings are off, so the test binaries link without Node). The suite starts real backends
// and fake CLIs, so on a machine with `agent-build` it queues as a heavy job instead of racing the
// other agents' builds. Extra arguments go to `cargo test` (`pnpm test:rust -p unleashd-server`).
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

/** `agent-build` on PATH, else the host's usual place; null when this machine has no scheduler. */
export function findAgentBuild(env = process.env, home = os.homedir()) {
  if (env.UNLEASHD_SKIP_AGENT_BUILD === '1') return null;
  const dirs = [...(env.PATH ?? '').split(path.delimiter), path.join(home, '.local', 'bin')];
  for (const dir of dirs.filter(path.isAbsolute)) {
    const candidate = path.join(dir, 'agent-build');
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {}
  }
  return null;
}

export function testCommand(extra, agentBuild) {
  const cargo = ['cargo', 'test', '--manifest-path', path.join(ROOT, 'crates', 'Cargo.toml')];
  cargo.push(...(extra.length ? extra : ['--workspace', '--no-default-features']));
  return agentBuild
    ? { command: agentBuild, args: ['--max-wait', '90', '--', ...cargo], scheduled: true }
    : { command: cargo[0], args: cargo.slice(1), scheduled: false };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const { command, args, scheduled } = testCommand(process.argv.slice(2), findAgentBuild());
  // agent-build exits 69 when it gave up waiting for a slot: that is a busy host, not a failure.
  for (let attempt = 1; ; attempt++) {
    const result = spawnSync(command, args, { cwd: ROOT, stdio: 'inherit' });
    if (scheduled && result.status === 69 && attempt < 3) {
      console.error(`[test:rust] agent-build queue busy (exit 69), retrying (${attempt + 1}/3)...`);
      continue;
    }
    process.exit(result.status ?? 1);
  }
}
