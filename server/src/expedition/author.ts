import { AsyncLocalStorage } from 'node:async_hooks';
import { createRequire, registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';
import type { ExpeditionRef, ExpeditionResult } from '@unleashd/shared';
import { z } from 'zod';
import { zodToJsonSchema } from 'zod-to-json-schema';

const toJsonSchema = zodToJsonSchema as unknown as (schema: unknown) => object;
const defaultReport = z.object({ summary: z.string(), files: z.array(z.string()) }).strict();

export type FileRef = { readonly file: string };
export const file = (p: string): FileRef => ({ file: p });
export type Mode = 'read' | 'write' | 'code-only' | 'verify';
export type Held<T = unknown> = { out: T; ref: ExpeditionRef };
export type Passed<T = unknown> = Held<T> & { t: 'passed' };
export type Readable = Held<unknown> | ExpeditionRef | string;
export type Result<T = unknown> =
  | Exclude<ExpeditionResult, { out: unknown }>
  | { t: 'passed'; out: T; ref: ExpeditionRef }
  | { t: 'failed'; out: T; ref: ExpeditionRef; why?: string };
export type Judge = { check: string } | { review: string | FileRef; by: string };
export type DoneCriterion = Judge | { owner: string };

export type WorkflowConfig = {
  goal: string;
  repo?: string;
  base?: string;
  budget?: { usd?: number; hours: number };
  pools?: Record<string, number>;
  rules?: string[];
  done?: DoneCriterion[];
  leader?: `buddy:${string}` | 'owner';
  call?: { usd?: number; minutes?: number };
  doneReview?: { usd?: number; minutes: number };
  contextFiles?: string[];
  unkeyedContext?: string[];
  cleanupWorktrees?: boolean;
  agents?: boolean;
  run(): Promise<unknown>;
};

export type Contract = Required<
  Pick<
    WorkflowConfig,
    | 'goal'
    | 'leader'
    | 'repo'
    | 'budget'
    | 'rules'
    | 'done'
    | 'pools'
    | 'contextFiles'
    | 'unkeyedContext'
    | 'cleanupWorktrees'
    | 'agents'
  >
> & {
  base?: string;
  call: { usd?: number; minutes: number };
  doneReview?: { usd?: number; minutes: number };
};

export type Call = {
  key: string;
  usd?: number;
  minutes: number;
  needs: string[];
  inputs: { reads?: readonly Readable[]; on?: Held<unknown> | { ref: ExpeditionRef } };
  output: object | null;
  retries?: number;
} & (
  | {
      t: 'agent';
      by: string;
      brief: string | FileRef;
      modeSuffix?: string;
      reads: string[];
      web: boolean;
      agents: boolean;
      checkout: boolean;
      thread?: string;
      baseCommit?: string;
      context?: string[];
      unkeyed?: string[];
      judge?: Judge;
    }
  | { t: 'command'; command: string }
  | { t: 'question'; question: string; kind: 'text' | 'confirm' }
);

export class StepError extends Error {
  constructor(
    readonly key: string,
    readonly result: Result<unknown>
  ) {
    super(`Step ${key} ${result.t}${'why' in result && result.why ? `: ${result.why}` : ''}`);
    this.name = 'StepError';
  }
}

export type AgentSpec<O extends z.ZodTypeAny = typeof defaultReport> = {
  by: string;
  brief: string | FileRef;
  mode?: Mode;
  on?: Held<unknown> | { ref: ExpeditionRef };
  baseCommit?: string;
  thread?: string;
  agents?: boolean;
  reads?: readonly Readable[];
  /** Concurrency flock locks. Only `'build'`, `'local-build'`, `'local-gpu'` (exclusive `--gpu`), and `'local-gpu-share'` (shared `--gpu-share`) wrap host commands in local Mac `agent-build`; `'gpu'`, `'cloud-gpu'`, `'rtx'`, etc. are pure flock locks. */
  locks?: readonly string[];
  contextFiles?: readonly string[];
  unkeyedContext?: readonly string[];
  returns?: O;
  web?: boolean;
  usd?: number;
  minutes?: number;
  retries?: number;
  judge?: Judge;
};
export type CmdOpts<O extends z.ZodTypeAny = typeof defaultReport> = {
  on?: Held<unknown>;
  /** Concurrency flock locks. Only `'build'`, `'local-build'`, `'local-gpu'` (exclusive `--gpu`), and `'local-gpu-share'` (shared `--gpu-share`) wrap in local Mac `agent-build`; `'gpu'`, `'cloud-gpu'`, `'rtx'`, etc. are pure flock locks (safe for remote/cloud GPUs). */
  locks?: readonly string[];
  minutes?: number;
  retries?: number;
  returns?: O;
};

export type RunContext = { contract: Contract; dispatch(call: Call): Promise<ExpeditionResult> };
const ctx = new AsyncLocalStorage<RunContext>();
const host = () => {
  const c = ctx.getStore();
  if (!c) throw new Error('Expedition step called outside workflow run()');
  return c;
};
export const runInContext = <T>(h: RunContext, fn: () => Promise<T>) => ctx.run(h, fn);

const MODES: Record<Mode, { checkout: boolean; locks: string[]; suffix?: string }> = {
  read: { checkout: false, locks: [] },
  write: { checkout: true, locks: [] },
  'code-only': {
    checkout: true,
    locks: [],
    suffix:
      'Write and commit code only. Do not compile, build or run tests; an integrator verifies later.',
  },
  verify: {
    checkout: true,
    locks: ['build'],
    suffix: 'Build and run the relevant checks. Fix only what fails. Commit.',
  },
};

async function callTyped<O extends z.ZodTypeAny>(
  call: Call,
  schema: O
): Promise<Result<z.output<O>>> {
  const r = await host().dispatch(call);
  if (r.t === 'passed' || r.t === 'failed') {
    const p = schema.safeParse(r.out);
    if (!p.success) throw new Error(`Step ${call.key}: ${p.error.message}`);
    return { ...r, out: p.data } as Result<z.output<O>>;
  }
  return r;
}
const requirePass = async <T>(key: string, p: Promise<Result<T>>): Promise<Passed<T>> => {
  const r = await p;
  if (r.t !== 'passed') throw new StepError(key, r);
  return r;
};

const tryAgent = <O extends z.ZodTypeAny = typeof defaultReport>(key: string, s: AgentSpec<O>) => {
  const c = host().contract,
    m = MODES[s.mode ?? 'read'],
    schema = (s.returns ?? defaultReport) as O;
  const staticReads = (s.reads ?? []).filter((r): r is string => typeof r === 'string');
  const heldReads = (s.reads ?? []).filter((r) => typeof r !== 'string');
  const context = [...c.contextFiles, ...(s.contextFiles ?? [])];
  const unkeyed = [...c.unkeyedContext, ...(s.unkeyedContext ?? [])];
  return callTyped(
    {
      t: 'agent',
      key,
      by: s.by,
      brief: s.brief,
      ...(m.suffix ? { modeSuffix: m.suffix } : {}),
      reads: staticReads,
      web: s.web ?? false,
      agents: s.agents ?? c.agents,
      checkout: m.checkout,
      ...(s.thread ? { thread: s.thread } : {}),
      ...(s.baseCommit ? { baseCommit: s.baseCommit } : {}),
      ...(s.usd !== undefined || c.call.usd !== undefined ? { usd: s.usd ?? c.call.usd } : {}),
      minutes: s.minutes ?? c.call.minutes,
      needs: [...(s.locks ?? m.locks)],
      inputs: { ...(s.on ? { on: s.on } : {}), ...(heldReads.length ? { reads: heldReads } : {}) },
      output: toJsonSchema(schema),
      ...(s.judge ? { judge: s.judge } : {}),
      ...(context.length ? { context } : {}),
      ...(unkeyed.length ? { unkeyed } : {}),
      ...(s.retries ? { retries: s.retries } : {}),
    },
    schema
  );
};
export const agent = Object.assign(
  <O extends z.ZodTypeAny = typeof defaultReport>(key: string, s: AgentSpec<O>) =>
    requirePass(key, tryAgent(key, s)),
  { try: tryAgent }
);

const tryCmd = <O extends z.ZodTypeAny = typeof defaultReport>(
  key: string,
  commandText: string,
  o: CmdOpts<O> = {}
) =>
  callTyped(
    {
      t: 'command',
      key,
      command: commandText,
      usd: 0,
      minutes: o.minutes ?? host().contract.call.minutes,
      needs: [...(o.locks ?? [])],
      inputs: o.on ? { on: o.on } : {},
      output: o.returns ? toJsonSchema(o.returns) : null,
      ...(o.retries ? { retries: o.retries } : {}),
    },
    (o.returns ?? defaultReport) as O
  );
export const cmd = Object.assign(
  <O extends z.ZodTypeAny = typeof defaultReport>(
    key: string,
    commandText: string,
    o?: CmdOpts<O>
  ) => requirePass(key, tryCmd(key, commandText, o)),
  { try: tryCmd }
);

const askQ = async (q: string, kind: 'text' | 'confirm') =>
  (
    await requirePass(
      `${kind}/${q}`,
      host().dispatch({
        t: 'question',
        key: `${kind}/${q}`,
        question: q,
        kind,
        usd: 0,
        minutes: 0,
        needs: [],
        inputs: {},
        output: null,
      }) as Promise<Result<unknown>>
    )
  ).out;
export const ask = async (q: string) => z.string().parse(await askQ(q, 'text'));
export const confirm = async (q: string) => z.boolean().parse(await askQ(q, 'confirm'));

export async function parallel<T extends readonly unknown[]>(
  ...branches: { [K in keyof T]: Promise<T[K]> | (() => Promise<T[K]>) }
): Promise<T> {
  const settled = await Promise.allSettled(
    branches.map((b) => (typeof b === 'function' ? (b as () => Promise<unknown>)() : b))
  );
  const bad = settled.find((s): s is PromiseRejectedResult => s.status === 'rejected');
  if (bad) throw bad.reason;
  return settled.map((s) => (s as PromiseFulfilledResult<unknown>).value) as unknown as T;
}

export async function pipeline<I, A>(
  items: readonly I[],
  s1: (item: I) => Promise<A>
): Promise<(A | undefined)[]>;
export async function pipeline<I, A, B>(
  items: readonly I[],
  s1: (item: I) => Promise<A>,
  s2: (prev: A, item: I) => Promise<B>
): Promise<(B | undefined)[]>;
export async function pipeline<I, A, B, C>(
  items: readonly I[],
  s1: (item: I) => Promise<A>,
  s2: (prev: A, item: I) => Promise<B>,
  s3: (prev: B, item: I) => Promise<C>
): Promise<(C | undefined)[]>;
export async function pipeline<I, A, B, C, D>(
  items: readonly I[],
  s1: (item: I) => Promise<A>,
  s2: (prev: A, item: I) => Promise<B>,
  s3: (prev: B, item: I) => Promise<C>,
  s4: (prev: C, item: I) => Promise<D>
): Promise<(D | undefined)[]>;
export async function pipeline(
  items: readonly unknown[],
  ...stages: Array<(a: unknown, b?: unknown) => Promise<unknown>>
) {
  let fatal: unknown,
    hasFatal = false;
  const out = await Promise.all(
    items.map(async (item) => {
      try {
        let v: unknown = await stages[0]!(item);
        for (let i = 1; i < stages.length; i++) v = await stages[i]!(v, item);
        return v;
      } catch (e) {
        if (e instanceof StepError) return undefined;
        if (!hasFatal) {
          hasFatal = true;
          fatal = e;
        }
        return undefined;
      }
    })
  );
  if (hasFatal) throw fatal;
  return out;
}

const WORKFLOW = Symbol.for('expedition.workflow');
export type WorkflowPlan = { readonly [WORKFLOW]: WorkflowConfig };
export function workflow(config: WorkflowConfig): WorkflowPlan {
  if (!config.goal?.trim() || typeof config.run !== 'function')
    throw new Error('workflow() requires goal and run()');
  return { [WORKFLOW]: config };
}

export function normalizeContract(c: WorkflowConfig, defaultRepo: string): Contract {
  const rawBudget = c.budget ?? { hours: 24 };
  if (!(rawBudget.hours > 0 && Number.isFinite(rawBudget.hours)))
    throw new Error('Budget hours must be a positive finite number');
  if (rawBudget.usd !== undefined && !(rawBudget.usd > 0 && Number.isFinite(rawBudget.usd)))
    throw new Error('Budget usd must be a positive finite number');
  const budget: { usd?: number; hours: number } =
    rawBudget.usd !== undefined
      ? { usd: rawBudget.usd, hours: rawBudget.hours }
      : { hours: rawBudget.hours };
  const callUsd = c.call?.usd ?? (budget.usd !== undefined ? 1 : undefined);
  return {
    goal: c.goal,
    leader: c.leader ?? 'owner',
    repo: c.repo ?? defaultRepo,
    ...(c.base ? { base: c.base } : {}),
    budget,
    rules: c.rules ?? [],
    done: c.done ?? [],
    pools: c.pools ?? { claude: 2, codex: 4, gemini: 2, build: 1, gpu: 1 },
    call: { ...(callUsd !== undefined ? { usd: callUsd } : {}), minutes: c.call?.minutes ?? 20 },
    ...(c.doneReview ? { doneReview: c.doneReview } : {}),
    contextFiles: c.contextFiles ?? [],
    unkeyedContext: c.unkeyedContext ?? [],
    cleanupWorktrees: c.cleanupWorktrees ?? false,
    agents: c.agents ?? false,
  };
}

let hooked = false;
const nativeImport = new Function('u', 'return import(u)') as (u: string) => Promise<unknown>;
export async function loadWorkflow(filePath: string): Promise<WorkflowConfig> {
  if (!hooked) {
    hooked = true;
    const selfUrl = pathToFileURL(__filename).href,
      req = createRequire(__filename);
    registerHooks({
      resolve(spec, context, next) {
        if (spec === 'expedition') return { url: selfUrl, shortCircuit: true };
        if (spec === 'zod' || spec.startsWith('zod/'))
          return { url: pathToFileURL(req.resolve(spec)).href, shortCircuit: true };
        return next(spec, context);
      },
    });
  }
  const mod = (await nativeImport(pathToFileURL(filePath).href)) as {
    default?: WorkflowPlan & { default?: WorkflowPlan };
  };
  // `typeof` first: `export default 1` made `in` throw a TypeError that named no file (2026-12-16).
  const plan = [mod.default, mod.default?.default].find(
    (x) => typeof x === 'object' && x !== null && WORKFLOW in x
  );
  if (!plan)
    throw new Error(`${filePath} must export default workflow({ goal, run }) from "expedition"`);
  return plan[WORKFLOW];
}
