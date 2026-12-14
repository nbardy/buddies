// One payload layout and smoke boundary for DMGs and managed source updates.
// Pattern: one-definition (docs/patterns.md#one-definition)
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { serverBinary } from './desktop-selection.mjs';
import { rustServerBinary } from './ensure-rust-server.mjs';
import { smokeServer } from './lib/server-smoke.mjs';

function copy(from, to) {
  fs.mkdirSync(path.dirname(to), { recursive: true });
  fs.cpSync(from, to, { recursive: true, dereference: true });
}

/**
 * The payload: the release `unleashd-server`, the built client, the agent-build scheduler and
 * the bundled node the helper scripts run on. The server is one native binary, so there is no
 * node_modules tree, no napi addon and nothing to load by path.
 */
export async function stageRuntime(ROOT, STAGE, node, _run) {
  fs.rmSync(STAGE, { recursive: true, force: true });
  const binary = rustServerBinary(ROOT, { release: true });
  if (!fs.existsSync(binary)) throw new Error(`${binary} missing: pnpm build`);
  copy(binary, serverBinary(STAGE));
  fs.chmodSync(serverBinary(STAGE), 0o755);
  copy(path.join(ROOT, 'client', 'dist'), path.join(STAGE, 'client', 'dist'));
  copy(path.join(ROOT, 'tools/agent-build.mjs'), path.join(STAGE, 'tools/agent-build.mjs'));
  copy(path.join(ROOT, 'vendor/agent-build'), path.join(STAGE, 'vendor/agent-build'));
  copy(node, path.join(STAGE, 'node', 'bin', 'node'));
  fs.chmodSync(path.join(STAGE, 'node', 'bin', 'node'), 0o755);
}

/**
 * The payload must run with nothing from the dev machine: bundled node, PATH stripped to
 * /usr/bin:/bin, HOME and every store in a temp dir. Same checks as test/package-smoke.js.
 */
export async function smokeRuntime(STAGE) {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'buddies-desktop-smoke-'));
  const nodeBin = path.join(STAGE, 'node', 'bin');
  try {
    execFileSync(path.join(nodeBin, 'node'), [path.join(STAGE, 'tools/agent-build.mjs')], {
      env: { HOME: temp, PATH: nodeBin },
    });
    fs.accessSync(path.join(temp, '.local/bin/agent-build'), fs.constants.X_OK);
  } finally {
    fs.rmSync(temp, { recursive: true, force: true });
  }
  await smokeServer({
    binary: serverBinary(STAGE),
    clientDist: path.join(STAGE, 'client', 'dist'),
    cwd: STAGE,
    env: { PATH: `${nodeBin}:/usr/bin:/bin`, UNLEASHD_AUTO_INSTALL: '0' },
  });
}
