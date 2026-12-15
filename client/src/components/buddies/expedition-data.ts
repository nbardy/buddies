import { ExpeditionRow, type ExpeditionState } from '@unleashd/shared';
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
  running: 'Running',
  waiting: 'Waiting on you',
  held: 'Held',
  done: 'Done',
  stopped: 'Stopped',
};

/** Answer a pending question; a non-2xx answer throws the server's `{error}` text. */
export async function answerExpedition(
  id: string,
  key: string,
  value: string | boolean
): Promise<void> {
  const response = await fetch(`${expeditionUrl(id)}/answer`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ key, value }),
  });
  if (response.ok) return;
  const payload = (await response.json().catch(() => ({}))) as { error?: string };
  throw new Error(payload.error ?? `Request failed (${response.status})`);
}
