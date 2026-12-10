import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type * as C from '@unleashd/buddies-core';
import * as S from '@unleashd/shared';
import type { Express, Request, Response } from 'express';
import multer from 'multer';
import { z } from 'zod';
import { CHANNEL_MEDIA_MAX_BYTES, channelMediaDirectory } from './channel-media';
import type { Channels } from './channels';
import * as bc from './core';
import { type BuddyEvents, announcePost } from './events';
import { resolveForWorkspace, resolvePost, wakes } from './mentions';
import type { Runner } from './runner';
import { channelsNamed } from './search-channels';
import { checkedEvidence } from './tool-views';
import { workspaceRegistration } from './workspace-registration';

const { OWNER, CoreError } = bc;
const M = S.buddyMutationRoute;
// The owner's Buddy API, behind the auth gate: acts as the Owner; bodies are parsed here (κ).
export interface BuddyRouteDeps {
  core: bc.BuddiesCore;
  events: BuddyEvents;
  runner: Runner;
  channels: Channels;
  uploadsRoot(): string;
  channelChanged(channelId: string, threads: S.ChannelThreads): void;
  onBuddyArchived(buddyId: string): void;
  createBuilderConversation(workingDirectory?: string): Promise<{ conversationId: string }>;
}
export const REQUEST_PREVIEW_CHARS = 600;
export function previewPost<T extends { body: string }>(post: T): T {
  if (post.body.length <= REQUEST_PREVIEW_CHARS) return post;
  const cut = post.body.slice(0, REQUEST_PREVIEW_CHARS).replace(/[\uD800-\uDBFF]$/, '');
  return { ...post, body: `${cut}…` };
}
export const clipPost = <T extends { body: string }>(post: T): T & { clippedFrom?: number } =>
  previewPost(post) === post ? post : { ...previewPost(post), clippedFrom: post.body.length };
// Fix-guard: Threads cards sent whole bodies (144 KB a page). Guard: "threads route clips long bodies".
export const clipFollowedThreads = (followed: C.FollowedThreads): C.FollowedThreads => ({
  ...followed,
  threads: followed.threads.map((thread) => ({
    ...thread,
    root: clipPost(thread.root),
    tail: { ...thread.tail, posts: thread.tail.posts.map(clipPost) },
  })),
});
/** κ for "New workspace": the real path, so `~/x`, `/x/` and a symlink find the one workspace. */
function workspaceInput(raw: unknown): { name: string; rootPath: string } {
  const { name, rootPath: typed } = S.WorkspaceSchema.parse(raw);
  const home = typed === '~' || typed.startsWith('~/');
  const expanded = home ? path.join(os.homedir(), typed.slice(1)) : typed;
  if (!path.isAbsolute(expanded)) throw new CoreError('invalid', `not an absolute path: ${typed}`);
  if (!fs.existsSync(expanded) || !fs.statSync(expanded).isDirectory())
    throw new CoreError('invalid', `not a directory: ${typed}`);
  const rootPath = fs.realpathSync(expanded);
  if (rootPath === path.parse(rootPath).root)
    throw new CoreError('invalid', 'the filesystem root cannot be a workspace');
  return { name: name ?? path.basename(rootPath), rootPath };
}
// Keyset pages on `Post.ord`, never timestamps; `from` is a permalink's page (T22).
const CursorSchema = z.object({
  before: z.string().optional(),
  from: z.string().min(1).optional(),
  limit: z.coerce.number().int().min(1).max(200).default(50),
});
function scopeOf(scope: string, scopeId: string | undefined): C.DocScope {
  if (scope === 'buddy') return { kind: 'buddy' };
  if (scope !== 'workspace') throw new Error(`unknown doc scope ${scope}`);
  const workspaceId = z.string().min(1, `scope ${scope} needs a scopeId`).parse(scopeId);
  return { kind: 'workspace', workspaceId };
}
export type OwnerPostInput = Omit<z.infer<typeof S.PostBodySchema>, 'asBuddyId' | 'mentionConfigs'>;
// Pattern: one-write-path (docs/patterns.md#one-write-path) — every owner-side post (and upstream).
export async function publishOwnerPost(
  deps: Pick<BuddyRouteDeps, 'core' | 'events' | 'uploadsRoot'>,
  author: C.Actor,
  ref: C.ChannelRef,
  input: OwnerPostInput,
  chosen: readonly S.OwnerPostMentionConfig[]
): Promise<{ post: C.Post }> {
  const { core, events } = deps;
  const target = await core.openChannel(OWNER, ref);
  const resolved = await resolvePost(deps, target.workspaceId, target.id, input.body);
  const mentioned = new Set(resolved.mentioned.map((buddy) => buddy.id));
  const picks = new Map<string, S.ConversationConfig>();
  for (const { buddyId, config } of chosen) {
    if (!mentioned.has(buddyId) || picks.has(buddyId))
      throw new Error(`mentionConfigs must name each mentioned Buddy at most once (${buddyId})`);
    picks.set(buddyId, config);
  }
  const { body } = resolved;
  const fields = { ...input, body, mentions: wakes(target, author, input.kind, body, picks) };
  const { post, created } = await core.post(author, { kind: 'id', id: target.id }, fields);
  if (created) events.emit({ kind: 'changed' });
  if (created) events.emit({ kind: 'posted', post, channel: target });
  return { post };
}
type Method = 'get' | 'post' | 'put' | 'patch' | 'delete';
// Pattern: table-driven (docs/patterns.md#table-driven) — one row per route, one registration loop.
// Pattern: idempotency-keys (docs/patterns.md#idempotency-keys) — every owner write carries `key`.
export function registerBuddyRoutes(app: Express, deps: BuddyRouteDeps): void {
  const { core, events, runner, channels } = deps;
  // A write emits `changed`: clients refresh and the runner wakes.
  const write = async <T>(result: Promise<T>) => {
    const value = await result;
    events.emit({ kind: 'changed' });
    return value;
  };
  const p = (req: Request, name: string) => String(req.params[name]);
  const q = (req: Request, name: string) =>
    typeof req.query[name] === 'string' ? (req.query[name] as string) : undefined;
  const feedPage = (req: Request, query: C.PostQuery) => {
    const { before, from, limit } = CursorSchema.parse(req.query);
    if (from !== undefined && before !== undefined)
      throw new Error('a page is `before` a cursor or `from` a post, not both');
    if (from !== undefined) return core.listPostsFrom(OWNER, query, from, limit);
    return core.listPosts(OWNER, query, before === undefined ? null : { ord: before }, limit);
  };
  // `answers` lands in the request's own thread; a stale or forged channel id fails loudly.
  const ownerAnswer = async (channelId: string, input: z.infer<typeof S.PostBodySchema>) => {
    const { answers, body, evidence, key, replyToId, taskId, purpose, asBuddyId } = input;
    const request = input.kind === 'request' || undefined;
    const mentionConfigs = input.mentionConfigs.length > 0 || undefined;
    const fields = { replyToId, taskId, purpose, asBuddyId, 'kind request': request };
    const extras = bc.droppedFields({ ...fields, mentionConfigs });
    if (extras)
      throw new CoreError('invalid', `answers takes only body, evidence and key; drop ${extras}`);
    const { id: requestId, channelId: home } = await core.getPost(OWNER, answers as string);
    if (home !== channelId)
      throw new CoreError('invalid', `request ${requestId} is not in channel ${channelId}`);
    const channel = await core.openChannel(OWNER, { kind: 'id', id: channelId });
    const resolved = await resolveForWorkspace(core, channel.workspaceId, body);
    const answer = await write(
      core.answer(OWNER, { requestId, body: resolved.body, evidence, key })
    );
    return { post: (await announcePost(deps, OWNER, answer)).post };
  };
  const ownerPost = (raw: unknown, channelId: string) => {
    const parsed = S.PostBodySchema.parse(raw);
    if (parsed.answers !== undefined) return ownerAnswer(channelId, parsed);
    const { asBuddyId, answers: _answers, ...input } = parsed;
    const author = asBuddyId === undefined ? OWNER : bc.buddyActor(asBuddyId);
    return publishOwnerPost(
      deps,
      author,
      { kind: 'id', id: channelId },
      input,
      input.mentionConfigs
    );
  };
  const updateBuddy = async (buddyId: string, changes: C.BuddyChanges, key: string) => {
    const buddy = await write(core.updateBuddy(OWNER, { buddyId, changes, key }));
    if (buddy.status === 'archived') deps.onBuddyArchived(buddy.id);
    return buddy;
  };
  const putSchedule = (req: Request, id: string | undefined) => {
    const fields = S.ScheduleSchema.parse(req.body);
    return write(core.putSchedule(OWNER, { ...fields, id, buddyId: p(req, 'buddyId') }));
  };
  const channelAdmin = async <T>(req: Request, change: (channelId: string) => Promise<T>) => {
    const channelId = p(req, 'channelId');
    const channel = await write(change(channelId));
    deps.channelChanged(channelId, 'all');
    return channel;
  };
  const RUN_QUERIES: Record<string, (id: string) => C.RunQuery> = {
    buddyId: (buddyId) => ({ kind: 'buddy', buddyId }),
    taskId: (taskId) => ({ kind: 'task', taskId }),
    conversationId: (conversationId) => ({ kind: 'conversation', conversationId }),
    liveInWorkspace: (workspaceId) => ({ kind: 'live', workspaceId }),
  };
  const routes = {
    'GET 200 /api/buddies/unread': () => core.ownerUnread(),
    'GET 200 /api/buddies/overview': async () =>
      Promise.all(
        (await core.listWorkspaces()).map(async (w) => ({
          ...w,
          buddies: await core.listBuddies(w.id),
          taskCounts: await core.taskCounts(w.id),
        }))
      ),
    [M('workspace.create')]: async (req) =>
      write(core.createWorkspace(OWNER, await workspaceRegistration(workspaceInput(req.body)))),
    [M('builder.open')]: async (req) => {
      const { workspaceId } = S.BuilderOpenSchema.parse(req.body ?? {});
      if (workspaceId === undefined) return deps.createBuilderConversation();
      const workspace = (await core.listWorkspaces()).find((item) => item.id === workspaceId);
      if (!workspace) throw new CoreError('not_found', `workspace ${workspaceId}`);
      return deps.createBuilderConversation(workspace.rootPath);
    },
    [M('buddy.create')]: (req) => {
      const { managerId, ...input } = S.BuddyCreateSchema.parse(req.body);
      const manager = bc.managerRef(managerId ?? null);
      return write(core.createBuddy(OWNER, { ...input, manager }));
    },
    [M('direct.open')]: async (req) => {
      const buddyId = p(req, 'buddyId');
      const [chat, channel] = await Promise.all([
        channels.openDirect(buddyId),
        core.openChannel(OWNER, { kind: 'direct', members: [OWNER, bc.buddyActor(buddyId)] }),
      ]);
      return { ...chat, channelId: channel.id };
    },
    [M('buddy.wake')]: (req) => channels.wake(p(req, 'buddyId')),
    'GET 200 /api/buddies/:buddyId/direct/chain': (req) => channels.directChain(p(req, 'buddyId')),
    [M('direct.new')]: (req) =>
      channels.newDirect(p(req, 'buddyId'), S.NewDirectSchema.parse(req.body ?? {})),
    'GET 200 /api/buddies/:buddyId/docs/:kind': (req) => {
      const [buddyId, kind] = [p(req, 'buddyId'), S.BuddyDocKindSchema.parse(p(req, 'kind'))];
      if (q(req, 'all') === '1') return core.listDocs(OWNER, buddyId, kind);
      const scope = scopeOf(q(req, 'scope') ?? 'buddy', q(req, 'scopeId'));
      return core.readDoc(OWNER, { buddyId, scope, kind, name: q(req, 'name') ?? '' });
    },
    [M('doc.write')]: (req) => {
      const { scope, scopeId, name, ...change } = S.DocWriteSchema.parse(req.body);
      const kind = S.BuddyDocKindSchema.parse(p(req, 'kind'));
      const doc = { buddyId: p(req, 'buddyId'), scope: scopeOf(scope, scopeId), kind, name };
      return write(core.writeDoc(OWNER, { doc, ...change }));
    },
    'GET 200 /api/buddies/docs/:docId/revisions': (req) =>
      core.docRevisions(OWNER, p(req, 'docId')),
    'GET 200 /api/buddies/tasks': (req) => {
      const [buddyId, parentId] = [q(req, 'buddyId'), q(req, 'parentId')];
      if (buddyId) return core.listTasks({ kind: 'owner', buddyId });
      if (parentId) return core.listTasks({ kind: 'children', parentId });
      const workspaceId = z.string().min(1).parse(q(req, 'workspaceId'));
      return core.listTasks({ kind: 'workspace', workspaceId });
    },
    // Fix-guard: the directory's polled Task list carries no free text (was 1.7 MB / 896 tasks).
    'GET 200 /api/buddies/workspaces/:workspaceId/tasks': (req) =>
      core.listTaskSummaries(p(req, 'workspaceId')),
    'GET 200 /api/buddies/tasks/:taskId': async (req) => ({
      ...(await bc.taskDetail(core, OWNER, p(req, 'taskId'), 100)),
      runs: await core.listRuns({ kind: 'task', taskId: p(req, 'taskId') }, 20),
    }),
    'GET 200 /api/buddies/tasks/:taskId/posts': (req) => {
      const { before, limit } = CursorSchema.parse(req.query);
      const cursor = before === undefined ? null : { ord: before };
      return core.taskPosts(OWNER, p(req, 'taskId'), cursor, limit);
    },
    [M('task.create')]: (req) =>
      write(core.upsertTask(OWNER, { kind: 'create', ...S.TaskCreateSchema.parse(req.body) })),
    [M('task.update')]: (req) => {
      const update = S.TaskUpdateSchema.parse(req.body);
      // The evidence cap holds on every write path (2026-10-06).
      if (update.changes.evidence) checkedEvidence(update.changes.evidence);
      const changes = bc.taskChanges(update.changes);
      const taskId = p(req, 'taskId');
      return write(core.upsertTask(OWNER, { kind: 'update', taskId, ...update, changes }));
    },
    'GET 200 /api/buddies/runs': (req) => {
      const name = Object.keys(RUN_QUERIES).find((key) => q(req, key));
      if (!name) throw new Error('runs need buddyId, taskId, conversationId or liveInWorkspace');
      return core.listRuns(RUN_QUERIES[name](q(req, name)!), 100);
    },
    'GET 200 /api/buddies/runs/:runId/workers': (req) => core.workersStarted(p(req, 'runId')),
    'GET 200 /api/buddies/runs/:runId': (req) => core.getRun(p(req, 'runId')),
    [M('run.cancel')]: (req) => runner.cancel(p(req, 'runId')),
    'GET 200 /api/buddies/:buddyId/schedules': (req) =>
      core.listSchedules({ kind: 'buddy', buddyId: p(req, 'buddyId') }),
    [M('schedule.create')]: (req) => putSchedule(req, undefined),
    [M('schedule.update')]: (req) => putSchedule(req, p(req, 'scheduleId')),
    [M('schedule.run')]: (req) => write(core.fireSchedule(OWNER, p(req, 'scheduleId'))),
    // `requests` show only as excerpts, so their bodies are previews; `waitingOn` stays whole.
    'GET 200 /api/buddies/workspaces/:workspaceId/inbox': async (req) => {
      const inbox = await core.inbox(OWNER, p(req, 'workspaceId'));
      return { ...inbox, requests: inbox.requests.map(previewPost) };
    },
    'GET 200 /api/buddies/workspaces/:workspaceId/search': async (req) => {
      const workspaceId = p(req, 'workspaceId');
      const text = z.string().trim().min(1).parse(q(req, 'q'));
      const search = { text, channels: [], from: [] };
      const { posts } = await core.searchPosts(OWNER, workspaceId, search, null, 50);
      const names = (await core.inbox(OWNER, workspaceId)).channels.map((row) => row.channel);
      return { channels: channelsNamed(names, text), posts };
    },
    'GET 200 /api/buddies/workspaces/:workspaceId/channels': async (req) =>
      q(req, 'archived') === '1'
        ? core.archivedChannels(OWNER, p(req, 'workspaceId'))
        : (await core.inbox(OWNER, p(req, 'workspaceId'))).channels.map((row) => row.channel),
    [M('channel.archive')]: (req) => {
      const { archived, key } = bc.ChannelArchiveSchema.parse(req.body);
      return channelAdmin(req, (id) => core.setChannelArchived(OWNER, id, archived, key));
    },
    [M('channel.rename')]: (req) => {
      const { name, key } = bc.ChannelRenameSchema.parse(req.body);
      return channelAdmin(req, (id) => core.renameChannel(OWNER, id, name, key));
    },
    [M('channel.create')]: (req) => {
      const fields = S.ChannelSchema.parse(req.body);
      return write(core.createChannel(OWNER, { ...fields, workspaceId: p(req, 'workspaceId') }));
    },
    'GET 200 /api/buddies/channels/:channelId': (req) =>
      core.openChannel(OWNER, { kind: 'id', id: p(req, 'channelId') }),
    'GET 200 /api/buddies/channels/:channelId/posts': async (req) => {
      const channelId = p(req, 'channelId');
      const page = await feedPage(req, { kind: 'channel', channelId });
      const roots = page.posts.map((post) => post.id);
      return { ...page, threads: await core.threadStats(OWNER, channelId, roots) };
    },
    // Fix-guard: no seats (request storm 2026-10-23). Guard: "thread route carries no seats".
    'GET 200 /api/buddies/posts/:postId/thread': async (req) => {
      const root = await core.getPost(OWNER, p(req, 'postId'));
      return { root, ...(await feedPage(req, { kind: 'thread', rootId: root.id })) };
    },
    'GET 200 /api/buddies/threads/seats': async (req) => {
      const roots = (q(req, 'roots') ?? '').split(',').filter((id) => id !== '');
      return channels.threadSeatsBatch(z.array(z.string().min(1)).min(1).max(50).parse(roots));
    },
    // An edit/reaction emits no `posted`, so it starts no Buddy replies.
    [M('post.edit')]: async (req) => {
      const { body, baseRevision, key } = S.PostEditSchema.parse(req.body);
      const original = await core.getPost(OWNER, p(req, 'postId'));
      const channel = await core.openChannel(OWNER, { kind: 'id', id: original.channelId });
      const resolved = await resolvePost(deps, channel.workspaceId, channel.id, body);
      return write(core.editPost(OWNER, original.id, resolved.body, baseRevision, key));
    },
    [M('post.react')]: (req) => {
      const { emoji, active, key } = S.PostReactionSchema.parse(req.body);
      return write(core.reactPost(OWNER, p(req, 'postId'), emoji, active, key));
    },
    [M('channel.post')]: (req) => ownerPost(req.body, p(req, 'channelId')),
    // A failed reply's retry on another harness (493c1c7); the new attempt is a later reply.
    [M('reply.retry')]: async (req) => {
      const post = await core.getPost(OWNER, p(req, 'postId'));
      return channels.retryReply(post, S.RetrySchema.parse(req.body).config);
    },
    // Read through `postId`, the newest post rendered: a later post stays unread.
    [M('read')]: async (req) => {
      const read = S.ReadSchema.parse(req.body);
      if ('channelId' in read) {
        await core.markRead(OWNER, read.channelId, read.postId);
        deps.channelChanged(read.channelId, []);
        return { ok: true };
      }
      const channelIds = new Set<string>();
      for (const mark of 'reads' in read ? read.reads : [read]) {
        const root = await core.getPost(OWNER, mark.rootId);
        await core.markThreadRead(OWNER, root.id, mark.postId);
        channelIds.add(root.channelId);
      }
      for (const channelId of channelIds) deps.channelChanged(channelId, []);
      return { ok: true };
    },
    'GET 200 /api/buddies/workspaces/:workspaceId/threads': async (req) => {
      const limit = z.coerce.number().int().min(1).max(200).default(30).parse(q(req, 'limit'));
      return clipFollowedThreads(await core.followedThreads(OWNER, p(req, 'workspaceId'), limit));
    },
    'GET 200 /api/buddies/channels/:channelId/responding': async (req) =>
      channels.responding(p(req, 'channelId')),
    // One buddy: last, so `/api/buddies/tasks` and friends never read as a buddy id.
    'GET 200 /api/buddies/:buddyId': async (req) => {
      const buddyId = p(req, 'buddyId');
      const [buddy, tasks, schedules, runs] = await Promise.all([
        core.getBuddy(buddyId),
        core.listTasks({ kind: 'owner', buddyId }),
        core.listSchedules({ kind: 'buddy', buddyId }),
        core.listRuns({ kind: 'buddy', buddyId }, 30),
      ]);
      return { buddy, tasks, schedules, runs };
    },
    [M('buddy.update')]: (req) => {
      const { key, ...changes } = S.BuddyPatchSchema.parse(req.body);
      return updateBuddy(p(req, 'buddyId'), bc.buddyChanges(changes), key);
    },
    [M('buddy.archive')]: (req) =>
      updateBuddy(p(req, 'buddyId'), { status: 'archived' }, `archive:${p(req, 'buddyId')}`),
  } satisfies Record<string, (req: Request) => Promise<unknown>> & {
    [K in S.BuddyRouteMutation as S.BuddyMutationRoute<K>]: (
      req: Request
    ) => Promise<S.BuddyMutationResults[K]>;
  };
  for (const [route, handle] of Object.entries(routes)) {
    const [method, status, path] = route.split(' ');
    // Fix-guard: sync schema failures escaped to Express's HTML page. Guard: malformed task patch.
    app[method.toLowerCase() as Method](path, async (req: Request, res: Response) => {
      let body: unknown;
      try {
        body = await handle(req);
      } catch (error) {
        const typed = bc.coreError(error);
        const code = typed ? typed.httpStatus : error instanceof z.ZodError ? 400 : 500;
        if (code >= 500) console.error('[buddies] request failed:', error);
        const message = error instanceof Error ? error.message : String(error);
        return void res.status(code).json({ error: typed?.message ?? message });
      }
      res.status(Number(status)).json(body ?? null);
    });
  }
  const upload = multer({
    storage: multer.diskStorage({
      destination: (req, _file, callback) => {
        try {
          const directory = channelMediaDirectory(deps.uploadsRoot(), String(req.params.channelId));
          fs.mkdirSync(directory, { recursive: true });
          callback(null, directory);
        } catch (error) {
          callback(error as Error, '');
        }
      },
      filename: (_req, file, callback) =>
        callback(null, `${Date.now()}_${file.originalname.replace(/[^a-zA-Z0-9._-]/g, '_')}`),
    }),
    limits: { fileSize: CHANNEL_MEDIA_MAX_BYTES, files: 10 },
  });
  app.post('/api/buddies/channels/:channelId/media', upload.array('files', 10), (req, res) => {
    const files = req.files as Express.Multer.File[];
    if (files.length === 0)
      return void res.status(400).json({ error: 'No files provided (up to 50 MB each)' });
    const saved = files.map((f) => ({
      originalName: f.originalname,
      absolutePath: f.path,
      mimeType: f.mimetype,
      size: f.size,
    }));
    res.status(201).json({ files: saved } satisfies S.BuddyMediaResult);
  });
}
