import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type {
  ExpeditionDiscussion,
  ExpeditionProposal,
  ExpeditionQuestion,
  ExpeditionResult,
  ExpeditionStep,
  ExpeditionView,
} from '@unleashd/shared';
import {
  type Call,
  type Contract,
  type WorkflowConfig,
  loadWorkflow,
  normalizeContract,
  runInContext,
} from './author';
import {
  type Beat,
  type CallDeps,
  type Receipt,
  defaultCap,
  execute,
  readContainedFile,
  releaseRun,
  turnKey,
  verdict,
} from './call';
import {
  type Locks,
  hash,
  isAbortError,
  memoryLocks,
  readJson,
  resolveBase,
  writeJson,
} from './exec';

export type ExecutionGate = { t: 'enabled' } | { t: 'disabled'; reason: string };
export type Actor = { t: 'buddy'; id: string } | { t: 'owner' };
export type InboxCommand =
  | { id: string; do: 'abort'; key: string; why: string }
  | { id: string; do: 'answer'; key: string; value: string | boolean }
  | { id: string; do: 'rewrite'; why: string }
  | { id: string; do: 'continue'; why: string }
  | { id: string; do: 'stop'; why: string; keepWorktrees?: boolean };
export type InboxReply =
  | { id: string; ok: true; view?: ExpeditionView }
  | { id: string; ok: false; error: string };
export type GraphNode = ExpeditionStep & { sid: string; beat?: Beat };
export type GraphEdge = { from: string; to: string; kind: 'on' | 'reads' };
export type GraphView = { nodes: GraphNode[]; edges: GraphEdge[] };

export type Ports = CallDeps & {
  root: string;
  gate: ExecutionGate;
  locks?: Locks;
  wake?(id: string, buddyId: string, question: string, folder: string, key: string): Promise<void>;
  openDiscussion?(
    id: string,
    workspaceId: string,
    buddyId: string,
    folder: string
  ): Promise<ExpeditionDiscussion>;
  loadPlan?(file: string): Promise<WorkflowConfig>;
  now?: () => number;
  backoffMs?: (attempt: number) => number;
};

type StepRecord = ExpeditionStep & {
  sid: string;
  attempt: number;
  inputs?: { on?: { ref: { id: string } }; reads?: readonly unknown[] };
  beat?: Beat;
};

export type PersistedState = {
  id: string;
  workspaceId: string;
  contract: Contract;
  repo: string;
  base: string;
  baseLine: string;
  at: number;
  versions: number[];
  status: ExpeditionView['status'];
  reason?: string;
  spend: number;
  steps: Record<string, StepRecord>;
  questions: Record<string, ExpeditionQuestion>;
  answers: Record<string, unknown>;
  discussion?: ExpeditionDiscussion;
};

type Active = {
  key: string;
  hash: string;
  sid: string;
  version: number;
  attempt: number;
  cap: number;
  abort: AbortController;
  reason?: 'abort' | 'rewrite' | 'stop';
  promise: Promise<ExpeditionResult>;
};

export const capOf = (c: Call, contract: Contract) =>
  c.usd +
  (c.t === 'agent' && c.judge && 'review' in c.judge
    ? (contract.doneReview ?? defaultCap(contract)).usd
    : 0);

const sleep = (ms: number, signal: AbortSignal) =>
  new Promise<void>((resolve) => {
    if (signal.aborted || ms <= 0) return resolve();
    const t = setTimeout(() => {
      signal.removeEventListener('abort', done);
      resolve();
    }, ms);
    const done = () => {
      clearTimeout(t);
      resolve();
    };
    signal.addEventListener('abort', done, { once: true });
  });

export function readState(folder: string): PersistedState | undefined {
  return readJson<PersistedState>(path.join(folder, 'state.json'));
}

export function viewOfState(s: PersistedState, reserved = 0): ExpeditionView {
  const steps: ExpeditionStep[] = Object.values(s.steps).map(
    ({ sid: _, inputs: _i, beat: _b, attempt, ...rest }) => ({
      ...rest,
      ...(attempt > 1 ? { attempt } : {}),
    })
  );
  return {
    id: s.id,
    workspaceId: s.workspaceId,
    managerId: s.contract.leader.startsWith('buddy:') ? s.contract.leader.slice(6) : '',
    goal: s.contract.goal,
    budget: s.contract.budget,
    status: s.status,
    reason: s.reason,
    spend: s.spend,
    reserved,
    steps,
    questions: s.status === 'stopped' ? [] : Object.values(s.questions),
    versions: s.versions,
    discussion: s.discussion,
  };
}

export function graphOfState(s: PersistedState): GraphView {
  const nodes: GraphNode[] = Object.values(s.steps).map(({ inputs: _, ...rest }) => rest);
  const bySid = new Set(nodes.map((n) => n.sid));
  const edges: GraphEdge[] = [];
  for (const st of Object.values(s.steps)) {
    const on = st.inputs?.on?.ref?.id;
    if (on && bySid.has(on)) edges.push({ from: on, to: st.sid, kind: 'on' });
    for (const r of st.inputs?.reads ?? []) {
      const id =
        typeof r === 'object' && r && 'ref' in r
          ? (r as { ref?: { id?: string } }).ref?.id
          : undefined;
      if (id && bySid.has(id)) edges.push({ from: id, to: st.sid, kind: 'reads' });
    }
  }
  return { nodes, edges };
}

class Run {
  readonly active = new Map<string, Active>();
  readonly waiters = new Map<string, (v: unknown) => void>();
  evalPromise?: Promise<void>;
  constructor(
    readonly folder: string,
    public state: PersistedState
  ) {}
  get id() {
    return this.state.id;
  }
  get version() {
    return this.state.versions.at(-1) ?? 1;
  }
  reserved() {
    let sum = 0;
    for (const a of this.active.values()) sum += a.cap;
    return sum;
  }
}

export function createExpeditions(d: Ports) {
  const runs = new Map<string, Run>();
  const locks = d.locks ?? memoryLocks();
  const load = d.loadPlan ?? loadWorkflow;
  const now = d.now ?? Date.now;
  const backoff = d.backoffMs ?? ((n) => Math.min(30_000 * 2 ** (n - 1), 300_000));
  const watchers = new Set<() => void>();
  let closed = false;

  const allowed = () => {
    if (d.gate.t === 'disabled') throw Object.assign(new Error(d.gate.reason), { status: 503 });
  };
  const get = (id: string) => {
    const r = runs.get(id);
    if (!r) throw new Error(`No expedition ${id}`);
    return r;
  };
  const save = (r: Run, event?: Record<string, unknown>) => {
    if (closed) return;
    allowed();
    writeJson(path.join(r.folder, 'state.json'), r.state);
    if (event)
      fs.appendFileSync(
        path.join(r.folder, 'events.jsonl'),
        `${JSON.stringify({ at: now(), ...event })}\n`,
        { mode: 0o600 }
      );
  };
  const cachePath = (r: Run, h: string) => path.join(r.folder, 'cache', `${h}.json`);
  const readCache = (r: Run, h: string) => readJson<Receipt>(cachePath(r, h));
  const writeCache = (r: Run, h: string, receipt: Receipt) => {
    if (!closed) writeJson(cachePath(r, h), receipt);
  };

  const stepHash = (r: Run, call: Call): string => {
    if (call.t !== 'agent') return hash(call);
    const roots = [r.state.repo, r.folder];
    const brief =
      typeof call.brief === 'string'
        ? call.brief
        : { file: call.brief.file, sha: readContainedFile(roots, call.brief.file).sha };
    const context = call.context?.map((p) => `${p}@${readContainedFile(roots, p).sha}`);
    const judge =
      call.judge && 'review' in call.judge && typeof call.judge.review !== 'string'
        ? {
            ...call.judge,
            review: {
              file: call.judge.review.file,
              sha: readContainedFile(roots, call.judge.review.file).sha,
            },
          }
        : call.judge;
    return hash({ ...call, brief, ...(context ? { context } : {}), ...(judge ? { judge } : {}) });
  };

  async function askOwner(
    r: Run,
    key: string,
    q: string,
    kind: 'text' | 'confirm'
  ): Promise<unknown> {
    if (key in r.state.answers) return r.state.answers[key];
    if (!r.state.questions[key]) {
      r.state.questions[key] = { key, question: q, kind };
      save(r, { t: 'question', key, kind });
    }
    return new Promise((resolve) => r.waiters.set(key, resolve));
  }

  async function hold(r: Run, reason: string) {
    if (r.state.status === 'stopped') return;
    r.state.status = 'held';
    r.state.reason = reason;
    save(r, { t: 'status', status: 'held', reason });
    const buddy = r.state.contract.leader.startsWith('buddy:')
      ? r.state.contract.leader.slice(6)
      : '';
    if (buddy && d.wake) {
      await d.wake(r.id, buddy, reason, r.folder, `hold/${hash(reason)}`).catch(() => {});
    }
  }

  function dispatch(r: Run, call: Call, evalVersion: number): Promise<ExpeditionResult> {
    if (evalVersion !== r.version || r.state.status === 'stopped')
      return Promise.resolve({ t: 'cancelled', partial: { id: 'stale' } });

    if (call.t === 'question') {
      return askOwner(r, call.key, call.question, call.kind).then((out) =>
        r.state.status === 'stopped'
          ? { t: 'cancelled', partial: { id: call.key } }
          : { t: 'passed', out, ref: { id: call.key } }
      );
    }

    const h = stepHash(r, call);
    const sid = hash([r.id, call.key, h]);
    const cached = readCache(r, h);
    if (cached) return Promise.resolve(cached.result);

    const existing = r.active.get(h);
    if (existing) {
      existing.version = evalVersion; // kept across rewrite!
      return existing.promise;
    }

    const contract = r.state.contract;
    const cap = capOf(call, contract);
    if (r.state.spend + r.reserved() + cap > contract.budget.usd + 1e-9) {
      const receipt: Receipt = { cost: 0, result: { t: 'refused', reason: 'budget' } };
      writeCache(r, h, receipt);
      r.state.steps[h] = {
        key: call.key,
        hash: h,
        sid,
        who: call.t === 'agent' ? call.by : 'command',
        state: 'refused',
        cost: 0,
        attempt: 1,
        why: 'budget',
      };
      save(r, { t: 'refused', key: call.key, hash: h, reason: 'budget' });
      return Promise.resolve(receipt.result);
    }

    const active: Active = {
      key: call.key,
      hash: h,
      sid,
      version: evalVersion,
      attempt: 1,
      cap,
      abort: new AbortController(),
      promise: undefined as never,
    };
    const record: StepRecord = {
      key: call.key,
      hash: h,
      sid,
      who: call.t === 'agent' ? call.by : 'command',
      state: 'running',
      cost: 0,
      attempt: 1,
      inputs: call.inputs as StepRecord['inputs'],
    };
    r.active.set(h, active);
    r.state.steps[h] = record;
    save(r, { t: 'start', key: call.key, hash: h, attempt: 1 });

    let lastBeat = 0;
    const onBeat = (b: Beat) => {
      if (closed) return;
      const changed = record.beat?.phase !== b.phase;
      record.beat = b;
      if (changed || now() - lastBeat >= 2000) {
        lastBeat = now();
        writeJson(path.join(r.folder, 'state.json'), r.state);
      }
    };

    const runStep = async (): Promise<ExpeditionResult> => {
      const maxRetries = call.retries ?? 0;
      for (;;) {
        if (now() > r.state.at + contract.budget.hours * 3_600_000) {
          const receipt: Receipt = { cost: 0, result: { t: 'refused', reason: 'deadline' } };
          writeCache(r, h, receipt);
          record.state = 'refused';
          record.why = 'deadline';
          save(r, { t: 'result', key: call.key, hash: h, state: 'refused' });
          return receipt.result;
        }
        let receipt: Receipt;
        let admitted = false;
        try {
          onBeat({ at: now(), phase: 'queued' });
          const release = await locks.acquire(call.needs, contract.pools, active.abort.signal);
          try {
            const deps: CallDeps = {
              resolve: d.resolve,
              cancelTurn: d.cancelTurn,
              runTurn: async (req, beat) => {
                const slot = await locks.acquire(
                  [req.provider],
                  contract.pools,
                  active.abort.signal
                );
                try {
                  if (active.abort.signal.aborted)
                    throw Object.assign(new Error('aborted'), { name: 'AbortError' });
                  admitted = true;
                  const sink = beat ?? onBeat;
                  sink({ at: now(), phase: 'running' });
                  return await d.runTurn(req, sink);
                } finally {
                  slot();
                }
              },
            };
            receipt = await execute(deps, call, {
              token: sid,
              attempt: active.attempt,
              folder: r.folder,
              repo: r.state.repo,
              base: r.state.base,
              contract,
              signal: active.abort.signal,
              beat: onBeat,
            });
          } finally {
            release();
          }
        } catch (err) {
          receipt =
            isAbortError(err) || active.abort.signal.aborted
              ? { cost: 0, result: { t: 'cancelled', partial: { id: sid } } }
              : { cost: admitted ? cap : 0, result: { t: 'errored', why: String(err) } };
        }

        r.state.spend += receipt.cost;
        record.cost += receipt.cost;
        record.conversationId = receipt.conversationId ?? record.conversationId;
        record.commit = receipt.commit ?? record.commit;

        // Real answer beats late cancel; rewrite/stop drops stay uncached so restoring re-runs them.
        if (
          receipt.result.t === 'passed' ||
          receipt.result.t === 'failed' ||
          receipt.result.t === 'refused'
        ) {
          writeCache(r, h, receipt);
          record.state = receipt.result.t;
          record.why = receipt.why ?? ('why' in receipt.result ? receipt.result.why : undefined);
          record.beat = undefined;
          save(r, { t: 'result', key: call.key, hash: h, state: record.state, cost: receipt.cost });
          return receipt.result;
        }

        if (active.reason === 'rewrite' || active.reason === 'stop') {
          record.state = 'cancelled';
          record.beat = undefined;
          save(r, { t: 'dropped', key: call.key, hash: h, reason: active.reason });
          return { t: 'cancelled', partial: { id: sid } };
        }

        if (active.reason === 'abort') {
          record.state = 'cancelled';
          record.why = 'aborted';
          record.beat = undefined;
          save(r, { t: 'aborted', key: call.key, hash: h });
          return { t: 'cancelled', partial: { id: sid } };
        }

        if (receipt.result.t === 'cancelled' && !active.abort.signal.aborted) {
          // Owner Stop from the chat UI cancels the turn without our AbortController firing.
          record.state = 'cancelled';
          record.why = 'owner Stop';
          record.beat = undefined;
          save(r, { t: 'result', key: call.key, hash: h, state: 'cancelled' });
          void hold(r, `Step ${call.key} cancelled by owner Stop`);
          return receipt.result;
        }

        // Retryable error: re-check budget, increment attempt, backoff, retry without polluting cache.
        if (
          receipt.result.t === 'errored' &&
          receipt.retry &&
          active.attempt <= maxRetries &&
          r.state.spend + r.reserved() <= contract.budget.usd + 1e-9
        ) {
          const delay = backoff(active.attempt);
          active.attempt++;
          record.attempt = active.attempt;
          save(r, {
            t: 'retry',
            key: call.key,
            hash: h,
            attempt: active.attempt,
            why: receipt.result.why,
          });
          await sleep(delay, active.abort.signal);
          if (active.abort.signal.aborted) continue;
          continue;
        }

        // Transport errors stay uncached so a restart/rewrite retries them; other errors are terminal.
        if (receipt.retry !== 'transport') writeCache(r, h, receipt);
        record.state = receipt.result.t;
        record.why = 'why' in receipt.result ? receipt.result.why : receipt.why;
        record.beat = undefined;
        save(r, { t: 'result', key: call.key, hash: h, state: record.state, why: record.why });
        return receipt.result;
      }
    };

    active.promise = runStep().finally(() => {
      if (r.active.get(h) === active) r.active.delete(h);
    });
    return active.promise;
  }

  async function evaluate(r: Run): Promise<void> {
    const ver = r.version;
    const planFile = path.join(r.folder, 'plans', `v${ver}.expedition.ts`);
    const dropStale = () => {
      if (ver !== r.version) return;
      for (const a of r.active.values()) {
        if (a.version < ver) {
          a.reason = 'rewrite';
          a.abort.abort();
        }
      }
    };
    const p = (async () => {
      try {
        const wf = await load(planFile);
        if (ver !== r.version || r.state.status === 'stopped') return;
        const sweep = setImmediate(dropStale);
        let raw: unknown;
        try {
          raw = await runInContext(
            { contract: r.state.contract, dispatch: (c) => dispatch(r, c, ver) },
            () => wf.run()
          );
        } finally {
          clearImmediate(sweep);
        }
        dropStale();
        if (ver !== r.version || r.state.status !== 'running') return;
        const result =
          raw && typeof raw === 'object' && 'out' in raw && 'ref' in raw
            ? (raw as { out: unknown; ref: { id: string; commit?: string } })
            : { out: raw, ref: { id: 'workflow' } };
        for (const [i, done] of r.state.contract.done.entries()) {
          if (ver !== r.version || r.state.status !== 'running') return;
          if ('owner' in done) {
            const ok = await askOwner(
              r,
              `done/${i}/${hash(result)}`,
              `${done.owner}\nCandidate: ${JSON.stringify(result)}`,
              'confirm'
            );
            if (ver !== r.version || r.state.status !== 'running') return;
            if (!ok) return hold(r, `Owner declined: ${done.owner}`);
          } else {
            const cap = r.state.contract.doneReview ?? defaultCap(r.state.contract);
            const res = await dispatch(
              r,
              'check' in done
                ? {
                    t: 'command',
                    key: `done/${i}`,
                    command: done.check,
                    usd: 0,
                    minutes: cap.minutes,
                    needs: [],
                    inputs: { on: result },
                    output: null,
                  }
                : {
                    t: 'agent',
                    key: `done/${i}`,
                    by: done.by,
                    brief:
                      typeof done.review === 'string'
                        ? `Review and quote the supplied work. ${done.review}`
                        : done.review,
                    ...(typeof done.review !== 'string'
                      ? { modeSuffix: 'Review and quote the supplied work.' }
                      : {}),
                    reads: [],
                    web: false,
                    checkout: false,
                    usd: cap.usd,
                    minutes: cap.minutes,
                    needs: [],
                    inputs: { on: result, reads: [result] },
                    output: verdict,
                  },
              ver
            );
            if (ver !== r.version || r.state.status !== 'running') return;
            if (
              res.t !== 'passed' ||
              ('review' in done && (res.out as { verdict: string }).verdict !== 'yes')
            )
              return hold(r, `Done criterion ${i} failed: ${JSON.stringify(res)}`);
          }
        }
        r.state.status = 'met';
        r.state.reason = undefined;
        save(r, { t: 'status', status: 'met' });
      } catch (err) {
        if (ver === r.version && r.state.status === 'running') await hold(r, String(err));
      }
    })();
    r.evalPromise = p;
    return p;
  }

  function abortStep(
    id: string,
    key: string,
    by: 'owner' | 'reflect',
    why: string
  ): ExpeditionView {
    allowed();
    const r = get(id);
    if (r.state.status === 'stopped') throw new Error('Expedition is finished');
    const matches = [...r.active.values()].filter((a) => a.key === key);
    if (matches.length !== 1)
      throw Object.assign(new Error(`No single active step ${key}`), { status: 409 });
    const a = matches[0]!;
    a.reason = 'abort';
    // Abort signal BEFORE cancelTurn so it is never mistaken for Owner Stop.
    a.abort.abort();
    void d.cancelTurn(turnKey(a.sid, a.attempt)).catch(() => {});
    save(r, { t: 'abort', key, hash: a.hash, by, why });
    return viewOfState(r.state, r.reserved());
  }

  function stopRun(r: Run, why: string, keepWorktrees = false) {
    const inflight = [...r.active.values()].map((a) => a.promise);
    for (const a of r.active.values()) {
      a.reason = 'stop';
      a.abort.abort();
      void d.cancelTurn(turnKey(a.sid, a.attempt)).catch(() => {});
    }
    r.state.status = 'stopped';
    r.state.reason = why;
    r.state.questions = {};
    for (const [k, resolve] of r.waiters) {
      resolve(undefined);
      r.waiters.delete(k);
    }
    save(r, { t: 'status', status: 'stopped', reason: why });
    if (!keepWorktrees && !d.loadPlan)
      void Promise.allSettled(inflight)
        .then(() => releaseRun(r.folder, r.state.repo))
        .catch(() => {});
  }

  async function act(
    id: string,
    who: string | Actor,
    action: 'continue' | 'stop' | 'rewrite',
    why: string,
    opts?: { keepWorktrees?: boolean }
  ): Promise<ExpeditionView | { issues: string[] }> {
    allowed();
    const actor: Actor = typeof who === 'string' ? { t: 'buddy', id: who } : who;
    const r = get(id);
    if (actor.t === 'buddy' && r.state.contract.leader !== `buddy:${actor.id}`)
      throw new Error('Only the manager may act');
    if (r.state.status === 'stopped') throw new Error('Expedition is finished');
    if (action === 'stop') {
      stopRun(r, why, opts?.keepWorktrees);
      return viewOfState(r.state, r.reserved());
    }
    if (action === 'rewrite') {
      const live = path.join(r.folder, 'plan.expedition.ts');
      const source = fs.readFileSync(live, 'utf8');
      const nextVersion = r.version + 1;
      const nextFile = path.join(r.folder, 'plans', `v${nextVersion}.expedition.ts`);
      fs.writeFileSync(nextFile, source);
      try {
        const wf = await load(nextFile);
        const nextContract = normalizeContract(wf, r.state.repo);
        if (
          actor.t === 'buddy' &&
          (nextContract.budget.usd !== r.state.contract.budget.usd ||
            nextContract.repo !== r.state.contract.repo)
        )
          return { issues: ['Budget and repository stay fixed on a Buddy rewrite.'] };
        r.state.contract = nextContract;
      } catch (e) {
        fs.rmSync(nextFile, { force: true });
        return { issues: [String(e)] };
      }
      r.state.versions.push(nextVersion);
      r.state.status = 'running';
      r.state.reason = why;
      save(r, { t: 'rewrite', version: nextVersion, why });
      void evaluate(r);
      return viewOfState(r.state, r.reserved());
    }
    r.state.status = 'running';
    r.state.reason = why;
    save(r, { t: 'continue', why });
    void evaluate(r);
    return viewOfState(r.state, r.reserved());
  }

  function answer(id: string, key: string, value: unknown): ExpeditionView {
    allowed();
    const r = get(id);
    const q = r.state.questions[key];
    if (r.state.status === 'stopped') throw new Error('Expedition is finished');
    if (!q || (q.kind === 'confirm' ? typeof value !== 'boolean' : typeof value !== 'string'))
      throw new Error('Invalid or closed owner question');
    delete r.state.questions[key];
    r.state.answers[key] = value;
    save(r, { t: 'answer', key, value });
    r.waiters.get(key)?.(value);
    r.waiters.delete(key);
    return viewOfState(r.state, r.reserved());
  }

  async function applyInbox(id: string, cmd: InboxCommand): Promise<InboxReply> {
    try {
      const out = await (() => {
        switch (cmd.do) {
          case 'abort':
            return abortStep(id, cmd.key, 'owner', cmd.why);
          case 'answer':
            return answer(id, cmd.key, cmd.value);
          case 'rewrite':
            return act(id, { t: 'owner' }, 'rewrite', cmd.why);
          case 'continue':
            return act(id, { t: 'owner' }, 'continue', cmd.why);
          case 'stop':
            return act(id, { t: 'owner' }, 'stop', cmd.why, { keepWorktrees: cmd.keepWorktrees });
        }
      })();
      return 'issues' in out
        ? { id: cmd.id, ok: false, error: out.issues.join('\n') }
        : { id: cmd.id, ok: true, view: out };
    } catch (e) {
      return { id: cmd.id, ok: false, error: String(e) };
    }
  }

  function watchInbox(id: string): () => void {
    const r = get(id);
    const inbox = path.join(r.folder, 'inbox'),
      outbox = path.join(r.folder, 'outbox');
    fs.mkdirSync(inbox, { recursive: true, mode: 0o700 });
    fs.mkdirSync(outbox, { recursive: true, mode: 0o700 });
    let busy = false,
      again = false,
      stopped = false;
    const drain = () => {
      if (stopped) return;
      if (busy) {
        again = true;
        return;
      }
      busy = true;
      void (async () => {
        do {
          again = false;
          for (const name of fs
            .readdirSync(inbox)
            .filter((n) => n.endsWith('.json'))
            .sort()) {
            const f = path.join(inbox, name);
            const raw = readJson<InboxCommand>(f);
            if (!raw) continue;
            writeJson(path.join(outbox, `${raw.id}.json`), await applyInbox(id, raw));
            fs.rmSync(f, { force: true });
          }
        } while (again && !stopped);
      })().finally(() => {
        busy = false;
      });
    };
    const w = fs.watch(inbox, drain);
    const poll = setInterval(drain, 500);
    drain();
    const stop = () => {
      stopped = true;
      w.close();
      clearInterval(poll);
      watchers.delete(stop);
    };
    watchers.add(stop);
    return stop;
  }

  return {
    allowed,
    view: (id: string) => {
      const r = get(id);
      return viewOfState(r.state, r.reserved());
    },
    graph: (id: string) => graphOfState(get(id).state),
    rows: () => [...runs.values()].map((r) => viewOfState(r.state, r.reserved())),
    async discussion(id: string) {
      allowed();
      const r = get(id);
      if (r.state.discussion) return r.state.discussion;
      if (!d.openDiscussion) throw new Error('Expedition discussions are unavailable');
      const buddy = r.state.contract.leader.slice(6);
      const thread = await d.openDiscussion(id, r.state.workspaceId, buddy, r.folder);
      r.state.discussion = thread;
      save(r, { t: 'discussion', thread });
      return thread;
    },
    async boot(onlyId?: string) {
      if (!fs.existsSync(d.root)) return;
      const ids = onlyId ? [onlyId] : fs.readdirSync(d.root);
      for (const id of ids) {
        const folder = path.join(d.root, id);
        const state = readState(folder);
        if (!state) continue;
        const r = new Run(folder, state);
        runs.set(id, r);
        if (d.gate.t === 'enabled' && !['met', 'stopped'].includes(state.status)) void evaluate(r);
      }
    },
    async launch(
      p: Omit<ExpeditionProposal, 'preview' | 'workspaceId'> & {
        id?: string;
        workspaceId?: string;
        repo?: string;
        preview?: ExpeditionProposal['preview'];
      }
    ) {
      allowed();
      const source = p.source ?? fs.readFileSync(p.file, 'utf8');
      if (hash(source) !== p.hash) throw new Error('Plan changed; propose again');
      const id = p.id ?? randomUUID();
      const folder = path.join(d.root, id);
      if (fs.existsSync(path.join(folder, 'state.json')))
        throw new Error(`Expedition ${id} already exists`);
      fs.mkdirSync(path.join(folder, 'plans'), { recursive: true, mode: 0o700 });
      const v1 = path.join(folder, 'plans/v1.expedition.ts');
      fs.writeFileSync(path.join(folder, 'plan.expedition.ts'), source);
      fs.writeFileSync(v1, source);
      let contract: Contract, repo: string, base: { commit: string; line: string };
      try {
        const wf = await load(v1);
        contract = normalizeContract(wf, p.repo ?? path.dirname(p.file));
        repo = contract.repo.replace(/^~(?=\/)/, os.homedir());
        base = p.preview?.start ?? (await resolveBase(repo, contract.base));
      } catch (e) {
        fs.rmSync(folder, { recursive: true, force: true });
        throw e;
      }
      const r = new Run(folder, {
        id,
        workspaceId: p.workspaceId ?? 'local',
        contract,
        repo,
        base: base.commit,
        baseLine: base.line,
        at: now(),
        versions: [1],
        status: 'running',
        spend: 0,
        steps: {},
        questions: {},
        answers: {},
      });
      runs.set(id, r);
      save(r, { t: 'launch', base: base.commit, baseLine: base.line });
      void evaluate(r);
      return viewOfState(r.state, r.reserved());
    },
    answer,
    act,
    abort: abortStep,
    applyInbox,
    watchInbox,
    waitDone: async (id: string) => {
      const r = get(id);
      while (r.evalPromise) {
        const cur = r.evalPromise;
        await cur;
        if (r.evalPromise === cur && ['met', 'stopped'].includes(r.state.status)) break;
        if (r.evalPromise === cur) break;
      }
      await Promise.allSettled([...r.active.values()].map((a) => a.promise));
      return viewOfState(r.state, r.reserved());
    },
    async close() {
      closed = true;
      for (const stop of [...watchers]) stop();
      for (const r of runs.values()) {
        for (const a of r.active.values()) a.abort.abort();
        for (const [, resolve] of r.waiters) resolve(undefined);
        r.waiters.clear();
      }
    },
  };
}
export type Expeditions = ReturnType<typeof createExpeditions>;
