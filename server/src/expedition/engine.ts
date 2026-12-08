import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ExpeditionProposal, ExpeditionQuestion, ExpeditionView } from '@unleashd/shared';
import { z } from 'zod';
import { pinFile, renderCallText, resolveCall } from './briefs';
import { execute, releaseRun, verdict } from './call';
import { resolveBase } from './cambium';
import { runPlan } from './child';
import {
  RunState,
  answered,
  capOf,
  defaultCap,
  foldEntries,
  foldEntry,
  graphOf,
  hash,
  sidOf,
  totals,
  turnKey,
  viewOf,
} from './fold';
import { gates } from './gates';
import { checkPoliteness, isAbortError, memoryLocks } from './locks';
import { labelled } from './ports';
import { createBeatWriter, readAllBeats, readBeat } from './telemetry';
import type {
  Actor,
  Call,
  CallDeps,
  Contract,
  Entry,
  ExecuteAt,
  GatesFn,
  InboxCommand,
  InboxReply,
  Open,
  PlanChild,
  Ports,
  Receipt,
  Revision,
  RunPlanFn,
} from './types';

export { foldEntries, graphOf, hash, turnKey, viewOf } from './fold';

// A Buddy manager can propose these terms; only the owner-answer route accepts them.
const revisable = ['goal', 'rules', 'done', 'autoApply'] as const;
// The owner may revise anything but where the run lives and who leads it.
const ownerFixed = new Set(['repo', 'base', 'leader']);

// Thrown by abort() when no single active step has the key: the step settled first (I5), never
// existed, or is a question. Typed so reflect and the inbox can tell it from a real failure.
export class StepNotActiveError extends Error {
  override name = 'StepNotActiveError';
  readonly status = 409;
}

const REFLECT_OUTPUT = {
  type: 'object',
  properties: { abort: { type: 'array', items: { type: 'string' } }, escalate: { type: 'string' } },
  required: ['abort'],
  additionalProperties: false,
};
const REFLECT_BRIEF =
  'You watch an expedition while it runs. INPUTS.item lists each active step with its attempt and latest telemetry (phase, tokens, tool calls, last activity, all timed in ms since epoch beside INPUTS.item.at). List in `abort` only the keys of steps that are stuck, looping or no longer useful. Set `escalate` only when the owner must decide something.';

const inboxId = z.string().regex(/^[\w.-]+$/);
const InboxCommandSchema = z.discriminatedUnion('do', [
  z.object({ id: inboxId, do: z.literal('abort'), key: z.string(), why: z.string() }).strict(),
  z
    .object({
      id: inboxId,
      do: z.literal('answer'),
      key: z.string(),
      value: z.union([z.string(), z.boolean()]),
    })
    .strict(),
  z.object({ id: inboxId, do: z.literal('rewrite'), why: z.string() }).strict(),
  z.object({ id: inboxId, do: z.literal('continue'), why: z.string() }).strict(),
  z
    .object({
      id: inboxId,
      do: z.literal('stop'),
      why: z.string(),
      keepWorktrees: z.boolean().optional(),
    })
    .strict(),
]);

type Reason = 'abort' | 'rewrite' | 'stop';
// One live step, keyed by sid for its whole life: retries change only `attempt` (T3).
type Active = {
  // The call as hashed (files resolved to pins), and as the plan wrote it (for the prompt text).
  call: Call;
  raw: Call;
  h: string;
  sid: string;
  // Plan version whose pins resolve its files; undefined for engine-owned calls.
  version?: number;
  attempt: number;
  abort: AbortController;
  reason?: Reason;
  done: Promise<Receipt>;
};
class Run {
  readonly active = new Map<string, Active>();
  readonly waiters = new Map<string, (v: unknown) => void>();
  child?: PlanChild;
  reflectTimer?: NodeJS.Timeout;
  constructor(
    readonly state: RunState,
    // Passed to gates on rewrites. Not in the log: a booted app host is strict, a CLI host is not.
    readonly strict: boolean,
    // False only after boot: the first true quiescence drops open starts nobody re-claimed.
    public quiescentSweepDone: boolean
  ) {}
  get id() {
    return this.state.id;
  }
  get folder() {
    return this.state.folder;
  }
}
type Settled =
  | { t: 'final'; receipt: Receipt; ownerStop?: boolean }
  | { t: 'retry'; delay: number };

const cancelled = (sid: string): Receipt => ({
  cost: 0,
  result: { t: 'cancelled', partial: { id: sid } },
});
const attemptField = (n: number) => (n > 1 ? { attempt: n } : {});
// Resolves early, never rejects, when the signal aborts; callers re-check the signal.
const sleep = (ms: number, signal: AbortSignal, label: string) =>
  new Promise<void>((resolve) => {
    if (signal.aborted) return resolve();
    const done = () => {
      clearTimeout(timer);
      signal.removeEventListener('abort', done);
      resolve();
    };
    const timer = setTimeout(labelled(label, done), ms);
    signal.addEventListener('abort', done, { once: true });
  });

export function createExpeditions(
  d: Ports & {
    // Retry backoff after attempt n. Default min(30 s * 2^(n-1), 5 min); tests shorten it.
    backoffMs?: (attempt: number) => number;
  }
) {
  const now = d.now ?? Date.now;
  const locks = d.locks ?? memoryLocks();
  // Machine politeness gates real hosts (those using flockLocks); in-memory test hosts admit immediately.
  const politeness = d.politeness ?? (d.locks ? checkPoliteness : () => Promise.resolve(true));
  const plans: { run: RunPlanFn; gates: GatesFn } = d.plans ?? { run: runPlan, gates };
  const backoff = d.backoffMs ?? ((n: number) => Math.min(30_000 * 2 ** (n - 1), 300_000));
  const runs = new Map<string, Run>();
  const watchers = new Set<() => void>();
  let closed = false;

  const allowed = () => {
    if (d.gate.t === 'disabled') throw Object.assign(new Error(d.gate.reason), { status: 503 });
  };
  const get = (id: string) => {
    const run = runs.get(id);
    if (!run) throw new Error(`No expedition ${id}`);
    return run;
  };
  // Pattern: one-write-path (docs/patterns.md#one-write-path)
  const append = (r: Run, e: Entry) => {
    allowed();
    fs.appendFileSync(path.join(r.folder, 'log.jsonl'), `${JSON.stringify(e)}\n`, { mode: 0o600 });
    foldEntry(r.state, e);
  };
  const latest = (r: Run) => r.state.versions.at(-1)!;
  const deadline = (r: Run) => r.state.launch.at + r.state.launch.contract.budget.hours * 3_600_000;
  const leaderBuddy = (r: Run) => {
    const { leader } = r.state.launch.contract;
    return leader.startsWith('buddy:') ? leader.slice(6) : undefined;
  };
  const view = (id: string): ExpeditionView => viewOf(get(id).state);
  const warn = (what: string) => (error: unknown) =>
    console.warn(`[expedition] ${what}: ${String(error)}`);

  // The first reference to a file by plan version v pins the live file for all of v.
  const pinner = (r: Run, version: number) => (file: string) => {
    const known = r.state.pins.get(`${version}\n${file}`);
    if (known) return known;
    const { sha } = pinFile(r.state.launch.repo, r.folder, file);
    append(r, { t: 'pin', version, path: file, sha });
    return sha;
  };

  async function question(
    r: Run,
    key: string,
    question: string,
    kind: ExpeditionQuestion['kind']
  ): Promise<unknown> {
    const done = r.state.answers.get(key);
    if (done) return done.value;
    if (!r.state.questions.has(key)) append(r, { t: 'question', key, question, kind });
    const waiting = new Promise((resolve) => r.waiters.set(key, resolve));
    if (kind === 'manager') {
      append(r, { t: 'status', status: 'held', reason: question });
      // T6: an owner-led run has nobody to wake and books no wake cost.
      const buddy = leaderBuddy(r);
      if (!buddy || !d.wake) return waiting;
      if (!r.state.wakes.has(key)) {
        const cost = (r.state.launch.contract.leaderWake ?? defaultCap(r.state.launch.contract))
          .usd;
        const { spend, reserved } = totals(r.state);
        if (spend + reserved + cost > r.state.launch.contract.budget.usd) return waiting;
        append(r, { t: 'wake', key, cost });
      }
      try {
        await d.wake(r.id, buddy, question, r.folder, key);
      } catch (error) {
        // Keep this run actionable if delivery fails during recovery. Other runs must still boot.
        append(r, {
          t: 'status',
          status: 'held',
          reason: `Could not notify the expedition manager: ${String(error)}`,
        });
      }
    }
    return waiting;
  }

  // Start: claim synchronously (no await before `active.set`), so a re-issued call joins.
  function step(r: Run, raw: Call, version?: number): Promise<Receipt> {
    const call = version === undefined ? raw : resolveCall(raw, pinner(r, version));
    const h = hash(call),
      sid = sidOf(r.id, call, h);
    const slot = r.state.steps.get(h);
    if (answered(slot)) return Promise.resolve(slot.receipt);
    const live = r.active.get(sid);
    if (live) return live.done;
    // I10: nothing starts after stop.
    if (r.state.status.status === 'stopped') return Promise.resolve(cancelled(sid));
    let attempt: number;
    if (slot && !slot.receipt) {
      // Boot: an open log start with no live work. Re-run it under the same turn key, so run-turn
      // adopts the turn or returns its settled outcome. Its reservation is already booked.
      attempt = slot.attempt;
    } else {
      attempt = (slot?.attempt ?? 0) + 1;
      const contract = r.state.launch.contract;
      const cap = capOf(call, contract);
      if (!Number.isFinite(cap) || cap < 0) throw new Error('Invalid step cap');
      const { spend, reserved } = totals(r.state);
      if (spend + reserved + cap > contract.budget.usd + 1e-9) {
        const receipt: Receipt = { cost: 0, result: { t: 'refused', reason: 'budget' } };
        append(r, { t: 'start', call: { ...call, usd: 0 }, hash: h, ...attemptField(attempt) });
        append(r, { t: 'result', key: call.key, hash: h, receipt, ...attemptField(attempt) });
        return Promise.resolve(receipt);
      }
      append(r, { t: 'start', call, hash: h, ...attemptField(attempt) });
    }
    const a: Active = {
      call,
      raw,
      h,
      sid,
      version,
      attempt,
      abort: new AbortController(),
      done: undefined as never,
    };
    r.active.set(sid, a);
    a.done = drive(r, a).finally(() => {
      if (r.active.get(sid) === a) r.active.delete(sid);
    });
    return a.done;
  }

  async function drive(r: Run, a: Active): Promise<Receipt> {
    for (;;) {
      const settled = settle(r, a, await run(r, a));
      if (settled.t === 'retry') {
        await sleep(settled.delay, a.abort.signal, 'expedition-retry');
        continue;
      }
      // Owner Stop holds even a .try call; abort, rewrite and stop all set a reason first.
      // Guard: expedition-backend owner Stop never starts the next step.
      if (settled.ownerStop) {
        await r.child?.kill();
        void hold(r, `Step ${a.call.key} cancelled by owner Stop`);
      }
      return settled.receipt;
    }
  }

  // One attempt. Never throws: every outcome is a receipt for the settle table.
  async function run(r: Run, a: Active): Promise<Receipt> {
    const { call, sid } = a,
      signal = a.abort.signal,
      n = a.attempt;
    if (call.t === 'question') {
      const out = await question(r, call.key, call.question, call.kind);
      if (signal.aborted && !r.state.answers.has(call.key)) return cancelled(sid);
      return { cost: 0, result: { t: 'passed', out, ref: { id: sid } } };
    }
    const { launch } = r.state,
      { contract } = launch;
    if (now() > deadline(r)) return { cost: 0, result: { t: 'refused', reason: 'deadline' } };
    const beat = createBeatWriter(r.folder, sid);
    let admitted = false;
    try {
      const text =
        a.raw.t === 'question'
          ? undefined
          : renderCallText(a.raw, launch.repo, r.folder, (file) =>
              r.state.pins.get(`${a.version ?? latest(r)}\n${file}`)
            );
      beat({ at: now(), phase: 'queued' });
      // Every wait before admission is abortable and costs nothing when aborted (T4).
      while (!signal.aborted && !(await politeness()))
        await sleep(5000, signal, 'expedition-politeness');
      if (signal.aborted) return cancelled(sid);
      const release = await locks.acquire(call.needs, contract.pools, signal);
      try {
        const deps: CallDeps = {
          resolve: d.resolve,
          cancelTurn: d.cancelTurn,
          runTurn: async (request, onBeat) => {
            // The harness slot is taken per turn, after the step's resources (reservation first).
            const slot = await locks.acquire([request.provider], contract.pools, signal);
            try {
              if (signal.aborted) throw Object.assign(new Error('aborted'), { name: 'AbortError' });
              admitted = true;
              const sink = onBeat ?? beat;
              sink({ at: now(), phase: 'running' });
              return await d.runTurn(request, sink);
            } finally {
              slot();
            }
          },
        };
        // execute derives each attempt's run-turn key, work dir and branch as turnKey(token, attempt)
        // (T14, T16); ref.id stays the sid.
        const at: ExecuteAt = {
          token: sid,
          attempt: n,
          folder: r.folder,
          repo: launch.repo,
          base: launch.base,
          contract,
          signal,
          text,
          beat,
        };
        return await execute(deps, call, at);
      } finally {
        release();
      }
    } catch (error) {
      // T4: a step aborted before any turn was admitted never ran; it costs nothing. The cap is
      // booked only when a turn ran and its price is unknown.
      if (!admitted && (signal.aborted || isAbortError(error))) return cancelled(sid);
      return {
        cost: admitted ? capOf(call, contract) : 0,
        result: { t: 'errored', why: String(error) },
      };
    }
  }

  // The settle table (§3.4). Synchronous: each row's appends happen with no await between them,
  // and exactly one result is appended per (hash, attempt) (I5).
  function settle(r: Run, a: Active, R: Receipt): Settled {
    const { call, h, sid } = a,
      n = a.attempt;
    const result = (receipt: Receipt, open?: Open): Settled & { t: 'final' } => {
      append(r, {
        t: 'result',
        key: call.key,
        hash: h,
        receipt,
        ...attemptField(n),
        ...(open ? { open } : {}),
      });
      return { t: 'final', receipt };
    };
    const t = R.result.t;
    // A real answer that beat a cancel is kept.
    if (t === 'passed' || t === 'failed' || t === 'refused') return result(R);
    if (a.reason === 'abort')
      return result(t === 'cancelled' ? R : { ...R, result: cancelled(sid).result });
    // T7: dropped work is booked and released, never memoized: restoring the step re-runs it.
    if (a.reason === 'rewrite' || a.reason === 'stop') return result(R, 'dropped');
    // T5: only an owner Stop in the app cancels a turn whose signal we did not abort.
    if (t === 'cancelled') return { ...result(R), ownerStop: !a.abort.signal.aborted };
    let why: string | undefined;
    if (R.retry) {
      const contract = r.state.launch.contract;
      if (
        n <= (call.retries ?? 0) &&
        now() < deadline(r) &&
        r.state.status.status !== 'stopped' &&
        !a.abort.signal.aborted
      ) {
        // After this result the slot books R.cost and reserves its cap again for attempt n + 1.
        const { spend, reserved } = totals(r.state);
        if (spend + reserved + R.cost <= contract.budget.usd + 1e-9) {
          result(R, 'retry');
          a.attempt = n + 1;
          append(r, { t: 'start', call, hash: h, attempt: n + 1 });
          return { t: 'retry', delay: backoff(n) };
        }
        why = 'retry refused: budget';
      }
      // A transport outage is never memoized: the next evaluation restarts the step.
      if (R.retry === 'transport') {
        const prior = R.why ?? ('why' in R.result ? R.result.why : undefined);
        return result(why ? { ...R, why: prior ? `${prior}; ${why}` : why } : R, 'transient');
      }
    }
    return result(R);
  }

  // The orphan sweep (boot step 4), at the first true quiescence only (T8).
  function sweep(r: Run) {
    if (r.quiescentSweepDone) return;
    r.quiescentSweepDone = true;
    const claimed = new Set([...r.active.values()].map((a) => a.h));
    for (const [h, slot] of r.state.steps) {
      if (slot.receipt || claimed.has(h)) continue;
      const sid = sidOf(r.id, slot.call, h);
      if (slot.call.t !== 'question')
        void d.cancelTurn(turnKey(sid, slot.attempt)).catch(warn('orphan cancel'));
      append(r, {
        t: 'result',
        key: slot.call.key,
        hash: h,
        receipt: cancelled(sid),
        ...attemptField(slot.attempt),
        open: 'dropped',
      });
    }
  }

  function evaluate(r: Run) {
    const version = latest(r);
    // Seqs the host has not answered: `waiting` on only these is real quiescence (T8).
    const unanswered = new Set<number>();
    r.child = plans.run(path.join(r.folder, 'plans', `v${version}.expedition.ts`), (m, reply) => {
      // T11: a retired child's messages are dropped.
      if (latest(r) !== version || r.state.status.status === 'stopped') return;
      switch (m.t) {
        case 'contract':
          break;
        case 'waiting':
          if (m.on.length > 0 && m.on.every((seq) => unanswered.has(seq))) sweep(r);
          break;
        case 'call': {
          // Reply settled/refused calls synchronously without adding to `unanswered`: the child
          // unrefs its IPC channel immediately after sending a call, so `waiting` can arrive on
          // the same read tick before a microtask `.then` removes the seq, firing orphan sweep
          // mid-replay and cancelling an adopted step (T8). Guard: expedition-backend count('slow')===1.
          let pending: Promise<Receipt>;
          let settledNow: Receipt | undefined;
          try {
            const resolved = resolveCall(m.call, pinner(r, version));
            const prev = r.state.steps.get(hash(resolved));
            if (answered(prev)) {
              settledNow = prev.receipt;
              pending = Promise.resolve(settledNow);
            } else {
              pending = step(r, m.call, version);
              const after = r.state.steps.get(hash(resolved));
              if (answered(after)) settledNow = after.receipt;
            }
          } catch (error) {
            settledNow = { cost: 0, result: { t: 'errored', why: String(error) } };
            pending = Promise.resolve(settledNow);
          }
          if (settledNow) {
            reply(settledNow.result);
            break;
          }
          unanswered.add(m.seq);
          void pending.then((x) => {
            unanswered.delete(m.seq);
            reply(x.result);
          });
          break;
        }
        case 'end':
          void finish(r, m.result, version).catch((error) => {
            if (latest(r) === version) return hold(r, String(error));
          });
          break;
        case 'error':
          sweep(r);
          void hold(r, m.why);
          break;
      }
    });
  }

  async function hold(r: Run, why: string) {
    append(r, { t: 'status', status: 'held', reason: why });
    await question(r, `failure/${hash(why)}`, why, 'manager');
  }

  async function finish(
    r: Run,
    result: { out: unknown; ref: { commit?: string } },
    version: number
  ) {
    const current = () => latest(r) === version && r.state.status.status !== 'stopped';
    const c = r.state.launch.contract;
    for (const [i, done] of c.done.entries()) {
      if ('owner' in done) {
        const pending = question(
          r,
          `done/${i}/${hash(result)}`,
          `${done.owner}\nCandidate: ${JSON.stringify(result)}`,
          'confirm'
        );
        sweep(r);
        const accepted = await pending;
        if (!current()) return;
        if (!accepted) return hold(r, `Owner declined: ${done.owner}`);
      } else {
        const call: Call = {
          key: `done/${i}`,
          usd: 0,
          minutes: (c.doneReview ?? defaultCap(c)).minutes,
          needs: [],
          inputs: { on: result as never, reads: [result as never] },
          output: null,
          ...('check' in done
            ? ({ t: 'command', command: done.check } as const)
            : ({
                t: 'agent',
                by: done.by,
                brief: `Review and quote the supplied work. ${done.review}`,
                reads: [],
                checkout: false,
                web: false,
                output: verdict,
                usd: (c.doneReview ?? defaultCap(c)).usd,
              } as const)),
        };
        if (!current()) return;
        const pending = step(r, call);
        sweep(r);
        const receipt = await pending;
        if (!current()) return;
        if (
          receipt.result.t !== 'passed' ||
          ('review' in done && (receipt.result.out as { verdict: string }).verdict !== 'yes')
        )
          return hold(r, `Done criterion ${i} failed: ${JSON.stringify(receipt.result)}`);
      }
    }
    sweep(r);
    append(r, { t: 'status', status: 'met' });
    scheduleReflect(r);
  }

  const pinsFile = (r: Run, sourceHash: string) =>
    path.join(r.folder, 'plans', `${sourceHash}.pins.json`);
  function install(
    r: Run,
    revision: Revision,
    source: string,
    consent: { approval?: string; owner?: boolean },
    pins?: Record<string, string>
  ) {
    const { approval } = consent;
    if (
      revision.from !== latest(r) ||
      r.state.status.status === 'stopped' ||
      (r.state.status.status === 'met' && !(revision.reopen && (approval || consent.owner)))
    )
      throw new Error('This revision is stale');
    if (revision.reopen && now() >= deadline(r))
      throw new Error('The original expedition deadline has passed');
    if (hash(source) !== revision.hash)
      throw new Error('Revision source does not match its approval');
    const version = revision.from + 1;
    fs.writeFileSync(path.join(r.folder, 'plans', `v${version}.expedition.ts`), source);
    // T3: keep holds sids; a kept step keeps the SAME controller and promise.
    const keep = new Set(revision.keep);
    for (const a of r.active.values())
      if (!keep.has(a.sid)) {
        a.reason = 'rewrite';
        a.abort.abort();
      }
    const droppedQuestions = new Set<string>();
    for (const [h, { call, receipt }] of r.state.steps)
      if (call.t === 'question' && !receipt && !keep.has(sidOf(r.id, call, h)))
        droppedQuestions.add(call.key);
    const retire = [...r.state.questions.values()]
      .filter(
        (q) =>
          q.revision ||
          q.kind === 'manager' ||
          q.key.startsWith('done/') ||
          q.key.startsWith('rewrite/') ||
          droppedQuestions.has(q.key)
      )
      .map((q) => q.key);
    // Commit the accepted terms, retired prompts, pins and version together. A crash replays this file.
    append(r, {
      t: 'plan',
      version,
      hash: revision.hash,
      revision,
      retire,
      approval,
      ...(pins && Object.keys(pins).length ? { pins } : {}),
    });
    void r.child?.kill();
    for (const key of retire) {
      r.waiters.get(key)?.(r.state.answers.get(key)?.value);
      r.waiters.delete(key);
    }
    evaluate(r);
    scheduleReflect(r);
    return viewOf(r.state);
  }

  async function rewrite(r: Run, actor: Actor, why: string, reopen: boolean) {
    const id = r.id,
      from = latest(r);
    const file = path.join(r.folder, 'plan.expedition.ts'),
      source = fs.readFileSync(file, 'utf8');
    const open = new Set(
      viewOf(r.state)
        .questions.filter((q) => q.kind === 'manager')
        .map((q) => q.key)
    );
    // The dry run reads the live tree, exactly as the version it previews will pin it.
    const pin = (p: string) => pinFile(r.state.launch.repo, r.folder, p).sha;
    const checked = await plans.gates(
      file,
      (c) => {
        const slot = r.state.steps.get(hash(resolveCall(c, pin)));
        if (answered(slot)) return slot.receipt.result;
        return c.t === 'question' && c.kind === 'manager' && open.has(c.key)
          ? { t: 'passed', out: why, ref: { id: hash(c) } }
          : undefined;
      },
      source,
      { repo: r.state.launch.repo, strict: r.strict, runFolder: r.folder }
    );
    const original = r.state.launch.contract;
    const next = checked.contract;
    const mutable = (k: string) =>
      actor.t === 'owner' ? !ownerFixed.has(k) : (revisable as readonly string[]).includes(k);
    if (
      Object.keys(original)
        .concat(Object.keys(next))
        .some(
          (k) =>
            !mutable(k) &&
            hash([original[k as keyof Contract]]) !== hash([next[k as keyof Contract]])
        )
    )
      return {
        issues: [
          actor.t === 'owner'
            ? 'The owner contract changed its repo, base or leader. Launch a new expedition for those.'
            : 'The owner contract changed outside goal, rules, done or autoApply. Keep the original budget, deadline, repository and manager.',
        ],
      };
    const statusAfterGates = r.state.status.status;
    if (
      fs.readFileSync(file, 'utf8') !== source ||
      from !== latest(r) ||
      (statusAfterGates === 'met') !== reopen ||
      statusAfterGates === 'stopped'
    )
      return { issues: ['Plan or run changed during gates'] };
    const revision: Revision = {
      from,
      reopen,
      hash: hash(source),
      why,
      contract: next,
      keep: checked.calls.map((c) => {
        const resolved = resolveCall(c, pin);
        return sidOf(id, resolved, hash(resolved));
      }),
    };
    // The owner's own command is the consent: no confirm question.
    if (actor.t === 'owner') return install(r, revision, source, { owner: true }, checked.pins);
    const extra = checked.preview.costUsd;
    const changed = revisable.filter((k) => hash(original[k]) !== hash(next[k]));
    if (reopen || changed.length || extra > original.autoApply.usd) {
      const key = `rewrite/${from}/${reopen ? 'follow-up/' : ''}${revision.hash}`;
      if (r.state.answers.get(key)?.value === false)
        return { issues: ['Owner declined this rewrite'] };
      if (!r.state.questions.has(key)) {
        const v = viewOf(r.state);
        const differences = changed.map((k) =>
          k === 'goal'
            ? `Revised goal\n${next.goal}`
            : `${k}: ${JSON.stringify(original[k])} → ${JSON.stringify(next[k])}`
        );
        const prompt = [
          `${reopen ? 'Reopen this completed expedition for a follow-up?' : 'Revise this expedition in place?'} ${why}`,
          `Next steps: ${checked.calls.map((c) => c.key).join(', ') || 'none'}. Up to $${extra} within the existing $${v.budget.usd} ceiling ($${v.spend} booked, $${v.reserved} reserved).`,
          ...differences,
        ].join('\n');
        fs.writeFileSync(path.join(r.folder, 'plans', `${revision.hash}.ts`), source);
        // Revision has no pins field: the approved dry run's pins wait beside its source.
        if (checked.pins && Object.keys(checked.pins).length)
          fs.writeFileSync(pinsFile(r, revision.hash), JSON.stringify(checked.pins));
        append(r, { t: 'question', key, kind: 'confirm', question: prompt, revision });
      }
      return viewOf(r.state);
    }
    return install(r, revision, source, {}, checked.pins);
  }

  function stop(r: Run, why: string, keepWorktrees = false) {
    const inflight = [...r.active.values()].map((a) => a.done);
    for (const a of r.active.values()) {
      a.reason = 'stop';
      a.abort.abort();
    }
    append(r, { t: 'status', status: 'stopped', reason: why });
    // Waiting questions settle as dropped instead of pending forever (I9).
    for (const [key, resolve] of r.waiters) {
      resolve(undefined);
      r.waiters.delete(key);
    }
    clearTimeout(r.reflectTimer);
    if (!keepWorktrees && !d.plans) {
      void Promise.allSettled(inflight)
        .then(() => releaseRun(r.folder, r.state.launch.repo))
        .catch(warn('release'));
    }
  }

  function answer(id: string, key: string, value: unknown) {
    allowed();
    const r = get(id),
      q = r.state.questions.get(key);
    if (
      r.state.status.status === 'stopped' ||
      (r.state.status.status === 'met' && !q?.revision?.reopen)
    )
      throw new Error('Expedition is finished');
    if (
      !q ||
      q.kind === 'manager' ||
      (q.kind === 'confirm' ? typeof value !== 'boolean' : typeof value !== 'string')
    )
      throw new Error('Invalid or closed owner question');
    if (q.revision && value === true) {
      const pins = pinsFile(r, q.revision.hash);
      return install(
        r,
        q.revision,
        fs.readFileSync(path.join(r.folder, 'plans', `${q.revision.hash}.ts`), 'utf8'),
        { approval: key },
        fs.existsSync(pins) ? JSON.parse(fs.readFileSync(pins, 'utf8')) : undefined
      );
    }
    append(r, { t: 'answer', key, value });
    r.waiters.get(key)?.(value);
    r.waiters.delete(key);
    return viewOf(r.state);
  }

  async function act(
    id: string,
    who: string | Actor,
    action: 'continue' | 'stop' | 'rewrite',
    why: string,
    options?: { keepWorktrees?: boolean }
  ) {
    allowed();
    const actor: Actor = typeof who === 'string' ? { t: 'buddy', id: who } : who;
    const r = get(id);
    if (actor.t === 'buddy' && r.state.launch.contract.leader !== `buddy:${actor.id}`)
      throw new Error('Only the manager may act');
    const reopen = r.state.status.status === 'met';
    if (r.state.status.status === 'stopped' || (reopen && action !== 'rewrite'))
      throw new Error('Expedition is finished');
    if (reopen && now() >= deadline(r))
      throw new Error('The original expedition deadline has passed');
    if (action === 'rewrite') return rewrite(r, actor, why, reopen);
    // Continuing also replays once; keeping the old child could run two plan loops.
    // Guard: expedition-backend manager actions reuse finished keys.
    await r.child?.kill();
    for (const q of viewOf(r.state).questions.filter((q) => q.kind === 'manager')) {
      append(r, { t: 'answer', key: q.key, value: why });
      r.waiters.get(q.key)?.(why);
      r.waiters.delete(q.key);
    }
    if (action === 'stop') stop(r, why, options?.keepWorktrees);
    else {
      append(r, { t: 'status', status: 'running', reason: why });
      evaluate(r);
      scheduleReflect(r);
    }
    return viewOf(r.state);
  }

  // Surgical: that step only. Never holds the run, kills the child or touches another step (I6).
  function abort(id: string, key: string, by: 'owner' | 'reflect', why: string) {
    allowed();
    const r = get(id);
    if (r.state.status.status === 'stopped') throw new Error('Expedition is finished');
    const matches = [...r.active.values()].filter(
      (a) => a.call.key === key && a.call.t !== 'question' && !r.state.steps.get(a.h)?.receipt
    );
    if (matches.length !== 1) throw new StepNotActiveError(`No single active step ${key}`);
    const a = matches[0]!;
    append(r, { t: 'abort', hash: a.h, attempt: a.attempt, by, why });
    a.reason = 'abort';
    // T5: abort the signal BEFORE cancelling the turn, or the cancel reads as an owner Stop.
    a.abort.abort();
    void d.cancelTurn(turnKey(a.sid, a.attempt)).catch(warn('abort cancel'));
    return viewOf(r.state);
  }

  // Reflect: an engine-owned step that reads the live telemetry and may abort unproductive steps.
  function scheduleReflect(r: Run) {
    clearTimeout(r.reflectTimer);
    r.reflectTimer = undefined;
    const cfg = r.state.launch.contract.reflect;
    if (!cfg || closed || ['met', 'stopped'].includes(r.state.status.status)) return;
    r.reflectTimer = setTimeout(
      labelled('expedition-reflect', () => reflect(r)),
      cfg.every * 60_000
    );
    r.reflectTimer.unref();
  }
  function reflect(r: Run) {
    r.reflectTimer = undefined;
    const cfg = r.state.launch.contract.reflect;
    if (closed || !cfg) return;
    const all = [...r.active.values()];
    const watched = all.filter(
      (a) => a.call.t !== 'question' && !a.call.key.startsWith('reflect/')
    );
    if (
      r.state.status.status !== 'running' ||
      !watched.length ||
      all.some((a) => a.call.key.startsWith('reflect/'))
    )
      return scheduleReflect(r);
    const contract = r.state.launch.contract,
      cap = defaultCap(contract);
    const count = [...r.state.steps.values()].filter((s) =>
      s.call.key.startsWith('reflect/')
    ).length;
    const snapshot = {
      at: now(),
      steps: watched.map((a) => {
        const beat = readBeat(r.folder, a.sid);
        return {
          key: a.call.key,
          who: a.call.t === 'agent' ? a.call.by : a.call.t,
          attempt: a.attempt,
          ...(beat ? { beat } : {}),
        };
      }),
    };
    const call: Call = {
      key: `reflect/${count}`,
      usd: cfg.usd ?? cap.usd,
      minutes: cap.minutes,
      needs: [],
      inputs: { item: snapshot },
      output: REFLECT_OUTPUT,
      t: 'agent',
      by: cfg.by,
      brief: cfg.brief ?? REFLECT_BRIEF,
      // Keep reflect's Call folder-independent (relocatable across run copies); call.ts grants
      // `<run>/work` as a read root for reflect/* steps directly.
      reads: [],
      web: false,
      checkout: false,
    };
    let pending: Promise<Receipt>;
    try {
      pending = step(r, call, latest(r));
    } catch (error) {
      warn('reflect')(error);
      return scheduleReflect(r);
    }
    void reflected(r, call.key, pending);
  }
  async function reflected(r: Run, key: string, pending: Promise<Receipt>) {
    const receipt = await pending;
    // Refused by budget, failed or dropped: skip this round.
    if (receipt.result.t === 'passed' && r.state.status.status !== 'stopped') {
      const out = receipt.result.out as { abort: string[]; escalate?: string };
      for (const k of out.abort) {
        if (k.startsWith('reflect/')) continue;
        try {
          abort(r.id, k, 'reflect', `${key} judged it unproductive`);
        } catch (error) {
          if (!(error instanceof StepNotActiveError)) throw error;
        }
      }
      if (out.escalate) void hold(r, out.escalate);
    }
    scheduleReflect(r);
  }

  // Boot recovery (§3.4 crash/boot): (1) finish intended aborts, (2) re-drive engine-owned reflect
  // starts, (3) replay the plan, (4) sweep orphans at its first quiescence.
  function recover(r: Run) {
    for (const [h, slot] of r.state.steps) {
      if (slot.receipt || !slot.aborting) continue;
      const sid = sidOf(r.id, slot.call, h);
      if (slot.call.t !== 'question')
        void d.cancelTurn(turnKey(sid, slot.attempt)).catch(warn('boot abort cancel'));
      append(r, {
        t: 'result',
        key: slot.call.key,
        hash: h,
        receipt: cancelled(sid),
        ...attemptField(slot.attempt),
      });
    }
    if (['met', 'stopped'].includes(r.state.status.status)) {
      // Nothing will re-claim an open start of a finished run.
      sweep(r);
      return;
    }
    for (const slot of [...r.state.steps.values()])
      if (!slot.receipt && slot.call.key.startsWith('reflect/'))
        void reflected(r, slot.call.key, step(r, slot.call));
    evaluate(r);
    scheduleReflect(r);
  }

  async function applyInbox(id: string, cmd: InboxCommand): Promise<InboxReply> {
    const owner: Actor = { t: 'owner' };
    try {
      const out = await (() => {
        switch (cmd.do) {
          case 'abort':
            return abort(id, cmd.key, 'owner', cmd.why);
          case 'answer':
            return answer(id, cmd.key, cmd.value);
          case 'rewrite':
            return act(id, owner, 'rewrite', cmd.why);
          case 'continue':
            return act(id, owner, 'continue', cmd.why);
          case 'stop':
            return act(id, owner, 'stop', cmd.why, { keepWorktrees: cmd.keepWorktrees });
        }
      })();
      if ('issues' in out) return { id: cmd.id, ok: false, error: out.issues.join('\n') };
      return { id: cmd.id, ok: true, view: out };
    } catch (error) {
      return { id: cmd.id, ok: false, error: String(error) };
    }
  }

  // Pattern: one-write-path (docs/patterns.md#one-write-path)
  // CLI commands never append to the log; they drop files here and this runner applies them in
  // filename order. Re-delivery after a crash is harmless: each command is checked against state.
  function watchInbox(id: string): () => void {
    const r = get(id);
    const inbox = path.join(r.folder, 'inbox'),
      outbox = path.join(r.folder, 'outbox');
    fs.mkdirSync(inbox, { recursive: true, mode: 0o700 });
    fs.mkdirSync(outbox, { recursive: true, mode: 0o700 });
    let draining = false,
      again = false,
      stopped = false;
    const reply = (out: InboxReply) => {
      const file = path.join(outbox, `${out.id}.json`),
        tmp = `${file}.${process.pid}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(out), { mode: 0o600 });
      fs.renameSync(tmp, file);
    };
    const drainOnce = async () => {
      for (const name of fs
        .readdirSync(inbox)
        .filter((n) => n.endsWith('.json'))
        .sort()) {
        if (stopped) return;
        const file = path.join(inbox, name);
        let raw: unknown;
        try {
          raw = JSON.parse(fs.readFileSync(file, 'utf8'));
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code === 'ENOENT') continue;
          raw = undefined;
        }
        const parsed = InboxCommandSchema.safeParse(raw);
        const fallbackId = inboxId.safeParse((raw as { id?: unknown } | undefined)?.id);
        reply(
          parsed.success
            ? await applyInbox(id, parsed.data)
            : {
                id: fallbackId.success ? fallbackId.data : name.slice(0, -'.json'.length),
                ok: false,
                error: `Malformed inbox command: ${parsed.error.message}`,
              }
        );
        fs.rmSync(file, { force: true });
      }
    };
    const drain = () => {
      if (stopped) return;
      if (draining) {
        again = true;
        return;
      }
      draining = true;
      void (async () => {
        do {
          again = false;
          await drainOnce();
        } while (again && !stopped);
      })()
        .catch(warn('inbox'))
        .finally(() => {
          draining = false;
        });
    };
    const watcher = fs.watch(inbox, () => drain());
    const poll = setInterval(labelled('expedition-inbox', drain), 1000);
    drain();
    const stopWatching = () => {
      stopped = true;
      watcher.close();
      clearInterval(poll);
      watchers.delete(stopWatching);
    };
    watchers.add(stopWatching);
    return stopWatching;
  }

  return {
    allowed,
    view,
    answer,
    act,
    abort,
    applyInbox,
    watchInbox,
    async discussion(id: string) {
      allowed();
      const r = get(id);
      if (r.state.discussion) return r.state.discussion;
      if (!d.openDiscussion) throw new Error('Expedition discussions are unavailable');
      const buddy = leaderBuddy(r);
      if (!buddy) throw new Error('An owner-led expedition has no manager thread');
      const thread = await d.openDiscussion(id, r.state.launch.workspaceId, buddy, r.folder);
      if (!r.state.discussion) append(r, { t: 'discussion', thread });
      return thread;
    },
    rows: () => [...runs.keys()].map(view),
    // The log's steps plus their live heartbeats (unlike view, it reads beat files).
    graph: (id: string) => {
      const r = get(id);
      return graphOf(r.state, readAllBeats(r.folder));
    },
    async boot() {
      if (!fs.existsSync(d.root)) return;
      for (const id of fs.readdirSync(d.root)) {
        const folder = path.join(d.root, id),
          log = path.join(folder, 'log.jsonl');
        // A launch that failed its gates leaves no log; there is nothing to recover.
        if (!fs.existsSync(log)) continue;
        const entries = fs
          .readFileSync(log, 'utf8')
          .trim()
          .split('\n')
          .map((line) => JSON.parse(line) as Entry);
        const r = new Run(foldEntries(id, folder, entries), Boolean(d.wake), false);
        runs.set(id, r);
        if (d.gate.t === 'enabled') recover(r);
      }
    },
    async launch(
      p: Omit<ExpeditionProposal, 'preview' | 'workspaceId'> & {
        workspaceId?: string;
        preview?: ExpeditionProposal['preview'];
        // false lets gates accept the flat standalone API's defaults (the CLI); default true.
        strict?: boolean;
        // Fills a contract that names no repo (the CLI passes its git toplevel).
        repo?: string;
      }
    ) {
      const { file, hash: contentHash, source: content } = p;
      const strict = p.strict ?? true;
      allowed();
      const source = content ?? fs.readFileSync(file, 'utf8');
      if (hash(source) !== contentHash) throw new Error('Plan changed; propose again');
      const id = randomUUID(),
        folder = path.join(d.root, id);
      fs.mkdirSync(path.join(folder, 'plans'), { recursive: true, mode: 0o700 });
      let checked: Awaited<ReturnType<GatesFn>>,
        repo: string,
        base: { commit: string; line: string };
      try {
        checked = await plans.gates(file, undefined, content, {
          ...(p.repo ? { repo: p.repo } : {}),
          strict,
          runFolder: folder,
        });
        if (content === undefined && fs.readFileSync(file, 'utf8') !== source)
          throw new Error('Plan changed during gates');
        // The port set decides who leads: the app wakes a Buddy, the standalone runner has the owner.
        const ownerLed = checked.contract.leader === 'owner';
        if (d.wake && ownerLed) throw new Error('An app expedition needs a buddy: leader');
        if (!d.wake && !ownerLed)
          throw new Error('A standalone expedition is led by its owner: set leader to owner');
        repo = checked.contract.repo.replace(/^~(?=\/)/, os.homedir());
        base = p.preview?.start ?? (await resolveBase(repo, checked.contract.base));
      } catch (error) {
        fs.rmSync(folder, { recursive: true, force: true });
        throw error;
      }
      fs.writeFileSync(path.join(folder, 'plan.expedition.ts'), source);
      fs.writeFileSync(path.join(folder, 'plans/v1.expedition.ts'), source);
      const r = new Run(new RunState(id, folder), strict, true);
      runs.set(id, r);
      append(r, {
        t: 'launch',
        workspaceId: p.workspaceId ?? 'local',
        contract: checked.contract,
        base: base.commit,
        baseLine: base.line,
        repo,
        at: now(),
      });
      append(r, {
        t: 'plan',
        version: 1,
        hash: contentHash,
        ...(checked.pins && Object.keys(checked.pins).length ? { pins: checked.pins } : {}),
      });
      evaluate(r);
      scheduleReflect(r);
      return viewOf(r.state);
    },
    async close() {
      closed = true;
      for (const stopWatching of [...watchers]) stopWatching();
      for (const r of runs.values()) {
        clearTimeout(r.reflectTimer);
        await r.child?.kill();
      }
    },
  };
}
export type Expeditions = ReturnType<typeof createExpeditions>;
