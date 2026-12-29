import { ExpeditionRow, type ExpeditionState, expeditionState } from '@unleashd/shared';
import { z } from 'zod';
import { wire } from '../../hooks/usePolledFetch';

// The owner's read of the expedition host: one list, one run, one answer.
export const EXPEDITIONS_URL = '/api/expeditions';
const EXPEDITION_REF = 'expedition:';

/** One card per run, in evidence order, as in the native PostEvidenceParser. */
export function expeditionIds(evidence: readonly string[]): readonly string[] {
  if (!evidence.length) return evidence;
  const ids = new Set<string>();
  for (const entry of evidence) {
    const ref = entry.trim();
    if (!ref.startsWith(EXPEDITION_REF)) continue;
    const id = ref.slice(EXPEDITION_REF.length).trim();
    if (id) ids.add(id);
  }
  return [...ids];
}

export const expeditionUrl = (id: string) => `${EXPEDITIONS_URL}/${encodeURIComponent(id)}`;
export const expeditionsResource = () => wire(EXPEDITIONS_URL, z.array(ExpeditionRow));
export const expeditionResource = (id: string) => wire(expeditionUrl(id), ExpeditionRow);

export const EXPEDITION_STATE: Record<ExpeditionState, string> = {
  proposed: 'Waiting for your approval',
  declined: 'Declined',
  running: 'Running',
  waiting: 'Waiting on you',
  paused: 'Paused',
  held: 'Held',
  done: 'Done',
  stopped: 'Stopped',
  unknown: 'Reload the page to see its state',
};

export const EXPEDITION_STATE_SHORT: Record<ExpeditionState, string> = {
  proposed: 'Needs approval',
  declined: 'Declined',
  running: 'Running',
  waiting: 'Needs input',
  paused: 'Paused',
  held: 'Held',
  done: 'Done',
  stopped: 'Stopped',
  unknown: 'Unknown',
};

export type ExpeditionTone = 'attention' | 'running' | 'paused' | 'done' | 'stopped';

export function expeditionTone(state: ExpeditionState): ExpeditionTone {
  switch (state) {
    case 'waiting':
    case 'proposed':
      return 'attention';
    case 'running':
      return 'running';
    case 'paused':
    case 'held':
    case 'unknown':
      return 'paused';
    case 'done':
      return 'done';
    case 'stopped':
    case 'declined':
      return 'stopped';
  }
}

/** Nothing more will happen to it: done, stopped, or a declined proposal. */
export const isSettled = (row: ExpeditionRow) =>
  ['done', 'stopped', 'declined'].includes(expeditionState(row));

/** Needs an explicit decision from the owner right now (approval or answer). */
export const needsOwnerAttention = (row: ExpeditionRow) => {
  const state = expeditionState(row);
  return state === 'waiting' || state === 'proposed';
};

/** Actively executing right now (running or waiting on an answer mid-run). */
export const isRunningExpedition = (row: ExpeditionRow) => {
  const state = expeditionState(row);
  return state === 'running' || state === 'waiting';
};

export type WorkspaceRef = { id: string; name: string; rootPath: string };

const pathContains = (rootPath: string, candidate?: string) =>
  !!candidate && (candidate === rootPath || candidate.startsWith(`${rootPath}/`));

/**
 * Resolve which workspace owns an expedition.
 * A workspace-bound run names its `workspaceId` directly; a standalone CLI run (`workspaceId === 'local'`)
 * belongs to the workspace with the most specific matching `rootPath` (longest prefix wins so a nested
 * project repo does not falsely belong to a parent portfolio folder).
 */
export function resolveExpeditionWorkspace(
  row: Pick<ExpeditionRow, 'workspaceId' | 'repo' | 'mainRepo'>,
  workspaces: readonly WorkspaceRef[]
): WorkspaceRef | null {
  if (row.workspaceId !== 'local') {
    return workspaces.find((ws) => ws.id === row.workspaceId) ?? null;
  }
  let best: WorkspaceRef | null = null;
  for (const ws of workspaces) {
    if (!ws.rootPath) continue;
    if (pathContains(ws.rootPath, row.repo) || pathContains(ws.rootPath, row.mainRepo)) {
      if (!best || ws.rootPath.length > best.rootPath.length) best = ws;
    }
  }
  return best;
}

/**
 * Whether an expedition belongs to a workspace. When the full workspace list is passed, a standalone
 * `local` run belongs only to its most specific matching workspace.
 */
export function expeditionInWorkspace(
  row: Pick<ExpeditionRow, 'workspaceId' | 'repo' | 'mainRepo'>,
  workspaceId: string,
  rootPath?: string | null,
  allWorkspaces?: readonly WorkspaceRef[]
): boolean {
  if (row.workspaceId === workspaceId) return true;
  if (row.workspaceId !== 'local') return false;
  if (allWorkspaces && allWorkspaces.length > 0) {
    return resolveExpeditionWorkspace(row, allWorkspaces)?.id === workspaceId;
  }
  return !!rootPath && (pathContains(rootPath, row.repo) || pathContains(rootPath, row.mainRepo));
}

/** Human-readable workspace or repo label for an expedition row. */
export function expeditionProjectLabel(
  row: Pick<ExpeditionRow, 'workspaceId' | 'workspaceName' | 'repo' | 'mainRepo'>,
  workspaces: readonly WorkspaceRef[] = []
): { name: string; workspaceId: string | null } {
  const matched = resolveExpeditionWorkspace(row, workspaces);
  const repo = row.mainRepo ?? row.repo;
  const repoBase = repo?.split('/').filter(Boolean).pop();
  if (matched) {
    // A standalone local run nested inside a broad portfolio workspace (e.g. ~/git/loft inside
    // ~/git) should display its own repo folder name rather than the parent portfolio name.
    const exactMatch =
      row.workspaceId !== 'local' ||
      row.repo === matched.rootPath ||
      row.mainRepo === matched.rootPath;
    return {
      name: exactMatch ? matched.name : (repoBase ?? matched.name),
      workspaceId: matched.id,
    };
  }
  if (row.workspaceName) {
    return {
      name: row.workspaceName,
      workspaceId: row.workspaceId !== 'local' ? row.workspaceId : null,
    };
  }
  if (repoBase) return { name: repoBase, workspaceId: null };
  return { name: 'Local', workspaceId: null };
}

const STATE_RANK: Record<ExpeditionState, number> = {
  waiting: 0,
  proposed: 1,
  running: 2,
  held: 3,
  paused: 4,
  unknown: 5,
  done: 6,
  stopped: 7,
  declined: 8,
};

/** Sort expeditions by urgency (needs owner → running → held/paused → settled), then newest change first. */
export function sortExpeditions(rows: readonly ExpeditionRow[]): ExpeditionRow[] {
  return [...rows].sort((a, b) => {
    const rankDiff = STATE_RANK[expeditionState(a)] - STATE_RANK[expeditionState(b)];
    if (rankDiff !== 0) return rankDiff;
    return (b.updatedAt ?? b.at) - (a.updatedAt ?? a.at);
  });
}

export type ExpeditionStepCounts = {
  total: number;
  running: number;
  queued: number;
  passed: number;
  failed: number;
  settled: number;
};

export function expeditionStepCounts(row: Pick<ExpeditionRow, 'steps'>): ExpeditionStepCounts {
  let running = 0;
  let queued = 0;
  let passed = 0;
  let failed = 0;
  let settled = 0;
  for (const step of row.steps) {
    if (step.state === 'running') running++;
    else if (step.state === 'queued') queued++;
    else {
      settled++;
      if (step.state === 'passed') passed++;
      else if (step.state === 'failed' || step.state === 'errored') failed++;
    }
  }
  return { total: row.steps.length, running, queued, passed, failed, settled };
}

export function formatUsd(amount: number): string {
  if (amount >= 1000 && Number.isInteger(amount)) return `$${amount.toLocaleString('en-US')}`;
  if (amount >= 100) return `$${amount.toFixed(0)}`;
  return `$${amount.toFixed(2)}`;
}

/** Summarize an expedition collection for rail/nav badges and headers. */
export function summarizeExpeditions(rows: readonly ExpeditionRow[]) {
  let active = 0;
  let running = 0;
  let needsAttention = 0;
  for (const row of rows) {
    if (!isSettled(row)) active++;
    if (isRunningExpedition(row)) running++;
    if (needsOwnerAttention(row)) needsAttention++;
  }
  return { total: rows.length, active, running, needsAttention };
}

/** One owner POST on a run, answering its JSON; a non-2xx answer throws the server's `{error}` text. */
async function post<T = void>(id: string, action: string, body: unknown): Promise<T> {
  const response = await fetch(`${expeditionUrl(id)}/${action}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });
  const payload = (await response.json().catch(() => ({}))) as { error?: string };
  if (response.ok) return payload as T;
  throw new Error(payload.error ?? `Request failed (${response.status})`);
}

/** Answer a pending question. */
export const answerExpedition = (id: string, key: string, value: string | boolean) =>
  post(id, 'answer', { key, value });

/** Start the proposed run; `hash` is the plan the owner was shown, so a changed plan is refused. */
export const approveExpedition = (id: string, hash: string) => post(id, 'approve', { hash });

export const declineExpedition = (id: string) => post(id, 'decline', {});

export const pauseExpedition = (id: string, why?: string) => post(id, 'pause', why ? { why } : {});

export const resumeExpedition = (id: string, why?: string) =>
  post(id, 'resume', why ? { why } : {});

export type ExpeditionChatThread = NonNullable<ExpeditionRow['chat']>;

/** The expedition's chat thread, made on the owner's first message; `buddyId` only for a run with no manager. */
export const openExpeditionChat = (id: string, buddyId: string | null) =>
  post<ExpeditionChatThread>(id, 'chat', buddyId ? { buddyId } : {});
