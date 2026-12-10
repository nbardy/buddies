import type { Inbox, Post, Run, RunRow, Task } from '@unleashd/buddies-core';
import { bodyText } from '@unleashd/shared';
import type { MessageSource } from '../conversations/messages';
import { CoreError, pick } from './core';

// Fix-guard: slim tool views (`tasks get` was 60-95k chars). Guard: buddies-v2 "slim read surface".
const clip = (text: string, max: number) => (text.length <= max ? text : `${text.slice(0, max)}…`);
export const PREVIEW_CHARS = 300;
const ERROR_CHARS = 500;
export const EVIDENCE_MAX_ENTRIES = 32;
export const EVIDENCE_MAX_CHARS = 500;
/** Evidence is capped where WRITTEN; the error names the entry, so the writer cites a file. */
export function checkedEvidence(evidence: readonly string[]): readonly string[] {
  const fail = (detail: string) => new CoreError('invalid', `task evidence ${detail}`);
  if (evidence.length > EVIDENCE_MAX_ENTRIES)
    throw fail(
      `takes at most ${EVIDENCE_MAX_ENTRIES} entries, got ${evidence.length}. Keep the newest pointers; long content goes in a file`
    );
  const long = evidence.findIndex((entry) => entry.length > EVIDENCE_MAX_CHARS);
  if (long >= 0)
    throw fail(
      `entry ${long} is ${evidence[long].length} chars (max ${EVIDENCE_MAX_CHARS}). Put the content in a file and cite its path`
    );
  return evidence;
}
const postPreview = (post: Post) => ({
  ...pick(post, 'id channelId author rootId replyToId taskId purpose request createdAt'),
  bodyChars: post.body.length,
  body: clip(post.body, PREVIEW_CHARS),
});
/** Requests as previews (`channel_read` has the body); channels only if unread (F8: 17k inbox). */
export const inboxView = ({ channels, ...inbox }: Inbox) => ({
  ...inbox,
  channels: channels.filter((row) => row.unread > 0),
  readChannels: channels.filter((row) => row.unread === 0).length,
  requests: inbox.requests.map(postPreview),
  waitingOn: inbox.waitingOn.map(postPreview),
});
type TaskDetail = { task: Task; channel: unknown; children: Task[]; comments: Post[] };
export const taskDetailView = ({ task, channel, children, comments }: TaskDetail) => ({
  task: { ...task, evidence: task.evidence.map((entry) => clip(entry, EVIDENCE_MAX_CHARS)) },
  channel,
  children: children.map((child) => pick(child, 'id ownerId title status paused updatedAt')),
  comments: comments.map((post) => ({
    ...pick(post, 'id author createdAt'),
    evidenceCount: post.evidence.length,
    bodyChars: post.body.length,
    body: clip(post.body, PREVIEW_CHARS),
  })),
});
// Run rows with what each run is FOR (post `purpose`, Task title: F4); `runs get` has the error.
export const runRowsView = (rows: RunRow[]) =>
  rows.map((row) => ({
    ...row,
    purpose: row.purpose ?? null,
    taskTitle: row.taskTitle ?? null,
    error: row.error === undefined ? undefined : clip(row.error, ERROR_CHARS),
  }));
export const TAIL_MAX = 20;
const TAIL_TEXT_CHARS = 600;
const TAIL_ARGS_CHARS = 200;
const TAIL_ROWS_PER_ENTRY = 4; // an assistant turn is text then a row per tool call
/** The last `n` assistant entries of a run (text, tool names, clipped args): audit-only (L2). */
export async function runTail(messages: MessageSource, run: Run, n: number) {
  if (run.conversationId === undefined) return [];
  const probe = await messages(run.conversationId, { afterSeq: -1, limit: 1 });
  if (probe === null) return [];
  const limit = n * TAIL_ROWS_PER_ENTRY;
  const afterSeq = Math.max(-1, probe.total - 1 - limit);
  const page = await messages(run.conversationId, { afterSeq, limit });
  return (page?.messages ?? [])
    .filter((m) => m.role === 'assistant' && (m.body.t === 'parts' || m.body.text !== ''))
    .slice(-n)
    .map(({ timestamp, body }) => ({
      at: timestamp,
      text: clip(bodyText(body), TAIL_TEXT_CHARS) || undefined,
      tools: (body.t === 'text' ? [] : body.parts).flatMap((part) =>
        part.t === 'tool'
          ? [{ name: part.name, args: clip(JSON.stringify(part.input ?? null), TAIL_ARGS_CHARS) }]
          : []
      ),
    }));
}
