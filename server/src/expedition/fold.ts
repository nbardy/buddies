import { createHash } from 'node:crypto';
import type {
  ExpeditionDiscussion,
  ExpeditionQuestion,
  ExpeditionStep,
  ExpeditionView,
} from '@unleashd/shared';
import type {
  Beat,
  Call,
  Contract,
  Entry,
  GraphEdge,
  GraphNode,
  GraphView,
  Open,
  Receipt,
  Revision,
} from './types';

// Pure: the log is the only input. No I/O, no clock, no Buddies import, so the CLI's `status`
// and the fuzzer's reference replay read exactly what the runner folds.

// T1: JSON.stringify keeps field order, so a legacy call hashes byte-identically.
export const hash = (value: unknown) =>
  createHash('sha256').update(JSON.stringify(value)).digest('hex');
// Attempt 1 keeps today's token as its run-turn key, so a restart adopts the same turn (T3, T14).
export const turnKey = (sid: string, attempt: number) =>
  attempt === 1 ? sid : hash([sid, attempt]);
// Same formula as gates.defaultCap; kept here so this module stays a leaf.
export const defaultCap = (c: Pick<Contract, 'budget'>) => ({
  usd: Math.min(c.budget.usd, Math.min(1, Math.max(0.25, c.budget.usd * 0.1))),
  minutes: Math.min(c.budget.hours * 60, Math.min(20, Math.max(5, c.budget.hours * 6))),
});
export const capOf = (call: Call, contract: Contract) =>
  call.usd +
  (call.t === 'agent' && call.judge && 'review' in call.judge
    ? (contract.doneReview ?? defaultCap(contract)).usd
    : 0);
export const sidOf = (id: string, call: Call, h: string) => hash([id, call.key, h]);

export type StepSlot = {
  call: Call;
  attempt: number;
  // Cost of every earlier attempt of this hash (T2: a later start must not erase it from spend).
  spent: number;
  receipt?: Receipt;
  open?: Open;
  aborting?: 'owner' | 'reflect';
};
export const answered = (slot?: StepSlot): slot is StepSlot & { receipt: Receipt } =>
  Boolean(slot?.receipt && !slot.open);

// Pattern: one-store-one-index (docs/patterns.md#one-store-one-index)
// Each entry is folded once, on append or boot. Guard: expedition-amendment replay, expedition-engine.
export class RunState {
  launch!: Extract<Entry, { t: 'launch' }>;
  readonly steps = new Map<string, StepSlot>();
  readonly pins = new Map<string, string>();
  readonly questions = new Map<string, ExpeditionQuestion & { revision?: Revision }>();
  readonly answers = new Map<string, Extract<Entry, { t: 'answer' }>>();
  readonly wakes = new Map<string, number>();
  readonly versions: number[] = [];
  discussion?: ExpeditionDiscussion;
  status: Extract<Entry, { t: 'status' }> = { t: 'status', status: 'running' };
  constructor(
    readonly id: string,
    readonly folder: string
  ) {}
}

export function foldEntry(s: RunState, e: Entry): void {
  switch (e.t) {
    case 'launch':
      s.launch = e;
      break;
    case 'plan':
      s.versions.push(e.version);
      for (const [path, sha] of Object.entries(e.pins ?? {}))
        s.pins.set(`${e.version}\n${path}`, sha);
      if (e.revision) {
        s.launch = { ...s.launch, contract: e.revision.contract };
        s.status = { t: 'status', status: 'running', reason: e.revision.why };
      }
      if (e.approval) s.answers.set(e.approval, { t: 'answer', key: e.approval, value: true });
      for (const key of e.retire ?? []) {
        if (s.questions.get(key)?.kind === 'manager' && e.revision)
          s.answers.set(key, { t: 'answer', key, value: e.revision.why });
        s.questions.delete(key);
      }
      break;
    case 'pin':
      s.pins.set(`${e.version}\n${e.path}`, e.sha);
      break;
    case 'start': {
      const prev = s.steps.get(e.hash);
      s.steps.set(e.hash, {
        call: e.call,
        attempt: e.attempt ?? 1,
        spent: (prev?.spent ?? 0) + (prev?.receipt?.cost ?? 0),
      });
      break;
    }
    case 'abort':
      s.steps.get(e.hash)!.aborting = e.by;
      break;
    case 'result': {
      const slot = s.steps.get(e.hash)!;
      slot.receipt = e.receipt;
      slot.open = e.open;
      break;
    }
    case 'wake':
      s.wakes.set(e.key, e.cost);
      break;
    case 'discussion':
      s.discussion = e.thread;
      break;
    case 'question':
      s.questions.set(e.key, e);
      break;
    case 'answer':
      s.answers.set(e.key, e);
      s.questions.delete(e.key);
      break;
    case 'status':
      s.status = e;
      // A proposal made while running cannot silently become approval to reopen a finished run.
      if (e.status === 'met')
        for (const [key, q] of s.questions) if (q.revision) s.questions.delete(key);
      break;
  }
}

export function foldEntries(id: string, folder: string, entries: Entry[]): RunState {
  const s = new RunState(id, folder);
  for (const e of entries) foldEntry(s, e);
  return s;
}

export function totals(s: RunState) {
  // Summation order matches the pre-v2 view so legacy spend replays to the same float.
  let spend = [...s.wakes.values()].reduce((a, b) => a + b, 0);
  let reserved = 0;
  for (const slot of s.steps.values()) {
    if (slot.spent) spend += slot.spent;
    if (slot.receipt) spend += slot.receipt.cost;
    else reserved += capOf(slot.call, s.launch.contract);
  }
  return { spend, reserved };
}

const whoOf = (call: Call) => (call.t === 'agent' ? call.by : call.t);

// Reads only the log: never beat files or clocks (I2; expedition-amendment deep-equals across restarts).
export function viewOf(s: RunState): ExpeditionView {
  const steps: ExpeditionStep[] = [];
  for (const [hash, { call, receipt, attempt, spent }] of s.steps) {
    if (call.t === 'question') continue;
    const row = (key: string, who: string, value?: Receipt): ExpeditionStep => ({
      key,
      hash,
      who,
      state: value?.result.t ?? 'running',
      cost: value?.cost ?? 0,
      conversationId: value?.conversationId,
      commit: receipt?.commit,
      why: value?.why ?? (value && 'why' in value.result ? value.result.why : undefined),
    });
    steps.push({
      ...row(call.key, whoOf(call), receipt),
      cost: spent + (receipt?.cost ?? 0) - (receipt?.review?.cost ?? 0),
      ...(attempt > 1 ? { attempt } : {}),
    });
    if (receipt?.review) steps.push(row(`${call.key}/review`, receipt.review.who, receipt.review));
  }
  const { leader } = s.launch.contract;
  return {
    id: s.id,
    workspaceId: s.launch.workspaceId,
    // T6: an owner-led run has no manager Buddy.
    managerId: leader.startsWith('buddy:') ? leader.slice(6) : '',
    goal: s.launch.contract.goal,
    budget: s.launch.contract.budget,
    status: s.status.status,
    reason: s.status.reason,
    ...totals(s),
    steps,
    questions:
      s.status.status === 'stopped'
        ? []
        : [...s.questions.values()].map(({ key, question, kind }) => ({ key, question, kind })),
    versions: s.versions,
    discussion: s.discussion,
  };
}

// Producer ids a call consumes: `on`/`continues` (kind on) and every Held or ref in `reads`.
function producers(call: Call): Array<{ id: string; kind: GraphEdge['kind'] }> {
  const idOf = (v: unknown): string | undefined => {
    if (!v || typeof v !== 'object') return undefined;
    const ref = 'ref' in v ? (v as { ref: unknown }).ref : v;
    return ref && typeof ref === 'object' && typeof (ref as { id?: unknown }).id === 'string'
      ? (ref as { id: string }).id
      : undefined;
  };
  const out: Array<{ id: string; kind: GraphEdge['kind'] }> = [];
  for (const held of [call.inputs.on, call.inputs.continues]) {
    const id = idOf(held);
    if (id) out.push({ id, kind: 'on' });
  }
  for (const read of call.inputs.reads ?? []) {
    const id = idOf(read);
    if (id) out.push({ id, kind: 'reads' });
  }
  return out;
}

export function graphOf(s: RunState, beats?: Map<string, Beat>): GraphView {
  const nodes: GraphNode[] = [];
  const consumers: Array<{ sid: string; call: Call }> = [];
  for (const [h, { call, receipt, attempt, spent }] of s.steps) {
    if (call.t === 'question') continue;
    const sid = sidOf(s.id, call, h);
    const beat = beats?.get(sid);
    const why =
      receipt?.why ?? (receipt && 'why' in receipt.result ? receipt.result.why : undefined);
    nodes.push({
      sid,
      key: call.key,
      hash: h,
      who: whoOf(call),
      state: receipt?.result.t ?? 'running',
      attempt,
      cost: spent + (receipt?.cost ?? 0),
      ...(receipt?.commit ? { commit: receipt.commit } : {}),
      ...(why ? { why } : {}),
      ...(beat ? { beat } : {}),
    });
    consumers.push({ sid, call });
  }
  const known = new Set(nodes.map((n) => n.sid));
  const edges: GraphEdge[] = [];
  const seen = new Set<string>();
  for (const { sid, call } of consumers)
    for (const { id, kind } of producers(call)) {
      const tag = `${id}>${sid}>${kind}`;
      if (!known.has(id) || id === sid || seen.has(tag)) continue;
      seen.add(tag);
      edges.push({ from: id, to: sid, kind });
    }
  return { nodes, edges };
}
