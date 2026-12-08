import { AsyncLocalStorage } from 'node:async_hooks';
import { createRequire, registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';
import type { ExpeditionRef, ExpeditionResult } from '@unleashd/shared';
import { z } from 'zod';
import { zodToJsonSchema } from 'zod-to-json-schema';

// Conversion is a runtime walk; avoid instantiating Zod's type graph twice.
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

export type DoneCriterion =
  | { check: string }
  | { review: string | FileRef; by: string }
  | { owner: string };

export type Contract = {
  goal: string;
  leader: string;
  repo: string;
  base?: string;
  budget: { usd: number; hours: number };
  rules: string[];
  done: DoneCriterion[];
  pools: Record<string, number>;
  call: { usd: number; minutes: number };
  doneReview?: { usd: number; minutes: number };
  contextFiles: string[];
  unkeyedContext: string[];
};

export type WorkflowConfig = {
  goal: string;
  repo?: string;
  base?: string;
  budget?: { usd: number; hours: number };
  pools?: Record<string, number>;
  rules?: string[];
  done?: DoneCriterion[];
  leader?: `buddy:${string}` | 'owner';
  call?: { usd?: number; minutes?: number };
  doneReview?: { usd: number; minutes: number };
  contextFiles?: string[];
  unkeyedContext?: string[];
  run(): Promise<unknown>;
};

export type Call = {
  key: string;
  usd: number;
  minutes: number;
  needs: string[];
  inputs: { reads?: readonly Readable[]; on?: Held<unknown> };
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
      checkout: boolean;
      context?: string[];
      unkeyed?: string[];
      judge?: { check: string } | { review: string | FileRef; by: string };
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
  on?: Held<unknown>;
  reads?: readonly Readable[];
  locks?: readonly string[];
  contextFiles?: readonly string[];
  unkeyedContext?: readonly string[];
  returns?: O;
  web?: boolean;
  usd?: number;
  minutes?: number;
  retries?: number;
  judge?: { check: string } | { review: string | FileRef; by: string };
};

export type CmdOpts<O extends z.ZodTypeAny = typeof defaultReport> = {
  on?: Held<unknown>;
  locks?: readonly string[];
  minutes?: number;
  retries?: number;
  returns?: O;
};

export type RunContext = {
  contract: Contract;
  dispatch(call: Call): Promise<ExpeditionResult>;
};

const ctx = new AsyncLocalStorage<RunContext>();
const current = (): RunContext => {
  const c = ctx.getStore();
  if (!c) throw new Error('Expedition step called outside workflow run()');
  return c;
};
export const runInContext = <T>(host: RunContext, fn: () => Promise<T>): Promise<T> =>
  ctx.run(host, fn);

const MODE_DIRECTIVE: Record<Mode, { checkout: boolean; locks: string[]; suffix?: string }> = {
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

async function runAgent<O extends z.ZodTypeAny = typeof defaultReport>(
  key: string,
  spec: AgentSpec<O>
): Promise<Result<z.output<O>>> {
  const host = current();
  const mode = MODE_DIRECTIVE[spec.mode ?? 'read'];
  const schema = (spec.returns ?? defaultReport) as O;
  const staticReads = (spec.reads ?? []).filter((r): r is string => typeof r === 'string');
  const heldReads = (spec.reads ?? []).filter((r) => typeof r !== 'string');
  const context = [...host.contract.contextFiles, ...(spec.contextFiles ?? [])];
  const unkeyed = [...host.contract.unkeyedContext, ...(spec.unkeyedContext ?? [])];
  const call: Call = {
    t: 'agent',
    key,
    by: spec.by,
    brief: spec.brief,
    ...(mode.suffix ? { modeSuffix: mode.suffix } : {}),
    reads: staticReads,
    web: spec.web ?? false,
    checkout: mode.checkout,
    usd: spec.usd ?? host.contract.call.usd,
    minutes: spec.minutes ?? host.contract.call.minutes,
    needs: [...(spec.locks ?? mode.locks)],
    inputs: {
      ...(spec.on ? { on: spec.on } : {}),
      ...(heldReads.length ? { reads: heldReads } : {}),
    },
    output: toJsonSchema(schema),
    ...(spec.judge ? { judge: spec.judge } : {}),
    ...(context.length ? { context } : {}),
    ...(unkeyed.length ? { unkeyed } : {}),
    ...(spec.retries ? { retries: spec.retries } : {}),
  };
  const r = await host.dispatch(call);
  if (r.t === 'passed' || r.t === 'failed') {
    const parsed = schema.safeParse(r.out);
    if (!parsed.success) throw new Error(`Step ${key}: ${parsed.error.message}`);
    return { ...r, out: parsed.data } as Result<z.output<O>>;
  }
  return r;
}

export const agent = Object.assign(
  async <O extends z.ZodTypeAny = typeof defaultReport>(
    key: string,
    spec: AgentSpec<O>
  ): Promise<Passed<z.output<O>>> => {
    const r = await runAgent(key, spec);
    if (r.t !== 'passed') throw new StepError(key, r);
    return r;
  },
  { try: runAgent }
);

async function runCmd<O extends z.ZodTypeAny = typeof defaultReport>(
  key: string,
  commandText: string,
  opts: CmdOpts<O> = {}
): Promise<Result<z.output<O>>> {
  const host = current();
  const call: Call = {
    t: 'command',
    key,
    command: commandText,
    usd: 0,
    minutes: opts.minutes ?? host.contract.call.minutes,
    needs: [...(opts.locks ?? [])],
    inputs: opts.on ? { on: opts.on } : {},
    output: opts.returns ? toJsonSchema(opts.returns) : null,
    ...(opts.retries ? { retries: opts.retries } : {}),
  };
  const r = await host.dispatch(call);
  if (r.t === 'passed' || r.t === 'failed') {
    const schema = (opts.returns ?? defaultReport) as O;
    const parsed = schema.safeParse(r.out);
    if (!parsed.success) throw new Error(`Step ${key}: ${parsed.error.message}`);
    return { ...r, out: parsed.data } as Result<z.output<O>>;
  }
  return r;
}

export const cmd = Object.assign(
  async <O extends z.ZodTypeAny = typeof defaultReport>(
    key: string,
    commandText: string,
    opts?: CmdOpts<O>
  ): Promise<Passed<z.output<O>>> => {
    const r = await runCmd(key, commandText, opts);
    if (r.t !== 'passed') throw new StepError(key, r);
    return r;
  },
  { try: runCmd }
);

async function question(q: string, kind: 'text' | 'confirm'): Promise<unknown> {
  const r = await current().dispatch({
    t: 'question',
    key: `${kind}/${q}`,
    question: q,
    kind,
    usd: 0,
    minutes: 0,
    needs: [],
    inputs: {},
    output: null,
  });
  if (r.t !== 'passed') throw new StepError(`${kind}/${q}`, r);
  return r.out;
}
export const ask = async (q: string): Promise<string> =>
  z.string().parse(await question(q, 'text'));
export const confirm = async (q: string): Promise<boolean> =>
  z.boolean().parse(await question(q, 'confirm'));

// Settles every branch before returning or throwing, so no sibling is left unawaited.
export async function parallel<T extends readonly unknown[]>(
  ...branches: { [K in keyof T]: Promise<T[K]> | (() => Promise<T[K]>) }
): Promise<T> {
  const settled = await Promise.allSettled(
    branches.map((b) => (typeof b === 'function' ? (b as () => Promise<unknown>)() : b))
  );
  const failed = settled.find((s): s is PromiseRejectedResult => s.status === 'rejected');
  if (failed) throw failed.reason;
  return settled.map((s) => (s as PromiseFulfilledResult<unknown>).value) as unknown as T;
}

// Barrierless per-item streaming: each item enters stage n+1 as soon as its own stage n finishes.
// A StepError drops that item to undefined while siblings finish; other errors rethrow after settle.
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
  ...stages: Array<(prev: unknown, item?: unknown) => Promise<unknown>>
): Promise<unknown[]> {
  let fatal: unknown;
  let hasFatal = false;
  const out = await Promise.all(
    items.map(async (item) => {
      try {
        let value: unknown = await stages[0]!(item);
        for (let i = 1; i < stages.length; i++) value = await stages[i]!(value, item);
        return value;
      } catch (error) {
        if (error instanceof StepError) return undefined;
        if (!hasFatal) {
          hasFatal = true;
          fatal = error;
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
  if (!config.goal?.trim()) throw new Error('workflow() requires a non-empty goal');
  if (typeof config.run !== 'function') throw new Error('workflow() requires a run() function');
  return { [WORKFLOW]: config };
}

export function normalizeContract(c: WorkflowConfig, defaultRepo: string): Contract {
  const budget = c.budget ?? { usd: 50, hours: 24 };
  if (
    !(
      budget.usd > 0 &&
      Number.isFinite(budget.usd) &&
      budget.hours > 0 &&
      Number.isFinite(budget.hours)
    )
  )
    throw new Error('Budget usd and hours must be positive finite numbers');
  return {
    goal: c.goal,
    leader: c.leader ?? 'owner',
    repo: c.repo ?? defaultRepo,
    ...(c.base ? { base: c.base } : {}),
    budget,
    rules: c.rules ?? [],
    done: c.done ?? [],
    pools: c.pools ?? { claude: 2, codex: 4, gemini: 2, build: 1, gpu: 1 },
    call: { usd: c.call?.usd ?? 1, minutes: c.call?.minutes ?? 20 },
    ...(c.doneReview ? { doneReview: c.doneReview } : {}),
    contextFiles: c.contextFiles ?? [],
    unkeyedContext: c.unkeyedContext ?? [],
  };
}

let hooked = false;
function ensureImportHook(): void {
  if (hooked) return;
  hooked = true;
  const selfUrl = pathToFileURL(__filename).href;
  const req = createRequire(__filename);
  registerHooks({
    resolve(specifier, context, next) {
      if (specifier === 'expedition') return { url: selfUrl, shortCircuit: true };
      if (specifier === 'zod' || specifier.startsWith('zod/')) {
        return { url: pathToFileURL(req.resolve(specifier)).href, shortCircuit: true };
      }
      return next(specifier, context);
    },
  });
}

// Prevent tsc (module: commonjs) from rewriting dynamic import() to require().
const nativeImport = new Function('u', 'return import(u)') as (u: string) => Promise<unknown>;

export async function loadWorkflow(filePath: string): Promise<WorkflowConfig> {
  ensureImportHook();
  const mod = (await nativeImport(pathToFileURL(filePath).href)) as {
    default?: WorkflowPlan & { default?: WorkflowPlan };
  };
  const plan = [mod.default, mod.default?.default].find((x) => x && WORKFLOW in x);
  if (!plan)
    throw new Error(`${filePath} must export default workflow({ goal, run }) from "expedition"`);
  return plan[WORKFLOW];
}
