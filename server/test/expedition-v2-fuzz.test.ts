import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { mock, test } from 'node:test';
import type { ExpeditionResult } from '@unleashd/shared';
import { createExpeditions, hash } from '../src/expedition/engine';
import { foldEntries, viewOf } from '../src/expedition/fold';
import { memoryLocks } from '../src/expedition/locks';
import type {
  Actor,
  Call,
  Contract,
  Entry,
  GatesFn,
  GatesResult,
  Held,
  Locks,
  Message,
  PlanChild,
  Ports,
  Receipt,
} from '../src/expedition/types';

// Pattern: fix-guards (docs/patterns.md#fix-guards)
// The stateful fuzzer of the expedition engine (spec §3.6). Each seed launches one run against
// in-process plans (no git, tsc or child process), a run-turn fake whose turns only the fuzzer
// settles, a fake clock and mocked timers, then takes ACTIONS random actions: settle a turn five
// ways, race a settle with an abort, abort, rewrite, answer, continue, stop, crash (drop the engine
// and boot a new one from a copy of the run folder) and tick (fires retry backoff and reflect).
// After EVERY action it checks I1–I10 against an independent reference fold of log.jsonl.
// A failure prints `EXPEDITION_FUZZ_SEED=<n>`; setting it replays exactly that seed.
// Requires the engine to wait with the global setTimeout (labelled), which mock.timers controls.

const ONE = process.env.EXPEDITION_FUZZ_SEED;
const SEEDS = ONE ? [Number(ONE)] : Array.from({ length: 500 }, (_, i) => i + 1);
const ACTIONS = 60;
const EPS = 1e-9;
const OWNER: Actor = { t: 'owner' };
const WORKER = 'codex:gpt-6.2-sol:low';
const REPORT = {
  type: 'object',
  properties: { summary: { type: 'string' }, files: { type: 'array', items: { type: 'string' } } },
  required: ['summary', 'files'],
  additionalProperties: false,
};
const USAGE = { t: 'unreported', why: 'fuzz', requests: [] } as const;

type Host = ReturnType<typeof createExpeditions>;
type Request = Parameters<Ports['runTurn']>[0];
type Outcome = Awaited<ReturnType<Ports['runTurn']>>;
type ResultEntry = Extract<Entry, { t: 'result' }>;
type Settle = 'complete' | 'transport' | 'answer-error' | 'terminal-error' | 'cancelled';
type After = (() => void) | undefined;

function mulberry32(seed: number) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// Identities restated from the spec (§3.2), not imported, so a drifted engine formula fails here.
const sidOf = (id: string, key: string, h: string) => hash([id, key, h]);
const turnKeyOf = (sid: string, n: number) => (n === 1 ? sid : hash([sid, n]));

// ---- In-process plans speaking the child's Message protocol ----------------------------------

type Opts = { usd: number; retries?: number; needs?: string[]; brief?: string };
type Ctx = {
  agent(key: string, o: Opts): Promise<ExpeditionResult>;
  ask(q: string): Promise<ExpeditionResult>;
  confirm(q: string): Promise<ExpeditionResult>;
};
const agentCall = (key: string, o: Opts): Call => ({
  key,
  usd: o.usd,
  minutes: 20,
  needs: o.needs ?? [],
  inputs: {},
  output: REPORT,
  t: 'agent',
  by: WORKER,
  brief: o.brief ?? `Do ${key}.`,
  reads: [],
  web: false,
  checkout: false,
  ...(o.retries ? { retries: o.retries } : {}),
});
const questionCall = (kind: 'text' | 'confirm', question: string): Call => ({
  t: 'question',
  key: `${kind}/${question}`,
  question,
  kind,
  usd: 0,
  minutes: 0,
  needs: [],
  inputs: {},
  output: null,
});
// A required step: anything but passed fails the plan, which holds the run (legacy semantics).
const need = (r: ExpeditionResult): Held<unknown> => {
  if (r.t !== 'passed') throw new Error(`Required step ${r.t}`);
  return { out: r.out, ref: r.ref };
};
const lane = (x: Ctx, l: string) =>
  x.agent(`code/${l}`, { usd: 0.3, retries: 1, needs: l === 'c' ? ['build'] : [] });
// Three versions sharing some identical calls (kept by a rewrite) and changing others (dropped).
const PLANS: Record<string, (x: Ctx) => Promise<Held<unknown>>> = {
  A: async (x) => {
    await x.agent('survey', { usd: 0.4, retries: 2 });
    await Promise.all(['a', 'b', 'c'].map((l) => lane(x, l)));
    await x.ask('Name the release');
    return need(await x.agent('verify', { usd: 0.5, needs: ['build'] }));
  },
  B: async (x) => {
    await x.agent('survey', { usd: 0.4, retries: 2 });
    await Promise.all([
      lane(x, 'a'),
      x.agent('code/b', { usd: 0.3, retries: 1, brief: 'Do code/b, revised.' }),
      x.agent('code/d', { usd: 0.2, needs: ['gpu'], retries: 3 }),
    ]);
    await x.confirm('Ship it?');
    return need(await x.agent('verify', { usd: 0.5, needs: ['build', 'gpu'], retries: 1 }));
  },
  C: async (x) => {
    const survey = await x.agent('survey', { usd: 0.4, retries: 2 });
    await Promise.all((survey.t === 'passed' ? ['a', 'c'] : ['a']).map((l) => lane(x, l)));
    return need(await x.agent('integrate', { usd: 0.6, needs: ['build'], retries: 2 }));
  },
};
const planSource = (variant: string, version: number) => `// fuzz plan ${variant} v${version}\n`;

type Child = PlanChild & { version?: number; kills: number; ended: boolean; finished: boolean };
/**
 * The plan child, in process: calls go out as `call`, replies come back a macrotask later (IPC is
 * asynchronous), `waiting` is sent when the plan is idle with every call unanswered, and `end` or
 * `error` closes it. kill() lands late, so a retired child can still send (T11).
 */
function startPlan(
  source: string,
  contract: Contract,
  send: (m: Message, reply: (r: unknown) => void) => void,
  live: () => boolean
): Child {
  const variant = /fuzz plan (\w)/.exec(source)?.[1] ?? 'A';
  let closedNow = () => {};
  const closed = new Promise<void>((resolve) => {
    closedNow = resolve;
  });
  const end = () => {
    if (child.ended) return;
    child.ended = true;
    closedNow();
  };
  const child: Child = {
    version: Number(/ v(\d+)/.exec(source)?.[1]) || undefined,
    kills: 0,
    ended: false,
    finished: false,
    closed,
    kill: () => {
      child.kills++;
      // Lands three macrotasks late, like a SIGKILL racing in-flight IPC: replies already on their
      // way still reach the retired plan, which answers with calls the engine must drop (T11).
      let turns = 3;
      const later = () => (--turns ? setImmediate(later) : end());
      setImmediate(later);
      return closed;
    },
  };
  const pending = new Map<number, (r: ExpeditionResult) => void>();
  let seq = 0,
    delivering = 0,
    waited = '';
  const post = (m: Message, reply: (r: unknown) => void = () => {}) => {
    if (!child.ended && live()) send(m, reply);
  };
  const idle = () =>
    setImmediate(() => {
      if (child.ended || child.finished || delivering) return;
      const on = [...pending.keys()];
      if (on.join() === waited) return;
      waited = on.join();
      post({ t: 'waiting', on });
    });
  const call = (c: Call) =>
    new Promise<ExpeditionResult>((resolve) => {
      const s = ++seq;
      pending.set(s, resolve);
      post({ t: 'call', seq: s, call: c }, (result) => {
        delivering++;
        setImmediate(() => {
          delivering--;
          const deliver = pending.get(s);
          pending.delete(s);
          if (deliver && !child.ended && live()) deliver(result as ExpeditionResult);
          idle();
        });
      });
      idle();
    });
  const x: Ctx = {
    agent: (k, o) => call(agentCall(k, o)),
    ask: (q) => call(questionCall('text', q)),
    confirm: (q) => call(questionCall('confirm', q)),
  };
  setImmediate(() => {
    post({ t: 'contract', contract, defaults: [] });
    void PLANS[variant]!(x).then(
      (result) => {
        child.finished = true;
        post(
          pending.size
            ? { t: 'error', why: 'The plan returned with unawaited steps.' }
            : { t: 'end', result }
        );
        end();
      },
      (error: unknown) => {
        child.finished = true;
        post({ t: 'error', why: String(error) });
        end();
      }
    );
  });
  return child;
}

// ---- One seed ----------------------------------------------------------------------------------

type Gen = {
  n: number;
  root: string;
  alive: boolean;
  host: Host;
  ledger: Map<number, string[]>;
  keys: Set<string>;
};
// One harness turn, keyed like run-turn: a second runTurn with the key joins it or gets its outcome.
type Turn = {
  request: string;
  title: string;
  outcome?: Outcome;
  listeners: Array<{ gen: Gen; resolve: (o: Outcome) => void }>;
};
// The reference fold (§3.3), written independently of fold.ts.
type Slot = { call: Call; n: number; spent: number; receipt?: Receipt; open?: string };

type Attempt = { ok: true; value: unknown } | { ok: false; error: unknown };
async function attempt(f: () => unknown): Promise<Attempt> {
  try {
    return { ok: true, value: await Promise.resolve(f()) };
  } catch (error) {
    return { ok: false, error };
  }
}
const describe = (r: ResultEntry) => `${r.receipt.result.t}${r.open ? ` open:${r.open}` : ''}`;

/** The settle table (§3.4), as what a fuzzer-chosen outcome must become. */
function expectation(kind: Settle, r: ResultEntry, aborted: boolean): string | undefined {
  const t = r.receipt.result.t,
    open = r.open;
  if (aborted) {
    if (open) return 'an aborted attempt settles terminal (I5)';
    if (kind === 'complete') return t === 'passed' ? undefined : 'a real answer beat the cancel';
    return t === 'cancelled' ? undefined : 'abort first settles cancelled (I5)';
  }
  switch (kind) {
    case 'complete':
      return t === 'passed' && !open ? undefined : 'expected terminal passed';
    case 'terminal-error':
      return t === 'errored' && !open ? undefined : 'expected terminal errored';
    case 'cancelled':
      return t === 'cancelled' && !open ? undefined : 'expected terminal cancelled (owner Stop)';
    case 'transport':
      return t === 'errored' && (open === 'retry' || open === 'transient')
        ? undefined
        : 'expected errored, open retry or transient';
    case 'answer-error':
      return t === 'errored' && (open === 'retry' || !open)
        ? undefined
        : 'expected errored, retry or terminal';
  }
}

class Fuzz {
  readonly rand: () => number;
  readonly violations: string[] = [];
  readonly trace: string[] = [];
  readonly contract: Contract;
  clock = 1_800_000_000_000;
  gen!: Gen;
  readonly gens: Gen[] = [];
  child?: Child;
  id = '';
  logPath = '';
  offset = 0;
  events = 0;
  lockIds = 0;
  // Reference model, folded from the bytes of log.jsonl.
  readonly log: Array<{ e: Entry; at: number }> = [];
  readonly slots = new Map<string, Slot>();
  readonly openTurns = new Map<string, { h: string; n: number }>();
  readonly aborted = new Set<string>();
  readonly issuers: Array<{ from: number; to: number; version: number }> = [];
  wakes = 0;
  status = 'running';
  latest = 0;
  budget = 0;
  // The harness: every runTurn and cancelTurn the engine made.
  readonly harness = new Map<string, Turn>();
  readonly cancels: string[] = [];

  constructor(
    readonly seed: number,
    readonly dir: string,
    readonly stats: Map<string, number>
  ) {
    this.rand = mulberry32(seed);
    fs.mkdirSync(dir, { recursive: true });
    this.contract = {
      goal: `fuzz ${seed}`,
      leader: 'owner',
      repo: dir,
      budget: { usd: Math.round((1.5 + this.rand() * 2.5) * 10) / 10, hours: 2 },
      rules: [],
      done: this.chance(0.4) ? [{ owner: 'Accept the result?' }] : [],
      pools: { codex: 1 + Math.floor(this.rand() * 2), claude: 1, build: 1, gpu: 1 },
      autoApply: { usd: 0 },
      call: { usd: 1, minutes: 20 },
      ...(this.chance(0.6)
        ? { reflect: { by: 'claude:claude-haiku-5-5:low', every: 10, usd: 0.1 } }
        : {}),
    };
    this.newGen();
  }

  chance(p: number) {
    return this.rand() < p;
  }
  pick<T>(xs: readonly T[]): T {
    return xs[Math.floor(this.rand() * xs.length)]!;
  }
  count(key: string) {
    this.stats.set(key, (this.stats.get(key) ?? 0) + 1);
  }
  fail(message: string) {
    this.violations.push(message);
  }

  // ---- ports ----

  newGen(from?: Gen) {
    const n = this.gens.length,
      root = path.join(this.dir, `g${n}`);
    fs.mkdirSync(root);
    if (from) {
      // What a restarted runner finds on disk that boot reads: the log and the plan sources. Work
      // folders and beats are advisory and rebuilt by execute.
      const src = path.join(from.root, this.id),
        dst = path.join(root, this.id);
      fs.cpSync(path.join(src, 'plans'), path.join(dst, 'plans'), { recursive: true });
      for (const f of ['log.jsonl', 'plan.expedition.ts'])
        fs.copyFileSync(path.join(src, f), path.join(dst, f));
    }
    const gen: Gen = { n, root, alive: true, ledger: new Map(), keys: new Set(), host: undefined! };
    const inner = memoryLocks();
    const locks: Locks = {
      acquire: (names, limits, signal) => this.acquire(gen, inner, names, limits, signal),
    };
    gen.host = createExpeditions({
      root,
      gate: { t: 'enabled' },
      runTurn: (r) => this.runTurn(gen, r),
      cancelTurn: async (key) => this.cancelTurn(gen, key),
      resolve: async (who) => {
        const [provider = '', model = '', effort = ''] = who.split(':');
        return { provider, model, effort };
      },
      locks,
      plans: { run: (file, receive) => this.spawn(gen, file, receive), gates: this.gates },
      now: () => this.clock,
      politeness: async () => true,
    });
    this.gens.push(gen);
    this.gen = gen;
    if (this.id) this.logPath = path.join(root, this.id, 'log.jsonl');
  }

  /** memoryLocks behind a ledger: what is held, by whom, never over a pool's limit. */
  async acquire(
    gen: Gen,
    inner: Locks,
    names: readonly string[],
    limits: Record<string, number>,
    signal: AbortSignal
  ) {
    const release = await inner.acquire(names, limits, signal);
    if (!gen.alive) return release;
    this.events++;
    const id = ++this.lockIds;
    gen.ledger.set(id, [...names]);
    for (const name of new Set(names)) {
      let held = 0;
      for (const ns of gen.ledger.values()) if (ns.includes(name)) held++;
      if (held > (limits[name] ?? 1))
        this.fail(`locks: ${held} holders of ${name}, limit ${limits[name] ?? 1}`);
    }
    let open = true;
    return () => {
      if (!open) return;
      open = false;
      gen.ledger.delete(id);
      this.events++;
      release();
    };
  }

  runTurn(gen: Gen, r: Request): Promise<Outcome> {
    // A crashed engine's turns never come back to it; the next engine adopts them by key.
    if (!gen.alive) return new Promise(() => {});
    this.events++;
    this.sync();
    if (this.status === 'stopped') this.fail(`I10: runTurn ${r.title} after stop`);
    if (!this.openTurns.has(r.key))
      this.fail(`I3: runTurn ${r.title} under a key that is no open attempt's turnKey(sid, n)`);
    if (gen.keys.has(r.key)) this.fail(`I3: a second runTurn for ${r.title} in one engine`);
    gen.keys.add(r.key);
    const request = JSON.stringify(r).split(gen.root).join('<root>');
    let t = this.harness.get(r.key);
    if (t && t.request !== request)
      this.fail(`I3: ${r.title} re-sent under its key with a different request`);
    if (!t) {
      t = { request, title: r.title, listeners: [] };
      this.harness.set(r.key, t);
    }
    if (t.outcome) return Promise.resolve(t.outcome);
    const turn = t;
    return new Promise((resolve) => turn.listeners.push({ gen, resolve }));
  }

  cancelTurn(gen: Gen, key: string) {
    if (!gen.alive) return;
    this.events++;
    this.cancels.push(key);
    const t = this.harness.get(key);
    // A real stop ends the process; its turn reports cancelled a little later.
    if (t && !t.outcome)
      setImmediate(() => this.resolveTurn(key, { ...this.base(key), t: 'cancelled' }));
  }

  resolveTurn(key: string, o: Outcome) {
    const t = this.harness.get(key)!;
    if (t.outcome) return;
    t.outcome = o;
    for (const l of t.listeners) if (l.gen.alive) l.resolve(o);
    t.listeners = [];
    this.events++;
  }

  spawn(
    gen: Gen,
    file: string,
    receive: (m: Message, reply: (r: unknown) => void) => void
  ): PlanChild {
    const child: Child = startPlan(
      fs.readFileSync(file, 'utf8'),
      this.contract,
      (m, reply) => {
        this.events++;
        // A retired child's call must start nothing (I7, T11). Only those calls are measured: every
        // entry the engine appends while handling one is attributed to the stale version.
        const stale = m.t === 'call' && child.version !== undefined && child.version < this.latest;
        const from = stale ? this.logSize() : 0;
        receive(m, reply);
        const to = stale ? this.logSize() : 0;
        if (to > from) this.issuers.push({ from, to, version: child.version! });
      },
      () => gen.alive
    );
    if (gen === this.gen) this.child = child;
    return child;
  }

  /** gates' dry run over the same in-process plans: first wave = calls unanswered at quiescence. */
  readonly gates: GatesFn = (file, known = () => undefined, source) =>
    new Promise((resolve, reject) => {
      const calls: Call[] = [],
        unanswered = new Set<number>();
      let done = false;
      const finish = (f: () => void) => {
        if (done) return;
        done = true;
        void child.kill();
        f();
      };
      const checked = (): GatesResult => ({
        contract: this.contract,
        calls,
        preview: this.preview(calls),
      });
      const child = startPlan(
        source ?? fs.readFileSync(file, 'utf8'),
        this.contract,
        (m, reply) => {
          switch (m.t) {
            case 'call': {
              const r = known(m.call);
              if (r) reply(r);
              else {
                calls.push(m.call);
                unanswered.add(m.seq);
              }
              break;
            }
            case 'waiting':
              if (m.on.length && m.on.every((s) => unanswered.has(s)))
                finish(() => resolve(checked()));
              break;
            case 'end':
              finish(() => resolve(checked()));
              break;
            case 'error':
              finish(() => reject(new Error(m.why)));
              break;
            case 'contract':
              break;
          }
        },
        () => !done
      );
    });

  preview(calls: Call[]): GatesResult['preview'] {
    const { goal, leader, repo, budget } = this.contract;
    return {
      goal,
      leader,
      repo,
      budget,
      costUsd: calls.reduce((sum, c) => sum + c.usd, 0),
      firstWave: calls.map((c) => ({ key: c.key, who: c.t === 'agent' ? c.by : c.t, usd: c.usd })),
      defaults: [],
    };
  }

  base(key: string) {
    return { usage: USAGE, conversationId: key };
  }

  outcome(key: string, kind: Settle): Outcome {
    const t = this.harness.get(key)!;
    switch (kind) {
      case 'complete': {
        if (!t.title.includes('reflect/'))
          return { ...this.base(key), t: 'complete', text: '{"summary":"ok","files":[]}' };
        const watched = this.active()
          .map(([, s]) => s.call)
          .filter((c) => c.t === 'agent' && !c.key.startsWith('reflect/'))
          .map((c) => c.key);
        const answer = {
          abort: watched.length && this.chance(0.3) ? [this.pick(watched)] : [],
          ...(this.chance(0.05) ? { escalate: 'fuzz: the owner should look' } : {}),
        };
        return { ...this.base(key), t: 'complete', text: JSON.stringify(answer) };
      }
      case 'transport':
        return { ...this.base(key), t: 'failed', cause: 'spawn_failed', detail: 'fuzz spawn' };
      case 'answer-error':
        return { ...this.base(key), t: 'complete', text: 'no json here' };
      case 'terminal-error':
        return { ...this.base(key), t: 'failed', cause: 'max_runtime_timeout', detail: 'fuzz' };
      case 'cancelled':
        return { ...this.base(key), t: 'cancelled' };
    }
  }

  // ---- the reference fold over log.jsonl ----

  logSize() {
    return this.logPath ? (fs.statSync(this.logPath, { throwIfNoEntry: false })?.size ?? 0) : 0;
  }

  sync() {
    if (!this.logPath || !fs.existsSync(this.logPath)) return;
    const fd = fs.openSync(this.logPath, 'r');
    try {
      const size = fs.fstatSync(fd).size;
      if (size <= this.offset) return;
      const buf = Buffer.alloc(size - this.offset);
      fs.readSync(fd, buf, 0, buf.length, this.offset);
      let start = 0;
      for (let nl = buf.indexOf(10); nl !== -1; nl = buf.indexOf(10, start)) {
        this.apply(
          JSON.parse(buf.subarray(start, nl).toString('utf8')) as Entry,
          this.offset + start
        );
        start = nl + 1;
      }
      this.offset += start;
    } finally {
      fs.closeSync(fd);
    }
  }

  active() {
    return [...this.slots].filter(([, s]) => !s.receipt);
  }

  money() {
    let spend = this.wakes,
      reserved = 0;
    for (const s of this.slots.values()) {
      spend += s.spent + (s.receipt?.cost ?? 0);
      if (!s.receipt) reserved += s.call.usd; // no fuzz call has a review judge
    }
    return { spend, reserved };
  }

  apply(e: Entry, at: number) {
    this.log.push({ e, at });
    this.count(e.t === 'result' ? `result:${e.open ?? e.receipt.result.t}` : e.t);
    if (e.t === 'status') this.count(`status:${e.status}`);
    if (this.status === 'stopped' && e.t !== 'result') this.fail(`I10: ${e.t} after stop`);
    switch (e.t) {
      case 'launch':
        this.budget = e.contract.budget.usd;
        break;
      case 'plan':
        if (e.version !== this.latest + 1) this.fail(`plan v${e.version} after v${this.latest}`);
        this.latest = e.version;
        if (e.revision) this.budget = e.revision.contract.budget.usd;
        break;
      case 'start': {
        const n = e.attempt ?? 1,
          prev = this.slots.get(e.hash);
        if (prev && !(prev.receipt && prev.open))
          this.fail(
            `I4: start ${e.call.key} #${n} after ${prev.receipt ? 'a terminal result (I3)' : `open #${prev.n}`}`
          );
        if (n !== (prev ? prev.n + 1 : 1))
          this.fail(`I4: ${e.call.key} attempt ${n} follows ${prev?.n ?? 0}`);
        const issuer = this.issuers.find((r) => at >= r.from && at < r.to);
        if (issuer && issuer.version < this.latest)
          this.fail(`I7: plan v${issuer.version} started ${e.call.key} after plan v${this.latest}`);
        this.slots.set(e.hash, {
          call: e.call,
          n,
          spent: (prev?.spent ?? 0) + (prev?.receipt?.cost ?? 0),
        });
        if (e.call.t === 'agent')
          this.openTurns.set(turnKeyOf(sidOf(this.id, e.call.key, e.hash), n), { h: e.hash, n });
        break;
      }
      case 'abort': {
        const s = this.slots.get(e.hash);
        if (!s || s.receipt || s.n !== e.attempt)
          this.fail(`I4: abort names attempt ${e.attempt} of ${s?.call.key}, not its open attempt`);
        this.aborted.add(`${e.hash}:${e.attempt}`);
        break;
      }
      case 'result': {
        const s = this.slots.get(e.hash),
          n = e.attempt ?? 1;
        if (!s || s.receipt) {
          this.fail(`I5: a second result for ${e.key} #${n}`);
          break;
        }
        if (s.n !== n) this.fail(`I4: result names ${e.key} #${n}; the open attempt is #${s.n}`);
        if (this.aborted.has(`${e.hash}:${n}`) && (e.open || e.receipt.result.t === 'errored'))
          this.fail(`I5: aborted ${e.key} #${n} settled ${describe(e)}, not terminal cancelled`);
        if (e.open === 'retry' && (!e.receipt.retry || n > (s.call.retries ?? 0)))
          this.fail(
            `I8: ${e.key} retry #${n} of ${s.call.retries ?? 0} (class ${e.receipt.retry})`
          );
        if (e.receipt.cost > s.call.usd + EPS)
          this.fail(`I1: ${e.key} cost ${e.receipt.cost} over its cap ${s.call.usd}`);
        s.receipt = e.receipt;
        s.open = e.open;
        if (s.call.t === 'agent')
          this.openTurns.delete(turnKeyOf(sidOf(this.id, e.key, e.hash), n));
        break;
      }
      case 'wake':
        this.wakes += e.cost;
        break;
      case 'status':
        this.status = e.status;
        break;
    }
    const { spend, reserved } = this.money();
    if (spend + reserved > this.budget + EPS)
      this.fail(`I1: spend ${spend} + reserved ${reserved} > budget ${this.budget} after ${e.t}`);
  }

  resultOf(at: { h: string; n: number }, from: number): ResultEntry | undefined {
    for (const { e } of this.log.slice(from))
      if (e.t === 'result' && e.hash === at.h && (e.attempt ?? 1) === at.n) return e;
    return undefined;
  }

  // ---- driving ----

  /** Run the event loop until the engine, plans and fakes stop moving. */
  async flush() {
    // Every engine step is a microtask chain off a fake call, a timer, a reply or a fake's
    // setImmediate, and the engine's file writes on this path are synchronous: two quiet macrotask
    // turns with no fake event and no log growth mean nothing is left to run.
    for (let i = 0; i < 2000; i++) {
      const mark = this.events,
        size = this.logSize();
      await new Promise<void>((resolve) => setImmediate(resolve));
      await new Promise<void>((resolve) => setImmediate(resolve));
      if (this.events === mark && this.logSize() === size) return;
    }
    this.fail('the engine never went quiet');
  }

  async check(label: string) {
    this.sync();
    const host = this.gen.host;
    if (this.id) {
      const live = host.view(this.id);
      try {
        const folder = path.join(this.gen.root, this.id);
        assert.deepEqual(
          viewOf(
            foldEntries(
              this.id,
              folder,
              this.log.map((l) => l.e)
            )
          ),
          live
        );
      } catch (error) {
        this.fail(
          `I2: replaying log.jsonl differs from the live view: ${String(error).slice(0, 800)}`
        );
      }
      const { spend, reserved } = this.money();
      if (Math.abs(spend - live.spend) > EPS || Math.abs(reserved - live.reserved) > EPS)
        this.fail(
          `I1: view books ${live.spend}+${live.reserved}; the log folds to ${spend}+${reserved}`
        );
      const open = this.active();
      if (!open.length && this.gen.ledger.size)
        this.fail(
          `I9: locks held with no step active: ${JSON.stringify([...this.gen.ledger.values()])}`
        );
      if (this.status === 'stopped') {
        if (open.length)
          this.fail(`I9: still active after stop: ${open.map(([, s]) => s.call.key).join(', ')}`);
        if (Math.abs(live.reserved) > EPS) this.fail(`I9: reserved ${live.reserved} after stop`);
        if (live.questions.length) this.fail('I10: questions shown after stop');
        const size = this.logSize();
        const key = [...this.slots.values()].at(-1)?.call.key ?? 'survey';
        for (const [what, f] of [
          ['answer', () => host.answer(this.id, 'text/Name the release', 'x')],
          ['abort', () => host.abort(this.id, key, 'owner', 'x')],
          ['rewrite', () => host.act(this.id, OWNER, 'rewrite', 'x')],
        ] as const)
          if ((await attempt(f)).ok) this.fail(`I10: ${what} after stop did not throw`);
        if (this.logSize() !== size) this.fail('I10: a refused command after stop appended');
      }
    }
    if (this.violations.length) {
      const tail = this.log.slice(-10).map(({ e }) => {
        const what =
          e.t === 'start' || e.t === 'abort'
            ? `${e.t === 'start' ? e.call.key : e.hash.slice(0, 8)} #${e.attempt ?? 1}`
            : e.t === 'result'
              ? `${e.key} #${e.attempt ?? 1} ${describe(e)}`
              : e.t === 'status'
                ? `${e.status} ${e.reason ?? ''}`
                : '';
        return `${e.t} ${what}`;
      });
      throw new Error(
        `after ${label}:\n${[...new Set(this.violations)].join('\n')}\nLog tail:\n  ${tail.join('\n  ')}`
      );
    }
  }

  liveTurns() {
    return [...this.harness].filter(([, t]) => !t.outcome).map(([key]) => key);
  }

  kind(): Settle {
    const x = this.rand();
    return x < 0.55
      ? 'complete'
      : x < 0.7
        ? 'transport'
        : x < 0.82
          ? 'answer-error'
          : x < 0.92
            ? 'terminal-error'
            : 'cancelled';
  }

  /** Settle a harness turn; if this engine is waiting on it, its result must follow the settle table. */
  settle(key: string, kind: Settle, race: boolean): After {
    const t = this.harness.get(key)!;
    const at = this.openTurns.get(key);
    const observed = t.listeners.some((l) => l.gen === this.gen);
    const from = this.log.length;
    this.resolveTurn(key, this.outcome(key, kind));
    // The race: the owner's abort lands in the same tick, before the engine has seen the outcome.
    const slot = at && this.slots.get(at.h);
    if (race && slot)
      void attempt(() => this.gen.host.abort(this.id, slot.call.key, 'owner', 'fuzz race'));
    return () => {
      if (!observed || !at) return;
      const r = this.resultOf(at, from);
      if (!r) return this.fail(`settle ${kind} of ${t.title} #${at.n}: no result appended`);
      const aborted = this.aborted.has(`${at.h}:${at.n}`);
      const wrong = expectation(kind, r, aborted);
      if (wrong)
        this.fail(`settle table: ${kind} of ${t.title} #${at.n} → ${describe(r)}: ${wrong}`);
      const held = this.log
        .slice(from)
        .some(
          ({ e }) =>
            e.t === 'status' &&
            e.status === 'held' &&
            /cancelled by owner Stop/.test(e.reason ?? '')
        );
      if (kind === 'cancelled' && !aborted && !held)
        this.fail(`owner Stop of ${t.title} held nothing`);
      if (aborted && held) this.fail(`T5: the aborted ${t.title} read as an owner Stop`);
    };
  }

  /** I6: an owner abort cancels exactly that step, appends one abort entry and nothing else. */
  abort(): After {
    const active = this.active().filter(([, s]) => s.call.t !== 'question');
    const known = [...new Set([...this.slots.values()].map((s) => s.call.key))];
    const key =
      active.length && this.chance(0.8)
        ? this.pick(active)[1].call.key
        : known.length && this.chance(0.5)
          ? this.pick(known)
          : 'no/such/step';
    const targets = active.filter(([, s]) => s.call.key === key);
    if (targets.length > 1) this.fail(`two active steps share the key ${key}`);
    const target = targets[0];
    const from = this.log.length,
      cancelsFrom = this.cancels.length;
    const child = this.child,
      kills = child?.kills ?? 0;
    let threw: unknown;
    try {
      this.gen.host.abort(this.id, key, 'owner', 'fuzz abort');
    } catch (error) {
      threw = error ?? 'threw';
    }
    this.sync();
    const now = this.log.slice(from).map((l) => l.e);
    if (!target || this.status === 'stopped') {
      if (!threw) this.fail(`abort ${key} with no single active step did not throw`);
      if (now.length) this.fail(`a refused abort appended ${now.map((e) => e.t).join(',')}`);
      return undefined;
    }
    if (threw) {
      this.fail(`abort of the active ${key} threw: ${String(threw)}`);
      return undefined;
    }
    const [h, s] = target;
    const first = now[0];
    if (
      now.length !== 1 ||
      first?.t !== 'abort' ||
      first.hash !== h ||
      first.attempt !== s.n ||
      first.by !== 'owner'
    )
      this.fail(`I6: abort ${key} appended [${now.map((e) => e.t)}], not one abort of #${s.n}`);
    const tk = turnKeyOf(sidOf(this.id, key, h), s.n);
    return () => {
      const after = this.log.slice(from).map((l) => l.e);
      const stray = this.cancels.slice(cancelsFrom).filter((k) => !k.startsWith(tk));
      if (stray.length) this.fail(`I6: abort ${key} also cancelled ${stray.length} other turn(s)`);
      const mine = this.resultOf({ h, n: s.n }, from);
      if (!mine || mine.open) this.fail(`I6: aborted ${key} has no terminal result`);
      for (const e of after)
        if (
          e.t === 'result' &&
          e.hash !== h &&
          (e.open === 'dropped' || e.receipt.result.t === 'cancelled')
        )
          this.fail(`I6: abort ${key} cancelled its sibling ${e.key}`);
      if (after.some((e) => e.t === 'status' && /cancelled by owner Stop/.test(e.reason ?? '')))
        this.fail(`I6/T5: abort ${key} read as an owner Stop`);
      if (child && !child.finished && child.kills !== kills)
        this.fail(`I6: abort ${key} killed the plan child`);
    };
  }

  /** I7: a rewrite keeps the steps its dry run re-issued and drops every other active one. */
  async rewrite(): Promise<After> {
    const variant = this.pick(['A', 'B', 'C']);
    const before = this.active().map(([h, s]) => ({
      h,
      n: s.n,
      key: s.call.key,
      sid: sidOf(this.id, s.call.key, h),
    }));
    const wasStopped = this.status === 'stopped';
    const from = this.log.length;
    const live = path.join(this.gen.root, this.id, 'plan.expedition.ts');
    fs.writeFileSync(live, planSource(variant, this.latest + 1));
    const r = await attempt(() => this.gen.host.act(this.id, OWNER, 'rewrite', `fuzz: ${variant}`));
    this.sync();
    const plans = this.log
      .slice(from)
      .map((l) => l.e)
      .filter((e): e is Extract<Entry, { t: 'plan' }> => e.t === 'plan');
    const installed =
      r.ok && !(typeof r.value === 'object' && r.value !== null && 'issues' in r.value);
    if (wasStopped && r.ok) this.fail('I10: rewrite after stop did not throw');
    if (plans.length !== (installed ? 1 : 0))
      this.fail(
        `a rewrite ${installed ? 'installed' : 'refused'} with ${plans.length} plan entries`
      );
    const keep = new Set(plans[0]?.revision?.keep ?? []);
    if (!plans[0]) return undefined;
    return () => {
      for (const a of before) {
        const res = this.resultOf(a, from);
        if (keep.has(a.sid) && res) this.fail(`I7: the kept ${a.key} settled ${describe(res)}`);
        if (!keep.has(a.sid) && res?.open !== 'dropped')
          this.fail(`I7: ${a.key}, active and not kept, ended ${res ? describe(res) : 'open'}`);
      }
    };
  }

  async answer(): Promise<After> {
    const host = this.gen.host;
    const qs = host.view(this.id).questions;
    if (!qs.length || this.chance(0.1)) {
      const size = this.logSize();
      if ((await attempt(() => host.answer(this.id, 'text/never asked', 'x'))).ok)
        this.fail('answering a question never asked did not throw');
      if (this.logSize() !== size) this.fail('a refused answer appended');
      return undefined;
    }
    const q = this.pick(qs);
    if (q.kind === 'manager') {
      await attempt(() => host.act(this.id, OWNER, 'continue', 'fuzz: owner continues'));
      return undefined;
    }
    const value = q.kind === 'confirm' ? this.chance(0.85) : 'fuzz answer';
    const r = await attempt(() => host.answer(this.id, q.key, value));
    if (!r.ok && this.status !== 'met') this.fail(`answer ${q.key} threw: ${String(r.error)}`);
    return undefined;
  }

  async owner(action: 'continue' | 'stop'): Promise<After> {
    const was = this.status;
    const r = await attempt(() => this.gen.host.act(this.id, OWNER, action, `fuzz: ${action}`));
    if (was === 'stopped' && r.ok) this.fail(`I10: ${action} after stop did not throw`);
    return undefined;
  }

  /** Drop the engine mid-flight and boot a fresh one from a copy of its folder. */
  async crash(): Promise<After> {
    const old = this.gen;
    old.alive = false;
    await attempt(() => old.host.close());
    this.newGen(old);
    await this.gen.host.boot();
    return undefined;
  }

  tick(): After {
    const ms = (1 + Math.floor(this.rand() * 20)) * 60_000;
    this.clock += ms;
    mock.timers.tick(ms);
    return undefined;
  }

  choose(): [string, () => After | Promise<After>] {
    const live = this.liveTurns();
    const options: Array<[number, string, () => After | Promise<After>]> = [];
    if (live.length) {
      const key = this.pick(live),
        kind = this.kind(),
        title = this.harness.get(key)!.title;
      options.push([40, `settle ${kind} ${title}`, () => this.settle(key, kind, false)]);
      options.push([4, `race ${kind} ${title}`, () => this.settle(key, kind, true)]);
    }
    // Weighted toward what can move: a blocked run gets answered or ticked, a busy one settled.
    const asked = this.status !== 'stopped' && this.gen.host.view(this.id).questions.length > 0;
    const abortable = this.active().some(([, s]) => s.call.t !== 'question');
    options.push([abortable ? 8 : 1, 'abort', () => this.abort()]);
    options.push([5, 'rewrite', () => this.rewrite()]);
    options.push([asked ? 14 : 1, 'answer', () => this.answer()]);
    options.push([2, 'continue', () => this.owner('continue')]);
    options.push([0.6, 'stop', () => this.owner('stop')]);
    options.push([2, 'crash', () => this.crash()]);
    options.push([live.length || asked ? 4 : 10, 'tick', () => this.tick()]);
    let x = this.rand() * options.reduce((sum, [w]) => sum + w, 0);
    for (const [w, label, act] of options) {
      x -= w;
      if (x < 0) return [label, act];
    }
    const [, label, act] = options.at(-1)!;
    return [label, act];
  }

  async run() {
    const source = planSource(this.pick(['A', 'B', 'C']), 1);
    const file = path.join(this.dir, 'plan.ts');
    fs.writeFileSync(file, source);
    this.trace.push('launch');
    const v = await this.gen.host.launch({
      file,
      hash: hash(source),
      workspaceId: 'local',
      strict: false,
      preview: { ...this.preview([]), start: { commit: 'f'.repeat(40), line: 'fuzz base' } },
    });
    this.id = v.id;
    this.logPath = path.join(this.gen.root, this.id, 'log.jsonl');
    await this.flush();
    await this.check('launch');
    for (let i = 1; i < ACTIONS; i++) {
      const [label, act] = this.choose();
      this.trace.push(label);
      this.count(`action:${label.split(' ')[0]}`);
      const after = await act();
      await this.flush();
      this.sync(); // the after-checks read the reference log
      after?.();
      await this.check(label);
      // A stopped run accepts nothing more; check() has probed that every command now throws.
      if (this.status === 'stopped') break;
    }
    await this.drain();
  }

  /** Answer, settle and tick until nothing moves, stop if unfinished, then I9 must hold. */
  async drain() {
    this.trace.push('drain');
    for (let round = 0; round < 12; round++) {
      const live = this.liveTurns();
      const qs = this.status === 'stopped' ? [] : this.gen.host.view(this.id).questions;
      if (!live.length && !qs.length && !this.active().length) break;
      for (const key of live) this.resolveTurn(key, this.outcome(key, 'complete'));
      for (const q of qs)
        await attempt(() =>
          q.kind === 'manager'
            ? this.gen.host.act(this.id, OWNER, 'continue', 'fuzz: drain')
            : this.gen.host.answer(this.id, q.key, q.kind === 'confirm' ? true : 'drained')
        );
      this.tick();
      await this.flush();
      await this.check('drain');
    }
    if (this.status !== 'stopped' && this.status !== 'met') {
      await this.owner('stop');
      await this.flush();
    }
    if (this.active().length)
      this.fail(
        `I9: at ${this.status}, drained, still active: ${this.active().map(([, s]) => s.call.key)}`
      );
    if (this.gen.ledger.size)
      this.fail(`I9: ${this.gen.ledger.size} lock(s) held at ${this.status}`);
    if (Math.abs(this.gen.host.view(this.id).reserved) > EPS)
      this.fail(`I9: reserved ${this.gen.host.view(this.id).reserved} at ${this.status}`);
    await this.check('final');
  }

  async close() {
    for (const gen of this.gens) {
      gen.alive = false;
      await attempt(() => gen.host.close());
    }
  }
}

test(`stateful fuzz: ${SEEDS.length} seed(s) × ${ACTIONS} actions keep I1–I10`, async (t) => {
  const stats = new Map<string, number>();
  const started = Date.now();
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-fuzz-')));
  let current: Fuzz | undefined;
  // An engine-internal rejection becomes a seeded failure instead of a seedless crash.
  const onRejection = (error: unknown) =>
    current?.fail(`unhandled rejection: ${error instanceof Error ? error.stack : String(error)}`);
  process.on('unhandledRejection', onRejection);
  try {
    for (const seed of SEEDS) {
      mock.timers.enable({ apis: ['setTimeout', 'setInterval'] });
      const dir = path.join(root, String(seed));
      current = new Fuzz(seed, dir, stats);
      try {
        await current.run();
      } catch (error) {
        assert.fail(
          `EXPEDITION_FUZZ_SEED=${seed} reproduces this.\n${error instanceof Error ? error.message : String(error)}\nLast actions:\n  ${current.trace.slice(-15).join('\n  ')}`
        );
      } finally {
        await current.close();
        mock.timers.reset();
        fs.rmSync(dir, { recursive: true, force: true });
      }
    }
  } finally {
    process.off('unhandledRejection', onRejection);
    fs.rmSync(root, { recursive: true, force: true });
  }
  t.diagnostic(`${SEEDS.length} seeds in ${Date.now() - started} ms`);
  t.diagnostic(JSON.stringify(Object.fromEntries([...stats].sort())));
  // A fuzzer that never reaches a path proves nothing about it.
  if (!ONE)
    for (const key of [
      'result:retry',
      'result:transient',
      'result:dropped',
      'result:refused',
      'abort',
      'status:stopped',
      'status:met',
      'action:crash',
      'action:race',
    ])
      assert.ok(stats.get(key), `no seed reached ${key}`);
});
