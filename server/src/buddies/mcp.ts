import { once } from 'node:events';
import { type IncomingMessage, type ServerResponse, createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/streamableHttp.js';
import type { McpServerSpec } from '@nbardy/agent-cli';
import type * as C from '@unleashd/buddies-core';
import type { Resolution } from '@unleashd/shared';
import { z } from 'zod';
import type { MessageSource } from '../conversations/messages';
import { EXPEDITION_TOOL } from '../expedition/buddies';
import type { Expeditions } from '../expedition/engine';
import type { BackgroundWork } from '../turns/background-work';
import * as bc from './core';
import { type BuddyEvents, NO_PICKS, announcePost, workerReturnAddress } from './events';
import type { BuddyGrant, Grants, OwnerChat, Role, TurnGrant } from './grants';
import { attachToRelay } from './mcp-relay';
import { resolveForWorkspace, resolvePost, wakes } from './mentions';
import * as views from './tool-views';
import { WorkerSchema, checkedRunConfig } from './worker-config';

// The Buddy tool endpoint, on its OWN loopback port: a turn's bearer never meets the owner routes.
export const MCP_SERVER_NAME = 'unleashd_buddy';
export interface ToolDeps {
  core: bc.BuddiesCore;
  events: BuddyEvents;
  uploadsRoot(): string;
  messages: MessageSource; // the one source of message bodies (`runs get {tail}`)
  openBranch(chat: OwnerChat): Promise<string>; // an owner chat's background branch (`subscriber`)
  backgroundWork: BackgroundWork; // turns idle while their background jobs run
  expeditions?: Expeditions;
}
// Pattern: route-at-send (docs/patterns.md#route-at-send) — later posts: here, or the chat's branch.
const subscriber = (deps: ToolDeps, grant: BuddyGrant) =>
  grant.subscribes === 'self' ? Promise.resolve(grant.conversationId) : deps.openBranch(grant);
type Tool<G extends TurnGrant, S extends z.AnyZodObject = z.AnyZodObject> = {
  description: string;
  schema: S;
  writes: boolean;
  handler(deps: ToolDeps, grant: G, input: z.infer<S>): Promise<unknown>;
};
type Tools = Record<string, Tool<TurnGrant>>;
const buddyTool = <S extends z.AnyZodObject>(t: Tool<BuddyGrant, S>) => t as unknown as Tools[''];
const teamTool = <S extends z.AnyZodObject>(t: Tool<TurnGrant, S>) => t as unknown as Tools[''];
// Fresh schema instances per use: one repeated inside a tool would advertise as a `$ref`.
const id = () => z.string().min(1);
const name = () => z.string().trim().min(1).max(80);
const act = <K extends string, T extends z.ZodRawShape>(kind: K, shape: T) =>
  z.object({ kind: z.literal(kind), ...shape });
const DIRECT = "Buddy ids or 'owner'; you are always in it, so [] is you alone";
const channelRef = z.union([
  z.object({ id: id() }),
  z.object({ direct: z.array(id()) }).describe(DIRECT),
  z.object({ task: id() }),
  z.object({ request: id(), to: z.enum(['worker', 'parent']) }),
]);
function toChannelRef(author: C.Actor, ref: z.infer<typeof channelRef>): C.ChannelRef {
  if ('id' in ref) return { kind: 'id', id: ref.id };
  if ('task' in ref) return { kind: 'task', taskId: ref.task };
  if ('request' in ref) return { kind: 'request', requestId: ref.request, to: ref.to };
  const members = ref.direct.map((m) => (m === 'owner' ? bc.OWNER : bc.buddyActor(m)));
  return { kind: 'direct', members: [author, ...members] };
}
// Pattern: sum-types (docs/patterns.md#sum-types) — every list takes one scope vocabulary.
const scopeSchema = z.union([
  z.object({ buddyId: id() }).strict(),
  z.object({ taskId: id() }).strict(),
  z.object({ workspace: id() }).strict(),
]);
// Pattern: capability-grants (docs/patterns.md#capability-grants) — a Buddy lists its own workspace.
function scopeQuery(grant: TurnGrant, scope: z.infer<typeof scopeSchema>): C.ListScope {
  if ('buddyId' in scope) return { kind: 'buddy', buddyId: scope.buddyId };
  if ('taskId' in scope) return { kind: 'task', taskId: scope.taskId };
  if (grant.role !== 'builder' && scope.workspace !== grant.workspaceId)
    throw new Error(`workspace ${scope.workspace} is not this turn's workspace`);
  return { kind: 'workspace', workspaceId: scope.workspace };
}
const RUN_ROW_LIMIT: Record<C.ListScope['kind'], number> = { buddy: 20, task: 20, workspace: 100 };
// Follow waits stay below the CLI/relay tool timeout.
export const FOLLOW_WAIT_DEFAULT_S = 2;
export const FOLLOW_WAIT_MAX_S = 30;
export const FOLLOW_GRACE_MS = FOLLOW_WAIT_DEFAULT_S * 1000;
const wait = () => z.number().min(0).max(FOLLOW_WAIT_MAX_S).default(FOLLOW_WAIT_DEFAULT_S);
function postInThread(events: BuddyEvents, rootId: string, author: C.Actor, ms: number) {
  return new Promise<void>((resolve) => {
    const done = () => {
      clearTimeout(timer);
      off();
      resolve();
    };
    const timer = setTimeout(done, ms);
    const off = events.on((event) => {
      if (event.kind !== 'posted' || event.post.rootId !== rootId) return;
      const by = event.post.author;
      if (!(by.kind === 'buddy' && author.kind === 'buddy' && by.id === author.id)) done();
    });
  });
}
// Pattern: route-at-send — subscribe, then read unread posts; later ones steer the live turn.
type Follow = { wait: number } | false;
async function followThread(d: ToolDeps, g: BuddyGrant, rootId: string, follow: Follow, n: number) {
  const { author } = g;
  const { id } = await d.core.getPost(author, rootId);
  const to = follow === false ? null : await subscriber(d, g);
  const read = await d.core.followThread(author, id, to, n);
  if (follow === false) return { kind: 'unsubscribed' as const, ...read };
  if (read.posts.length > 0) return { kind: 'unread' as const, ...read };
  await postInThread(d.events, id, author, follow.wait * 1000);
  const late = await d.core.catchUpThread(author, id, n);
  if (late.posts.length > 0) return { kind: 'unread' as const, ...late };
  return { kind: 'subscribed' as const, posts: [] };
}
const docReadSchema = (kind: z.ZodType<C.DocRef['kind']>) =>
  z.object({
    buddyId: z.string().optional().describe('Default: you'),
    kind,
    scope: z.enum(['buddy', 'workspace']).default('buddy').describe("'workspace' for a shared doc"),
    name: z.string().optional(),
  });
const REVISION = 'The revision you read (0 = new); a stale write conflicts: re-read';
const docWriteSchema = (kind: z.ZodType<C.DocRef['kind']>) =>
  docReadSchema(kind).extend({
    content: z.string().max(40_000),
    baseRevision: z.number().int().nonnegative().describe(REVISION),
    reason: z.string().min(1).max(2000),
    key: bc.key,
  });
const docKind = z.enum(['soul', 'working', 'long_term', 'shared']);
const docRef = (grant: BuddyGrant, { buddyId, scope, kind, name }: DocInput): C.DocRef => ({
  buddyId: buddyId ?? grant.buddyId,
  scope:
    scope === 'workspace' ? { kind: scope, workspaceId: grant.workspaceId } : { kind: 'buddy' },
  kind,
  name: name ?? '',
});
type DocInput = z.infer<ReturnType<typeof docReadSchema>>;
const taskWriteSchema = () =>
  z.object({
    write: z.discriminatedUnion('kind', [
      act('create', {
        ownerId: z.string().optional().describe('Default: you'),
        parentId: z.string().optional(),
        title: z.string().min(1).max(300),
        doneCriteria: z.string().min(1).max(4000),
      }),
      act('update', {
        taskId: id(),
        baseRevision: z.number().int().positive(),
        changes: bc.TaskChangesSchema,
      }),
    ]),
    key: bc.key,
  });
type TaskWrite = z.infer<ReturnType<typeof taskWriteSchema>>;
async function writeTask(d: ToolDeps, g: TurnGrant, { write, key }: TaskWrite, me: string | null) {
  if (write.kind === 'update') {
    if (write.changes.evidence) views.checkedEvidence(write.changes.evidence);
    const changes = bc.taskChanges(write.changes);
    return d.core.upsertTask(g.principal, { ...write, changes, key });
  }
  const { ownerId = me, ...create } = write;
  if (ownerId === null) throw new Error('a task needs an ownerId');
  return d.core.upsertTask(g.principal, { ...create, ownerId, key });
}
// Open tasks by default: all 109 (~206k chars) overflowed a tool result (2026-09-27).
const TASKS_TOOL = teamTool({
  description:
    "List tasks by {buddyId}, {taskId} (children) or {workspace}, or get one; include:'all' adds closed ones.",
  writes: false,
  schema: z.object({
    action: z.discriminatedUnion('kind', [
      act('list', { scope: scopeSchema, include: z.enum(['open', 'all']).default('open') }),
      act('get', { taskId: id() }),
    ]),
  }),
  async handler({ core }, grant, { action: a }) {
    if (a.kind === 'get')
      return views.taskDetailView(await bc.taskDetail(core, grant.author, a.taskId, 20));
    const s = scopeQuery(grant, a.scope);
    const tasks = await core.listTasks(
      s.kind === 'workspace'
        ? s
        : s.kind === 'buddy'
          ? { kind: 'owner', buddyId: s.buddyId }
          : { kind: 'children', parentId: s.taskId }
    );
    const open = (t: C.Task) => a.include === 'all' || !['done', 'cancelled'].includes(t.status);
    const row = 'id ownerId parentId title status paused pin updatedAt';
    return tasks.filter(open).map((task) => bc.pick(task, row));
  },
});
// The author learns whom the post woke; an unresolved `@Token` is data, not a silent no-op.
const withMentions = (post: C.Post, { mentioned, unresolved, ambiguous }: Resolution) => ({
  ...post,
  mentioned,
  unresolved: [...unresolved, ...ambiguous],
});
// Pattern: table-driven (docs/patterns.md#table-driven)
const BUDDY_TOOLS = {
  post: buddyTool({
    description:
      "Post to a channel, 1:1 DM ({direct:[id]}; groups go public) or task, or answer (`answers`). A DM request starts its recipient; a Buddy-DM inform is inert; public/task posts wake @mentions+followers. {request:id,to:'worker'|'parent'} messages a live request's peer. Thread: replyToId; mention [@Name](buddy:<id>); media ![alt](/absolute/path).",
    writes: true,
    schema: z.object({
      channel: channelRef.optional(),
      answers: z.string().min(1).optional().describe('A request id; not with channel'),
      body: z.string().min(1).max(32_000).describe('Exact @Name mentions; see `unresolved`'),
      kind: z.enum(['inform', 'request']).default('inform'),
      replyToId: z.string().optional(),
      taskId: z.string().optional(),
      purpose: z.string().max(200).optional(),
      worker: WorkerSchema.optional().describe("kind 'request' only: run on this model"),
      evidence: bc.evidence,
      key: bc.key,
    }),
    async handler(deps, grant, { worker, answers, channel: ref, ...input }) {
      const { core } = deps;
      const { author, workspaceId } = grant;
      if (answers) {
        // An answer lands in the request's thread: other post fields are refused, never dropped.
        const { replyToId, taskId, purpose, evidence, key } = input;
        const request = input.kind === 'request' || undefined;
        const fields = { channel: ref, worker, replyToId, taskId, purpose };
        const drop = bc.droppedFields({ ...fields, 'kind request': request });
        if (drop) throw new Error(`post answers takes only body, evidence and key; drop ${drop}`);
        const resolved = await resolveForWorkspace(core, workspaceId, input.body);
        const { body } = resolved;
        const fromConversationId = await subscriber(deps, grant);
        const answer = { requestId: answers, body, evidence, fromConversationId, key };
        const { post } = await announcePost(deps, author, await core.answer(author, answer));
        return withMentions(post, resolved);
      }
      if (!ref) throw new Error('post needs channel or answers');
      const runConfig = worker && checkedRunConfig(worker);
      const target = toChannelRef(author, ref);
      const channel = await core.openChannel(author, target);
      const resolved = await resolvePost(deps, workspaceId, channel.id, input.body);
      const body = resolved.body;
      const fromConversationId = await subscriber(deps, grant);
      // A `{request, to}` message's receipt is its only delivery: it wakes no mention.
      const mentions =
        target.kind === 'request' ? [] : wakes(channel, author, input.kind, body, NO_PICKS);
      const post = { ...input, body, fromConversationId, mentions, runConfig, broadcast: false };
      const parentRun = input.kind === 'request' ? (grant.runId ?? undefined) : undefined;
      const sent = await core.post(author, target, post, parentRun);
      // A replayed key (a retried tool call) announces nothing: it would wake everyone again.
      if (sent.created) deps.events.emit({ kind: 'posted', post: sent.post, channel });
      if (sent.created && sent.receipt) await announcePost(deps, author, sent.receipt);
      const result = withMentions(sent.post, resolved);
      if (!sent.launchParentId) return result;
      const label = sent.post.purpose ?? 'Worker';
      const thread = { parentRunId: sent.launchParentId, requestId: sent.post.id, label };
      return { ...result, buddyWorkerThread: thread };
    },
  }),
  inbox: buddyTool({
    description:
      'Requests you owe, your open requests (clipped), channels with unread posts (readChannels counts the rest).',
    writes: false,
    schema: z.object({}),
    handler: async ({ core }, g) => views.inboxView(await core.inbox(g.author, g.workspaceId)),
  }),
  // Fix-guard: 0fef9d4 dropped channel creation for ~10 days. Guard: "Buddy MCP creates a channel".
  channel: buddyTool({
    description: 'Create a public channel, or rename, archive or restore one.',
    writes: true,
    schema: z.object({
      action: z.discriminatedUnion('kind', [
        act('create', { name: name(), purpose: z.string().trim().min(1).max(500) }),
        act('rename', { channelId: id(), name: name() }),
        act('archive', { channelId: id() }),
        act('restore', { channelId: id() }),
      ]),
      key: bc.key,
    }),
    handler: ({ core }, { author, workspaceId }, { action: a, key }) =>
      a.kind === 'create'
        ? core.createChannel(author, { name: a.name, purpose: a.purpose, key, workspaceId })
        : a.kind === 'rename'
          ? core.renameChannel(author, a.channelId, a.name, key)
          : core.setChannelArchived(author, a.channelId, a.kind === 'archive', key),
  }),
  channel_read: buddyTool({
    description:
      'Read a channel (newest first), a thread, or search every channel here; returns {posts, next} (page older: `next` as `before`). Search text: words (all match; stems and one typo count), "phrase", -excluded, OR, @Name (posts by that Buddy or @owner). Reading from the newest post marks it read.',
    writes: false,
    schema: z.object({
      read: z.union([
        z.object({ channelId: id() }),
        z.object({
          threadId: id(),
          follow: z
            .union([z.object({ wait: wait() }), z.literal(false)])
            .optional()
            .describe(
              "Subscribe: later posts by others here start THIS conversation's next turn. Returns unread posts now or within `wait` s (≤30). false unsubscribes."
            ),
        }),
        z.object({
          search: z.object({
            text: z.string().min(1).max(200),
            channels: z.array(id()).max(20).optional().describe('ids or public names'),
            from: z.array(id()).max(20).optional().describe("buddy ids or 'owner'"),
            after: z.string().optional().describe('YYYY-MM-DD or RFC 3339, inclusive'),
            before: z.string().optional().describe('YYYY-MM-DD or RFC 3339, exclusive'),
            inThread: z.string().optional().describe('root post id'),
          }),
        }),
      ]),
      before: z.object({ ord: z.string() }).optional(),
      limit: z.number().int().min(1).max(100).default(30),
    }),
    async handler(deps, grant, { read, before, limit }) {
      const { core } = deps;
      const { author } = grant;
      if ('search' in read) {
        const search = { channels: [], from: [], ...read.search };
        return core.searchPosts(author, grant.workspaceId, search, before, limit);
      }
      if ('threadId' in read && read.follow !== undefined) {
        if (before) throw new Error('follow reads from the newest post: drop before');
        return followThread(deps, grant, read.threadId, read.follow, limit);
      }
      const query: C.PostQuery =
        'channelId' in read
          ? { kind: 'channel', channelId: read.channelId }
          : { kind: 'thread', rootId: read.threadId };
      const page = await core.listPosts(author, query, before, limit);
      const newest = page.posts[0]?.id;
      // A thread read moves the read mark, settling the deliveries it covers (read fence).
      if (before || !newest) return page;
      if (query.kind === 'channel') await core.markRead(author, query.channelId, newest);
      else await core.markThreadRead(author, query.rootId, newest);
      return page;
    },
  }),
  tasks: TASKS_TOOL,
  task_write: buddyTool({
    description:
      'Create or compare-and-swap update a task; pausing, cancelling or reassigning cancels queued runs. changes.pin: N>0 pins a top-level task on Home (lower first, max + 1 appends), 0 unpins. Comment with post {channel:{task}}.',
    writes: true,
    schema: taskWriteSchema(),
    handler: (deps, grant, input) => writeTask(deps, grant, input, grant.buddyId),
  }),
  doc_read: buddyTool({
    description:
      'Read soul, working or long-term memory, or a shared doc; returns the revision for doc_write. Notes are agent_notes/*.md files: use your own file tools.',
    writes: false,
    schema: docReadSchema(docKind),
    handler: ({ core }, grant, input) => core.readDoc(grant.principal, docRef(grant, input)),
  }),
  doc_write: buddyTool({
    description:
      'Replace a doc with its complete content (compare-and-swap on baseRevision). Never copy task status into memory.',
    writes: true,
    schema: docWriteSchema(docKind),
    handler: ({ core }, grant, { content, baseRevision, reason, key, ...doc }) =>
      core.writeDoc(grant.principal, {
        doc: docRef(grant, doc),
        content,
        baseRevision,
        reason,
        key,
      }),
  }),
  runs: buddyTool({
    description:
      'List runs by {buddyId}, {taskId} or {workspace} (live first, then ended in the last 12 h) as {runs, truncated}; rows give purpose, taskTitle, status, errorCode (lease_expired = the holder died mid-run), conversationId, waiting. get {tail:n} adds its last n assistant entries. Also cancel, or retry a failed or cancelled run (same input, optionally another `worker`; reopens the request it answers).',
    writes: true,
    schema: z.object({
      action: z.discriminatedUnion('kind', [
        act('list', { scope: scopeSchema }),
        act('get', { runId: id(), tail: z.number().int().min(1).max(views.TAIL_MAX).optional() }),
        act('cancel', { runId: id() }),
        act('retry', {
          runId: id(),
          worker: WorkerSchema.optional().describe('Absent: same as the failed run'),
          key: bc.key,
        }),
      ]),
    }),
    async handler({ core, events, messages }, grant, { action: a }) {
      const { author, principal } = grant;
      switch (a.kind) {
        case 'list': {
          const scope = scopeQuery(grant, a.scope);
          const limit = RUN_ROW_LIMIT[scope.kind];
          const rows = await core.listRunRows(author, scope, limit + 1);
          return { runs: views.runRowsView(rows.slice(0, limit)), truncated: rows.length > limit };
        }
        case 'get': {
          const run = await core.getRun(a.runId);
          if (a.tail === undefined) return run;
          return { ...run, tail: await views.runTail(messages, run, a.tail) };
        }
        case 'cancel': {
          const run = await core.cancelRun(principal, a.runId);
          events.emit({ kind: 'cancelled', run });
          return run;
        }
        case 'retry': // Attempts, the request re-open and authority live in the crate (runs.rs).
          return core.retryRun(principal, a.runId, a.worker && checkedRunConfig(a.worker), a.key);
      }
    },
  }),
  schedule: buddyTool({
    description:
      'List schedules, or create/update one (cron + IANA timezone + prompt). A due slot posts in its thread and wakes you there.',
    writes: true,
    schema: z.object({
      action: z.discriminatedUnion('kind', [
        act('list', { scope: scopeSchema }),
        bc.ScheduleFieldsSchema.extend({
          kind: z.literal('put'),
          id: z.string().optional().describe('Absent: create'),
          buddyId: z.string().optional(),
          key: bc.key,
        }),
      ]),
    }),
    handler: ({ core }, grant, { action: a }) =>
      a.kind === 'list'
        ? core.listSchedules(scopeQuery(grant, a.scope))
        : core.putSchedule(grant.principal, { ...a, buddyId: a.buddyId ?? grant.buddyId }),
  }),
  expedition: buddyTool(EXPEDITION_TOOL),
};
const SOUL = "The new buddy's soul: its identity and role";
const TEAM_TOOLS = {
  team: teamTool({
    description: 'List workspace and Buddy rows, or get one full workspace or Buddy.',
    writes: false,
    schema: z.object({
      action: z
        .discriminatedUnion('kind', [
          act('list', { workspace: id().optional() }),
          act('get', {
            target: z.union([
              z.object({ buddyId: id() }).strict(),
              z.object({ workspace: id() }).strict(),
            ]),
          }),
        ])
        .default({ kind: 'list' }),
    }),
    async handler({ core }, _grant, { action }) {
      const target = action.kind === 'get' ? action.target : { workspace: action.workspace };
      if ('buddyId' in target) return core.getBuddy(target.buddyId);
      const want = target.workspace;
      const workspaces = (await core.listWorkspaces()).filter((w) => !want || w.id === want);
      if (action.kind === 'get' && !workspaces[0]) throw new Error(`workspace ${want} not found`);
      if (action.kind === 'get') return workspaces[0];
      const buddies = await Promise.all(workspaces.map((w) => core.listBuddies(w.id)));
      const row = 'id workspaceId name role status managerId';
      return {
        workspaces: workspaces.map((w) => bc.pick(w, 'id name')),
        buddies: buddies.flat().map((b) => bc.pick(b, row)),
      };
    },
  }),
  team_admin: teamTool({
    description:
      'Owner only: hire a buddy, or change one (profile, manager, model, limits, archive).',
    writes: true,
    schema: z.object({
      change: z.discriminatedUnion('kind', [
        bc.BuddyCreateFieldsSchema.extend({
          kind: z.literal('create'),
          soul: z.string().max(10_000).optional().describe(SOUL),
        }),
        bc.BuddyChangesSchema.extend({ kind: z.literal('update'), buddyId: id() }),
      ]),
      key: bc.key,
    }),
    async handler({ core }, { principal }, { change, key }) {
      if (change.kind === 'update') {
        const { kind: _kind, buddyId, ...changes } = change;
        return core.updateBuddy(principal, { buddyId, changes: bc.buddyChanges(changes), key });
      }
      const { soul, kind: _kind, managerId, ...profile } = change;
      const manager = bc.managerRef(managerId ?? null);
      const buddy = await core.createBuddy(principal, { ...profile, manager, key });
      const doc = { buddyId: buddy.id, scope: { kind: 'buddy' }, kind: 'soul', name: '' } as const;
      const hired = { doc, baseRevision: 0, reason: 'hired', key: `${key}:soul` };
      if (soul) await core.writeDoc(principal, { ...hired, content: soul });
      return buddy;
    },
  }),
};
const BUILDER_TOOLS = {
  tasks: TASKS_TOOL,
  task_write: teamTool({
    description:
      'Create a task (ownerId required), or compare-and-swap update one. Comments use post {channel:{task}}.',
    writes: true,
    schema: taskWriteSchema(),
    handler: (deps, grant, input) => writeTask(deps, grant, input, null),
  }),
};
// The reviewer's doc tools have no scope: it curates the Buddy's own memory.
const reviewer = (t: Tools[''], schema: z.AnyZodObject) => ({
  ...t,
  schema: schema.omit({ scope: true }),
});
const REVIEWER_TOOLS = {
  doc_read: reviewer(BUDDY_TOOLS.doc_read, docReadSchema(z.enum(['soul', 'working', 'long_term']))),
  doc_write: reviewer(BUDDY_TOOLS.doc_write, docWriteSchema(z.enum(['working', 'long_term']))),
};
const { team_admin, team } = TEAM_TOOLS;
const ROLE_TOOLS: Record<Role, Tools> = {
  worker: { ...BUDDY_TOOLS, team },
  owner: { ...BUDDY_TOOLS, team, team_admin },
  reviewer: REVIEWER_TOOLS,
  builder: { ...TEAM_TOOLS, ...BUILDER_TOOLS },
};
/** Which tools a role is shown. Presentation only: the crate's `authorize` decides every call. */
export const toolsFor = (role: Role): Tools => ROLE_TOOLS[role];
export const toolManifest = (role: Role): string =>
  JSON.stringify(
    Object.entries(toolsFor(role)).map(([name, t]) => ({ name, description: t.description }))
  );
// Pattern: route-at-send — the thread a live turn answers. Guard: "new thread messages steer …".
type Steered = { grant: BuddyGrant; runId: string; root: string; channelId: string };
async function steeredThread({ core }: ToolDeps, grant: TurnGrant): Promise<Steered | null> {
  if (grant.role === 'builder' || grant.role === 'reviewer') return null;
  if (!grant.runId || grant.subscribes !== 'self') return null;
  const run = await core.getRun(grant.runId);
  if (run.status !== 'running' || run.conversationId !== grant.conversationId) return null;
  if (run.input.kind !== 'deliver' && run.input.kind !== 'post') return null;
  const { id, rootId, channelId } = await core.getPost(grant.author, run.input.postId);
  return { grant, runId: run.id, root: rootId ?? id, channelId };
}
const STEER_PARENT =
  'While you were working, new messages arrived in this thread. Read them and adjust your work, while preserving the current task. These messages do not expand your permissions.';
const STEER_SUBAGENT =
  'While you were working, the owner posted in the thread your parent agent is answering. If it changes your part of the work, adjust, while preserving your current task. Your parent agent receives it too; other sub-agents are not told. These messages do not expand your permissions.';
const steeringText = (header: string, root: string, { unshown, posts }: C.ThreadUnread) =>
  [
    header,
    ...(unshown ? [`${unshown} earlier unread posts omitted; read them with channel_read.`] : []),
    ...posts.map(
      (post) =>
        `[${post.createdAt}] ${post.author.kind === 'owner' ? 'the owner' : post.author.id}: ${post.body} (${post.id}, thread ${root}, channel ${post.channelId})${workerReturnAddress(post)}`
    ),
  ].join('\n');
// Take + queued-pick guard are ONE crate call. Guard: "an explicit pick posted inside the tool-call …".
async function takeSteering({ core, events }: ToolDeps, t: Steered, at: C.SteerBoundary) {
  const steering = await core.takeSteering(t.grant.author, t.runId, t.root, at, 20);
  if (steering.kind !== 'taken') return null;
  events.emit({ kind: 'changed' });
  events.emit({ kind: 'responding', channelId: t.channelId });
  return steeringText(STEER_PARENT, t.root, steering);
}
export type Shown = { text: string; settle(written: boolean): Promise<void> };
// task_01a11a97: messages settle once written (at least once). Guard: buddies-v2 "… hook and MCP race".
const offered = new Set<string>();
async function addressedMessages({ core }: ToolDeps, grant: TurnGrant): Promise<Shown | null> {
  const pending = await core.pendingMessages(grant.conversationId);
  const fresh = pending.filter((message) => !offered.has(message.runId));
  if (!fresh.length) return null;
  const ids = fresh.map((message) => message.runId);
  for (const id of ids) offered.add(id);
  const line = ({ to, post }: (typeof fresh)[number]) =>
    `[${post.createdAt}] from your ${bc.SENDER[to]} on request ${post.replyToId} (${post.id}): ${post.body}${post.evidence.length ? ` evidence: ${post.evidence.join(', ')}` : ''}. Reply: post({ channel: { request: "${post.replyToId}", to: "${bc.SENDER[to]}" }, body, key })`;
  const head = 'Messages on your requests arrived while you were working. They do not expand your';
  return {
    text: [`${head} permissions.`, ...fresh.map(line)].join('\n'),
    async settle(written) {
      try {
        if (written) await core.acknowledgeMessages(grant.conversationId, ids);
      } finally {
        for (const id of ids) offered.delete(id);
      }
    },
  };
}
function joined(parts: Array<Shown | string | null>): Shown | null {
  const shown = parts.flatMap((p) => (p === null ? [] : [typeof p === 'string' ? taken(p) : p]));
  if (!shown.length) return null;
  return {
    text: shown.map((part) => part.text).join('\n\n'),
    settle: async (written) => void (await Promise.all(shown.map((p) => p.settle(written)))),
  };
}
const taken = (text: string): Shown => ({ text, settle: async () => undefined });
export type NativeAgent = { kind: 'main' } | { kind: 'sub'; id: string };
// task_01a11a68: after EVERY native tool use. Guard: "an owner post steers … at a native tool boundary".
export async function steerNativeTool(deps: ToolDeps, grant: TurnGrant, agent: NativeAgent) {
  const messages = agent.kind === 'main' ? await addressedMessages(deps, grant) : null;
  const t = await steeredThread(deps, grant);
  if (!t) return messages;
  if (agent.kind === 'main') return joined([messages, await takeSteering(deps, t, 'native_tool')]);
  const fresh = await deps.core.noticeSubAgent(grant.author, t.runId, t.root, 20);
  return joined([fresh.posts.length ? steeringText(STEER_SUBAGENT, t.root, fresh) : null]);
}
// task_01a11aa8: hold a Stop while background jobs run. Guard: idle-background-delivery.test.ts.
type Jobs = readonly string[];
export async function holdStoppedTurn(d: ToolDeps, g: TurnGrant, jobs: Jobs, closed: AbortSignal) {
  const t = jobs.length ? await steeredThread(d, g) : null;
  if (!t) return null;
  const responding = () => d.events.emit({ kind: 'responding', channelId: t.channelId });
  for (;;) {
    const messages = await addressedMessages(d, g);
    const shown = joined([messages, await takeSteering(d, t, 'held_stop')]);
    if (shown !== null || closed.aborted) return shown;
    // Wake on an owner post in the thread, or any DM post (request messages live in DMs).
    const wake = new AbortController();
    const off = d.events.on((e) => {
      const owner =
        e.kind === 'posted' && e.post.rootId === t.root && e.post.author.kind === 'owner';
      if (owner || (e.kind === 'posted' && e.channel.kind.type === 'direct')) wake.abort();
    });
    const at = { buddyId: t.grant.buddyId, rootId: t.root };
    const signal = AbortSignal.any([closed, wake.signal]);
    const held = d.backgroundWork.hold(t.grant.conversationId, at, jobs, signal);
    responding(); // `background` shows only while held
    const drained = await held;
    off();
    responding();
    if (drained) return null;
  }
}
const text = (t: string) => ({ type: 'text' as const, text: t });
const warn = (what: string) => (e: unknown) => void console.warn(`[buddies-mcp] ${what}:`, e);
// Pattern: idempotency-keys (docs/patterns.md#idempotency-keys) — a retried `key` replays.
type Show = (part: Shown) => void;
export async function callTool(d: ToolDeps, g: TurnGrant, name: string, raw: unknown, show: Show) {
  const tool = toolsFor(g.role)[name];
  if (!tool)
    return { isError: true, content: [text(`[denied] ${name} is not available to this turn`)] };
  try {
    const result = await g.observe(name, raw, () => tool.handler(d, g, tool.schema.parse(raw)));
    if (tool.writes) d.events.emit({ kind: 'changed' });
    const messages = addressedMessages(d, g);
    const steer = steeredThread(d, g).then((t) => t && takeSteering(d, t, 'buddy_tool'));
    const all = Promise.all([messages, steer]);
    const boundary = await all.then(joined).catch(warn('live delivery deferred'));
    if (boundary) show(boundary);
    const shown = boundary ? [text(boundary.text)] : [];
    return { content: [text(JSON.stringify(result ?? null)), ...shown] };
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    return { isError: true, content: [text(bc.coreError(error)?.message ?? message)] };
  }
}
// One hook URL; the per-event URLs from before task_01a11af2 stay for adopted processes.
const HOOK_PATH = '/hooks/event';
const HOOK_PATHS = new Set([HOOK_PATH, '/hooks/post-tool-use', '/hooks/stop']);
const ToolHook = z.object({
  hook_event_name: z.enum(['PostToolUse', 'PostToolUseFailure']),
  agent_id: z.string().min(1).optional(),
});
const StopHook = z.object({
  hook_event_name: z.literal('Stop'),
  background_tasks: z.array(z.object({ id: z.string().min(1) })).default([]),
});
async function answerHook(deps: ToolDeps, grant: TurnGrant, raw: unknown, closed: AbortSignal) {
  const event = z.object({ hook_event_name: z.string().min(1) }).parse(raw).hook_event_name;
  if (event === 'Stop') {
    const tasks = StopHook.parse(raw).background_tasks.map((task) => task.id);
    const shown = await holdStoppedTurn(deps, grant, tasks, closed);
    return shown && { shown, body: JSON.stringify({ decision: 'block', reason: shown.text }) };
  }
  if (event !== 'PostToolUse' && event !== 'PostToolUseFailure') return null;
  const { hook_event_name: hookEventName, agent_id: sub } = ToolHook.parse(raw);
  const agent: NativeAgent = sub ? { kind: 'sub', id: sub } : { kind: 'main' };
  const shown = await steerNativeTool(deps, grant, agent);
  const output = { hookEventName, additionalContext: shown?.text };
  return shown && { shown, body: JSON.stringify({ hookSpecificOutput: output }) };
}
// Fix-guard (2026-11-03): a retired tool says why (never reuse its name). Guard: retired-tools.test.ts.
export const RETIRED_TOOLS = {
  oompa:
    'the Buddy Oompa host was retired on 2026-11-03; Buddies no longer launch, steer or accept ' +
    'Oompa runs. Use the expedition tool for long-running goals, or ask the owner.',
} as const;
const RetiredCall = z.object({
  jsonrpc: z.literal('2.0'),
  id: z.union([z.string(), z.number()]),
  method: z.literal('tools/call'),
  params: z.object({ name: z.enum(Object.keys(RETIRED_TOOLS) as [keyof typeof RETIRED_TOOLS]) }),
});
async function readJson(req: IncomingMessage): Promise<unknown> {
  let body = '';
  for await (const chunk of req) body += chunk;
  return body ? JSON.parse(body) : undefined;
}
export type McpEndpoint = {
  readonly url: string;
  readonly hookUrl: string; // every native hook POSTs here (harness-steering.ts) with the bearer
  close(): Promise<void>;
  spec(grant: TurnGrant): McpServerSpec;
};
export async function startMcpEndpoint(
  deps: ToolDeps & { grants: Grants; portFile: string }
): Promise<McpEndpoint> {
  const json = (res: ServerResponse, body: string) =>
    void res.writeHead(200, { 'content-type': 'application/json' }).end(body);
  const handle = async (req: IncomingMessage, res: ServerResponse) => {
    const bearer = /^Bearer (.+)$/.exec(req.headers.authorization ?? '')?.[1];
    const grant = bearer ? deps.grants.lookup(bearer) : null;
    if (!grant) return void res.writeHead(401).end('unknown, expired or revoked turn grant');
    // Shown parts settle once written (or unwritten after a close); a closed hook ends a hold.
    const shown: Shown[] = [];
    const closed = new AbortController();
    const settle = (part: Shown) =>
      void part.settle(res.writableFinished).catch(warn('receipt not settled'));
    const show = (part: Shown) => (closed.signal.aborted ? settle(part) : void shown.push(part));
    res.on('close', () => {
      closed.abort();
      for (const part of shown) settle(part);
    });
    if (req.method === 'POST' && HOOK_PATHS.has(req.url ?? '')) {
      const answer = await answerHook(deps, grant, await readJson(req), closed.signal);
      if (answer) show(answer.shown);
      return json(res, answer?.body ?? '');
    }
    if (req.method !== 'POST' || req.url !== '/mcp') return void res.writeHead(405).end();
    const body = await readJson(req);
    const retired = RetiredCall.safeParse(body);
    if (retired.success) {
      const { id, params } = retired.data;
      const content = [text(`[retired] ${params.name}: ${RETIRED_TOOLS[params.name]}`)];
      return json(res, JSON.stringify({ jsonrpc: '2.0', id, result: { isError: true, content } }));
    }
    const server = new McpServer({ name: MCP_SERVER_NAME, version: '3' });
    // Registered untyped: the SDK's generics instantiate every zod schema deeply (TS2589).
    for (const [name, { description, schema }] of Object.entries(toolsFor(grant.role))) {
      const call = (input: unknown) => callTool(deps, grant, name, input, show);
      server.registerTool(name, { description, inputSchema: schema as never }, call as never);
    }
    const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined });
    res.on('close', () => void Promise.all([transport.close(), server.close()]));
    await server.connect(transport);
    await transport.handleRequest(req, res, body);
  };
  const http = createServer((req, res) => {
    handle(req, res).catch((error) => {
      console.error('[buddies-mcp] request failed:', error);
      if (!res.headersSent) res.writeHead(500).end(String(error));
    });
  });
  await once(http.listen(0, '127.0.0.1'), 'listening'); // rejects on 'error'
  const relay = await attachToRelay(deps.portFile, (http.address() as AddressInfo).port);
  const base = () => `http://127.0.0.1:${relay.port}`;
  const auth = (token: string) => ({ Authorization: `Bearer ${token}` });
  return {
    get url() {
      return `${base()}/mcp`;
    },
    get hookUrl() {
      return `${base()}${HOOK_PATH}`;
    },
    spec: ({ token }) => ({
      kind: 'http',
      url: `${base()}/mcp`,
      headers: auth(token),
      required: true,
    }),
    close: () => {
      relay.close();
      return new Promise((resolve) => http.close(() => resolve()));
    },
  };
}
