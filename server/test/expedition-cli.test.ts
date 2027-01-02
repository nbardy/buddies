import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import type { ExpeditionView } from '@unleashd/shared';
import type { RunTurnOutcome, RunTurnRequest } from '../src/expedition/call';
import { bindCtl, ctlRequest, detachedSpawnArgs, sockPath } from '../src/expedition/cli';
import { createExpeditions, readState } from '../src/expedition/engine';
import { hash } from '../src/expedition/exec';

const BIN = path.resolve(__dirname, '../../bin/expedition.mjs');

function tempGitRepo(prefix = 'exp-cli-') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  const repo = path.join(dir, 'repo');
  const root = path.join(dir, 'runs');
  const locks = path.join(dir, 'locks');
  fs.mkdirSync(repo);
  fs.mkdirSync(root);
  fs.mkdirSync(locks);
  const g = (...a: string[]) => execFileSync('git', a, { cwd: repo, encoding: 'utf8' }).trim();
  g('init', '-q', '-b', 'main');
  fs.writeFileSync(path.join(repo, 'README.md'), 'init\n');
  g('-c', 'user.name=T', '-c', 'user.email=t@t', 'add', '.');
  g('-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'init');
  return { dir, repo, root, locks };
}

const waitFor = async (pred: () => boolean, ms = 15_000, label = 'condition') => {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (pred()) return;
    await new Promise((r) => setTimeout(r, 25));
  }
  throw new Error(`Timed out after ${ms}ms waiting for ${label}`);
};

const killQuietly = (pid: number | undefined) => {
  if (!pid) return;
  try {
    process.kill(pid, 'SIGTERM');
  } catch {}
};

test('detachedSpawnArgs forwards process.execArgv ahead of the CLI entrypoint', () => {
  const args = detachedSpawnArgs(
    ['run', 'plan.ts', '--id', 'abc'],
    ['--import', 'file:///path/to/tsx/dist/loader.mjs'],
    '/repo/server/src/expedition/cli.ts'
  );
  assert.deepEqual(args, [
    '--import',
    'file:///path/to/tsx/dist/loader.mjs',
    '/repo/server/src/expedition/cli.ts',
    'run',
    'plan.ts',
    '--id',
    'abc',
  ]);
});

test('bin/expedition.mjs run --detach and resume --detach preserve tsx loader and run to completion', async () => {
  const { dir, repo, root, locks } = tempGitRepo('exp-detach-');
  const env = { ...process.env, EXPEDITION_HOME: root, EXPEDITION_LOCK_DIR: locks };
  const pids: number[] = [];
  try {
    const plan = path.join(repo, 'detach.workflow.ts');
    fs.writeFileSync(
      plan,
      `import { confirm, workflow } from 'expedition';
export default workflow({
  goal: 'Detach round-trip',
  async run() {
    const ok = await confirm('continue detached?');
    return { ok };
  },
});`
    );

    const runOut = JSON.parse(
      execFileSync(process.execPath, [BIN, 'run', plan, '--id', 'det1', '--detach'], {
        cwd: repo,
        env,
        encoding: 'utf8',
      })
    ) as { id: string; detached: boolean; pid?: number };
    assert.equal(runOut.id, 'det1');
    assert.equal(runOut.detached, true);
    assert.equal(typeof runOut.pid, 'number');
    if (runOut.pid) pids.push(runOut.pid);

    const folder = path.join(root, 'det1');
    const sp = sockPath(folder);
    await waitFor(
      () =>
        fs.existsSync(sp) && Boolean(readState(folder)?.questions['confirm/continue detached?']),
      15_000,
      'detached run to bind ctl.sock and persist question'
    );

    // Pause over ctl.sock and wait for detached runner to exit cleanly.
    const pauseRes = spawnSync(
      process.execPath,
      [BIN, 'pause', 'det1', '--why', 'pause before detached resume'],
      { cwd: repo, env, encoding: 'utf8' }
    );
    assert.equal(pauseRes.status, 0, pauseRes.stderr);
    const pausedView = JSON.parse(pauseRes.stdout) as ExpeditionView;
    assert.equal(pausedView.status, 'paused');
    await waitFor(() => !fs.existsSync(sp), 10_000, 'paused runner to unlink ctl.sock');

    // Resume via --detach: child must also keep tsx execArgv, re-bind ctl.sock, and resume.
    const resumeOut = JSON.parse(
      execFileSync(
        process.execPath,
        [BIN, 'resume', 'det1', '--detach', '--why', 'resume detached'],
        { cwd: repo, env, encoding: 'utf8' }
      )
    ) as { id: string; detached: boolean; pid?: number };
    assert.equal(resumeOut.id, 'det1');
    assert.equal(resumeOut.detached, true);
    assert.equal(typeof resumeOut.pid, 'number');
    if (resumeOut.pid) pids.push(resumeOut.pid);

    await waitFor(
      () => fs.existsSync(sp) && readState(folder)?.status === 'running',
      15_000,
      'detached resume to re-bind ctl.sock and mark running'
    );

    // Answer the preserved question and verify the detached runner finishes to met.
    const ansRes = spawnSync(
      process.execPath,
      [BIN, 'answer', 'det1', 'confirm/continue detached?', 'true'],
      { cwd: repo, env, encoding: 'utf8' }
    );
    assert.equal(ansRes.status, 0, ansRes.stderr);
    await waitFor(
      () => readState(folder)?.status === 'met' && !fs.existsSync(sp),
      15_000,
      'detached resumed run to reach met'
    );
  } finally {
    for (const pid of pids) killQuietly(pid);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('ctlRequest and bindCtl survive async handlers, legacy half-open FIN, and large chunked UTF-8 replies', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-ctl-ipc-'));
  try {
    // 1. Async handler (simulating `rewrite` awaiting dynamic import) + large ~200KB UTF-8 view.
    const largeSteps = Array.from({ length: 40 }, (_, i) => ({
      key: `node/${i}`,
      hash: `h${i}`,
      who: 'codex:gpt-6',
      state: 'running',
      cost: 0.05 * i,
      why: `step ${i} — detail → 日本語 🚀 ${'x'.repeat(4096)}`,
    }));
    const expectedView = { status: 'running', versions: [1, 2], steps: largeSteps };
    let handledCount = 0;

    const closeCtl = await bindCtl(dir, async () => {
      handledCount++;
      await new Promise((r) => setTimeout(r, 60));
      return { ok: true, view: expectedView };
    });
    try {
      // Standard ctlRequest
      const reply = await ctlRequest(dir, { do: 'rewrite', why: 'large async rewrite' });
      assert.deepEqual(reply, { ok: true, view: expectedView });

      // Legacy half-open client that immediately calls s.end() (sends FIN before async handler finishes)
      const legacyReply = await new Promise<unknown>((resolve, reject) => {
        const c = net.createConnection(sockPath(dir));
        const chunks: Buffer[] = [];
        c.on('error', reject);
        c.on('connect', () => c.end(`${JSON.stringify({ do: 'rewrite', why: 'legacy-fin' })}\n`));
        c.on('data', (b: Buffer) => chunks.push(b));
        c.on('end', () => {
          try {
            resolve(JSON.parse(Buffer.concat(chunks).toString('utf8').trim()));
          } catch (e) {
            reject(e);
          }
        });
      });
      assert.deepEqual(legacyReply, { ok: true, view: expectedView });
      assert.equal(handledCount, 2);

      // Liveness probe from a second bindCtl must detect the active runner cleanly without hanging
      await assert.rejects(
        () => bindCtl(dir, async () => ({ ok: true })),
        /already has an active runner/
      );
    } finally {
      closeCtl();
    }

    // 2. Chunked server splitting multi-byte UTF-8 characters across socket write boundaries.
    const chunkDir = path.join(dir, 'chunked');
    fs.mkdirSync(chunkDir, { recursive: true });
    const payload = {
      ok: true,
      view: {
        status: 'running',
        note: `split-utf8 — → 日本語テスト 🚀🎉 ${'é€𐍈'.repeat(500)}`,
      },
    };
    const encoded = Buffer.from(`${JSON.stringify(payload)}\n`, 'utf8');
    const rawSrv = net.createServer((conn) => {
      conn.on('data', () => {
        let offset = 0;
        const pump = () => {
          if (offset >= encoded.length) {
            conn.end();
            return;
          }
          // 7-byte slices intentionally cut across 2-, 3-, and 4-byte UTF-8 sequences.
          const next = Math.min(offset + 7, encoded.length);
          conn.write(encoded.subarray(offset, next));
          offset = next;
          setTimeout(pump, 1);
        };
        pump();
      });
    });
    await new Promise<void>((res, rej) => {
      rawSrv.once('error', rej);
      rawSrv.listen(sockPath(chunkDir), () => res());
    });
    try {
      const reply = await ctlRequest(chunkDir, { do: 'rewrite', why: 'chunked-utf8' });
      assert.deepEqual(reply, payload);
    } finally {
      rawSrv.close();
      fs.rmSync(sockPath(chunkDir), { force: true });
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('live ctl.sock rewrite on a 35-node expedition returns valid JSON ack and transitions to v2', async () => {
  const { dir, repo, root } = tempGitRepo('exp-rewrite35-');
  const inflight = new Map<string, { req: RunTurnRequest; resolve: (o: RunTurnOutcome) => void }>();
  const host = createExpeditions({
    root,
    gate: { t: 'enabled' },
    resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
    cancelTurn: async (key) => {
      const d = inflight.get(key);
      if (d) {
        inflight.delete(key);
        d.resolve({
          t: 'cancelled',
          conversationId: 'c',
          usage: { t: 'unreported', why: 'cancel', requests: [] },
        });
      }
    },
    runTurn: (req) =>
      new Promise<RunTurnOutcome>((resolve) => {
        inflight.set(req.key, { req, resolve });
      }),
  });
  let closeCtl: (() => void) | undefined;
  try {
    const v1 = path.join(repo, 'v1.workflow.ts');
    fs.writeFileSync(
      v1,
      `import { agent, parallel, workflow } from 'expedition';
export default workflow({
  goal: '35-node live rewrite v1 — utf8 → check',
  budget: { usd: 100, hours: 1 },
  pools: { claude: 40 },
  async run() {
    const steps = Array.from({ length: 35 }, (_, i) =>
      agent('old-' + i, { by: 'claude:claude-haiku-5-5:low', brief: 'old node ' + i })
    );
    return await parallel(...steps);
  },
});`
    );
    const v2 = path.join(repo, 'v2.workflow.ts');
    fs.writeFileSync(
      v2,
      `import { agent, parallel, workflow } from 'expedition';
export default workflow({
  goal: '35-node live rewrite v2 — utf8 → check',
  budget: { usd: 100, hours: 1 },
  pools: { claude: 40 },
  async run() {
    const steps = Array.from({ length: 35 }, (_, i) =>
      agent(i < 5 ? 'old-' + i : 'new-' + i, {
        by: 'claude:claude-haiku-5-5:low',
        brief: i < 5 ? 'old node ' + i : 'new node ' + i,
      })
    );
    return await parallel(...steps);
  },
});`
    );

    const folder = path.join(root, 'big35');
    closeCtl = await bindCtl(folder, (cmd) => host.applyCtl('big35', cmd));
    await host.launch({ id: 'big35', file: v1, hash: hash(fs.readFileSync(v1, 'utf8')), repo });
    await waitFor(() => inflight.size === 35, 10_000, 'all 35 v1 steps in-flight');

    // Stage v2 plan and rewrite over real ctl.sock (triggers real async tsx dynamic import in loadWorkflow).
    fs.copyFileSync(v2, path.join(folder, 'plan.expedition.ts'));
    const reply = await ctlRequest(folder, { do: 'rewrite', why: 'swap 30 of 35 nodes' });
    assert.ok(reply, 'expected live ctl.sock reply');
    assert.equal(reply.ok, true, `unexpected ctl error: ${reply.error}`);
    const view = reply.view as ExpeditionView;
    assert.deepEqual(view.versions, [1, 2]);
    assert.equal(view.status, 'running');
    assert.ok(view.steps.length >= 35);
    assert.ok(fs.existsSync(path.join(folder, 'plans', 'v2.expedition.ts')));

    // Verify v2 starts all 30 new steps while keeping 5 unchanged v1 steps in-flight.
    await waitFor(
      () =>
        inflight.size === 35 &&
        [...inflight.values()].filter((d) => d.req.title.startsWith('Expedition new-')).length ===
          30,
      10_000,
      '30 new v2 steps + 5 preserved v1 steps in-flight'
    );

    // Resolve remaining steps -> expedition reaches met.
    for (const [k, d] of [...inflight.entries()]) {
      inflight.delete(k);
      d.resolve({
        t: 'complete',
        text: JSON.stringify({ summary: 'done', files: [] }),
        conversationId: 'c',
        usage: {
          t: 'reported',
          tokens: { input: 10, output: 10, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
        },
      });
    }
    await waitFor(() => host.view('big35').status === 'met', 10_000, 'big35 to reach met');
  } finally {
    closeCtl?.();
    await host.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('bin/expedition.mjs rewrite against a live detached runner succeeds with valid JSON and exit 0', async () => {
  const { dir, repo, root, locks } = tempGitRepo('exp-cli-rewrite-');
  const env = { ...process.env, EXPEDITION_HOME: root, EXPEDITION_LOCK_DIR: locks };
  let pid: number | undefined;
  try {
    const v1 = path.join(repo, 'v1.workflow.ts');
    fs.writeFileSync(
      v1,
      `import { cmd, workflow } from 'expedition';
export default workflow({
  goal: 'CLI rewrite v1',
  async run() {
    return await cmd('hold', 'sleep 30');
  },
});`
    );
    const v2 = path.join(repo, 'v2.workflow.ts');
    fs.writeFileSync(
      v2,
      `import { cmd, workflow } from 'expedition';
export default workflow({
  goal: 'CLI rewrite v2',
  async run() {
    return await cmd('fast', 'printf "{\\"summary\\":\\"rewritten\\",\\"files\\":[]}"');
  },
});`
    );

    const started = JSON.parse(
      execFileSync(process.execPath, [BIN, 'run', v1, '--id', 'rw1', '--detach'], {
        cwd: repo,
        env,
        encoding: 'utf8',
      })
    ) as { pid?: number };
    pid = started.pid;

    const folder = path.join(root, 'rw1');
    const sp = sockPath(folder);
    await waitFor(
      () =>
        fs.existsSync(sp) &&
        Object.values(readState(folder)?.steps ?? {}).some(
          (s) => s.key === 'hold' && s.state === 'running'
        ),
      15_000,
      'v1 detached runner to start hold step'
    );

    const rw = spawnSync(
      process.execPath,
      [BIN, 'rewrite', 'rw1', v2, '--why', 'switch to fast plan'],
      { cwd: repo, env, encoding: 'utf8' }
    );
    assert.equal(rw.status, 0, `rewrite failed: ${rw.stderr}`);
    const rwView = JSON.parse(rw.stdout) as ExpeditionView;
    assert.deepEqual(rwView.versions, [1, 2]);
    assert.ok(fs.existsSync(path.join(folder, 'plans', 'v2.expedition.ts')));

    await waitFor(
      () => readState(folder)?.status === 'met' && !fs.existsSync(sp),
      15_000,
      'rewritten detached runner to finish v2'
    );
  } finally {
    killQuietly(pid);
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
