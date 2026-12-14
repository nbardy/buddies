// One smoke boundary for a built `unleashd-server`: `pnpm test:package` (the release binary of
// this checkout) and the desktop payload (tools/desktop-runtime.mjs) both run it, so the
// "a first-time install boots and serves" claim is defined once.
// Pattern: one-definition (docs/patterns.md#one-definition)
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

function sparePort() {
  return new Promise((resolve) => {
    const probe = net.createServer().listen(0, '127.0.0.1', () => {
      const { port } = probe.address();
      probe.close(() => resolve(port));
    });
  });
}

/**
 * Boots `binary` on temp stores (HOME, data dir and Buddies home all under one temp dir, so it
 * never reads the owner's ~/.agent-viewer or ~/.buddies) and checks the provider catalog, the
 * client at `/`, and a Buddies workspace write plus read-back. `env` is the whole environment of
 * the child (the desktop payload passes a stripped PATH); defaults to this process's.
 */
export async function smokeServer({ binary, clientDist, cwd, env = process.env }) {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'unleashd-smoke-'));
  const port = await sparePort();
  const token = 'smoke-test-secret-token-1234567890';
  const auth = { authorization: `Bearer ${token}` };
  const child = spawn(
    binary,
    ['--host', '127.0.0.1', '--port', String(port), '--client-dist', clientDist],
    {
      cwd,
      env: {
        ...env,
        HOME: temp,
        UNLEASHD_DATA_DIR: path.join(temp, 'agent-viewer'),
        BUDDIES_HOME: path.join(temp, 'buddies'),
        UNLEASHD_BUDDIES_DB: path.join(temp, 'buddies', 'buddies-v3.sqlite'),
        UNLEASHD_AUTH_TOKEN: token,
        UNLEASHD_BUDDY_EXECUTION: '0',
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    }
  );
  let output = '';
  for (const stream of [child.stdout, child.stderr]) {
    stream.on('data', (chunk) => {
      output += chunk;
    });
  }
  const exited = new Promise((resolve) => child.once('exit', resolve));
  const base = `http://127.0.0.1:${port}`;
  try {
    const started = Date.now();
    for (;;) {
      if (child.exitCode !== null) throw new Error(`server exited ${child.exitCode}:\n${output}`);
      if (Date.now() - started > 30_000) throw new Error(`no answer in 30s:\n${output}`);
      const ok = await fetch(`${base}/api/provider-catalog`, { headers: auth }).then(
        (r) => r.ok,
        () => false
      );
      if (ok) break;
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    console.log(`ok listening after ${Date.now() - started}ms`);
    if (!(await fetch(base, { headers: auth })).ok) throw new Error('client not served at /');
    const created = await fetch(`${base}/api/buddies/workspaces`, {
      method: 'POST',
      headers: { ...auth, 'content-type': 'application/json' },
      body: JSON.stringify({ name: 'Smoke', rootPath: temp }),
    });
    if (created.status !== 201) {
      throw new Error(`create workspace: HTTP ${created.status} ${await created.text()}`);
    }
    const overview = await (await fetch(`${base}/api/buddies/overview`, { headers: auth })).json();
    if (!overview.some((workspace) => workspace.name === 'Smoke')) {
      throw new Error('workspace not read back');
    }
    console.log('ok built server: catalog, client, Buddies write + read');
  } finally {
    child.kill('SIGTERM');
    await exited;
    fs.rmSync(temp, { recursive: true, force: true });
  }
}
