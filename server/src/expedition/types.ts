import type {
  ExpeditionDiscussion,
  ExpeditionProposal,
  ExpeditionQuestion,
  ExpeditionRef,
  ExpeditionResult,
} from '@unleashd/shared';
import type { RunTurnOutcome, RunTurnRequest } from '../turns/run-turn';

export type ExecutionGate = { t: 'enabled' } | { t: 'disabled'; reason: string };

export type FileRef = { readonly file: string };
export type Mode = 'read' | 'code-only' | 'verify';
export type Held<T> = { out: T; ref: ExpeditionRef };
export type Readable = Held<unknown> | ExpeditionRef | string;
export type Result<T> =
  | Exclude<ExpeditionResult, { out: unknown }>
  | { t: 'passed'; out: T; ref: ExpeditionRef }
  | { t: 'failed'; out: T; ref: ExpeditionRef; why: string };

export type CallOptions = {
  id?: string | number;
  reads?: readonly Readable[];
  on?: Held<unknown>;
  continues?: Held<unknown>;
};

export type Cap = { usd: number; minutes: number };
export type ReflectConfig = {
  by: string;
  every: number;
  brief?: string | FileRef;
  usd?: number;
};

export type DoneCriterion =
  | { check: string }
  | { review: string; by: string }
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
  autoApply: { usd: number };
  call: Partial<Cap>;
  leaderWake?: { usd: number };
  doneReview?: Cap;
  reflect?: ReflectConfig;
};

export type ContractInput = {
  goal: string;
  leader?: string;
  repo?: string;
  base?: string;
  budget?: { usd: number; hours: number };
  rules?: string[];
  done?: DoneCriterion[];
  pools?: Record<string, number>;
  autoApply?: { usd: number };
  call?: Partial<Cap>;
  leaderWake?: { usd: number };
  doneReview?: Cap;
  reflect?: ReflectConfig;
};

// Note (T1): New optional fields MUST go last and be omitted when unused so legacy
// JSON.stringify hashes remain byte-identical across upgrades.
export type Call = {
  key: string;
  usd: number;
  minutes: number;
  needs: string[];
  inputs: CallOptions & { item?: unknown };
  output: object | null;
} & (
  | {
      t: 'agent';
      by: string;
      brief: string | FileRef;
      reads: string[];
      web: boolean;
      checkout: boolean;
      judge?: { check: string } | { review: string; by: string };
      context?: string[];
      unkeyed?: string[];
      retries?: number;
    }
  | {
      t: 'command';
      command: string;
      retries?: number;
    }
  | {
      t: 'question';
      question: string;
      kind: 'text' | 'confirm' | 'manager';
      retries?: number;
    }
);

export type Message =
  | { t: 'contract'; contract: ContractInput; defaults: string[] }
  | { t: 'call'; seq: number; call: Call }
  | { t: 'waiting'; on: number[] }
  | { t: 'end'; result: Held<unknown> }
  | { t: 'error'; why: string };

export type Plan = {
  [k: symbol]: () => Promise<void>;
};

export type Revision = {
  from: number;
  reopen?: boolean;
  hash: string;
  contract: Contract;
  why: string;
  keep: string[];
};

export type Open = 'retry' | 'transient' | 'dropped';
export type RetryClass = 'transport' | 'answer';

export type Receipt = {
  result: ExpeditionResult;
  cost: number;
  conversationId?: string;
  commit?: string;
  why?: string;
  review?: Receipt & { who: string };
  retry?: RetryClass;
};

export type Entry =
  | {
      t: 'launch';
      workspaceId: string;
      contract: Contract;
      repo: string;
      base: string;
      baseLine: string;
      at: number;
    }
  | {
      t: 'plan';
      version: number;
      hash: string;
      revision?: Revision;
      retire?: string[];
      approval?: string;
      pins?: Record<string, string>;
    }
  | { t: 'pin'; version: number; path: string; sha: string }
  | { t: 'start'; call: Call; hash: string; attempt?: number }
  | { t: 'abort'; hash: string; attempt: number; by: 'owner' | 'reflect'; why: string }
  | { t: 'result'; key: string; hash: string; receipt: Receipt; attempt?: number; open?: Open }
  | { t: 'wake'; key: string; cost: number }
  | { t: 'discussion'; thread: ExpeditionDiscussion }
  | ({ t: 'question'; revision?: Revision } & ExpeditionQuestion)
  | { t: 'answer'; key: string; value: unknown }
  | { t: 'status'; status: 'running' | 'held' | 'met' | 'stopped'; reason?: string };

export type Seat = { provider: string; model: string; effort: string };

export type Beat = {
  at: number;
  phase: 'queued' | 'running' | 'judging';
  pid?: number;
  tokens?: { in: number; out: number };
  usd?: number;
  tools?: number;
  last?: string;
};

export type Locks = {
  acquire(
    names: readonly string[],
    limits: Record<string, number>,
    signal: AbortSignal
  ): Promise<() => void>;
};

export type CallDeps = {
  runTurn(r: RunTurnRequest, beat?: (b: Beat) => void): Promise<RunTurnOutcome>;
  cancelTurn(key: string): Promise<void>;
  resolve(who: string): Promise<Seat>;
};

export type ExecuteAt = {
  token: string;
  attempt?: number;
  folder: string;
  repo: string;
  base: string;
  contract: Contract;
  signal: AbortSignal;
  text?: { brief: string; context: Array<{ path: string; content: string }> };
  beat?: (b: Beat) => void;
};

export type PlanChild = {
  kill(): Promise<void>;
  closed: Promise<void>;
};

export type RunPlanFn = (
  file: string,
  receive: (m: Message, reply: (result: unknown) => void) => void
) => PlanChild;

export type GatesResult = {
  contract: Contract;
  preview: ExpeditionProposal['preview'];
  calls: Call[];
  pins?: Record<string, string>;
};

export type GatesFn = (
  inputFile: string,
  known?: (c: Call) => ExpeditionResult | undefined,
  source?: string,
  options?: { repo?: string; strict?: boolean; runFolder?: string }
) => Promise<GatesResult>;

export type Actor = { t: 'buddy'; id: string } | { t: 'owner' };

export type InboxCommand =
  | { id: string; do: 'abort'; key: string; why: string }
  | { id: string; do: 'answer'; key: string; value: string | boolean }
  | { id: string; do: 'rewrite'; why: string }
  | { id: string; do: 'continue'; why: string }
  | { id: string; do: 'stop'; why: string; keepWorktrees?: boolean };

export type InboxReply = { id: string; ok: true; view?: unknown } | { id: string; ok: false; error: string };

export type GraphNode = {
  sid: string;
  key: string;
  hash: string;
  who: string;
  state: string;
  attempt: number;
  cost: number;
  commit?: string;
  why?: string;
  beat?: Beat;
};

export type GraphEdge = { from: string; to: string; kind: 'on' | 'reads' };
export type GraphView = { nodes: GraphNode[]; edges: GraphEdge[] };

export type Ports = CallDeps & {
  root: string;
  gate: ExecutionGate;
  locks?: Locks;
  wake?(
    id: string,
    buddyId: string,
    question: string,
    folder: string,
    key: string
  ): Promise<void>;
  openDiscussion?(
    id: string,
    workspaceId: string,
    buddyId: string,
    folder: string
  ): Promise<ExpeditionDiscussion>;
  plans?: { run: RunPlanFn; gates: GatesFn };
  now?: () => number;
  politeness?: () => Promise<boolean>;
};
