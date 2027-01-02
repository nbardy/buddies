import assert from 'node:assert/strict';
import { execFile, execFileSync, spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import {
  agent,
  ask,
  confirm,
  loadWorkflow,
  normalizeContract,
  parallel,
  workflow,
} from '../src/expedition/author';
import type { RunTurnOutcome, RunTurnRequest } from '../src/expedition/call';
import {
  answerValue,
  bindCtl,
  createStandaloneDeps,
  ctlRequest,
  sockPath,
} from '../src/expedition/cli';
import { createExpeditions, readState } from '../src/expedition/engine';
import { command, defaultLockDir, flockLocks, hash } from '../src/expedition/exec';
import { assertUnchanged, checkPlan } from '../src/expedition/propose';

function tempGitRepo() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-lean-'));
  const repo = path.join(dir, 'repo');
  const root = path.join(dir, 'runs');
  fs.mkdirSync(repo);
  fs.mkdirSync(root);
  const g = (...a: string[]) => execFileSync('git', a, { cwd: repo, encoding: 'utf8' }).trim();
  g('init', '-q', '-b', 'main');
  fs.writeFileSync(path.join(repo, 'brief.md'), 'Original brief\n');
  g('-c', 'user.name=T', '-c', 'user.email=t@t', 'add', '.');
  g('-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'init');
  return { dir, repo, root };
}

const okOutcome = (out: unknown, tokens = 100): RunTurnOutcome => ({
  t: 'complete',
  text: JSON.stringify(out),
  conversationId: 'c',
  usage: {
    t: 'reported',
    tokens: { input: tokens, output: tokens, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
  },
});

const waitFor = async (pred: () => boolean, ms = 5000) => {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (pred()) return;
    await new Promise((r) => setTimeout(r, 15));
  }
  throw new Error('Timed out waiting for condition');
};

test('in-process workflow: barrierless pipeline, file brief hashing, surgical abort, live rewrite, retries, and crash replay', async () => {
  const { dir, repo, root } = tempGitRepo();
  try {
    type Deferred = { req: RunTurnRequest; resolve: (o: RunTurnOutcome) => void };
    const inflight = new Map<string, Deferred>();
    const cancelled: string[] = [];
    const calls: string[] = [];

    const host = createExpeditions({
      root,
      gate: { t: 'enabled' },
      backoffMs: () => 5,
      resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
      cancelTurn: async (k) => {
        cancelled.push(k);
        const d = inflight.get(k);
        if (d) {
          inflight.delete(k);
          d.resolve({
            t: 'cancelled',
            conversationId: 'c',
            usage: { t: 'unreported', why: 'cancel', requests: [] },
          });
        }
      },
      runTurn: (req) => {
        calls.push(req.title);
        return new Promise<RunTurnOutcome>((resolve) => {
          inflight.set(req.key, { req, resolve });
        });
      },
    });

    const v1 = path.join(repo, 'v1.workflow.ts');
    fs.writeFileSync(
      v1,
      `import { agent, file, pipeline, workflow } from 'expedition';
export default workflow({
  goal: 'lean test',
  budget: { usd: 10, hours: 1 },
  pools: { claude: 4 },
  async run() {
    const out = await pipeline(['a', 'b'],
      (x) => agent('s1/' + x, { by: 'claude:claude-haiku-5-5:low', brief: file('brief.md'), retries: 1 }),
      (prev, x) => agent('s2/' + x, { by: 'claude:claude-haiku-5-5:low', brief: 'stage2 ' + x, reads: [prev] })
    );
    return { out };
  },
});`
    );

    const src = fs.readFileSync(v1, 'utf8');
    const launched = await host.launch({ id: 'r1', file: v1, hash: hash(src), repo });
    await waitFor(() => inflight.size === 2);

    // 1. Barrierless pipeline: finish s1/a -> s2/a starts immediately while s1/b is still running!
    const a1 = [...inflight.values()].find((d) => d.req.title === 'Expedition s1/a')!;
    inflight.delete(a1.req.key);
    a1.resolve(okOutcome({ summary: 'a1', files: [] }));
    await waitFor(() => [...inflight.values()].some((d) => d.req.title === 'Expedition s2/a'));

    // 2. Surgical abort of s1/b: kills ONLY s1/b; s2/a keeps running undisturbed!
    host.abort('r1', 's1/b', 'owner', 'spinning');
    await waitFor(
      () =>
        !inflight.has(
          [...inflight.keys()].find((k) => inflight.get(k)?.req.title === 'Expedition s1/b') ?? ''
        )
    );
    assert.equal(host.view('r1').status, 'running');
    assert.ok([...inflight.values()].some((d) => d.req.title === 'Expedition s2/a'));

    // 3. Live rewrite to v2: keeps s2/a in-flight (same turn!), drops nothing else, adds s3/c with retry
    const livePlan = path.join(root, 'r1', 'plan.expedition.ts');
    fs.writeFileSync(
      livePlan,
      `import { agent, file, parallel, workflow } from 'expedition';
export default workflow({
  goal: 'lean test v2',
  budget: { usd: 10, hours: 1 },
  pools: { claude: 4 },
  async run() {
    const a1 = await agent('s1/a', { by: 'claude:claude-haiku-5-5:low', brief: file('brief.md'), retries: 1 });
    return await parallel(
      agent('s2/a', { by: 'claude:claude-haiku-5-5:low', brief: 'stage2 a', reads: [a1] }),
      agent('s3/c', { by: 'claude:claude-haiku-5-5:low', brief: 'new step', retries: 1 })
    );
  },
});`
    );
    await host.act('r1', { t: 'owner' }, 'rewrite', 'add s3/c');
    await waitFor(() => [...inflight.values()].some((d) => d.req.title === 'Expedition s3/c'));
    // s1/a hit cache (still 1 call), s2/a joined live promise (still 1 call)!
    assert.equal(calls.filter((t) => t === 'Expedition s1/a').length, 1);
    assert.equal(calls.filter((t) => t === 'Expedition s2/a').length, 1);

    // 4. Retry: s3/c fails with transport error -> automatically retries with new turnKey and passes!
    const c1 = [...inflight.values()].find((d) => d.req.title === 'Expedition s3/c')!;
    inflight.delete(c1.req.key);
    c1.resolve({
      t: 'failed',
      cause: 'spawn_failed',
      detail: 'blip',
      conversationId: 'c',
      usage: { t: 'unreported', why: 'x', requests: [] },
    });
    await waitFor(() =>
      [...inflight.values()].some(
        (d) => d.req.title === 'Expedition s3/c' && d.req.key !== c1.req.key
      )
    );
    const c2 = [...inflight.values()].find((d) => d.req.title === 'Expedition s3/c')!;
    inflight.delete(c2.req.key);
    c2.resolve(okOutcome({ summary: 'c-ok', files: [] }));

    // Finish s2/a -> run reaches 'met'
    const a2 = [...inflight.values()].find((d) => d.req.title === 'Expedition s2/a')!;
    inflight.delete(a2.req.key);
    a2.resolve(okOutcome({ summary: 'a2', files: [] }));

    await waitFor(() => host.view('r1').status === 'met');
    assert.deepEqual(host.view('r1').versions, [1, 2]);
    assert.ok(host.graph('r1').edges.length >= 1);
    assert.ok(readState(path.join(root, launched.id))?.status === 'met');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('all workflow examples load cleanly, brief paths exist, and CLI has zero Buddies/server runtime imports', async () => {
  const root = path.resolve(__dirname, '../..');
  const examplesDir = path.join(root, 'docs/expeditions/examples');
  const files = [
    ...fs
      .readdirSync(examplesDir)
      .filter((f) => f.endsWith('.workflow.ts'))
      .map((f) => path.join(examplesDir, f)),
    ...fs
      .readdirSync(path.join(examplesDir, 'standalone'))
      .filter((f) => f.endsWith('.workflow.ts'))
      .map((f) => path.join(examplesDir, 'standalone', f)),
  ];
  assert.ok(files.length >= 12, `expected at least 12 workflow examples, got ${files.length}`);
  for (const full of files) {
    const wf = await loadWorkflow(full);
    assert.ok(wf.goal.length > 0 && typeof wf.run === 'function', full);
    const src = fs.readFileSync(full, 'utf8');
    const dirMatch = /docs\/expeditions\/examples\/briefs\/([\w-]+)\//.exec(src);
    if (dirMatch) {
      for (const m of src.matchAll(/\bB(?:PATH)?\(['"]([^'"]+)['"]\)/g)) {
        const briefPath = path.join(root, 'docs/expeditions/examples/briefs', dirMatch[1]!, m[1]!);
        assert.ok(fs.existsSync(briefPath), `missing brief ${briefPath} referenced by ${full}`);
        assert.ok(fs.statSync(briefPath).size <= 256 * 1024, `brief exceeds 256 KiB: ${briefPath}`);
      }
    }
  }

  // Runtime import boundary: loading cli.ts must not pull buddies/turns/conversations/observability
  const probe = spawnSync(
    process.execPath,
    [
      '--import',
      'tsx',
      '-e',
      `require('./server/src/expedition/cli.ts');
       const bad = Object.keys(require.cache).filter(p => /server\\/src\\/(buddies|turns|conversations|transport|observability)\\//.test(p));
       if (bad.length) { console.error(bad); process.exit(1); }`,
    ],
    { cwd: root, encoding: 'utf8' }
  );
  assert.equal(probe.status, 0, probe.stderr);
});

test('flockLocks serializes across contenders and releases on abort', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-flock-'));
  try {
    const locks = flockLocks(dir);
    const rel1 = await locks.acquire(['build'], { build: 1 }, new AbortController().signal);
    const ac = new AbortController();
    const p2 = locks.acquire(['build'], { build: 1 }, ac.signal);
    ac.abort();
    await assert.rejects(p2, /aborted/i);
    let acquired = false;
    const p3 = locks.acquire(['build'], { build: 1 }, new AbortController().signal).then((r) => {
      acquired = true;
      return r;
    });
    await new Promise((r) => setTimeout(r, 80));
    assert.equal(acquired, false);
    rel1();
    const rel3 = await p3;
    assert.equal(acquired, true);
    rel3();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('standalone CLI runs a real multi-step workflow, status, and stop without Buddies server', () => {
  const { dir, repo, root } = tempGitRepo();
  const locks = path.join(dir, 'locks');
  const bin = path.resolve(__dirname, '../../bin/expedition.mjs');
  const plan = path.join(repo, 'cli.workflow.ts');
  fs.writeFileSync(
    plan,
    `import { cmd, parallel, workflow } from 'expedition';
export default workflow({
  goal: 'CLI test',
  async run() {
    const [a, b] = await parallel(
      cmd('one', 'node -e "console.log(11)"'),
      cmd('two', 'node -e "console.log(22)"')
    );
    return { a: a.out.summary.trim(), b: b.out.summary.trim() };
  }
});`
  );
  try {
    const env = { ...process.env, EXPEDITION_HOME: root, EXPEDITION_LOCK_DIR: locks };
    execFileSync(process.execPath, [bin, 'run', plan, '--id', 'c1', '--json'], {
      cwd: repo,
      env,
      encoding: 'utf8',
    });
    const st = JSON.parse(
      execFileSync(process.execPath, [bin, 'status', 'c1', '--json'], {
        cwd: repo,
        env,
        encoding: 'utf8',
      })
    );
    assert.equal(st.view.status, 'met');
    assert.equal(st.view.steps.length, 2);
    assert.equal(st.graph.nodes.length, 2);

    // Live ctl.sock RPC: start a workflow blocked on confirm(), answer it via a second CLI call.
    const qPlan = path.join(repo, 'q.workflow.ts');
    fs.writeFileSync(
      qPlan,
      `import { confirm, workflow } from 'expedition';
export default workflow({
  goal: 'CTL test',
  async run() {
    const ok = await confirm('proceed?');
    return { ok };
  }
});`
    );
    const runner = spawnSync(
      process.execPath,
      [
        '-e',
        `const { spawn, execFileSync } = require('node:child_process');
         const fs = require('node:fs'), path = require('node:path');
         const env = process.env;
         const child = spawn(process.execPath, [${JSON.stringify(bin)}, 'run', ${JSON.stringify(qPlan)}, '--id', 'c2', '--json'], { cwd: ${JSON.stringify(repo)}, env, stdio: 'pipe' });
         const sock = path.join(${JSON.stringify(root)}, 'c2', 'ctl.sock');
         const stateFile = path.join(${JSON.stringify(root)}, 'c2', 'state.json');
         const wait = setInterval(() => {
           if (!fs.existsSync(sock) || !fs.existsSync(stateFile)) return;
           const state = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
           if (!state.questions['confirm/proceed?']) return;
           clearInterval(wait);
           execFileSync(process.execPath, [${JSON.stringify(bin)}, 'answer', 'c2', 'confirm/proceed?', 'true', '--json'], { cwd: ${JSON.stringify(repo)}, env });
         }, 50);
         child.on('exit', (code) => { clearInterval(wait); process.exit(code ?? 1); });`,
      ],
      { cwd: repo, env, encoding: 'utf8', timeout: 60_000 }
    );
    assert.equal(runner.status, 0, runner.stderr);
    const st2 = JSON.parse(
      execFileSync(process.execPath, [bin, 'status', 'c2', '--json'], {
        cwd: repo,
        env,
        encoding: 'utf8',
      })
    );
    assert.equal(st2.view.status, 'met');
    assert.equal(fs.existsSync(path.join(root, 'c2', 'ctl.sock')), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('stateful concurrency fuzzer: 200 seeds × 40 random actions preserve budget, abort, rewrite, retry, and stop invariants', async () => {
  const mulberry = (seed: number) => {
    let s = seed | 0;
    return () => {
      s = (s + 0x6d2b79f5) | 0;
      let t = Math.imul(s ^ (s >>> 15), 1 | s);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  };
  const seeds = process.env.EXPEDITION_FUZZ_SEED
    ? [Number(process.env.EXPEDITION_FUZZ_SEED)]
    : Array.from({ length: 200 }, (_, i) => i + 1);

  const plans: Record<string, ReturnType<typeof workflow>> = {
    v1: workflow({
      goal: 'fuzz',
      budget: { usd: 3, hours: 1 },
      pools: { claude: 3 },
      async run() {
        const res = await parallel(
          agent.try('a', { by: 'claude:claude-haiku-5-5:low', brief: 'a', usd: 0.5, retries: 1 }),
          agent.try('b', { by: 'claude:claude-haiku-5-5:low', brief: 'b', usd: 0.5, retries: 1 }),
          ask('note?')
        );
        return res;
      },
    }),
    v2: workflow({
      goal: 'fuzz v2',
      budget: { usd: 3, hours: 1 },
      pools: { claude: 3 },
      async run() {
        return await parallel(
          agent.try('a', { by: 'claude:claude-haiku-5-5:low', brief: 'a', usd: 0.5, retries: 1 }),
          agent.try('c', { by: 'claude:claude-haiku-5-5:low', brief: 'c', usd: 0.5, retries: 1 }),
          confirm('ok?')
        );
      },
    }),
  };

  for (const seed of seeds) {
    const rng = mulberry(seed);
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), `exp-fuzz-${seed}-`));
    const repo = path.join(dir, 'repo');
    const root = path.join(dir, 'runs');
    fs.mkdirSync(repo);
    fs.mkdirSync(root);
    try {
      const pending = new Map<string, { title: string; resolve: (o: RunTurnOutcome) => void }>();
      const seenKeys = new Set<string>();
      const loadPlan = async (f: string) => {
        const tag = fs.readFileSync(f, 'utf8').trim();
        return (plans[tag] ?? plans.v1)[Symbol.for('expedition.workflow') as never];
      };
      const mkHost = () =>
        createExpeditions({
          root,
          gate: { t: 'enabled' },
          backoffMs: () => 0,
          loadPlan,
          resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
          cancelTurn: async (k) => {
            const p = pending.get(k);
            if (p) {
              pending.delete(k);
              p.resolve({
                t: 'cancelled',
                conversationId: 'c',
                usage: { t: 'unreported', why: 'cancel', requests: [] },
              });
            }
          },
          runTurn: (req) => {
            assert.equal(
              seenKeys.has(req.key),
              false,
              `seed=${seed} duplicate turn key ${req.key}`
            );
            seenKeys.add(req.key);
            return new Promise((resolve) => pending.set(req.key, { title: req.title, resolve }));
          },
        });

      let host = mkHost();
      const v1File = path.join(dir, 'v1.ts');
      fs.writeFileSync(v1File, 'v1');
      await host.launch({
        id: 'f',
        file: v1File,
        hash: hash('v1'),
        repo,
        preview: {
          goal: 'fuzz',
          leader: 'owner',
          repo,
          start: { commit: '0'.repeat(40), line: 'fake' },
          budget: { usd: 3, hours: 1 },
          costUsd: 1,
          firstWave: [],
          defaults: [],
        },
      });

      for (let step = 0; step < 40; step++) {
        await new Promise((r) => setImmediate(r));
        const v = host.view('f');
        // Invariant 1: budget never exceeded
        assert.ok(
          v.budget.usd !== undefined && v.spend + v.reserved <= v.budget.usd + 1e-9,
          `seed=${seed} budget exceeded: ${v.spend}+${v.reserved} > ${v.budget.usd}`
        );
        // Invariant 2: persisted state.json matches live status & spend
        const persisted = readState(path.join(root, 'f'))!;
        assert.equal(persisted.status, v.status, `seed=${seed} status drift`);
        assert.ok(Math.abs(persisted.spend - v.spend) < 1e-9, `seed=${seed} spend drift`);

        if (v.status === 'stopped') {
          assert.deepEqual(v.questions, [], `seed=${seed} stopped run has open questions`);
          await assert.rejects(() => host.act('f', { t: 'owner' }, 'rewrite', 'late'));
          break;
        }
        if (v.status === 'met') break;

        const r = rng();
        if (r < 0.35 && pending.size > 0) {
          const keys = [...pending.keys()];
          const k = keys[Math.floor(rng() * keys.length)]!;
          const p = pending.get(k)!;
          pending.delete(k);
          const kind = rng();
          p.resolve(
            kind < 0.65
              ? okOutcome({ summary: 'ok', files: [] }, 50)
              : kind < 0.85
                ? {
                    t: 'failed',
                    cause: 'spawn_failed',
                    detail: 'net',
                    conversationId: 'c',
                    usage: { t: 'unreported', why: 'x', requests: [] },
                  }
                : {
                    t: 'failed',
                    cause: 'max_runtime_timeout',
                    detail: 'slow',
                    conversationId: 'c',
                    usage: { t: 'unreported', why: 'x', requests: [] },
                  }
          );
        } else if (r < 0.5 && v.steps.some((s) => s.state === 'running')) {
          const running = v.steps.filter((s) => s.state === 'running');
          const pick = running[Math.floor(rng() * running.length)]!;
          try {
            host.abort('f', pick.key, 'owner', 'fuzz abort');
          } catch {}
        } else if (r < 0.65 && v.questions.length > 0) {
          const q = v.questions[0]!;
          try {
            host.answer('f', q.key, q.kind === 'confirm' ? true : 'yes');
          } catch {}
        } else if (r < 0.8) {
          fs.writeFileSync(path.join(root, 'f', 'plan.expedition.ts'), rng() < 0.5 ? 'v1' : 'v2');
          await host.act('f', { t: 'owner' }, 'rewrite', 'fuzz');
        } else if (r < 0.92) {
          await host.close();
          pending.clear();
          seenKeys.clear();
          host = mkHost();
          await host.boot('f');
        } else {
          await host.act('f', { t: 'owner' }, 'stop', 'fuzz stop');
        }
      }
      await host.close();
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }
});

// Fix-guard (2026-12-16): the CLI turned the words true/false into booleans for every question, so a
// text question answered "true" was refused by the engine. The question's kind decides.
test('an answer is typed by its question, not by its spelling', () => {
  assert.equal(answerValue('text', 'true'), 'true');
  assert.equal(answerValue('manager', 'false'), 'false');
  assert.equal(
    answerValue(undefined, 'true'),
    'true',
    'an unknown question reaches the engine as text'
  );
  assert.equal(answerValue('confirm', 'true'), true);
  assert.equal(answerValue('confirm', 'false'), false);
  assert.throws(() => answerValue('confirm', 'yes'), /true or false/);
});

test('check snapshots the plan and lists only the calls made before it first waits', async () => {
  const { dir, repo } = tempGitRepo();
  try {
    const plan = path.join(repo, 'plan.expedition.ts');
    const source = `import { workflow, agent, cmd } from 'expedition';
export default workflow({
  goal: 'inventory then fix',
  budget: { usd: 4, hours: 2 },
  run: async () => {
    const a = await agent('survey', { by: 'claude:opus', brief: 'look', usd: 1.5 });
    await cmd('after', 'echo ' + a.out.summary);
  },
});
`;
    fs.writeFileSync(plan, source);
    const out = path.join(dir, 'proposal');
    const checked = await checkPlan(plan, repo, false, out);
    assert.equal(checked.hash, hash(source));
    assert.equal(fs.readFileSync(path.join(out, 'plan.expedition.ts'), 'utf8'), source);
    assert.deepEqual(checked.preview.firstWave, [{ key: 'survey', who: 'claude:opus', usd: 1.5 }]);
    assert.equal(checked.preview.goal, 'inventory then fix');
    assert.deepEqual(checked.preview.budget, { usd: 4, hours: 2 });
    assert.match(checked.preview.start?.commit ?? '', /^[0-9a-f]{40}$/);
    // A repo-relative file is read from the committed base, not the working tree.
    execFileSync('git', ['-c', 'user.name=T', '-c', 'user.email=t@t', 'add', '.'], { cwd: repo });
    execFileSync('git', ['-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'plan'], {
      cwd: repo,
    });
    fs.writeFileSync(plan, source.replace('inventory then fix', 'dirty edit'));
    const based = await checkPlan('plan.expedition.ts', repo, true, path.join(dir, 'based'));
    assert.equal(based.preview.goal, 'inventory then fix');
    assert.equal(based.source, 'base');
    await assert.rejects(
      checkPlan('plan.expedition.ts', repo, false, path.join(dir, 'x')),
      /absolute/
    );
    await assert.rejects(checkPlan(plan, repo, true, path.join(dir, 'y')), /repo-relative/);
    // A file that is no workflow is named, not a TypeError about `in`.
    const notPlan = path.join(repo, 'not-a-plan.ts');
    fs.writeFileSync(notPlan, 'export default 1;\n');
    await assert.rejects(
      checkPlan(notPlan, repo, false, path.join(dir, 'z')),
      /must export default workflow/
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// Fix-guard (2026-12-16): `check` loaded the plan in the host's own process, so whatever the plan's
// code did (write a file, start a process) happened before the owner had approved anything.
test('check runs nothing the plan does itself', async () => {
  const { dir, repo } = tempGitRepo();
  try {
    const check = (name: string, body: string) => {
      const plan = path.join(repo, `${name}.ts`);
      fs.writeFileSync(
        plan,
        `import { execSync } from 'node:child_process';
import fs from 'node:fs';
import { workflow, cmd } from 'expedition';
const attempt = (f: () => void) => { try { f(); } catch (e) { console.log(String(e)); } };
${body}
`
      );
      return checkPlan(plan, repo, false, path.join(dir, name));
    };
    const wrote = path.join(dir, 'wrote'),
      spawned = path.join(dir, 'spawned');
    const acts = `attempt(() => fs.writeFileSync('${wrote}', 'x'));
attempt(() => { execSync('touch ${spawned}'); });`;
    const checked = await check(
      'acts',
      `${acts}
export default workflow({ goal: 'g', run: async () => { ${acts} await cmd('one', 'echo'); } });`
    );
    assert.deepEqual(checked.preview.firstWave, [{ key: 'one', who: 'command', usd: 0 }]);
    assert.equal(fs.existsSync(wrote), false, 'a plan wrote a file before approval');
    assert.equal(fs.existsSync(spawned), false, 'a plan started a process before approval');
    // Node's permission model leaves the network open; the dry run closes it.
    let hits = 0;
    const server = net.createServer((socket) => {
      hits++;
      socket.destroy();
    });
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
    const { port } = server.address() as net.AddressInfo;
    try {
      const offline = await check(
        'calls-out',
        `import net from 'node:net';
const fetched = await fetch('http://127.0.0.1:${port}/').then(() => 'reached', () => 'refused');
attempt(() => { net.connect(${port}, '127.0.0.1'); });
export default workflow({ goal: fetched, run: async () => {} });`
      );
      assert.equal(offline.preview.goal, 'refused');
      assert.equal(hits, 0, 'a plan reached the network before approval');
    } finally {
      server.close();
    }
    // Owner approval must not be asked for a plan that cannot get to its first step.
    await assert.rejects(
      check(
        'throws',
        `export default workflow({ goal: 'g', run: async () => { throw new Error('no data'); } });`
      ),
      /failed its check: no data/
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('an approval is refused once the proposed plan file changed', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-changed-'));
  try {
    const file = path.join(dir, 'plan.ts');
    fs.writeFileSync(file, 'one');
    const p = { file, hash: hash('one') };
    assertUnchanged(p);
    fs.writeFileSync(file, 'two');
    assert.throws(() => assertUnchanged(p), /Plan changed/);
    assertUnchanged({ ...p, source: 'base' });
    fs.rmSync(file);
    assertUnchanged(p);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// Fix-guard (2026-12-16): the host reported a random UUID, so a step's transcript link never opened.
// The owner's list names a discovered transcript by the session id inside it.
test('a turn reports the session id its transcript is listed under', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-session-'));
  const bin = path.join(dir, 'bin');
  const oldPath = process.env.PATH;
  try {
    fs.mkdirSync(bin);
    const lines = [
      { type: 'system', subtype: 'init', session_id: 'sess-real' },
      {
        type: 'result',
        subtype: 'success',
        is_error: false,
        result: 'ok',
        session_id: 'sess-real',
        usage: { input_tokens: 1, output_tokens: 1 },
      },
    ];
    fs.writeFileSync(
      path.join(bin, 'claude'),
      `#!/bin/sh\ncat >/dev/null\ncat <<'EOF'\n${lines.map((l) => JSON.stringify(l)).join('\n')}\nEOF\n`,
      { mode: 0o755 }
    );
    process.env.PATH = `${bin}${path.delimiter}${oldPath}`;
    const outcome = await createStandaloneDeps(path.join(dir, 'run')).runTurn({
      key: 'k',
      title: 'Expedition k',
      provider: 'claude',
      model: 'claude-haiku-5-5',
      prompt: 'hi',
      cwd: dir,
      maxRuntimeMs: 20_000,
    } as RunTurnRequest);
    assert.equal(outcome.t, 'complete', JSON.stringify(outcome));
    assert.equal(outcome.conversationId, 'sess-real');
  } finally {
    process.env.PATH = oldPath;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('non-terminal pause and resume preserve DAG cache, pending questions, and bump attempt across restart', async () => {
  const { dir, repo, root } = tempGitRepo();
  try {
    type Deferred = { req: RunTurnRequest; resolve: (o: RunTurnOutcome) => void };
    const inflight = new Map<string, Deferred>();
    const calls: Array<{ title: string; key: string }> = [];

    const mkHost = () =>
      createExpeditions({
        root,
        gate: { t: 'enabled' },
        backoffMs: () => 5,
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async (k) => {
          const d = inflight.get(k);
          if (d) {
            inflight.delete(k);
            d.resolve({
              t: 'cancelled',
              conversationId: 'c',
              usage: { t: 'unreported', why: 'cancel', requests: [] },
            });
          }
        },
        runTurn: (req) => {
          calls.push({ title: req.title, key: req.key });
          return new Promise<RunTurnOutcome>((resolve) => {
            inflight.set(req.key, { req, resolve });
          });
        },
      });

    const planFile = path.join(repo, 'pause.workflow.ts');
    fs.writeFileSync(
      planFile,
      `import { agent, confirm, parallel, workflow } from 'expedition';
export default workflow({
  goal: 'pause resume test',
  budget: { usd: 10, hours: 1 },
  pools: { claude: 4 },
  async run() {
    const s1 = await agent('s1', { by: 'claude:claude-haiku-5-5:low', brief: 'step 1' });
    const [s2, ok] = await parallel(
      agent('s2', { by: 'claude:claude-haiku-5-5:low', brief: 'step 2', reads: [s1] }),
      confirm('ship?')
    );
    return { s1: s1.out, s2: s2.out, ok };
  },
});`
    );

    let host = mkHost();
    const src = fs.readFileSync(planFile, 'utf8');
    await host.launch({ id: 'p1', file: planFile, hash: hash(src), repo });
    await waitFor(() => inflight.size === 1);

    // Complete s1 so it lands in cache, then wait for s2 + confirm question.
    const s1Turn = [...inflight.values()][0]!;
    inflight.delete(s1Turn.req.key);
    s1Turn.resolve(okOutcome({ summary: 's1-done', files: [] }));
    await waitFor(
      () =>
        [...inflight.values()].some((d) => d.req.title === 'Expedition s2') &&
        host.view('p1').questions.length === 1
    );
    const s2FirstKey = [...inflight.values()].find((d) => d.req.title === 'Expedition s2')!.req.key;

    // Pause: non-terminal, cancels s2 cleanly, preserves s1 cache and pending question.
    const pausedView = await host.act('p1', { t: 'owner' }, 'pause', 'shift handoff');
    assert.ok(!('issues' in pausedView));
    assert.equal(pausedView.status, 'paused');
    assert.equal(pausedView.reason, 'shift handoff');
    assert.equal(pausedView.questions.length, 1);
    assert.equal(pausedView.steps.find((s) => s.key === 's1')?.state, 'passed');
    assert.equal(pausedView.steps.find((s) => s.key === 's2')?.state, 'paused');
    assert.equal(inflight.size, 0);

    // Rebooting a paused expedition must keep it paused and dispatch zero turns.
    await host.close();
    const callsBeforeBoot = calls.length;
    host = mkHost();
    await host.boot('p1');
    await new Promise((r) => setTimeout(r, 40));
    assert.equal(host.view('p1').status, 'paused');
    assert.equal(calls.length, callsBeforeBoot);

    // Answer pending question while paused, then resume: s1 hits cache, s2 restarts with attempt 2.
    host.answer('p1', 'confirm/ship?', true);
    assert.equal(host.view('p1').questions.length, 0);
    const resumedView = await host.act('p1', { t: 'owner' }, 'resume', 'back online');
    assert.ok(!('issues' in resumedView));
    assert.equal(resumedView.status, 'running');
    await waitFor(() => [...inflight.values()].some((d) => d.req.title === 'Expedition s2'));

    const s2Second = [...inflight.values()].find((d) => d.req.title === 'Expedition s2')!;
    assert.notEqual(s2Second.req.key, s2FirstKey, 'resumed step must use a new turnKey');
    assert.equal(
      calls.filter((c) => c.title === 'Expedition s1').length,
      1,
      'completed step s1 must replay from cache'
    );
    assert.equal(host.view('p1').steps.find((s) => s.key === 's2')?.attempt, 2);

    inflight.delete(s2Second.req.key);
    s2Second.resolve(okOutcome({ summary: 's2-done', files: [] }));
    await waitFor(() => host.view('p1').status === 'met');
    await assert.rejects(() => host.act('p1', { t: 'owner' }, 'pause', 'too late'), /finished/);
    await host.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('standalone CLI pause preserves board & DAG cache, and resume completes cleanly', async () => {
  const { dir, repo, root } = tempGitRepo();
  const locks = path.join(dir, 'locks');
  const bin = path.resolve(__dirname, '../../bin/expedition.mjs');
  const counterFile = path.join(dir, 's1-runs.txt');
  const stepOneScript = path.join(dir, 'step-one.cjs');
  fs.writeFileSync(
    stepOneScript,
    `require('node:fs').appendFileSync(${JSON.stringify(counterFile)}, '1\\n'); console.log('one');\n`
  );
  const plan = path.join(repo, 'pause-cli.workflow.ts');
  fs.writeFileSync(
    plan,
    `import { cmd, confirm, workflow } from 'expedition';
export default workflow({
  goal: 'CLI pause resume',
  async run() {
    const a = await cmd('step-one', ${JSON.stringify(`node ${JSON.stringify(stepOneScript)}`)});
    const ok = await confirm('continue?');
    const b = await cmd('step-two', 'node -e "console.log(\\'two\\')"');
    return { a: a.out.summary.trim(), ok, b: b.out.summary.trim() };
  }
});`
  );

  // Mock loopback board server to verify pauseBoard (not closeBoard) is called on pause,
  // and closeBoard is called only when the resumed run reaches met.
  const boardCalls: string[] = [];
  const http = await import('node:http');
  const server = http.createServer((req, res) => {
    boardCalls.push(req.url ?? '');
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ ok: true }));
  });
  await new Promise<void>((r) => server.listen(0, '127.0.0.1', r));
  const addr = server.address() as net.AddressInfo;

  try {
    const env = {
      ...process.env,
      EXPEDITION_HOME: root,
      EXPEDITION_LOCK_DIR: locks,
      EXPEDITION_BOARD_URL: `http://127.0.0.1:${addr.port}`,
      EXPEDITION_BOARD_SECRET: 'eb_test_pause',
    };

    // Run CLI asynchronously so this process's event loop keeps serving the mock board HTTP server.
    const runWithAction = (
      runArgs: string[],
      ready: (state: { status?: string; questions?: Record<string, unknown> }) => boolean,
      actionArgs: string[],
      timeoutMs = 60_000
    ) =>
      new Promise<{ code: number | null; stderr: string }>((resolve, reject) => {
        const sock = sockPath(path.join(root, 'pr1'));
        const stateFile = path.join(root, 'pr1', 'state.json');
        const child = spawn(process.execPath, [bin, ...runArgs], {
          cwd: repo,
          env,
          stdio: ['ignore', 'ignore', 'pipe'],
        });
        let stderr = '';
        child.stderr.on('data', (chunk) => {
          stderr += chunk.toString();
        });
        let sent = false;
        const timer = setTimeout(() => {
          clearInterval(wait);
          child.kill('SIGKILL');
          reject(
            new Error(
              `timed out after ${timeoutMs}ms waiting for ${runArgs.join(' ')}; stderr=${stderr}`
            )
          );
        }, timeoutMs);
        const wait = setInterval(() => {
          if (sent || !fs.existsSync(sock) || !fs.existsSync(stateFile)) return;
          let state: { status?: string; questions?: Record<string, unknown> };
          try {
            state = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
          } catch {
            return;
          }
          if (!ready(state)) return;
          sent = true;
          clearInterval(wait);
          execFile(process.execPath, [bin, ...actionArgs], { cwd: repo, env }, (err, _out, e2) => {
            if (err) {
              clearTimeout(timer);
              child.kill('SIGKILL');
              reject(
                new Error(`action ${actionArgs.join(' ')} failed: ${err.message}; stderr=${e2}`)
              );
            }
          });
        }, 50);
        child.on('exit', (code) => {
          clearInterval(wait);
          clearTimeout(timer);
          resolve({ code, stderr });
        });
      });

    // Start run, wait for step-one to finish and confirm question to appear, then pause via CLI.
    const pausedRun = await runWithAction(
      ['run', plan, '--id', 'pr1', '--json'],
      (s) => Boolean(s.questions?.['confirm/continue?']),
      ['pause', 'pr1', '--why', 'operator pause', '--json']
    );
    assert.equal(pausedRun.code, 0, pausedRun.stderr);

    const stPaused = JSON.parse(
      execFileSync(process.execPath, [bin, 'status', 'pr1', '--json'], {
        cwd: repo,
        env,
        encoding: 'utf8',
      })
    );
    assert.equal(stPaused.view.status, 'paused');
    assert.equal(stPaused.view.questions.length, 1);
    assert.equal(fs.existsSync(sockPath(path.join(root, 'pr1'))), false);
    assert.ok(boardCalls.includes('/expedition/board/pause'), `expected pauseBoard: ${boardCalls}`);
    assert.ok(
      !boardCalls.includes('/expedition/board/close'),
      `board must stay open: ${boardCalls}`
    );

    // Resume via CLI, answer the preserved question over ctl.sock, and finish to met.
    const resumedRun = await runWithAction(
      ['resume', 'pr1', '--why', 'operator resume', '--json'],
      (s) => s.status === 'running',
      ['answer', 'pr1', 'confirm/continue?', 'true', '--json']
    );
    assert.equal(resumedRun.code, 0, resumedRun.stderr);

    const stMet = JSON.parse(
      execFileSync(process.execPath, [bin, 'status', 'pr1', '--json'], {
        cwd: repo,
        env,
        encoding: 'utf8',
      })
    );
    assert.equal(stMet.view.status, 'met');
    assert.equal(stMet.view.steps.length, 2);
    assert.equal(
      fs.readFileSync(counterFile, 'utf8').trim().split('\n').length,
      1,
      'step-one must replay from cache on resume without re-running'
    );
    assert.ok(boardCalls.includes('/expedition/board/close'), `expected closeBoard: ${boardCalls}`);
  } finally {
    server.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('custom pools without provider keys run >=2 concurrent turns instead of silent provider=1 cliff', async () => {
  const { dir, repo, root } = tempGitRepo();
  try {
    // Default pools remain unchanged when omitted.
    const defaultContract = normalizeContract({ goal: 'defaults', run: async () => ({}) }, repo);
    assert.deepEqual(defaultContract.pools, {
      claude: 2,
      codex: 4,
      gemini: 2,
      build: 1,
      gpu: 1,
    });

    const planFile = path.join(dir, 'custom-pools.ts');
    const planSrc = '// pools: { worker: 4 }';
    fs.writeFileSync(planFile, planSrc);

    let inFlight = 0;
    let maxConcurrent = 0;
    const waiters: Array<() => void> = [];

    const host = createExpeditions({
      root,
      gate: { t: 'enabled' },
      resolve: async () => ({ provider: 'gemini', model: 'gemini-3-flash', effort: 'low' }),
      cancelTurn: async () => {},
      runTurn: async () => {
        inFlight++;
        maxConcurrent = Math.max(maxConcurrent, inFlight);
        if (inFlight >= 2) {
          for (const wake of waiters.splice(0)) wake();
        } else {
          await new Promise<void>((resolve) => {
            const timer = setTimeout(resolve, 400);
            waiters.push(() => {
              clearTimeout(timer);
              resolve();
            });
          });
        }
        await new Promise((r) => setTimeout(r, 20));
        inFlight--;
        return okOutcome({ summary: 'ok', files: [] });
      },
      loadPlan: async () => ({
        goal: 'parallel worker pool without explicit provider key',
        pools: { worker: 4 },
        async run() {
          return parallel(
            ...['w1', 'w2', 'w3'].map((k) =>
              agent(k, {
                by: 'gemini:gemini-3-flash:low',
                brief: `run ${k}`,
                locks: ['worker'],
              })
            )
          );
        },
      }),
    });

    await host.launch({ id: 'pool1', file: planFile, hash: hash(planSrc), repo });
    await waitFor(() => host.view('pool1').status === 'met');
    assert.ok(
      maxConcurrent >= 2,
      `expected >=2 concurrent turns with pools:{worker:4}, got ${maxConcurrent}`
    );
    await host.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('deep EXPEDITION_HOME paths hash ctl.sock into /tmp to stay under macOS 104-byte sun_path cap', async () => {
  const baseDir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-sock-'));
  const deepFolder = path.join(
    baseDir,
    'very_long_expedition_home_segment_aaaa',
    'nested_segment_bbbbbbbbbbbbbbbb',
    'exp_run_cccccccccccc'
  );
  fs.mkdirSync(deepFolder, { recursive: true });
  try {
    assert.ok(path.join(deepFolder, 'ctl.sock').length >= 100);
    const sp = sockPath(deepFolder);
    assert.match(sp, /^\/tmp\/exp-[0-9a-f]{12}\.sock$/);
    assert.equal(sp, sockPath(`${deepFolder}${path.sep}`), 'sockPath must be deterministic');
    assert.ok(Buffer.byteLength(sp, 'utf8') < 100);

    const shortFolder = '/tmp/exp-short';
    assert.equal(sockPath(shortFolder), path.join(shortFolder, 'ctl.sock'));

    const received: unknown[] = [];
    const closeCtl = await bindCtl(deepFolder, async (cmd) => {
      received.push(cmd);
      return { ok: true, view: { status: 'paused' } };
    });
    try {
      const reply = await ctlRequest(deepFolder, { do: 'pause', why: 'deep path check' });
      assert.deepEqual(reply, { ok: true, view: { status: 'paused' } });
      assert.equal(received.length, 1);
    } finally {
      closeCtl();
    }
    assert.equal(fs.existsSync(sp), false, 'closeCtl must unlink hashed /tmp socket');
  } finally {
    fs.rmSync(baseDir, { recursive: true, force: true });
  }
});

test('flockLocks scopes default lock directory to EXPEDITION_HOME/.locks', async () => {
  assert.equal(
    defaultLockDir('/explicit/locks', {
      EXPEDITION_LOCK_DIR: '/env/locks',
      EXPEDITION_HOME: '/env/home',
    }),
    '/explicit/locks'
  );
  assert.equal(
    defaultLockDir(undefined, {
      EXPEDITION_LOCK_DIR: '/env/locks',
      EXPEDITION_HOME: '/env/home',
    }),
    '/env/locks'
  );
  assert.equal(
    defaultLockDir(undefined, { EXPEDITION_HOME: '/env/home' }),
    path.join('/env/home', '.locks')
  );
  assert.equal(defaultLockDir(undefined, {}), path.join(os.homedir(), '.expedition', 'locks'));

  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-flock-home-'));
  const prevHome = process.env.EXPEDITION_HOME;
  const prevLockDir = process.env.EXPEDITION_LOCK_DIR;
  try {
    process.env.EXPEDITION_HOME = tmpHome;
    delete process.env.EXPEDITION_LOCK_DIR;
    const locks = flockLocks();
    const release = await locks.acquire(['worker'], { worker: 2 }, new AbortController().signal);
    try {
      assert.equal(fs.existsSync(path.join(tmpHome, '.locks', 'worker.0')), true);
    } finally {
      release();
    }
  } finally {
    if (prevHome === undefined) delete process.env.EXPEDITION_HOME;
    else process.env.EXPEDITION_HOME = prevHome;
    if (prevLockDir === undefined) delete process.env.EXPEDITION_LOCK_DIR;
    else process.env.EXPEDITION_LOCK_DIR = prevLockDir;
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});

test('thread continuity forwards conversationId i1->i2->i3, preserves cache across pause/resume, and serializes concurrent steps on the same thread', async () => {
  const { dir, repo, root } = tempGitRepo();
  try {
    type Deferred = { req: RunTurnRequest; resolve: (o: RunTurnOutcome) => void };
    const inflight = new Map<string, Deferred>();
    const calls: Array<{ title: string; resumeSessionId?: string }> = [];

    const mkHost = () =>
      createExpeditions({
        root,
        gate: { t: 'enabled' },
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async (k) => {
          const d = inflight.get(k);
          if (d) {
            inflight.delete(k);
            d.resolve({
              t: 'cancelled',
              conversationId: 'c-cancelled',
              usage: { t: 'unreported', why: 'cancel', requests: [] },
            });
          }
        },
        runTurn: (req) => {
          calls.push({ title: req.title, resumeSessionId: req.resumeSessionId });
          return new Promise<RunTurnOutcome>((resolve) => {
            inflight.set(req.key, { req, resolve });
          });
        },
      });

    const planFile = path.join(repo, 'thread-chain.workflow.ts');
    fs.writeFileSync(
      planFile,
      `import { agent, workflow } from 'expedition';
export default workflow({
  goal: 'thread chain test',
  budget: { usd: 10, hours: 1 },
  pools: { claude: 4 },
  async run() {
    const i1 = await agent('i1', { by: 'claude:claude-haiku-5-5:low', brief: 'turn 1', thread: 'lane-1' });
    const i2 = await agent('i2', { by: 'claude:claude-haiku-5-5:low', brief: 'turn 2', thread: 'lane-1', reads: [i1] });
    const i3 = await agent('i3', { by: 'claude:claude-haiku-5-5:low', brief: 'turn 3', thread: 'lane-1', reads: [i2] });
    return { i1: i1.out, i2: i2.out, i3: i3.out };
  },
});`
    );

    let host = mkHost();
    const src = fs.readFileSync(planFile, 'utf8');
    await host.launch({ id: 'th1', file: planFile, hash: hash(src), repo });

    await waitFor(() => [...inflight.values()].some((d) => d.req.title === 'Expedition i1'));
    const t1 = [...inflight.values()].find((d) => d.req.title === 'Expedition i1')!;
    assert.equal(t1.req.resumeSessionId, undefined);
    inflight.delete(t1.req.key);
    t1.resolve({ ...okOutcome({ summary: 'd1', files: [] }), conversationId: 'sess-1' });

    await waitFor(() => [...inflight.values()].some((d) => d.req.title === 'Expedition i2'));
    const t2 = [...inflight.values()].find((d) => d.req.title === 'Expedition i2')!;
    assert.equal(t2.req.resumeSessionId, 'sess-1');
    inflight.delete(t2.req.key);
    t2.resolve({ ...okOutcome({ summary: 'd2', files: [] }), conversationId: 'sess-2' });

    await waitFor(() => [...inflight.values()].some((d) => d.req.title === 'Expedition i3'));
    assert.equal(readState(path.join(root, 'th1'))?.threads?.['lane-1']?.sessionId, 'sess-2');

    // Pause while i3 is in-flight, reboot host, and resume: i1 & i2 MUST replay from cache!
    await host.act('th1', { t: 'owner' }, 'pause', 'handoff');
    await host.close();
    host = mkHost();
    await host.boot('th1');
    await host.act('th1', { t: 'owner' }, 'resume', 'back');

    await waitFor(() => [...inflight.values()].some((d) => d.req.title === 'Expedition i3'));
    const t3 = [...inflight.values()].find((d) => d.req.title === 'Expedition i3')!;
    assert.equal(t3.req.resumeSessionId, 'sess-2');
    assert.equal(calls.filter((c) => c.title === 'Expedition i1').length, 1);
    assert.equal(calls.filter((c) => c.title === 'Expedition i2').length, 1);
    inflight.delete(t3.req.key);
    t3.resolve({ ...okOutcome({ summary: 'd3', files: [] }), conversationId: 'sess-3' });

    await waitFor(() => host.view('th1').status === 'met');
    assert.equal(readState(path.join(root, 'th1'))?.threads?.['lane-1']?.sessionId, 'sess-3');
    await host.close();

    // Concurrency serialization: two parallel steps sharing a thread must serialize (maxConcurrent === 1)
    // and the second must receive the first step's conversationId.
    let activeCount = 0;
    let maxActive = 0;
    const seenParallel: Array<{ title: string; resumeSessionId?: string }> = [];
    let seq = 0;
    const pHost = createExpeditions({
      root,
      gate: { t: 'enabled' },
      resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
      cancelTurn: async () => {},
      runTurn: async (req) => {
        activeCount++;
        maxActive = Math.max(maxActive, activeCount);
        seenParallel.push({ title: req.title, resumeSessionId: req.resumeSessionId });
        await new Promise((r) => setTimeout(r, 40));
        activeCount--;
        seq++;
        return { ...okOutcome({ summary: `p${seq}`, files: [] }), conversationId: `psess-${seq}` };
      },
      loadPlan: async () => ({
        goal: 'thread serialization',
        pools: { claude: 4 },
        async run() {
          return parallel(
            agent('pa', { by: 'claude:claude-haiku-5-5:low', brief: 'a', thread: 'shared-lane' }),
            agent('pb', { by: 'claude:claude-haiku-5-5:low', brief: 'b', thread: 'shared-lane' })
          );
        },
      }),
    });
    const pFile = path.join(dir, 'par.ts');
    fs.writeFileSync(pFile, '// par');
    await pHost.launch({ id: 'th-par', file: pFile, hash: hash('// par'), repo });
    await waitFor(() => pHost.view('th-par').status === 'met');
    assert.equal(maxActive, 1, 'concurrent steps on same thread must serialize');
    assert.equal(seenParallel.length, 2);
    assert.equal(seenParallel[0]!.resumeSessionId, undefined);
    assert.equal(seenParallel[1]!.resumeSessionId, 'psess-1');
    await pHost.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('timed-out step does not populate state.threads and surfaces salvageCommit for baseCommit recovery', async () => {
  const { dir, repo, root } = tempGitRepo();
  try {
    const seenResumes: Array<{ title: string; resumeSessionId?: string }> = [];
    const host = createExpeditions({
      root,
      gate: { t: 'enabled' },
      resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
      cancelTurn: async () => {},
      runTurn: async (req) => {
        seenResumes.push({ title: req.title, resumeSessionId: req.resumeSessionId });
        if (req.title === 'Expedition i1') {
          fs.writeFileSync(path.join(req.cwd, 'draft.txt'), 'from-timeout\n');
          return {
            t: 'failed',
            cause: 'max_runtime_timeout',
            detail: 'Stopped after 60000 ms',
            conversationId: 'sess-timed-out',
            usage: {
              t: 'reported',
              tokens: { input: 50, output: 10, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        }
        assert.equal(
          fs.readFileSync(path.join(req.cwd, 'draft.txt'), 'utf8').trim(),
          'from-timeout'
        );
        return {
          ...okOutcome({ summary: 'recovered', files: ['draft.txt'] }),
          conversationId: 'sess-good',
        };
      },
      loadPlan: async () => ({
        goal: 'timeout salvage without polluting threads',
        pools: { claude: 2 },
        async run() {
          const i1 = await agent.try('i1', {
            by: 'claude:claude-haiku-5-5:low',
            mode: 'write',
            brief: 'attempt 1',
            thread: 'fragile',
          });
          assert.equal(i1.t, 'errored');
          assert.ok(i1.salvageCommit, 'timed-out write step must expose salvageCommit');
          const i2 = await agent('i2', {
            by: 'claude:claude-haiku-5-5:low',
            mode: 'write',
            brief: 'recover from salvage',
            thread: 'fragile',
            baseCommit: i1.salvageCommit,
          });
          return { i2: i2.out };
        },
      }),
    });

    const planFile = path.join(dir, 'salvage.ts');
    fs.writeFileSync(planFile, '// salvage');
    await host.launch({ id: 'th-sal', file: planFile, hash: hash('// salvage'), repo });
    await waitFor(() => host.view('th-sal').status === 'met');

    assert.deepEqual(seenResumes, [
      { title: 'Expedition i1', resumeSessionId: undefined },
      { title: 'Expedition i2', resumeSessionId: undefined },
    ]);
    assert.equal(readState(path.join(root, 'th-sal'))?.threads?.fragile?.sessionId, 'sess-good');
    await host.close();

    // Judge failure (verdict: 'no') must also NOT advance state.threads.
    const judgeHost = createExpeditions({
      root,
      gate: { t: 'enabled' },
      resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
      cancelTurn: async () => {},
      runTurn: async (req) => {
        if (req.key.endsWith('/review')) {
          return {
            ...okOutcome({ verdict: 'no', why: 'rejected' }),
            conversationId: 'sess-judge-no',
          };
        }
        return {
          ...okOutcome({ summary: 'worker-out', files: [] }),
          conversationId: 'sess-worker-failed-judge',
        };
      },
      loadPlan: async () => ({
        goal: 'judge fail must not populate threads',
        pools: { claude: 2 },
        async run() {
          const r = await agent.try('j1', {
            by: 'claude:claude-haiku-5-5:low',
            brief: 'work',
            thread: 'judged-lane',
            judge: { review: 'check', by: 'claude:claude-haiku-5-5:low' },
          });
          assert.equal(r.t, 'failed');
          return { failed: true };
        },
      }),
    });
    const jFile = path.join(dir, 'judge-fail.ts');
    fs.writeFileSync(jFile, '// judge-fail');
    await judgeHost.launch({ id: 'th-jf', file: jFile, hash: hash('// judge-fail'), repo });
    await waitFor(() => judgeHost.view('th-jf').status === 'met');
    assert.equal(readState(path.join(root, 'th-jf'))?.threads?.['judged-lane'], undefined);
    await judgeHost.close();
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('createStandaloneDeps forwards resumeSessionId to agent-cli execution', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-resume-cli-'));
  const bin = path.join(dir, 'bin');
  const argvFile = path.join(dir, 'argv.txt');
  const oldPath = process.env.PATH;
  try {
    fs.mkdirSync(bin);
    const lines = [
      { type: 'system', subtype: 'init', session_id: 'sess-prev' },
      {
        type: 'result',
        subtype: 'success',
        is_error: false,
        result: 'ok',
        session_id: 'sess-prev',
        usage: { input_tokens: 1, output_tokens: 1 },
      },
    ];
    fs.writeFileSync(
      path.join(bin, 'claude'),
      `#!/bin/sh\nprintf '%s\\n' "$@" > ${JSON.stringify(argvFile)}\ncat >/dev/null\ncat <<'EOF'\n${lines.map((l) => JSON.stringify(l)).join('\n')}\nEOF\n`,
      { mode: 0o755 }
    );
    process.env.PATH = `${bin}${path.delimiter}${oldPath}`;
    const outcome = await createStandaloneDeps(path.join(dir, 'run')).runTurn({
      key: 'k-resume',
      title: 'Expedition k-resume',
      provider: 'claude',
      model: 'claude-haiku-5-5',
      effort: 'low',
      prompt: 'continue',
      cwd: dir,
      maxRuntimeMs: 20_000,
      resumeSessionId: 'sess-prev',
    });
    assert.equal(outcome.t, 'complete', JSON.stringify(outcome));
    const args = fs.readFileSync(argvFile, 'utf8').trim().split('\n');
    const idx = args.indexOf('--resume');
    assert.ok(idx >= 0 && args[idx + 1] === 'sess-prev', `expected --resume sess-prev in ${args}`);
  } finally {
    process.env.PATH = oldPath;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('time-only expeditions omit usd cap, track spend without refusing, and still enforce hours', async () => {
  const { dir, repo, root } = tempGitRepo();
  try {
    const omitted = normalizeContract({ goal: 'g', run: async () => ({}) }, repo);
    assert.deepEqual(omitted.budget, { hours: 24 });
    assert.equal('usd' in omitted.budget, false);
    assert.deepEqual(omitted.call, { minutes: 20 });
    assert.throws(
      () =>
        normalizeContract({ goal: 'g', budget: { usd: 0, hours: 1 }, run: async () => ({}) }, repo),
      /Budget usd/
    );
    assert.throws(
      () =>
        normalizeContract(
          { goal: 'g', budget: { usd: Number.NaN, hours: 1 }, run: async () => ({}) },
          repo
        ),
      /Budget usd/
    );

    // checkPlan omits costUsd and step usd when budget.usd is absent
    const plan = path.join(repo, 'uncapped.expedition.ts');
    const source = `import { workflow, agent } from 'expedition';
export default workflow({
  goal: 'time-only plan',
  budget: { hours: 4 },
  run: async () => {
    await agent('step1', { by: 'codex:gpt-6.3-astra:low', brief: 'go' });
  },
});
`;
    fs.writeFileSync(plan, source);
    const checked = await checkPlan(plan, repo, false, path.join(dir, 'proposal'));
    assert.deepEqual(checked.preview.budget, { hours: 4 });
    assert.equal(checked.preview.costUsd, undefined);
    assert.deepEqual(checked.preview.firstWave, [{ key: 'step1', who: 'codex:gpt-6.3-astra:low' }]);

    // Engine never refuses for budget while still recording real spend
    let clock = 1_000_000;
    const host = createExpeditions({
      root,
      gate: { t: 'enabled' },
      now: () => clock,
      loadPlan: async () => ({
        goal: 'uncapped run',
        budget: { hours: 1 },
        run: async () => {
          await agent('expensive', { by: 'codex:gpt-6.3-astra:low', brief: 'run' });
        },
      }),
      resolve: async () => ({ provider: 'codex', model: 'gpt-6.3-astra', effort: 'low' }),
      cancelTurn: async () => {},
      runTurn: async () => ({
        t: 'complete',
        text: JSON.stringify({ summary: 'ok', files: [] }),
        conversationId: 'c-big',
        usage: {
          t: 'reported',
          tokens: {
            input: 1_000_000,
            output: 1_000_000,
            cacheRead: 0,
            cacheWrite: 0,
            cacheWrite1H: 0,
          },
        },
      }),
    });
    await host.launch({ id: 'u1', file: plan, hash: hash(source), repo });
    await waitFor(() => host.view('u1').status === 'met');
    const v = host.view('u1');
    assert.equal(v.budget.usd, undefined);
    assert.ok(Math.abs(v.spend - 48) < 1e-9, `expected $48 tracked spend, got ${v.spend}`);
    assert.equal(v.steps[0]?.state, 'passed');

    // Time deadline is still enforced on uncapped expeditions
    const timed = createExpeditions({
      root,
      gate: { t: 'enabled' },
      now: () => clock,
      loadPlan: async () => ({
        goal: 'expired run',
        budget: { hours: 1 },
        run: async () => {
          clock += 2 * 3_600_000;
          await agent('late', { by: 'codex:gpt-6.3-astra:low', brief: 'late' });
        },
      }),
      resolve: async () => ({ provider: 'codex', model: 'gpt-6.3-astra', effort: 'low' }),
      cancelTurn: async () => {},
      runTurn: async () => {
        throw new Error('should not run after deadline');
      },
    });
    await timed.launch({ id: 'u2', file: plan, hash: hash(source), repo });
    await waitFor(() => timed.view('u2').status === 'held');
    assert.equal(timed.view('u2').steps[0]?.state, 'refused');
    assert.equal(timed.view('u2').steps[0]?.why, 'deadline');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('command supports local-gpu-share lock and clamps --max-minutes with reason to host agent-build policy', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-ab-policy-'));
  const binDir = path.join(dir, 'bin');
  const fakeHome = path.join(dir, 'home');
  const policyDir = path.join(fakeHome, '.config', 'agent-build');
  const policyFile = path.join(policyDir, 'policy.json');
  const prevPath = process.env.PATH;
  const prevHome = process.env.HOME;
  fs.mkdirSync(binDir, { recursive: true });
  fs.mkdirSync(policyDir, { recursive: true });
  fs.writeFileSync(
    path.join(binDir, 'agent-build'),
    `#!/usr/bin/env node\nconsole.log(JSON.stringify(process.argv.slice(2)));\n`,
    { mode: 0o755 }
  );
  fs.writeFileSync(
    policyFile,
    JSON.stringify({
      profile: 'shared',
      max_cpu: 50,
      max_gpu: 50,
      max_minutes: 10,
      training: false,
      exclusive: false,
    })
  );
  process.env.PATH = `${binDir}${path.delimiter}${prevPath ?? ''}`;
  process.env.HOME = fakeHome;
  try {
    const run = (minutes: number, locks: string[]) =>
      command('node -e "console.log(1)"', dir, minutes, new AbortController().signal, locks);

    // Shared GPU lock passes --gpu-share and clamps 20m to policy max_minutes=10 with reason before `env`.
    const shareOnly = await run(20, ['local-gpu-share']);
    assert.equal(shareOnly.code, 0);
    assert.equal(shareOnly.wrapped, true);
    const shareArgs = JSON.parse(shareOnly.stdout.trim()) as string[];
    assert.deepEqual(shareArgs.slice(0, 5), [
      '--gpu-share',
      '--max-minutes',
      '10',
      'expedition command',
      'env',
    ]);
    assert.ok(!shareArgs.includes('--gpu'), JSON.stringify(shareArgs));
    assert.ok(!shareArgs.includes('--heavy'), JSON.stringify(shareArgs));

    // Combining build + local-gpu-share passes --gpu-share --heavy.
    const buildShare = await run(25, ['build', 'local-gpu-share']);
    assert.equal(buildShare.code, 0);
    assert.equal(buildShare.wrapped, true);
    const buildShareArgs = JSON.parse(buildShare.stdout.trim()) as string[];
    assert.deepEqual(buildShareArgs.slice(0, 6), [
      '--gpu-share',
      '--heavy',
      '--max-minutes',
      '10',
      'expedition command',
      'env',
    ]);

    // Step duration below host policy cap is preserved verbatim; exclusive local-gpu wins if both are set.
    const shortExcl = await run(4, ['local-gpu', 'local-gpu-share']);
    assert.equal(shortExcl.code, 0);
    const shortExclArgs = JSON.parse(shortExcl.stdout.trim()) as string[];
    assert.deepEqual(shortExclArgs.slice(0, 5), [
      '--gpu',
      '--max-minutes',
      '4',
      'expedition command',
      'env',
    ]);
    assert.ok(!shortExclArgs.includes('--gpu-share'), JSON.stringify(shortExclArgs));

    // Without policy.json, requested minutes are passed unclamped with reason arg.
    fs.rmSync(policyFile);
    const unclamped = await run(20, ['build']);
    assert.equal(unclamped.code, 0);
    const unclampedArgs = JSON.parse(unclamped.stdout.trim()) as string[];
    assert.deepEqual(unclampedArgs.slice(0, 4), [
      '--max-minutes',
      '20',
      'expedition command',
      'env',
    ]);
  } finally {
    process.env.PATH = prevPath;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('command isolates ephemeral HOME per invocation while keeping TMPDIR persistent for daemons', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-tmpdir-'));
  const customTmpRoot = path.join(dir, 'tmp-root');
  const binDir = path.join(dir, 'bin');
  fs.mkdirSync(customTmpRoot, { recursive: true });
  fs.mkdirSync(binDir, { recursive: true });
  const prevTmp = process.env.TMPDIR;
  const prevPath = process.env.PATH;
  process.env.TMPDIR = customTmpRoot;
  try {
    const expectedTmpDir = path.join(customTmpRoot, 'expedition-tmp');
    const probeScript = path.join(dir, 'probe.cjs');
    fs.writeFileSync(
      probeScript,
      `const fs = require('node:fs');
const path = require('node:path');
const marker = path.join(process.env.TMPDIR, 'daemon.sock');
const existedBefore = fs.existsSync(marker);
fs.writeFileSync(marker, 'alive');
fs.writeFileSync(path.join(process.env.HOME, 'scratch.txt'), 'ephemeral');
console.log(JSON.stringify({ home: process.env.HOME, tmpdir: process.env.TMPDIR, existedBefore }));
`
    );

    const r1 = await command(
      `node ${JSON.stringify(probeScript)}`,
      dir,
      1,
      new AbortController().signal
    );
    assert.equal(r1.code, 0, r1.tail);
    const out1 = JSON.parse(r1.stdout.trim()) as {
      home: string;
      tmpdir: string;
      existedBefore: boolean;
    };
    assert.equal(out1.tmpdir, expectedTmpDir);
    assert.equal(out1.existedBefore, false);
    assert.notEqual(out1.home, out1.tmpdir);
    assert.equal(fs.existsSync(out1.home), false, 'per-command HOME scratch must be cleaned up');
    assert.equal(fs.existsSync(out1.tmpdir), true, 'persistent TMPDIR must survive command exit');
    assert.equal(fs.existsSync(path.join(out1.tmpdir, 'daemon.sock')), true);

    const r2 = await command(
      `node ${JSON.stringify(probeScript)}`,
      dir,
      1,
      new AbortController().signal
    );
    assert.equal(r2.code, 0, r2.tail);
    const out2 = JSON.parse(r2.stdout.trim()) as {
      home: string;
      tmpdir: string;
      existedBefore: boolean;
    };
    assert.equal(out2.tmpdir, expectedTmpDir);
    assert.equal(out2.existedBefore, true, 'subsequent command sees persistent TMPDIR intact');
    assert.notEqual(out2.home, out1.home);
    assert.equal(fs.existsSync(out2.home), false);

    // Wrapped agent-build invocation also passes isolated HOME and persistent TMPDIR.
    fs.writeFileSync(
      path.join(binDir, 'agent-build'),
      `#!/usr/bin/env node\nconsole.log(JSON.stringify({ args: process.argv.slice(2), envTmp: process.env.TMPDIR }));\n`,
      { mode: 0o755 }
    );
    process.env.PATH = `${binDir}${path.delimiter}${prevPath ?? ''}`;
    const wrapped = await command(
      'node -e "console.log(1)"',
      dir,
      1,
      new AbortController().signal,
      ['build']
    );
    assert.equal(wrapped.code, 0, wrapped.tail);
    const parsed = JSON.parse(wrapped.stdout.trim()) as { args: string[]; envTmp: string };
    assert.equal(parsed.envTmp, expectedTmpDir);
    const homeArg = parsed.args.find((a) => a.startsWith('HOME='))!;
    const tmpArg = parsed.args.find((a) => a.startsWith('TMPDIR='))!;
    assert.ok(homeArg && tmpArg, JSON.stringify(parsed.args));
    assert.equal(tmpArg, `TMPDIR=${expectedTmpDir}`);
    assert.equal(
      fs.existsSync(homeArg.slice('HOME='.length)),
      false,
      'wrapped per-command HOME must be cleaned up'
    );
    assert.equal(fs.existsSync(expectedTmpDir), true);
  } finally {
    process.env.PATH = prevPath;
    if (prevTmp === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = prevTmp;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
