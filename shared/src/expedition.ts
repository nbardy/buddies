import { z } from 'zod';

export const ExpeditionPreview = z.object({
  goal: z.string(),
  leader: z.string(),
  repo: z.string(),
  start: z.object({ commit: z.string(), line: z.string() }).optional(),
  budget: z.object({ usd: z.number().optional(), hours: z.number() }),
  costUsd: z.number().optional(),
  firstWave: z.array(z.object({ key: z.string(), who: z.string(), usd: z.number().optional() })),
  defaults: z.array(z.string()),
});
export const ExpeditionProposal = z.object({
  file: z.string(),
  hash: z.string(),
  workspaceId: z.string(),
  source: z.string().optional(),
  preview: ExpeditionPreview,
});
export type ExpeditionProposal = z.infer<typeof ExpeditionProposal>;
export const EXPEDITION_PROPOSAL = 'expedition-small:';
export type ExpeditionRef = { id: string; commit?: string; base?: string };
export type ExpeditionResult =
  | { t: 'passed' | 'failed'; out: unknown; ref: ExpeditionRef; why?: string }
  | { t: 'errored'; why: string; salvageCommit?: string; conversationId?: string }
  | { t: 'cancelled'; partial: ExpeditionRef }
  | { t: 'refused'; reason: string };
export type ExpeditionStep = {
  key: string;
  hash: string;
  who: string;
  state: string;
  cost: number;
  attempt?: number;
  why?: string;
  conversationId?: string;
  commit?: string;
};
export type ExpeditionQuestion = {
  key: string;
  question: string;
  kind: 'text' | 'confirm' | 'manager';
};
export type ExpeditionView = {
  id: string;
  workspaceId: string;
  at: number;
  repo: string;
  managerId: string;
  status: 'running' | 'paused' | 'held' | 'met' | 'stopped';
  goal: string;
  budget: { usd?: number; hours: number };
  spend: number;
  reserved: number;
  steps: ExpeditionStep[];
  questions: ExpeditionQuestion[];
  versions: number[];
  reason?: string;
};

/** `proposed` and `declined` are a Buddy's proposal before the owner decided; the id becomes the run's on approval. */
export const ExpeditionStatus = z.enum([
  'proposed',
  'declined',
  'running',
  'paused',
  'held',
  'met',
  'stopped',
]);

/** One row of `GET /api/expeditions`: the host's view plus what the server knows around it. */
export const ExpeditionRow = z.object({
  id: z.string(),
  workspaceId: z.string(),
  at: z.number(),
  /** The git checkout the plan runs in; a run with no recorded workspace belongs to the one holding it. */
  repo: z.string().optional(),
  managerId: z.string(),
  /**
   * An `ExpeditionStatus`, or a status a newer server added: read it through `expeditionState`,
   * which names that one `unknown`. An enum here rejected the whole list when `proposed` was added
   * (2026-12-16). Guard: client/test/unknown-variants.test.tsx.
   */
  status: z.string(),
  goal: z.string(),
  budget: z.object({ usd: z.number().optional(), hours: z.number() }),
  spend: z.number(),
  reserved: z.number(),
  reason: z.string().optional(),
  steps: z.array(
    z.object({
      key: z.string(),
      who: z.string(),
      state: z.string(),
      cost: z.number(),
      attempt: z.number().optional(),
      why: z.string().optional(),
      conversationId: z.string().optional(),
      commit: z.string().optional(),
    })
  ),
  questions: z.array(
    z.object({ key: z.string(), question: z.string(), kind: z.enum(['text', 'confirm']) })
  ),
  /** The main checkout of the repo when `repo` is a linked git worktree of it. */
  mainRepo: z.string().optional(),
  /** What the owner decides on: present while the row is a proposal (`hash` is what Approve must echo). */
  proposal: z.object({ hash: z.string(), preview: ExpeditionPreview }).optional(),
  /** When the run's state last changed (ms). */
  updatedAt: z.number().optional(),
  workspaceName: z.string().optional(),
  managerName: z.string().optional(),
  /**
   * The owner's chat about this expedition: a thread in the owner's DM with `buddyId` (its
   * manager, or the Buddy the owner named for a run with none). Absent until the first message.
   */
  chat: z.object({ channelId: z.string(), rootId: z.string(), buddyId: z.string() }).optional(),
});
export type ExpeditionRow = z.infer<typeof ExpeditionRow>;

/** What the owner sees: a running run with a question open is waiting on the owner. */
export type ExpeditionState =
  | 'proposed'
  | 'declined'
  | 'running'
  | 'waiting'
  | 'paused'
  | 'held'
  | 'done'
  | 'stopped'
  | 'unknown';
export const expeditionState = (
  row: Pick<ExpeditionRow, 'status' | 'questions'>
): ExpeditionState => {
  const status = ExpeditionStatus.safeParse(row.status);
  if (!status.success) return 'unknown';
  if (status.data === 'met') return 'done';
  return status.data === 'running' && row.questions.length > 0 ? 'waiting' : status.data;
};
