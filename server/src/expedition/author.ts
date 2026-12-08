import process from 'node:process';
import type { ExpeditionResult } from '@unleashd/shared';
import { z } from 'zod';
import { zodToJsonSchema as convert } from 'zod-to-json-schema';
import type { ContractInput } from './gates';
import type {
  Call,
  CallOptions,
  FileRef,
  Held,
  Message,
  Mode,
  Plan,
  Readable,
  Result,
  ContractInput as WireContract,
} from './types';

export type { Call, FileRef, Held, Message, Mode, Plan, Readable, Result };

// Conversion is a runtime walk. Avoid instantiating Zod's graph twice (2026-11-10 OOM).
const jsonSchema = convert as unknown as (schema: unknown) => object;
const report = z.object({ summary: z.string(), files: z.array(z.string()) }).strict();
type Definition<I = never> = z.input<ReturnType<typeof definition<I>>>;
type ItemDefinition<I extends z.ZodType<{ id: string }>, O extends z.ZodTypeAny> = (Definition<
  z.output<I>
> extends infer D
  ? D extends unknown
    ? Omit<D, 'item' | 'returns'>
    : never
  : never) & { item: I; returns?: O };
export function step<I extends z.ZodType<{ id: string }>, O extends z.ZodTypeAny = typeof report>(
  d: ItemDefinition<I, O>
): typeof d {
  return d;
}
const options = z
  .object({
    id: z.union([z.string(), z.number()]).optional(),
    reads: z.array(z.custom<Readable>()).readonly().optional(),
    on: z.custom<Held<unknown>>().optional(),
    continues: z.custom<Held<unknown>>().optional(),
  })
  .strict();
type Options = z.infer<typeof options>;
type Out<D> = D extends { returns?: infer O extends z.ZodTypeAny }
  ? z.output<O>
  : z.output<typeof report>;
type Args<D> = D extends { item: infer I extends z.ZodTypeAny }
  ? [item: z.output<I>, options?: Options]
  : [options?: Options];
type Passed<T> = Held<T> & { t: 'passed' };
type Made<S> = {
  [K in keyof S]: ((...a: Args<S[K]>) => Promise<Passed<Out<S[K]>>>) & {
    try: (...a: Args<S[K]>) => Promise<Result<Out<S[K]>>>;
  };
};
const text = <I>() =>
  z.union([z.string().min(1), z.custom<(item: I) => string>((v) => typeof v === 'function')]);
const schema = z.custom<z.ZodTypeAny>((v) => v instanceof z.ZodType);
export const capSchema = z
  .object({
    usd: z.number().positive().finite(),
    minutes: z.number().positive().max(35791),
  })
  .strict();
const common = {
  item: schema.optional(),
  returns: schema.optional(),
  minutes: capSchema.shape.minutes.optional(),
  needs: z.array(z.string()).optional(),
};
const definition = <I>() =>
  z.union([
    z
      .object({
        ...common,
        by: z.string(),
        brief: text<I>(),
        reads: z.union([z.string(), z.array(z.string())]).optional(),
        web: z.boolean().optional(),
        checkout: z.boolean().optional(),
        usd: capSchema.shape.usd.optional(),
        judge: z
          .union([
            z.object({ check: text<I>() }).strict(),
            z.object({ review: z.string(), by: z.string() }).strict(),
          ])
          .optional(),
      })
      .strict(),
    z.object({ ...common, run: text<I>() }).strict(),
  ]);
const render = (value: unknown, item: unknown): string =>
  z
    .string()
    .min(1)
    .parse(typeof value === 'function' ? value(item) : value);
const HARNESSES = ['claude', 'codex', 'gemini', 'cursor', 'muse'];
const checkNeeds = (needs: readonly string[] | undefined) => {
  if (needs?.some((key) => HARNESSES.includes(key)))
    throw new Error('needs names resources; agent harness slots are acquired automatically');
};

// Pattern: one-write-path (docs/patterns.md#one-write-path)
// The child owns only promises. The server owns all durable answers, including questions.
// One IPC runtime per plan process, shared by expedition() and workflow().
function connect() {
  let serial = 0;
  const pending = new Map<number, (r: ExpeditionResult) => void>();
  const keys = new Set<string>();
  const send = (m: Message) => process.send!(m);
  const call = (c: Call): Promise<ExpeditionResult> => {
    if (keys.has(c.key)) throw new Error(`Duplicate step key ${c.key}; supply a distinct id.`);
    keys.add(c.key);
    const seq = ++serial;
    return new Promise((resolve) => {
      pending.set(seq, resolve);
      process.channel!.ref();
      send({ t: 'call', seq, call: c });
      process.channel!.unref();
    });
  };
  process.on('message', (m: { seq: number; result: ExpeditionResult }) => {
    pending.get(m.seq)?.(m.result);
    pending.delete(m.seq);
    process.channel!.unref();
  });
  process.on('disconnect', () => process.exit(0));
  process.on('beforeExit', () => {
    send({ t: 'waiting', on: [...pending.keys()] });
    process.channel!.ref();
  });
  const question = async (question: string, kind: 'text' | 'confirm' | 'manager') => {
    const r = await call({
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
    if (r.t !== 'passed') throw new Error(`Question unanswered: ${question}`);
    return r.out;
  };
  const finish = async (body: () => Promise<Held<unknown>>) => {
    try {
      const result = await body();
      if (pending.size) throw new Error('The plan returned with unawaited steps.');
      send({ t: 'end', result });
    } catch (error) {
      send({ t: 'error', why: String(error) });
    }
  };
  return { call, send, question, finish };
}

const askVia = async (io: ReturnType<typeof connect>, q: string) =>
  z.string().parse(await io.question(q, 'text'));
const confirmVia = async (io: ReturnType<typeof connect>, q: string) =>
  z.boolean().parse(await io.question(q, 'confirm'));

export function expedition<const S extends Record<string, Definition>>(config: {
  contract: ContractInput & { leader: string };
  agents?: Record<string, string | { use: string; usd?: number; minutes?: number }>;
  steps: S;
  plan: (
    steps: Made<S>,
    x: {
      phase<T>(name: string, body: () => Promise<T>): Promise<T>;
      ask(q: string): Promise<string>;
      confirm(q: string): Promise<boolean>;
      checkin(q: string): Promise<void>;
    }
  ) => Promise<Held<unknown>>;
}): Plan {
  return {
    [Symbol.for('expedition.start')]: async () => {
      const io = connect();
      const resolve = (name: string) => {
        const a = config.agents?.[name];
        const who = a ? (typeof a === 'string' ? a : a.use) : name;
        if (!who.includes(':')) throw new Error(`Unknown agent ${name}`);
        return who;
      };
      const defaults: string[] = [];
      const compiled = Object.entries(config.steps).map(([name, raw]) => {
        const d = definition<unknown>().parse(raw);
        const agent = 'by' in d ? config.agents?.[d.by] : undefined;
        const cap = (field: 'usd' | 'minutes', fallback: number) => {
          const value =
            (field in d ? d[field as keyof typeof d] : undefined) ??
            (typeof agent === 'object' ? agent[field] : undefined) ??
            config.contract.call?.[field] ??
            fallback;
          defaults.push(`${name}.${field} = ${value}`);
          // Infinity crosses JSON IPC as null, turning an alias cap into a $0 reservation.
          // Guard: expedition-small rejects nonfinite alias caps.
          return capSchema.shape[field].parse(value);
        };
        const usd = 'by' in d ? cap('usd', 1) : 0,
          minutes = cap('minutes', 20);
        const by = 'by' in d ? resolve(d.by) : '';
        if ('by' in d && d.judge && 'review' in d.judge) d.judge.by = resolve(d.judge.by);
        checkNeeds(d.needs);
        const attempt = async (first?: unknown, second?: Options): Promise<ExpeditionResult> => {
          const item: unknown = d.item?.parse(first);
          if (d.item) z.object({ id: z.string() }).parse(item);
          const input = options.parse(d.item ? (second ?? {}) : (first ?? {}));
          const id = input.id ?? (item as { id: string } | undefined)?.id;
          const key = `${name}${id === undefined ? '' : `/${id}`}`;
          // T1: hash(call) is JSON.stringify, so these fields and their ORDER are every legacy
          // step's identity. Never reorder or add here. Guard: expedition-author legacy hash test.
          const base = {
            key,
            usd,
            minutes,
            needs: d.needs ?? [],
            inputs: { ...input, ...(d.item ? { item } : {}) },
            output: d.returns ? jsonSchema(d.returns) : 'by' in d ? jsonSchema(report) : null,
          };
          const c: Call =
            'run' in d
              ? { ...base, t: 'command', command: render(d.run, item) }
              : {
                  ...base,
                  t: 'agent',
                  by,
                  brief: render(d.brief, item),
                  reads: typeof d.reads === 'string' ? [d.reads] : (d.reads ?? []),
                  web: d.web ?? false,
                  checkout: d.checkout ?? false,
                  judge:
                    d.judge &&
                    ('check' in d.judge ? { check: render(d.judge.check, item) } : d.judge),
                };
          return typed(key, d.returns, await io.call(c));
        };
        return [
          name,
          Object.assign(
            async (a?: unknown, b?: Options) => {
              const r = await attempt(a, b);
              if (r.t !== 'passed') {
                throw new Error(`Required step ${name} ${r.t}; rewrite its inputs to retry.`);
              }
              return r;
            },
            { try: attempt }
          ),
        ];
      });
      io.send({
        t: 'contract',
        defaults,
        contract: {
          ...config.contract,
          leader: resolve(config.contract.leader),
          done: config.contract.done.map((d) => ('review' in d ? { ...d, by: resolve(d.by) } : d)),
        },
      });
      await io.finish(() =>
        config.plan(Object.fromEntries(compiled) as Made<S>, {
          phase: (_name, body) => body(),
          ask: (q) => askVia(io, q),
          confirm: (q) => confirmVia(io, q),
          checkin: async (q) => {
            await io.question(q, 'manager');
          },
        })
      );
    },
  };
}

// A passed or failed answer is parsed with the step's own schema; the host checked only JSON Schema.
function typed(
  key: string,
  returns: z.ZodTypeAny | undefined,
  result: ExpeditionResult
): ExpeditionResult {
  if (result.t !== 'passed' && result.t !== 'failed') return result;
  const parsed = (returns ?? report).safeParse(result.out);
  if (!parsed.success) throw new Error(`Step ${key}: ${parsed.error.message}`);
  return { ...result, out: parsed.data };
}

// ---------------------------------------------------------------------------------------------
// Flat API: module-level functions that compile to the same Call wire as expedition().

/** A file the host reads (the plan has no fs). As a brief or context it is pinned per plan version. */
export const file = (path: string): FileRef => ({ file: path });

/** Thrown by agent() and cmd() when a step does not pass; `.try` returns the Result instead. */
export class StepError extends Error {
  readonly key: string;
  readonly result: Result<unknown>;
  constructor(key: string, result: Result<unknown>) {
    super(`Step ${key} ${result.t}${'why' in result && result.why ? `: ${result.why}` : ''}`);
    this.name = 'StepError';
    this.key = key;
    this.result = result;
  }
}

type Common = {
  on?: Held<unknown>;
  locks?: readonly string[];
  retries?: number;
  minutes?: number;
};
export type AgentSpec<O extends z.ZodTypeAny> = Common & {
  /** 'claude:model[:effort]' | 'codex:…' | 'gemini:…' | 'buddy:<id>' */
  by: string;
  brief: string | FileRef;
  /** default 'read' */
  mode?: Mode;
  /** Held → its committed tree and diff; string → a repo path at base. */
  reads?: readonly (Held<unknown> | string)[];
  /** Read into the prompt; their content is part of the step key. */
  contextFiles?: readonly string[];
  /** Read into the prompt; only their paths are part of the step key. */
  unkeyedContext?: readonly string[];
  returns?: O;
  web?: boolean;
  usd?: number;
  judge?: { check: string } | { review: string; by: string };
};
export type CmdOptions<O extends z.ZodTypeAny> = Common & { returns?: O };
interface Agent {
  <O extends z.ZodTypeAny = typeof report>(
    key: string,
    spec: AgentSpec<O>
  ): Promise<Passed<z.output<O>>>;
  try<O extends z.ZodTypeAny = typeof report>(
    key: string,
    spec: AgentSpec<O>
  ): Promise<Result<z.output<O>>>;
}
interface Cmd {
  <O extends z.ZodTypeAny = typeof report>(
    key: string,
    run: string,
    o?: CmdOptions<O>
  ): Promise<Passed<z.output<O>>>;
  try<O extends z.ZodTypeAny = typeof report>(
    key: string,
    run: string,
    o?: CmdOptions<O>
  ): Promise<Result<z.output<O>>>;
}

const DIRECTIVE: Record<Mode, string | undefined> = {
  read: undefined,
  'code-only':
    'Write and commit code only. Do not compile, build or run tests; an integrator verifies later.',
  verify: 'Build and run the relevant checks. Fix only what fails. Commit.',
};
const retriesSchema = z.number().int().min(0).max(5);
const modeSchema = z.enum(['read', 'code-only', 'verify']);

type WorkflowConfig = {
  goal: string;
  /** default: the git toplevel of the CLI's cwd (the host fills it) */
  repo?: string;
  base?: string;
  /** default { usd: 50, hours: 24 } */
  budget?: { usd: number; hours: number };
  /** default { claude: 2, codex: 4, gemini: 2, build: 1, gpu: 1 } */
  pools?: Record<string, number>;
  rules?: string[];
  done?: ContractInput['done'];
  /** default 'owner' */
  leader?: `buddy:${string}`;
  /** prepended to every agent step's contextFiles */
  contextFiles?: string[];
  /** prepended to every agent step's unkeyedContext */
  unkeyedContext?: string[];
  /** every = minutes */
  reflect?: { by: string; every: number; brief?: string | FileRef; usd?: number };
  run(): Promise<unknown>;
};

type Host = { io: ReturnType<typeof connect>; config: WorkflowConfig };
// One workflow per plan process. Set only while run() is live, so a stray call fails loudly.
let host: Host | undefined;
const live = (what: string): Host => {
  if (!host) throw new Error(`${what} must be called inside workflow({ run }).`);
  return host;
};

const unique = (...lists: (readonly string[] | undefined)[]) => [
  ...new Set(lists.flatMap((l) => l ?? [])),
];
const isHeld = (v: unknown): v is Held<unknown> =>
  typeof v === 'object' &&
  v !== null &&
  'out' in v &&
  typeof (v as { ref?: { id?: unknown } }).ref?.id === 'string';

// A typo'd option must not vanish silently when the plan is run without tsc (gates strict: false).
const known = (what: string, spec: object, keys: readonly string[]) => {
  const extra = Object.keys(spec).filter((k) => !keys.includes(k));
  if (extra.length) throw new Error(`${what}: unknown option ${extra.join(', ')}`);
};
const COMMON = ['on', 'locks', 'retries', 'minutes'];
const AGENT_KEYS = [
  ...COMMON,
  ...['by', 'brief', 'mode', 'reads', 'contextFiles', 'unkeyedContext', 'returns', 'web', 'usd'],
  'judge',
];

function compileAgent(h: Host, key: string, spec: AgentSpec<z.ZodTypeAny>): Call {
  known(`agent ${key}`, spec, AGENT_KEYS);
  const mode = modeSchema.parse(spec.mode ?? 'read');
  const directive = DIRECTIVE[mode];
  checkNeeds(spec.locks);
  const held = (spec.reads ?? []).filter((r): r is Held<unknown> => typeof r !== 'string');
  const paths = (spec.reads ?? []).filter((r): r is string => typeof r === 'string');
  const context = unique(h.config.contextFiles, spec.contextFiles);
  const unkeyed = unique(h.config.unkeyedContext, spec.unkeyedContext);
  const inputs: CallOptions = {
    ...(held.length ? { reads: held } : {}),
    ...(spec.on ? { on: spec.on } : {}),
  };
  const brief: string | FileRef =
    typeof spec.brief === 'string'
      ? `${z.string().min(1).parse(spec.brief)}${directive ? `\n\n${directive}` : ''}`
      : // briefs.ts renders the suffix after the pinned file and hashes it with the brief.
        ({
          file: z.string().min(1).parse(spec.brief.file),
          ...(directive ? { suffix: directive } : {}),
        } as FileRef);
  // Same field order as expedition()'s calls; new fields last and only when used (T1).
  return {
    key,
    usd: capSchema.shape.usd.parse(spec.usd ?? 1),
    minutes: capSchema.shape.minutes.parse(spec.minutes ?? 20),
    needs: [...(spec.locks ?? (mode === 'verify' ? ['build'] : []))],
    inputs,
    output: jsonSchema(spec.returns ?? report),
    t: 'agent',
    by: z.string().min(1).parse(spec.by),
    brief,
    reads: paths,
    web: spec.web ?? false,
    checkout: mode !== 'read',
    judge: spec.judge,
    ...(context.length ? { context } : {}),
    ...(unkeyed.length ? { unkeyed } : {}),
    ...(spec.retries !== undefined ? { retries: retriesSchema.parse(spec.retries) } : {}),
  };
}

function compileCmd(key: string, run: string, o: CmdOptions<z.ZodTypeAny> = {}): Call {
  known(`cmd ${key}`, o, [...COMMON, 'returns']);
  checkNeeds(o.locks);
  return {
    key,
    usd: 0,
    minutes: capSchema.shape.minutes.parse(o.minutes ?? 20),
    needs: [...(o.locks ?? [])],
    inputs: o.on ? { on: o.on } : {},
    output: o.returns ? jsonSchema(o.returns) : null,
    t: 'command',
    command: z.string().min(1).parse(run),
    ...(o.retries !== undefined ? { retries: retriesSchema.parse(o.retries) } : {}),
  };
}

const settle = async (
  what: string,
  key: string,
  returns: z.ZodTypeAny | undefined,
  compile: (h: Host) => Call
) => {
  const h = live(what);
  return typed(key, returns, await h.io.call(compile(h))) as Result<unknown>;
};
const required = async (r: Promise<Result<unknown>>, key: string) => {
  const result = await r;
  if (result.t !== 'passed') throw new StepError(key, result);
  return result;
};

const tryAgent = (key: string, spec: AgentSpec<z.ZodTypeAny>) =>
  settle('agent()', key, spec.returns, (h) => compileAgent(h, key, spec));
export const agent = Object.assign(
  (key: string, spec: AgentSpec<z.ZodTypeAny>) => required(tryAgent(key, spec), key),
  { try: tryAgent }
) as Agent;

const tryCmd = (key: string, run: string, o?: CmdOptions<z.ZodTypeAny>) =>
  settle('cmd()', key, o?.returns, () => compileCmd(key, run, o));
export const cmd = Object.assign(
  (key: string, run: string, o?: CmdOptions<z.ZodTypeAny>) => required(tryCmd(key, run, o), key),
  { try: tryCmd }
) as Cmd;

export const ask = async (q: string): Promise<string> => askVia(live('ask()').io, q);
export const confirm = async (q: string): Promise<boolean> => confirmVia(live('confirm()').io, q);

// Promise.all rejects on the first failure and leaves siblings pending, and a plan that then returns
// ends `threw` with unawaited steps (T20). Both helpers settle every branch first.
// Guard: expedition-author "parallel waits for every branch".
type Branch<T> = Promise<T> | (() => Promise<T>);
const begin = <T>(b: Branch<T>): Promise<T> =>
  typeof b === 'function' ? (async () => b())() : Promise.resolve(b);

export async function parallel<T extends readonly unknown[]>(
  ...branches: { [K in keyof T]: Branch<T[K]> }
): Promise<T> {
  const settled = await Promise.allSettled((branches as readonly Branch<unknown>[]).map(begin));
  const failed = settled.find((s) => s.status === 'rejected');
  if (failed) throw failed.reason;
  return settled.map((s) => (s as PromiseFulfilledResult<unknown>).value) as unknown as T;
}

export function pipeline<I, A>(
  items: readonly I[],
  s1: (item: I) => Promise<A>
): Promise<(A | undefined)[]>;
export function pipeline<I, A, B>(
  items: readonly I[],
  s1: (item: I) => Promise<A>,
  s2: (prev: A, item: I) => Promise<B>
): Promise<(B | undefined)[]>;
export function pipeline<I, A, B, C>(
  items: readonly I[],
  s1: (item: I) => Promise<A>,
  s2: (prev: A, item: I) => Promise<B>,
  s3: (prev: B, item: I) => Promise<C>
): Promise<(C | undefined)[]>;
export function pipeline<I, A, B, C, D>(
  items: readonly I[],
  s1: (item: I) => Promise<A>,
  s2: (prev: A, item: I) => Promise<B>,
  s3: (prev: B, item: I) => Promise<C>,
  s4: (prev: C, item: I) => Promise<D>
): Promise<(D | undefined)[]>;
/** Item i enters stage n+1 the moment ITS stage n resolves: no wave barrier between stages. */
export async function pipeline(
  items: readonly unknown[],
  ...stages: ((a: unknown, b?: unknown) => Promise<unknown>)[]
): Promise<unknown[]> {
  const settled = await Promise.allSettled(
    items.map(async (item) => {
      let prev: unknown = await stages[0]!(item);
      for (const s of stages.slice(1)) prev = await s(prev, item);
      return prev;
    })
  );
  // A StepError drops only its own item; anything else is a plan bug, rethrown once all settle.
  const fatal = settled.find((s) => s.status === 'rejected' && !(s.reason instanceof StepError));
  if (fatal) throw (fatal as PromiseRejectedResult).reason;
  return settled.map((s) => (s.status === 'fulfilled' ? s.value : undefined));
}

const DEFAULT_BUDGET = { usd: 50, hours: 24 };
const DEFAULT_POOLS = { claude: 2, codex: 4, gemini: 2, build: 1, gpu: 1 };

export function workflow(config: WorkflowConfig): Plan {
  return {
    [Symbol.for('expedition.start')]: async () => {
      const io = connect();
      const defaults = [
        ...(config.budget ? [] : [`budget = ${JSON.stringify(DEFAULT_BUDGET)}`]),
        ...(config.leader ? [] : ['leader = owner']),
      ];
      // Absent fields stay absent: the host fills repo, Contract defaults leader. Defaults are finite (T10).
      const contract: WireContract = {
        goal: config.goal,
        ...(config.leader ? { leader: config.leader } : {}),
        ...(config.repo ? { repo: config.repo } : {}),
        ...(config.base ? { base: config.base } : {}),
        budget: config.budget ?? DEFAULT_BUDGET,
        rules: config.rules ?? [],
        done: config.done ?? [],
        pools: config.pools ?? DEFAULT_POOLS,
        ...(config.reflect ? { reflect: config.reflect } : {}),
      };
      io.send({ t: 'contract', contract, defaults });
      host = { io, config };
      await io.finish(async () => {
        try {
          const out = await config.run();
          return isHeld(out) ? out : { out, ref: { id: 'workflow' } };
        } finally {
          host = undefined;
        }
      });
    },
  };
}
