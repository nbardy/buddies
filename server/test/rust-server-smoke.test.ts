import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { gunzipSync } from 'node:zlib';

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address();
      if (!addr || typeof addr === 'string') return reject(new Error('no port'));
      const port = addr.port;
      srv.close(() => resolve(port));
    });
  });
}

test('native Rust unleashd-server boots, enforces copied-store guard, serves HTTP + Buddies + WS v4', async (t) => {
  const root = path.resolve(__dirname, '../..');
  const bin = path.join(root, 'crates', 'target', 'debug', 'unleashd-server');
  if (!fs.existsSync(bin)) {
    t.skip('unleashd-server binary not built (run `node tools/ensure-rust-server.mjs`)');
    return;
  }

  const port = await freePort();
  const base = `http://127.0.0.1:${port}`;
  const token = 'smoke-test-secret-token-1234567890';
  const auth = { Authorization: `Bearer ${token}` };

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'unleashd-rust-e2e-'));
  const dataDir = path.join(tmp, 'data');
  const buddiesHome = path.join(tmp, 'buddies');
  const wsDir = path.join(tmp, 'repo');
  fs.mkdirSync(wsDir, { recursive: true });

  let logs = '';
  const proc = spawn(bin, ['--host', '127.0.0.1', '--port', String(port)], {
    env: {
      ...process.env,
      UNLEASHD_DATA_DIR: dataDir,
      BUDDIES_HOME: buddiesHome,
      UNLEASHD_AUTH_TOKEN: token,
      RUST_LOG: 'info',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  proc.stdout.on('data', (d) => {
    logs += d.toString();
  });
  proc.stderr.on('data', (d) => {
    logs += d.toString();
  });

  t.after(async () => {
    proc.kill('SIGTERM');
    await new Promise((r) => setTimeout(r, 250));
    fs.rmSync(tmp, { recursive: true, force: true });
  });

  const deadline = Date.now() + 15_000;
  let ready = false;
  while (Date.now() < deadline) {
    try {
      const r = await fetch(`${base}/api/audit`, { headers: auth });
      if (r.ok) {
        ready = true;
        break;
      }
    } catch {}
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.ok(ready, `unleashd-server did not become ready:\n${logs}`);
  assert.match(logs, /Execution disabled/, 'copied-store guard must disable execution');

  const api404 = await fetch(`${base}/api/does-not-exist`, { headers: auth });
  assert.equal(api404.status, 404);

  const cat = (await (await fetch(`${base}/api/provider-catalog`, { headers: auth })).json()) as {
    revision: string;
    providers: Array<{ id: string }>;
  };
  assert.ok(cat.revision);
  assert.ok(cat.providers.some((p) => p.id === 'claude'));
  assert.ok(cat.providers.some((p) => p.id === 'codex'));

  const wsRes = await fetch(`${base}/api/buddies/workspaces`, {
    method: 'POST',
    headers: { ...auth, 'Content-Type': 'application/json' },
    body: JSON.stringify({ name: 'Smoke WS', rootPath: wsDir }),
  });
  assert.ok(wsRes.status === 200 || wsRes.status === 201);
  const wsData = (await wsRes.json()) as { id?: string; workspace?: { id: string } };
  const wsId = wsData.workspace?.id ?? wsData.id;
  assert.ok(wsId);

  const hello = await new Promise<{ type: string; protocol?: { version: number } }>(
    (resolve, reject) => {
      const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?protocol=4&token=${token}`);
      // A hello of 16 KB or more is one gzipped binary frame (crates/unleashd-server/src/ws.rs).
      ws.binaryType = 'arraybuffer';
      ws.addEventListener(
        'message',
        (ev) => {
          const raw =
            typeof ev.data === 'string'
              ? ev.data
              : gunzipSync(Buffer.from(ev.data as ArrayBuffer)).toString();
          const msg = JSON.parse(raw) as {
            type: string;
            protocol?: { version: number };
          };
          ws.close();
          resolve(msg);
        },
        { once: true }
      );
      ws.addEventListener('error', () => reject(new Error('ws error')), { once: true });
    }
  );
  assert.equal(hello.type, 'hello');
  assert.equal(hello.protocol?.version, 4);

  const skew = await new Promise<{ code: number; reason: string }>((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?protocol=3&token=${token}`);
    ws.addEventListener('close', (ev) => resolve({ code: ev.code, reason: ev.reason }), {
      once: true,
    });
    ws.addEventListener('error', () => reject(new Error('ws skew error')), { once: true });
  });
  assert.equal(skew.code, 4426);
  assert.equal(skew.reason, 'protocol 4');
});
