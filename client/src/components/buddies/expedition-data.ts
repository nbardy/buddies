import { ExpeditionRow, type ExpeditionState, expeditionState } from '@unleashd/shared';
import { z } from 'zod';
import { wire } from '../../hooks/usePolledFetch';

// The owner's read of the expedition host: one list, one run, one answer.
export const EXPEDITIONS_URL = '/api/expeditions';
/** A channel post about an expedition names it in `evidence` (the post's own ref list). */
export const EXPEDITION_REF = 'expedition:';
export const expeditionOfPost = (post: { evidence?: string[] }) =>
  post.evidence?.find((ref) => ref.startsWith(EXPEDITION_REF))?.slice(EXPEDITION_REF.length);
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

/** Nothing more will happen to it: done, stopped, or a declined proposal. */
export const isSettled = (row: ExpeditionRow) =>
  ['done', 'stopped', 'declined'].includes(expeditionState(row));

/** One owner POST on a run; a non-2xx answer throws the server's `{error}` text. */
async function post(id: string, action: string, body: unknown): Promise<void> {
  const response = await fetch(`${expeditionUrl(id)}/${action}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });
  if (response.ok) return;
  const payload = (await response.json().catch(() => ({}))) as { error?: string };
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
