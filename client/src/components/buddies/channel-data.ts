// Channel data shared by the desktop browser and the mobile channel screens: resource URLs,
// transcript rows, the workspace directory, who is replying and the owner's unread state. No JSX,
// no CSS: mobile may import it (gate G3). Server: server/src/buddies/routes.ts.
import {
  type BuddyMemberExecution,
  ChannelPageSchema,
  ChannelResponseSchema,
  type InstalledAgent,
  type MessageBody,
  type OwnerUnread,
  PostPageSchema,
  ProviderSchema,
  ThreadPageSchema,
  type ThreadSeat,
  type ThreadSeatsResult,
  buddyExecutionPreferences,
  configFromProviderPreferences,
  legacyBody,
} from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import {
  type RefObject,
  type UIEvent,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react';
import { z } from 'zod';
import { type OutboxEntry, channelOutboxAtom, outboxDrop } from '../../atoms/channel-outbox';
import { warmResources } from '../../atoms/prefetch';
import { invalidateBuddyResources, seedResource } from '../../atoms/resources';
import { DEPENDENCIES_STATUS } from '../../hooks/dependencies-status';
import { useBuddyOverview } from '../../hooks/useBuddyData';
import {
  type PolledState,
  checkWire,
  resource,
  usePolledFetch,
  wire,
} from '../../hooks/usePolledFetch';
import { buddyApi, buddyWrite } from './api';
import {
  type ChannelReference,
  type ChannelTask,
  type ThreadSeats,
  channelTasks,
} from './channel-text';
import { activeBuddies, buddyNamesOf, findWorkspace } from './roster';
import type {
  Actor,
  Buddy,
  BuddyOverview,
  ChannelKind,
  ChannelPage,
  ChannelResponse,
  ChannelUnread,
  Cursor,
  Inbox,
  LiveReach,
  Post,
  PostPage,
  TaskSummary,
  ThreadPage,
  ThreadStat,
} from './types';

type Names = Readonly<Record<string, string>>;
const enc = encodeURIComponent;

/** Legacy generated replies carried markers; owner posts remain literal prose. */
export const channelPostBody = (post: Post): MessageBody =>
  post.author.kind === 'buddy' && post.conversationId
    ? legacyBody(post.body)
    : { t: 'text', text: post.body };

const authorKey = (author: Actor) => (author.kind === 'owner' ? 'owner' : author.id);

/** The name a post's author shows as: the owner is "You", a Buddy its name. */
export const authorName = (author: Actor, buddyNames: Names): string =>
  author.kind === 'owner' ? 'You' : (buddyNames[author.id] ?? author.id);

// Channels are pushed (`channel_changed`, `buddies_changed`; atoms/resources.ts); this poll is
// only a backstop for a lost push.
export const CHANNEL_BACKSTOP_MS = 30_000;
/** Posts per page read; the newest page is what every channel warms. */
export const CHANNEL_PAGE = 50;

/** GET: the owner's requests, its channels in the workspace, unread per channel. */
export const inboxUrl = (workspaceId: string) =>
  `/api/buddies/workspaces/${enc(workspaceId)}/inbox`;

export const useWorkspaceInbox = (workspaceId: string) =>
  usePolledFetch<Inbox>(inboxUrl(workspaceId), CHANNEL_BACKSTOP_MS);

/** Route-addressable channels: public and direct. Task channels live on their task. */
export function railChannels(inbox: Inbox | null) {
  const all = inbox?.channels ?? [];
  return {
    channels: all.filter((entry) => entry.channel.kind.type === 'public'),
    direct: all.filter((entry) => entry.channel.kind.type === 'direct'),
  };
}

// Fix-guard (perf audit 2026-12-14): warming every rail channel at idle was 16 feed requests on a
// cold channel page (134 KB gz). Only what the owner is likely to switch to next is warmed; any
// other channel loads on first open. Guard: client/test/warm-channels.test.ts.
const WARM_RECENT = 5;
const WARM_MAX = 8;

/** Unread channels, then the first rail entries (the rail is activity-ordered), capped. */
export function channelsToWarm(entries: readonly ChannelUnread[]): string[] {
  const unread = entries.filter((entry) => entry.unread > 0);
  const recent = entries.slice(0, WARM_RECENT);
  const ids = new Set([...unread, ...recent].map((entry) => entry.channel.id));
  return [...ids].slice(0, WARM_MAX);
}

/** Warm the likely next channels' newest page at idle, so a first switch renders from cache. */
export function useWarmChannelPosts(entries: readonly ChannelUnread[]): void {
  const ids = channelsToWarm(entries).join('\n');
  useEffect(() => {
    if (ids) warmResources(ids.split('\n').map((id) => latestResource(channelFeed(id))));
  }, [ids]);
}

/** A channel's heading: `#name` and its purpose, a DM's other members, a task's channel. */
export type ChannelHeading = { mark: '#' | '@' | '◇'; name: string; about: string };

export function channelHeading(kind: ChannelKind, buddyNames: Names): ChannelHeading {
  switch (kind.type) {
    case 'public':
      return { mark: '#', name: kind.name, about: kind.purpose };
    case 'direct': {
      const buddies = kind.members.filter((member) => member.kind === 'buddy');
      const name = buddies.map((member) => authorName(member, buddyNames)).join(', ');
      return { mark: '@', name, about: 'Direct messages' };
    }
    case 'task':
      return { mark: '◇', name: 'Task discussion', about: kind.taskId };
  }
}

/** A DM is one-to-one (agent_notes/2026-10-06_dm-is-one-to-one-decision.md); an older group DM
 * stays readable and the crate refuses new posts. */
export const isGroupDm = (kind: ChannelKind) => kind.type === 'direct' && kind.members.length > 2;

/** Create a public channel as the owner; resolves to the new channel. */
export const createChannel = (workspaceId: string, name: string, purpose: string) =>
  buddyWrite('channel.create', { workspaceId }, { name, purpose });

// A feed the owner reads, newest first, keyset-paged: D = Channel ⊕ Thread ⊕ Task. `base` is the
// URL up to the query (ending in `?`); every per-channel key starts with it (invalidation).
type FeedPage = { posts: readonly Post[]; next?: Cursor; threads: readonly ThreadStat[] };
type PostFeed<V> = {
  base: string;
  from: string | null;
  /** The page's generated wire schema: every page is checked before a view reads it. */
  schema: z.ZodType<V>;
  page(value: V): FeedPage;
};
const NO_STATS: readonly ThreadStat[] = [];
const noStats = <V extends { posts: Post[]; next?: Cursor }>(value: V) => ({
  ...value,
  threads: NO_STATS,
});

export const channelFeed = (channelId: string): PostFeed<ChannelPage> => ({
  base: `/api/buddies/channels/${enc(channelId)}/posts?`,
  from: null,
  schema: ChannelPageSchema,
  page: (value) => value,
});

// `from`: a reply permalink opens its thread FROM the reply, so a reply older than the newest page
// still renders and is scrolled to (T22).
export const threadFeed = (rootId: string, from: string | null): PostFeed<ThreadPage> => ({
  base: `/api/buddies/posts/${enc(rootId)}/thread?`,
  from,
  schema: ThreadPageSchema,
  page: noStats,
});

/** A thread's newest page: the SAME key the open thread and a card's expanded replies read. */
export const threadPageResource = (rootId: string) => latestResource(threadFeed(rootId, null));

/** The whole copy of `postId` in a thread page (the root, or a reply in its newest page). */
export const wholePostIn = (page: ThreadPage, postId: string): Post | null =>
  page.root.id === postId ? page.root : (page.posts.find((p) => p.id === postId) ?? null);

/** One Task's posts across every channel: the channel browser's Task filter (T22). */
export const taskPostsFeed = (taskId: string): PostFeed<PostPage> => ({
  base: `/api/buddies/tasks/${enc(taskId)}/posts?`,
  from: null,
  schema: PostPageSchema,
  page: noStats,
});

// Pages go back by the post's ordered id (a UUIDv7 the server issues in write order).
const pageUrl = <V>(feed: PostFeed<V>, before: Cursor) =>
  `${feed.base}limit=${CHANNEL_PAGE}&before=${enc(before.ord)}`;
const openingQuery = (feed: PostFeed<unknown>) => (feed.from ? `&from=${enc(feed.from)}` : '');

function latestResource<V>(feed: PostFeed<V>) {
  const url = `${feed.base}limit=${CHANNEL_PAGE}${openingQuery(feed)}`;
  return resource(url, async (signal) =>
    checkWire(url, feed.schema, await buddyApi<unknown>(url, { signal }))
  );
}

// History paged back into: `pages` pages before `start` (where the newest page ended when paging
// began). Keyed by its start, so new posts on the newest page never move it.
type History = { start: Cursor; pages: number };

function historyResource<V>(feed: PostFeed<V>, history: History) {
  return resource(`${pageUrl(feed, history.start)}&pages=${history.pages}`, async (signal) => {
    const posts: Post[] = [];
    const threads: ThreadStat[] = [];
    let cursor: Cursor | undefined = history.start;
    for (let n = 0; n < history.pages && cursor; n += 1) {
      const url = pageUrl(feed, cursor);
      const next = feed.page(checkWire(url, feed.schema, await buddyApi<unknown>(url, { signal })));
      posts.push(...next.posts);
      threads.push(...next.threads);
      cursor = next.next;
    }
    return { posts, next: cursor, threads } satisfies FeedPage;
  });
}

// The top of a feed: D = More ⊕ Loading ⊕ Failed ⊕ Complete.
export type OlderEdge =
  | { kind: 'more' }
  | { kind: 'loading' }
  | { kind: 'failed'; error: Error }
  | { kind: 'complete' };
type OlderRequest = { kind: 'idle' } | Extract<OlderEdge, { kind: 'loading' | 'failed' }>;
type Paging = { base: string; history: History | null; request: OlderRequest };
const IDLE: OlderRequest = { kind: 'idle' };

/**
 * One feed's posts, newest-first, with history on demand. `loadOlder` reads the page before the
 * oldest post held and seeds the grown history key with everything held, so the switch renders at
 * once; `beforePrepend` runs just before older rows render (useFollowBottom's `hold`). The newest
 * page keeps polling; history is fixed where paging began (a gap can open, left for T14).
 */
export function useChannelFeed<V>(feed: PostFeed<V>) {
  // Paging belongs to one feed AND where it opened: a new permalink starts over.
  const identity = `${feed.base}${openingQuery(feed)}`;
  const fresh: Paging = { base: identity, history: null, request: IDLE };
  const [held, setHeld] = useState<Paging>(fresh);
  const paging = held.base === identity ? held : fresh;
  const latest = usePolledFetch(latestResource(feed), CHANNEL_BACKSTOP_MS);
  const history = usePolledFetch(paging.history && historyResource(feed, paging.history), 0);
  const newest = latest.data === null ? null : feed.page(latest.data);
  const posts = useMemo(() => {
    if (newest === null || history.data === null) return newest?.posts ?? null;
    const seen = new Set(newest.posts.map((post) => post.id));
    return [...newest.posts, ...history.data.posts.filter((post) => !seen.has(post.id))];
  }, [newest, history.data]);
  // The newest page's stats win: they are refreshed with every poll.
  const threads = useMemo(
    () =>
      new Map(
        [...(history.data?.threads ?? NO_STATS), ...(newest?.threads ?? NO_STATS)].map(
          (stat) => [stat.rootId, stat] as const
        )
      ),
    [newest, history.data]
  );
  // `null`: the page that decides the edge has not loaded yet.
  const next = (paging.history === null ? newest : history.data)?.next ?? null;
  const decided = (paging.history === null ? newest : history.data) !== null;
  const edge: OlderEdge =
    paging.request.kind !== 'idle'
      ? paging.request
      : !decided
        ? { kind: 'loading' }
        : next === null
          ? { kind: 'complete' }
          : { kind: 'more' };
  const loadOlder = async (beforePrepend: () => void) => {
    if (edge.kind !== 'more' || !next) return;
    setHeld({ ...paging, request: { kind: 'loading' } });
    try {
      // Checked like every other page: this one is seeded into the history resource unparsed.
      const url = pageUrl(feed, next);
      const page = feed.page(checkWire(url, feed.schema, await buddyApi<unknown>(url)));
      const grown: History = paging.history
        ? { start: paging.history.start, pages: paging.history.pages + 1 }
        : { start: next, pages: 1 };
      if (page.posts.length > 0) beforePrepend();
      seedResource(historyResource(feed, grown), {
        posts: [...(history.data?.posts ?? []), ...page.posts],
        next: page.next,
        threads: [...(history.data?.threads ?? NO_STATS), ...page.threads],
      });
      setHeld({ base: identity, history: grown, request: IDLE });
    } catch (cause) {
      const error = cause instanceof Error ? cause : new Error(String(cause));
      setHeld({ ...paging, request: { kind: 'failed', error } });
    }
  };
  return { latest, posts, threads, edge, loadOlder };
}

/** ChannelHistory's props: reaching the top loads the page before, holding the reader's place. */
const olderProps = (
  feed: { edge: OlderEdge; loadOlder(beforePrepend: () => void): Promise<void> },
  follow: { scrollRef: RefObject<HTMLDivElement | null>; hold(): void }
) => ({
  edge: feed.edge,
  scrollRef: follow.scrollRef,
  onReach: () => void feed.loadOlder(follow.hold),
});

/** The newest post a feed has served (never an outbox stand-in): what "read" marks through. */
export const newestServedId = (posts: readonly Post[] | null) => posts?.[0]?.id ?? null;

/** One open channel as both shells render it: feed + outbox, rows, who is replying, the bottom
 * follow and the channel read mark. */
export function useChannelView(channelId: string, unread: boolean, buddyNames: Names) {
  const feed = useChannelFeed(channelFeed(channelId));
  const responding = useChannelResponding(channelId, buddyNames);
  const posts = useWithOutbox(channelId, null, feed.posts);
  const rows = useMemo(() => channelRows(posts ?? []), [posts]);
  const follow = useFollowBottom(rows.length, posts, null);
  useMarkRead({ kind: 'channel', channelId }, unread, newestServedId(feed.posts));
  const onPosted = () => {
    follow.pin();
    void feed.latest.refetch();
  };
  return { feed, responding, posts, rows, follow, onPosted, older: olderProps(feed, follow) };
}

/** One open thread as both shells render it: root, replies (with the outbox), who is replying,
 * bottom-following and the thread read mark. */
export function useThreadView(
  channelId: string,
  rootId: string,
  linkedPostId: string | null,
  buddyNames: Names
) {
  const thread = useChannelFeed(threadFeed(rootId, linkedPostId));
  const root = thread.latest.data?.root;
  const replying = useChannelResponding(channelId, buddyNames).get(rootId);
  const replies = useWithOutbox(channelId, rootId, thread.posts);
  const replyRows = useMemo(() => channelRows(replies ?? []), [replies]);
  const follow = useFollowBottom(
    replyRows.length + (replying === undefined ? 0 : 1),
    thread.posts,
    linkedPostId
  );
  // A thread the owner does not follow has no cursor; the server ignores the mark.
  useMarkRead({ kind: 'thread', rootId }, true, newestServedId(thread.posts) ?? root?.id ?? null);
  const onPosted = () => {
    follow.pin();
    void thread.latest.refetch();
  };
  const older = olderProps(thread, follow);
  return { thread, root, replying, replyRows, follow, onPosted, older };
}

// D = Day ⊕ Lead ⊕ Continuation. A Continuation is a later post by the same instance (author AND
// conversation) within GROUP_WINDOW_MS, so two conversations of one Buddy never merge.
export type ChannelRow =
  | { kind: 'day'; key: string; label: string }
  | { kind: 'lead'; key: string; post: Post }
  | { kind: 'continuation'; key: string; post: Post };

const GROUP_WINDOW_MS = 5 * 60_000;
const dayKey = (iso: string) => new Date(iso).toDateString();

/**
 * `posts` plus the owner's posts the server has not returned yet (atoms/channel-outbox.ts), so
 * Send shows at once; entries a refetch now includes leave the outbox. `null` stays `null`.
 */
export function useWithOutbox(
  channelId: string,
  rootId: string | null,
  posts: readonly Post[] | null
): readonly Post[] | null {
  const outbox = useAtomValue(channelOutboxAtom);
  const served = useMemo(() => new Set(posts?.map((post) => post.id)), [posts]);
  const pending = useMemo(
    () =>
      outbox
        .map(outboxPost)
        .filter(
          (post) =>
            post.channelId === channelId && (post.rootId ?? null) === rootId && !served.has(post.id)
        ),
    [outbox, channelId, rootId, served]
  );
  const confirmed = useMemo(
    () => outbox.flatMap((e) => (e.kind === 'sent' && served.has(e.post.id) ? [e.key] : [])),
    [outbox, served]
  );
  useEffect(() => {
    if (confirmed.length > 0) outboxDrop(new Set(confirmed));
  }, [confirmed]);
  return useMemo(() => (posts === null ? null : [...pending, ...posts]), [pending, posts]);
}

function outboxPost(entry: OutboxEntry): Post {
  if (entry.kind === 'sent') return entry.post;
  return {
    id: `outbox:${entry.key}`,
    channelId: entry.channelId,
    author: { kind: 'owner' },
    ...(entry.rootId === null ? {} : { rootId: entry.rootId, replyToId: entry.rootId }),
    body: entry.body,
    evidence: [],
    request: { state: 'none' },
    broadcast: false,
    createdAt: entry.createdAt,
    // After every served post (hex UUIDs sort below 'z'), in the order they were sent.
    ord: `z-outbox-${entry.createdAt}-${entry.key}`,
  };
}

/** Newest-first posts as a Slack transcript: oldest first, newest beside the composer. */
export function channelRows(newestFirst: readonly Post[]): ChannelRow[] {
  // By the ordered id (write order), never createdAt: same-millisecond posts came back shuffled.
  const posts = [...newestFirst].sort((a, b) => (a.ord < b.ord ? -1 : a.ord > b.ord ? 1 : 0));
  // Pattern: fix-guards (docs/patterns.md#fix-guards)
  // Repeated delivery attempts left permanent failure posts beside a successful answer: project
  // one status per trigger/Buddy. Guard: reply status recovery.
  const statuses = new Map<string, Post>();
  const superseded = new Set<string>();
  for (const post of posts) {
    if (post.author.kind !== 'buddy' || !post.replyToId) continue;
    const key = `${post.replyToId}:${post.author.id}`;
    const previous = statuses.get(key);
    if (previous) superseded.add(previous.id);
    if (post.purpose === 'reply_failed') statuses.set(key, post);
    else statuses.delete(key);
  }
  const rows: ChannelRow[] = [];
  let previous: Post | null = null;
  for (const post of posts) {
    if (superseded.has(post.id)) continue;
    const day = dayKey(post.createdAt);
    const newDay = previous === null || dayKey(previous.createdAt) !== day;
    if (newDay) {
      const label = new Date(post.createdAt).toLocaleDateString([], {
        weekday: 'long',
        month: 'long',
        day: 'numeric',
      });
      rows.push({ kind: 'day', key: `day:${day}`, label });
    }
    const continues =
      previous !== null &&
      !newDay &&
      authorKey(previous.author) === authorKey(post.author) &&
      previous.conversationId === post.conversationId &&
      Date.parse(post.createdAt) - Date.parse(previous.createdAt) < GROUP_WINDOW_MS;
    rows.push({ kind: continues ? 'continuation' : 'lead', key: post.id, post });
    previous = post;
  }
  return rows;
}

// What a feed pane shows: D = Loading ⊕ Failed ⊕ Empty ⊕ Posts. `rows.length === 0` alone made
// every cold channel say "No posts yet" and then flash its posts in.
export type FeedPhase = 'loading' | 'failed' | 'empty' | 'posts';

export function feedPhase(
  kind: PolledState<unknown>['kind'],
  posts: readonly unknown[] | null
): FeedPhase {
  if (posts === null) return kind === 'failed' ? 'failed' : 'loading';
  return posts.length === 0 ? 'empty' : 'posts';
}

/** Thin dispatcher: one handler per phase, exhaustive by the Record type. */
export const renderFeed = <R>(phase: FeedPhase, handlers: Record<FeedPhase, () => R>): R =>
  handlers[phase]();

export const clockTime = (iso: string) =>
  new Date(iso).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });

export const joinNames = (names: readonly string[]) =>
  names.length <= 2 ? names.join(' and ') : `${names.slice(0, -1).join(', ')} and ${names.at(-1)}`;

// Kept here so the mobile tree never reads a raw `.purpose` (gate G2).
export const postPurposeTag = (post: Post): string | undefined => post.purpose;

/** A reply is conversation; the expedition host's posts are their own label (2026-11-01: the
 * green mono tags read as debug output); `expedition_badge`/`_draft` are the old host's. */
const UNLABELLED_PURPOSES: ReadonlySet<string> = new Set([
  'reply',
  'expedition',
  'expedition_status',
  'expedition_badge',
  'expedition_draft',
  'host_command',
]);

export const postPurposeLabel = (post: Post) =>
  post.purpose === undefined || UNLABELLED_PURPOSES.has(post.purpose)
    ? null
    : post.purpose.replaceAll('_', ' ');

/**
 * What a mentioned Buddy's reply runs on when nobody picks: its profile, mapped like the server's
 * seat creation with the install agent (GET /api/dependencies). An unknown provider is
 * `unreported`; a profile that needs the agent before it loads is `resolving`.
 */
function profileExecution(buddy: Buddy, agent: InstalledAgent | null): BuddyMemberExecution {
  if (buddy.provider && !ProviderSchema.safeParse(buddy.provider).success)
    return { kind: 'unreported' };
  const profile = {
    provider: buddy.provider ?? null,
    model: buddy.model ?? null,
    reasoning_effort: buddy.reasoningEffort ?? null,
  };
  // A pinned profile never reads the agent, so it resolves even before the agent is known.
  const execution = buddyExecutionPreferences(profile, agent ?? { kind: 'none' });
  if (execution.kind === 'run')
    return { kind: 'profile', config: configFromProviderPreferences(execution) };
  return agent === null ? { kind: 'resolving' } : { kind: 'no-agent' };
}

export type WorkspaceDirectory = {
  workspaceId: string;
  workspaceName: string;
  /** Active Buddies of the workspace: the rail and the @ menu. */
  activeMembers: readonly Buddy[];
  /** Every Buddy's name, archived and other workspaces' included: they author posts. */
  buddyNames: Names;
  taskById: ReadonlyMap<string, ChannelTask>;
  /** Every Task of the workspace, todos included: the Home's pinned-project progress. */
  tasks: readonly TaskSummary[];
  /** The workspace folder; null while the overview has not loaded it. */
  rootPath: string | null;
  references: readonly ChannelReference[];
};

const NO_TASKS: readonly TaskSummary[] = [];
const NO_OVERVIEW: BuddyOverview = [];

/** Every lookup the channel views derive from the overview and a workspace's Tasks. */
export function workspaceDirectory(
  overview: BuddyOverview,
  workspaceId: string,
  tasks: readonly TaskSummary[],
  agent: InstalledAgent | null
): WorkspaceDirectory {
  const workspace = findWorkspace(overview, workspaceId);
  const buddyNames = buddyNamesOf(overview);
  const activeMembers = workspace ? activeBuddies(workspace) : [];
  return {
    workspaceId,
    workspaceName: workspace?.name ?? 'Channels',
    activeMembers,
    buddyNames,
    taskById: new Map(channelTasks(tasks, buddyNames).map((task) => [task.id, task])),
    tasks,
    rootPath: workspace?.rootPath ?? null,
    // The @ menu selects active Buddies. Tasks remain in taskById for existing post chips.
    references: activeMembers.map((member) => ({
      kind: 'buddy',
      id: member.id,
      label: member.name,
      detail: member.role,
      execution: profileExecution(member, agent),
    })),
  };
}

export const workspaceTasksUrl = (workspaceId: string) =>
  `/api/buddies/workspaces/${enc(workspaceId)}/tasks`;

/** Members, Tasks and the @ index for one workspace, polled and cached. */
export function useWorkspaceDirectory(workspaceId: string): WorkspaceDirectory {
  const overview = useBuddyOverview(CHANNEL_BACKSTOP_MS);
  const tasks = usePolledFetch<TaskSummary[]>(workspaceTasksUrl(workspaceId), 15_000);
  // Polled so a first-boot install flips the picker from "Needs an agent" without a reload.
  const agent = usePolledFetch(DEPENDENCIES_STATUS, 15_000).data?.agent ?? null;
  return useMemo(
    () =>
      workspaceDirectory(overview.data ?? NO_OVERVIEW, workspaceId, tasks.data ?? NO_TASKS, agent),
    [overview.data, workspaceId, tasks.data, agent]
  );
}

export const respondingUrl = (channelId: string) =>
  `/api/buddies/channels/${enc(channelId)}/responding`;
const RESPONDING = z.array(ChannelResponseSchema);
/** Who is replying in a channel, checked against the generated `ChannelResponse`. */
export const respondingResource = (channelId: string) => wire(respondingUrl(channelId), RESPONDING);

// task_01a11af2 (owner, 2026-10-08): "we should never see waiting unless it's at the 5 worker
// max." A post queued behind its Buddy's live turn says what reaches that turn (server `reachOf`).
// Pattern: table-driven (docs/patterns.md#table-driven)
const REACH_VERB: { readonly [R in LiveReach as R['kind']]: (reach: R) => string } = {
  next_step: () => 'taking new messages at its next step…',
  buddy_tool_only: ({ harness }) =>
    `on ${harness}: reads new messages at its next Buddy tool call or after this turn…`,
  spawned_before_live_delivery: () =>
    'in a turn started before live delivery: it answers after it…',
  model_pick: () => 'answering on your picked model after this turn…',
  turn_not_live: () => 'answering after its current turn ends…',
};
// The claim gate's reason (a busy seat once read "at the run limit"); old backends say "queued".
type RunWaiting = NonNullable<ChannelResponse['waiting']>;
const WAIT_VERB: {
  readonly [W in RunWaiting as W['kind']]: (w: W, row: ChannelResponse) => string;
} = {
  conversation_busy: (_, { reach }) =>
    reach ? REACH_VERB[reach.kind](reach as never) : 'answering after its current turn ends…',
  pool_full: ({ active, max }) => `queued at the run limit (${active}/${max})…`,
  not_before: () => 'waiting for its scheduled time…',
  task_paused: () => 'waiting for the Task to resume…',
  buddy_archived: () => 'waiting while archived…',
};
const verbOf = (row: ChannelResponse) =>
  row.state === 'replying'
    ? 'replying…'
    : row.state === 'background'
      ? 'running background work…'
      : row.waiting
        ? WAIT_VERB[row.waiting.kind](row.waiting as never, row)
        : 'queued…';

/** "Ada is replying…", "Ada is queued at the run limit…", or several, per thread root. */
export function respondingText(
  rows: readonly ChannelResponse[],
  buddyNames: Names
): ReadonlyMap<string, string> {
  // root → verb → Buddy name → how many of its rows say that verb.
  const byRoot = new Map<string, Map<string, Map<string, number>>>();
  for (const row of rows) {
    const verb = verbOf(row);
    const groups = byRoot.get(row.threadRootId) ?? new Map<string, Map<string, number>>();
    const counts = groups.get(verb) ?? new Map<string, number>();
    const name = buddyNames[row.buddyId] ?? row.buddyId;
    counts.set(name, (counts.get(name) ?? 0) + 1);
    groups.set(verb, counts);
    byRoot.set(row.threadRootId, groups);
  }
  // Fix guard (owner, 2026-10-12): 15 queued posts read "Game Designer, Game Designer, …". A Buddy
  // is named once per verb, with its post count. Guard: channel-response-status test.
  const named = ([name, posts]: [string, number]) =>
    posts === 1 ? name : `${name} (${posts} posts)`;
  const line = ([verb, counts]: [string, Map<string, number>]) =>
    `${joinNames([...counts].map(named))} ${counts.size === 1 ? 'is' : 'are'} ${verb}`;
  return new Map([...byRoot].map(([root, groups]) => [root, [...groups].map(line).join(' · ')]));
}

/** Who is composing a reply, as display text by thread root. */
export function useChannelResponding(channelId: string, buddyNames: Names) {
  const responding = usePolledFetch(respondingResource(channelId), CHANNEL_BACKSTOP_MS);
  return useMemo(
    () => respondingText(responding.data ?? [], buddyNames),
    [responding.data, buddyNames]
  );
}

// Pin to the newest message on open and follow new posts only while the reader is at the bottom.
// `linkedPostId` (a permalink's `post=`): once its row renders, scroll it into view once and stop
// following the bottom.
export function useFollowBottom(rowCount: number, version: unknown, linkedPostId: string | null) {
  const scrollRef = useRef<HTMLDivElement>(null);
  const contentRef = useRef<HTMLDivElement>(null);
  const followRef = useRef(true);
  const revealedRef = useRef<string | null>(null);
  const heldRef = useRef<number | null>(null);
  // Fix guard: DM history loads in separate generations; following only the active transcript
  // left new chats at the top. Observe the whole timeline as it hydrates.
  useLayoutEffect(() => {
    const content = contentRef.current;
    if (!content) return;
    const observer = new ResizeObserver(() => {
      const node = scrollRef.current;
      if (node && followRef.current) node.scrollTop = node.scrollHeight;
    });
    observer.observe(content);
    return () => observer.disconnect();
  });
  // biome-ignore lint/correctness/useExhaustiveDependencies: version is the re-pin trigger
  useEffect(() => {
    const node = scrollRef.current;
    if (!node || rowCount === 0) return;
    const linked =
      linkedPostId !== null && revealedRef.current !== linkedPostId
        ? node.querySelector<HTMLElement>(`[data-post-id="${CSS.escape(linkedPostId)}"]`)
        : null;
    if (linked) {
      revealedRef.current = linkedPostId;
      followRef.current = false;
      // Scroll only this pane; scrollIntoView would also scroll its ancestors.
      const offset = linked.getBoundingClientRect().top - node.getBoundingClientRect().top;
      node.scrollTop += offset - node.clientHeight / 4;
    } else if (followRef.current) node.scrollTop = node.scrollHeight;
  }, [rowCount, version, linkedPostId]);
  // Older posts render ABOVE the reader: keep their distance from the bottom across that render
  // (a layout effect, so the restored position is the first one painted).
  // biome-ignore lint/correctness/useExhaustiveDependencies: rowCount is the prepend trigger
  useLayoutEffect(() => {
    const node = scrollRef.current;
    if (!node || heldRef.current === null) return;
    node.scrollTop = node.scrollHeight - heldRef.current;
    heldRef.current = null;
  }, [rowCount]);
  return {
    scrollRef,
    contentRef,
    onScroll: (event: UIEvent<HTMLDivElement>) => {
      const node = event.currentTarget;
      followRef.current = node.scrollHeight - node.scrollTop - node.clientHeight < 48;
    },
    pin: () => {
      followRef.current = true;
    },
    hold: () => {
      const node = scrollRef.current;
      if (node) heldRef.current = node.scrollHeight - node.scrollTop;
    },
    // A tap-to-top is reading history. Guard: check-mobile-keyboard-scroll.mjs.
    top: () => {
      followRef.current = false;
      scrollRef.current?.scrollTo({ top: 0, behavior: 'instant' });
    },
  };
}

// Pattern: patches-not-snapshots (docs/patterns.md#patches-not-snapshots)
// Navigation loads counts in one request; full inboxes load only in views that display them.
export const useOwnerUnread = () =>
  usePolledFetch<readonly OwnerUnread[]>('/api/buddies/unread', CHANNEL_BACKSTOP_MS);

/** Requests awaiting the owner that sit in one of `inbox`'s channels. */
export function inboxRequests(inbox: Inbox): Post[] {
  const channels = new Set(inbox.channels.map((entry) => entry.channel.id));
  return inbox.requests.filter((post) => channels.has(post.channelId));
}

/** The workspace badge, or the total across every workspace when `workspaceId` is null. */
export type OwnerUnreadTotal = Omit<OwnerUnread, 'workspaceId'>;
export function ownerUnreadTotal(
  rows: readonly OwnerUnread[] | null,
  workspaceId: string | null
): OwnerUnreadTotal {
  const total: OwnerUnreadTotal = { requests: 0, unreadChannels: 0, unreadThreads: 0 };
  for (const row of rows ?? []) {
    if (workspaceId !== null && row.workspaceId !== workspaceId) continue;
    total.requests += row.requests;
    total.unreadChannels += row.unreadChannels;
    total.unreadThreads += row.unreadThreads;
  }
  return total;
}

/** New posts in a channel or new replies in a followed thread: the one "something is new" dot. */
export const anyUnread = (total: OwnerUnreadTotal) =>
  total.unreadChannels > 0 || total.unreadThreads > 0;

/** Requests awaiting the owner in one channel: a DM row's badge. */
export const channelRequestCount = (inbox: Inbox | null, channelId: string) =>
  inbox?.requests.filter((post) => post.channelId === channelId).length ?? 0;

// Slack's rail: a channel with anything new reads bold; a quiet one dims; unknown is neither.
export const channelUnreadAttr = (unread: number | undefined) =>
  unread === undefined ? undefined : unread > 0 ? 'new' : 'read';

/**
 * Where the owner stood on opening a channel, from the inbox's read cursor: D = NeverRead ⊕
 * ReadThrough(ord). Snapshotted once per visit, so "New messages" and the bold threads stay put
 * while this visit marks the channel read (T22).
 */
export type ChannelArrival = { kind: 'never-read' } | { kind: 'read-through'; ord: string };
export const arrivalOf = (entry: ChannelUnread): ChannelArrival =>
  entry.lastReadOrd === undefined
    ? { kind: 'never-read' }
    : { kind: 'read-through', ord: entry.lastReadOrd };
const unreadAt = (arrival: ChannelArrival, ord: string) =>
  arrival.kind === 'never-read' || ord > arrival.ord;

/** Where "New messages" goes: the oldest loaded top-level post by someone else after the mark. */
export function firstUnreadPostId(newestFirst: readonly Post[], arrival: ChannelArrival) {
  let first: string | null = null;
  for (const post of newestFirst)
    if (post.author.kind !== 'owner' && unreadAt(arrival, post.ord)) first = post.id;
  return first;
}

/** Thread roots whose newest reply, by someone else, landed after the mark: bold in the channel. */
export function unreadThreadIds(threads: ReadonlyMap<string, ThreadStat>, arrival: ChannelArrival) {
  const unread = new Set<string>();
  for (const stat of threads.values())
    if (stat.lastReplyAuthor.kind !== 'owner' && unreadAt(arrival, stat.lastReplyOrd))
      unread.add(stat.rootId);
  return unread;
}

// Starts false and reads `document` only in the effect: client tests render without a document.
function useDocumentVisible(): boolean {
  const [visible, setVisible] = useState(false);
  useEffect(() => {
    const update = () => setVisible(document.visibilityState === 'visible');
    update();
    document.addEventListener('visibilitychange', update);
    return () => document.removeEventListener('visibilitychange', update);
  }, []);
  return visible;
}

// What the owner reads: D = Channel (its top-level cursor) ⊕ Thread (a followed thread's cursor,
// THREADS_VIEW_2026-09-28.md); the thread pane once moved the CHANNEL cursor through a reply.
type ReadTarget = { kind: 'channel'; channelId: string } | { kind: 'thread'; rootId: string };

// Pattern: one-write-path (docs/patterns.md#one-write-path)
// Thread read marks made within READ_BATCH_MS go out as ONE `reads` request (a POST per Threads
// card was a push and refetch wave per card); a thread marked twice keeps the later mark.
// Fix-guard: threads request storm 2026-10-23. Guard: client/test/threads-request-storm.test.ts.
export const READ_BATCH_MS = 50;
let queuedReads = new Map<string, { postId: string; waiters: Array<(error?: unknown) => void> }>();
let readTimer: ReturnType<typeof setTimeout> | null = null;

function flushReads(): void {
  const batch = queuedReads;
  queuedReads = new Map();
  readTimer = null;
  const reads = [...batch].map(([rootId, { postId }]) => ({ rootId, postId }));
  const settle = (error?: unknown) => {
    for (const { waiters } of batch.values()) for (const done of waiters) done(error);
  };
  void buddyWrite('read', {}, { reads }).then(
    () => settle(),
    (error: unknown) => settle(error ?? new Error('read failed'))
  );
}

/** Mark a followed thread read through `postId`; resolves when the batch it joined is written. */
export function markThreadRead(rootId: string, postId: string): Promise<void> {
  return new Promise<void>((resolve, reject) => {
    const done = (error?: unknown) => (error === undefined ? resolve() : reject(error));
    const held = queuedReads.get(rootId);
    if (held) {
      held.postId = postId; // the latest render is the newest the owner saw
      held.waiters.push(done);
    } else queuedReads.set(rootId, { postId, waiters: [done] });
    if (readTimer === null) readTimer = setTimeout(flushReads, READ_BATCH_MS);
  });
}

/** The owner is looking at a channel or thread: mark it read through the newest post rendered
 * whenever it is on screen with something unread. */
export function useMarkRead(target: ReadTarget, hasUnread: boolean, newestPostId: string | null) {
  const visible = useDocumentVisible();
  const id = target.kind === 'channel' ? target.channelId : target.rootId;
  const { kind } = target;
  useEffect(() => {
    if (!visible || !hasUnread || newestPostId === null) return;
    const write =
      kind === 'channel'
        ? buddyWrite('read', {}, { channelId: id, postId: newestPostId })
        : markThreadRead(id, newestPostId);
    void write.catch((error: unknown) =>
      console.warn(`[channels] could not mark ${kind} ${id} read:`, error)
    );
  }, [kind, id, newestPostId, hasUnread, visible]);
}

// Pattern: batched-reads (docs/patterns.md#batched-reads)
// Every root asked for within SEATS_BATCH_MS is one `threads/seats?roots=` request; each root
// keeps its own cache key. Fix-guard (2026-10-23 request storm): each Threads card's composer
// fetched the FULL /posts/:id/thread on mount. Guard: client/test/threads-request-storm.test.ts.
const SEATS_BATCH_MS = 10;
const SEATS_PER_REQUEST = 50;
type SeatWaiter = { resolve(seats: ThreadSeat[]): void; reject(error: Error): void };
let queuedSeats = new Map<string, SeatWaiter[]>();
let seatsTimer: ReturnType<typeof setTimeout> | null = null;

function flushSeats(): void {
  const batch = queuedSeats;
  queuedSeats = new Map();
  seatsTimer = null;
  const roots = [...batch.keys()];
  for (let at = 0; at < roots.length; at += SEATS_PER_REQUEST) {
    const chunk = roots.slice(at, at + SEATS_PER_REQUEST);
    const waiters = (root: string) => batch.get(root) ?? [];
    buddyApi<Record<string, ThreadSeatsResult>>(
      `/api/buddies/threads/seats?roots=${chunk.map(enc).join(',')}`
    ).then(
      (answers) => {
        for (const root of chunk) {
          const answer = answers[root];
          for (const waiter of waiters(root))
            if (answer?.kind === 'seats') waiter.resolve(answer.seats);
            else waiter.reject(new Error(answer?.message ?? 'No seats were returned'));
        }
      },
      (cause: unknown) => {
        const error = cause instanceof Error ? cause : new Error(String(cause));
        for (const root of chunk) for (const waiter of waiters(root)) waiter.reject(error);
      }
    );
  }
}

/** A thread's seats as one keyed resource; every reader of the root shares this entry. */
export const seatsResource = (rootId: string) =>
  resource(
    `/api/buddies/threads/seats?roots=${enc(rootId)}`,
    () =>
      new Promise<ThreadSeat[]>((resolve, reject) => {
        queuedSeats.set(rootId, [...(queuedSeats.get(rootId) ?? []), { resolve, reject }]);
        if (seatsTimer === null) seatsTimer = setTimeout(flushSeats, SEATS_BATCH_MS);
      })
  );

/**
 * A thread's Buddy seats, owned by whoever composes in it, loaded only when `wanted` (the draft
 * holds or is typing an @mention), pushed not polled. Fix-guards: composers once took `seats` as
 * a prop that ThreadsPane / ThreadsMobile / TaskPage never passed, and a failed read once read as
 * `loading`; both stuck Send (task_01a1100d). Guard: client/test/composer-thread-seats.test.tsx.
 */
export function useThreadSeats(
  rootId: string | null,
  wanted: boolean
): { seats: ThreadSeats; retry(): void } {
  const result = usePolledFetch(rootId === null || !wanted ? null : seatsResource(rootId), 0);
  const retry = () => void result.refetch();
  switch (result.kind) {
    case 'ready':
    case 'stale':
      return { seats: { kind: 'loaded', seats: result.data }, retry };
    case 'failed':
      return { seats: { kind: 'failed' }, retry };
    case 'idle':
    case 'loading':
      return { seats: { kind: 'loading' }, retry };
  }
}

/** The tab title carries the owner's unread state: `(3) Unleashd` for requests, `• Unleashd` for
 * new posts only. Mounted once, in AppInner. */
export function useOwnerUnreadTitle(): void {
  const total = ownerUnreadTotal(useOwnerUnread().data, null);
  const baseTitle = useRef(document.title);
  useEffect(() => {
    const prefix = total.requests > 0 ? `(${total.requests}) ` : anyUnread(total) ? '• ' : '';
    document.title = `${prefix}${baseTitle.current}`;
  }, [total.requests, total.unreadChannels, total.unreadThreads, total]);
}

/** Archive changes navigation and unread counts on both shells through the shared keyed cache. */
export async function setChannelArchived(channelId: string, archived: boolean): Promise<void> {
  await buddyWrite('channel.archive', { channelId }, { archived });
  invalidateBuddyResources();
}
