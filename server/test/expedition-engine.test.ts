import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import type { ExpeditionResult } from '@unleashd/shared';
import { createExpeditions, hash, turnKey } from '../src/expedition/engine';
import { flockLocks } from '../src/expedition/locks';
import type {
  Call,
  Contract,
  Entry,
  GatesFn,
  Held,
  Message,
  Ports,
  RunPlanFn,
} from '../src/expedition/types';
import type { RunTurnOutcome, RunTurnRequest } from '../src/turns/run-turn';

// Bugs caught: a surgical abort holds the run or cancels siblings (I6, T5); a step aborted while
// queued is billed its cap (T4); a retry reuses attempt 1's turn key or erases its cost (T2, I3);
// retries outrun the budget (I1); a step dropped by a rewrite replays `cancelled` when restored
// (T7); reflect cannot abort; flock pools leak or ignore abort; the inbox misroutes commands.

// In-process plans: a plan's source text names a function speaking the child's Message protocol.
type Host = { call(c: Call): Promise<ExpeditionResult> };
type Plan = { contract: Contract; body: (h: Host) => Promise<Held<unknown>> };
const registry = new Map<string, Plan>();
let serial = 0;
const define = (plan: Plan) => {
  const source = `// plan ${++serial}\n`;
  registry.set(source, plan);
  return source;
};
const run: RunPlanFn = (file, receive) => {
  const plan = registry.get(fs.readFileSync(file, 'utf8'))!;
  let ended = false,
    seq = 0,
    queued = false,
    done!: () => void;
  const closed = new Promise<void>((resolve) => {
    done = resolve;
  });
  const pending = new Map<number, (r: ExpeditionResult) => void>();
  const send = (m: Message) => {
    if (!ended)
      receive(m, (result) => {
        if (ended || m.t !== 'call') return;
        pending.get(m.seq)?.(result as ExpeditionResult);
        pending.delete(m.seq);
      });
  };
  const waiting = () => {
    if (queued) return;
    queued = true;
    setImmediate(() => {
      queued = false;
      if (pending.size) send({ t: 'waiting', on: [...pending.keys()] });
    });
  };
  const end = () => {
    ended = true;
    done();
  };
  queueMicrotask(() => {
    send({ t: 'contract', contract: plan.contract, defaults: [] });
    plan
      .body({
        call: (c) =>
          new Promise((resolve) => {
            const s = ++seq;
            pending.set(s, resolve);
            send({ t: 'call', seq: s, call: c });
            waiting();
          }),
      })
      .then(
        (result) => {
          send({ t: 'end', result });
          end();
        },
        (error) => {
          send({ t: 'error', why: String(error) });
          end();
        }
      );
  });
  return { kill: async () => end(), closed };
};
const gates: GatesFn = async (file, known = () => undefined, source) => {
  const plan = registry.get(source ?? fs.readFileSync(file, 'utf8'))!;
  const calls: Call[] = [];
  void plan
    .body({
      call: (c) => {
        const k = known(c);
        if (k) return Promise.resolve(k);
        calls.push(c);
        return new Promise(() => {});
      },
    })
    .catch(() => {});
  for (let i = 0; i < 5; i++) await new Promise((r) => setImmediate(r));
  return {
    contract: plan.contract,
    calls,
    preview: {
      ...plan.contract,
      costUsd: calls.reduce((s, c) => s + c.usd, 0),
      firstWave: calls.map((c) => ({ key: c.key, who: c.t, usd: c.usd })),
      defaults: [],
    },
  };
};

const REPORT = {
  type: 'object',
  properties: { summary: { type: 'string' }, files: { type: 'array', items: { type: 'string' } } },
  required: ['summary', 'files'],
  additionalProperties: false,
};
const agent = (key: string, extra: Partial<Extract<Call, { t: 'agent' }>> = {}): Call => ({
  key,
  usd: 0.5,
  minutes: 5,
  needs: [],
  inputs: {},
  output: REPORT,
  t: 'agent',
  by: 'claude:claude-haiku-5-5:low',
  brief: `TAG:${key}`,
  reads: [],
  web: false,
  checkout: false,
  ...extra,
});
const ask = (q: string): Call => ({
  t: 'question',
  key: `text/${q}`,
  question: q,
  kind: 'text',
  usd: 0,
  minutes: 0,
  needs: [],
  inputs: {},
  output: null,
});
const held = (r: ExpeditionResult): Held<unknown> =>
  'out' in r ? { out: r.out, ref: r.ref } : { out: r.t, ref: { id: 'plan' } };

const usage = { t: 'unreported', why: 'fixture', requests: [] } as const;
// A harness whose turns stay open until the test settles them; cancelTurn settles one cancelled.
function harness(script: (r: RunTurnRequest) => RunTurnOutcome | undefined = () => undefined) {
  const requests: RunTurnRequest[] = [];
  const cancels: string[] = [];
  const open = new Map<string, (o: RunTurnOutcome) => void>();
  const complete = (key: string, text = '{"summary":"ok","files":[]}') => {
    open.get(key)!({ t: 'complete', text, usage, conversationId: key });
    open.delete(key);
  };
  return {
    requests,
    cancels,
    open,
    complete,
    titled: (title: string) => requests.filter((r) => r.title === `Expedition ${title}`),
    runTurn: (r: RunTurnRequest) => {
      requests.push(r);
      const now = script(r);
      if (now) return Promise.resolve(now);
      return new Promise<RunTurnOutcome>((resolve) => open.set(r.key, resolve));
    },
    cancelTurn: async (key: string) => {
      cancels.push(key);
      open.get(key)?.({ t: 'cancelled', usage, conversationId: key });
      open.delete(key);
    },
  };
}

function fixture(t: test.TestContext) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-engine-'));
  const repo = path.join(dir, 'repo');
  fs.mkdirSync(repo);
  execFileSync('git', ['init', '-q', repo]);
  execFileSync('git', [
    '-C',
    repo,
    '-c',
    'user.name=t',
    '-c',
    'user.email=t@example.invalid',
    'commit',
    '--allow-empty',
    '-qm',
    'base',
  ]);
  const commit = execFileSync('git', ['-C', repo, 'rev-parse', 'HEAD'], {
    encoding: 'utf8',
  }).trim();
  const hosts: Array<ReturnType<typeof createExpeditions>> = [];
  t.after(async () => {
    for (const h of hosts) await h.close();
    fs.rmSync(dir, { recursive: true, force: true });
  });
  const contract = (over: Partial<Contract> = {}): Contract => ({
    goal: 'test',
    leader: 'owner',
    repo,
    budget: { usd: 10, hours: 1 },
    rules: [],
    done: [],
    pools: { claude: 4, codex: 4 },
    autoApply: { usd: 100 },
    call: {},
    ...over,
  });
  const host = (h: ReturnType<typeof harness>, over: Partial<Ports> = {}) => {
    const x = createExpeditions({
      root: path.join(dir, 'runs'),
      gate: { t: 'enabled' },
      runTurn: h.runTurn,
      cancelTurn: h.cancelTurn,
      resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
      plans: { run, gates },
      politeness: async () => true,
      backoffMs: () => 5,
      ...over,
    });
    hosts.push(x);
    const launch = (source: string) =>
      x.launch({
        file: path.join(dir, 'unused.ts'),
        source,
        hash: hash(source),
        preview: {
          goal: 'test',
          leader: 'owner',
          repo,
          start: { commit, line: 'test base' },
          budget: { usd: 10, hours: 1 },
          costUsd: 0,
          firstWave: [],
          defaults: [],
        },
      });
    return Object.assign(x, { launchSource: launch });
  };
  const log = (id: string) =>
    fs
      .readFileSync(path.join(dir, 'runs', id, 'log.jsonl'), 'utf8')
      .trim()
      .split('\n')
      .map((l) => JSON.parse(l) as Entry);
  const sid = (id: string, key: string) => {
    const start = log(id).find(
      (e): e is Extract<Entry, { t: 'start' }> => e.t === 'start' && e.call.key === key
    )!;
    return hash([id, key, start.hash]);
  };
  return { dir, repo, contract, host, log, sid };
}
async function until(ok: () => boolean, why: string | (() => string)) {
  for (let i = 0; i < 400; i++) {
    if (ok()) return;
    await delay(10);
  }
  assert.fail(typeof why === 'string' ? why : why());
}

test('surgical abort cancels one step; siblings, the child and the run status are untouched', async (t) => {
  const f = fixture(t);
  const h = harness();
  const x = f.host(h);
  const source = define({
    contract: f.contract(),
    body: async (p) => {
      const [a, b] = await Promise.all([p.call(agent('a')), p.call(agent('b'))]);
      if (a.t !== 'cancelled') throw new Error(`a settled ${a.t}`);
      return held(b);
    },
  });
  const { id } = await x.launchSource(source);
  await until(() => h.open.size === 2, 'both steps running');
  const a = f.sid(id, 'a'),
    b = f.sid(id, 'b');
  x.abort(id, 'a', 'owner', 'stuck');
  await until(
    () => x.view(id).steps.find((s) => s.key === 'a')?.state === 'cancelled',
    'a cancelled'
  );
  assert.equal(x.view(id).status, 'running');
  assert.ok(h.cancels.length >= 1 && h.cancels.every((k) => k === a), JSON.stringify(h.cancels));
  assert.ok(h.open.has(b), 'the sibling turn still runs');
  assert.throws(() => x.abort(id, 'a', 'owner', 'again'), { name: 'StepNotActiveError' });
  h.complete(b);
  await until(() => x.view(id).status === 'met', 'plan continued past the aborted step');
  const entries = f.log(id);
  assert.equal(entries.filter((e) => e.t === 'abort').length, 1);
  const result = entries.find(
    (e): e is Extract<Entry, { t: 'result' }> => e.t === 'result' && e.key === 'a'
  )!;
  assert.equal(result.receipt.result.t, 'cancelled');
  assert.equal(result.open, undefined, 'an aborted step is terminal');
  assert.ok(!entries.some((e) => e.t === 'status' && e.status === 'held'));
});

test('a step aborted before turn admission costs nothing (T4)', async (t) => {
  const f = fixture(t);
  // Queued behind the harness slot.
  const h = harness();
  const x = f.host(h);
  const source = define({
    contract: f.contract({ pools: { claude: 1 } }),
    body: async (p) => {
      const [a] = await Promise.all([p.call(agent('a')), p.call(agent('b'))]);
      return held(a);
    },
  });
  const { id } = await x.launchSource(source);
  await until(() => h.open.size === 1 && x.view(id).steps.length === 2, 'b queued');
  x.abort(id, 'b', 'owner', 'not needed');
  await until(
    () => x.view(id).steps.find((s) => s.key === 'b')?.state === 'cancelled',
    'b cancelled'
  );
  assert.equal(x.view(id).steps.find((s) => s.key === 'b')!.cost, 0);
  assert.equal(x.view(id).reserved, 0.5, 'only a is still reserved');
  h.complete(f.sid(id, 'a'));
  await until(() => x.view(id).status === 'met', 'met');
  assert.deepEqual(
    h.requests.map((r) => r.title),
    ['Expedition a']
  );
  assert.equal(x.view(id).spend, 0.5);
  // Queued behind the politeness gate.
  const h2 = harness();
  const y = f.host(h2, { politeness: async () => false });
  const lone = define({
    contract: f.contract(),
    body: async (p) => held(await p.call(agent('c'))),
  });
  const run2 = await y.launchSource(lone);
  await until(() => y.view(run2.id).steps.length === 1, 'c queued');
  y.abort(run2.id, 'c', 'owner', 'machine busy');
  await until(() => y.view(run2.id).status === 'met', 'plan ended');
  assert.equal(y.view(run2.id).spend, 0);
  assert.equal(h2.requests.length, 0);
});

test('transport retries use a new turn key per attempt, keep earlier costs and stop at the budget', async (t) => {
  const f = fixture(t);
  let failures = 2;
  const flaky = (r: RunTurnRequest): RunTurnOutcome | undefined =>
    failures-- > 0
      ? { t: 'failed', cause: 'spawn_failed', detail: 'spawn ENOENT', usage, conversationId: r.key }
      : { t: 'complete', text: '{"summary":"ok","files":[]}', usage, conversationId: r.key };
  const h = harness(flaky);
  const x = f.host(h);
  const source = define({
    contract: f.contract(),
    body: async (p) => held(await p.call(agent('flaky', { usd: 1, retries: 2 }))),
  });
  const { id } = await x.launchSource(source);
  await until(() => x.view(id).status === 'met', 'third attempt passed');
  const s = f.sid(id, 'flaky');
  assert.deepEqual(
    h.requests.map((r) => r.key),
    [s, turnKey(s, 2), turnKey(s, 3)]
  );
  const step = x.view(id).steps[0]!;
  assert.equal(step.attempt, 3);
  assert.equal(step.cost, 3, 'attempts 1 and 2 stay booked (T2)');
  assert.equal(x.view(id).spend, 3);
  const opens = f
    .log(id)
    .filter((e): e is Extract<Entry, { t: 'result' }> => e.t === 'result')
    .map((e) => e.open);
  assert.deepEqual(opens, ['retry', 'retry', undefined]);

  // $2.5: attempt 1 ($1) fits a retry, attempt 2 ($1) does not: transient, never memoized (I1).
  failures = 5;
  const h2 = harness(flaky);
  const y = f.host(h2);
  let seen: ExpeditionResult | undefined;
  const tight = define({
    contract: f.contract({ budget: { usd: 2.5, hours: 1 } }),
    body: async (p) => {
      seen = await p.call(agent('flaky', { usd: 1, retries: 2 }));
      return held(seen);
    },
  });
  const run2 = await y.launchSource(tight);
  await until(() => seen !== undefined, 'plan got the error');
  assert.equal(seen!.t, 'errored');
  assert.equal(h2.requests.length, 2);
  const last = f
    .log(run2.id)
    .filter((e): e is Extract<Entry, { t: 'result' }> => e.t === 'result')
    .at(-1)!;
  assert.equal(last.open, 'transient');
  assert.match(last.receipt.why ?? '', /retry refused: budget/);
  const v = y.view(run2.id);
  assert.ok(v.spend + v.reserved <= v.budget.usd + 1e-9, JSON.stringify(v));
});

test('a step dropped by a rewrite re-runs when a later version restores it (T7)', async (t) => {
  const f = fixture(t);
  const h = harness();
  const x = f.host(h);
  const contract = f.contract();
  const withX = define({ contract, body: async (p) => held(await p.call(agent('x'))) });
  const withY = define({ contract, body: async (p) => held(await p.call(agent('y'))) });
  const { id } = await x.launchSource(withX);
  await until(() => h.open.size === 1, 'x running');
  const sx = f.sid(id, 'x');
  const live = path.join(f.dir, 'runs', id, 'plan.expedition.ts');
  fs.writeFileSync(live, withY);
  await x.act(id, { t: 'owner' }, 'rewrite', 'try y');
  await until(() => h.titled('y').length === 1, 'y running');
  const dropped = f
    .log(id)
    .find((e): e is Extract<Entry, { t: 'result' }> => e.t === 'result' && e.key === 'x')!;
  assert.equal(dropped.open, 'dropped');
  fs.writeFileSync(live, withX);
  await x.act(id, { t: 'owner' }, 'rewrite', 'back to x');
  await until(() => h.titled('x').length === 2, 'x restarted');
  assert.deepEqual(
    h.titled('x').map((r) => r.key),
    [sx, turnKey(sx, 2)]
  );
  h.complete(turnKey(sx, 2));
  await until(() => x.view(id).status === 'met', 'met');
  assert.deepEqual(x.view(id).versions, [1, 2, 3]);
  assert.equal(x.view(id).steps.find((s) => s.key === 'x')!.attempt, 2);
});

test('reflect aborts an unproductive step without holding the run', async (t) => {
  const f = fixture(t);
  const h = harness((r) =>
    r.title.startsWith('Expedition reflect/')
      ? { t: 'complete', text: '{"abort":["slow"]}', usage, conversationId: r.key }
      : undefined
  );
  const x = f.host(h);
  const source = define({
    contract: f.contract({
      reflect: { by: 'claude:claude-haiku-5-5:low', every: 0.002, usd: 0.1 },
    }),
    body: async (p) => held(await p.call(agent('slow'))),
  });
  const { id } = await x.launchSource(source);
  await until(
    () => x.view(id).status === 'met',
    () => JSON.stringify(f.log(id).slice(2))
  );
  const v = x.view(id);
  assert.equal(v.steps.find((s) => s.key === 'slow')!.state, 'cancelled');
  assert.equal(v.steps.find((s) => s.key === 'reflect/0')!.state, 'passed');
  const abort = f.log(id).find((e) => e.t === 'abort');
  assert.ok(abort && abort.t === 'abort' && abort.by === 'reflect');
});

test('flock pools: all-or-nothing, blocking, release and abort', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-locks-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const locks = flockLocks(dir);
  const live = new AbortController().signal;
  const first = await locks.acquire(['build'], { build: 1 }, live);
  let granted = false;
  const waiting = locks.acquire(['build', 'gpu'], { build: 1, gpu: 1 }, live);
  void waiting.then(() => {
    granted = true;
  });
  await delay(600);
  assert.equal(granted, false, 'build is held');
  // The waiter takes both names or neither: gpu stays free while it waits.
  const gpu = await locks.acquire(['gpu'], { gpu: 1 }, live);
  gpu();
  first();
  const second = await waiting;
  const aborted = new AbortController();
  const third = locks.acquire(['build'], { build: 1 }, aborted.signal);
  setTimeout(() => aborted.abort(), 300);
  await assert.rejects(third, { name: 'AbortError' });
  second();
  const pair = await Promise.all([
    locks.acquire(['pool'], { pool: 2 }, live),
    locks.acquire(['pool'], { pool: 2 }, live),
  ]);
  for (const release of pair) release();
  const again = await locks.acquire(['build'], { build: 1 }, live);
  again();
});

test('the inbox applies answer, abort, rewrite and stop, and replies in the outbox', async (t) => {
  const f = fixture(t);
  const h = harness();
  const x = f.host(h);
  const contract = f.contract();
  const v1 = define({
    contract,
    body: async (p) => {
      await p.call(ask('Name?'));
      const a = await p.call(agent('a'));
      if (a.t !== 'cancelled') throw new Error('a should be aborted');
      return held(await p.call(agent('b')));
    },
  });
  const v2 = define({
    contract,
    body: async (p) => {
      await p.call(ask('Name?'));
      return held(await p.call(agent('c')));
    },
  });
  const { id } = await x.launchSource(v1);
  const folder = path.join(f.dir, 'runs', id);
  const stopWatching = x.watchInbox(id);
  let n = 0;
  const send = async (cmd: object) => {
    const name = `${Date.now()}-${++n}`;
    const file = path.join(folder, 'inbox', `${name}.json`);
    fs.writeFileSync(`${file}.tmp`, JSON.stringify({ id: name, ...cmd }));
    fs.renameSync(`${file}.tmp`, file);
    const out = path.join(folder, 'outbox', `${name}.json`);
    await until(() => fs.existsSync(out), `reply to ${JSON.stringify(cmd)}`);
    assert.equal(fs.existsSync(file), false, 'applied commands are removed');
    return JSON.parse(fs.readFileSync(out, 'utf8')) as { ok: boolean; error?: string };
  };
  await until(() => x.view(id).questions.length === 1, 'question asked');
  assert.equal((await send({ do: 'answer', key: 'text/Name?', value: 'Nick' })).ok, true);
  await until(() => h.titled('a').length === 1, 'a running');
  assert.equal((await send({ do: 'abort', key: 'a', why: 'stuck' })).ok, true);
  await until(() => h.titled('b').length === 1, 'b running');
  fs.writeFileSync(path.join(folder, 'plan.expedition.ts'), v2);
  assert.equal((await send({ do: 'rewrite', why: 'use c' })).ok, true);
  await until(() => h.titled('c').length === 1, 'c running after rewrite');
  assert.deepEqual(x.view(id).versions, [1, 2]);
  assert.equal((await send({ do: 'stop', why: 'enough' })).ok, true);
  assert.equal(x.view(id).status, 'stopped');
  const refused = await send({ do: 'abort', key: 'c', why: 'late' });
  assert.equal(refused.ok, false);
  const malformed = await send({ do: 'explode' });
  assert.equal(malformed.ok, false);
  assert.match(malformed.error ?? '', /Malformed/);
  stopWatching();
  await until(
    () => x.view(id).steps.every((s) => s.state !== 'running'),
    'stopped steps settle as dropped'
  );
  assert.equal(x.view(id).reserved, 0);
});
