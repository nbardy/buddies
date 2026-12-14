/**
 * client/src/components/buddies/types.ts
 *
 * The Buddy owner API's shapes (server/src/buddies/routes.ts). Every domain
 * type is the crate's generated one (`@unleashd/buddies-core`, the same
 * `index.d.ts` the server compiles against), so a crate rename fails the
 * client build instead of drifting. Only the route envelopes are declared here.
 * Pure types: mobile may import this file (gate G3).
 */
import type {
  Buddy,
  Channel,
  Cursor,
  Post,
  PostPage,
  Run,
  Schedule,
  Task,
  TaskCount,
  TaskSummary,
  ThreadStat,
  Workspace,
} from '@unleashd/buddies-core';
import type { BuddyMutationResults, ConversationConfig } from '@unleashd/shared';

// Pattern: one-type-source (docs/patterns.md#one-type-source)
export type {
  Actor,
  Buddy,
  Channel,
  ChannelKind,
  ChannelUnread,
  Cursor,
  Doc,
  DocKind,
  DocRevision,
  DocScope,
  FollowedThread,
  FollowedThreads,
  Inbox,
  Post,
  PostPage,
  Run,
  RunInput,
  RunStatus,
  Schedule,
  Task,
  TaskCount,
  TaskStatus,
  TaskSummary,
  ThreadStat,
  Workspace,
} from '@unleashd/buddies-core';

/** A Buddy page section; each is a URL segment (buddy-tabs.ts). */
export type EmployeeTab =
  | 'conversations'
  | 'work'
  | 'mailbox'
  | 'background'
  | 'memory'
  | 'working-memory'
  | 'long-term-memory'
  | 'recent-tasks'
  | 'schedules'
  | 'settings';

/**
 * GET /api/buddies/overview: one entry per workspace, archived Buddies included. `taskCounts`
 * names only Buddies with unfinished top-level tasks (the crate's `taskCounts`).
 */
export type WorkspaceRoster = Workspace & { buddies: Buddy[]; taskCounts: TaskCount[] };
export type BuddyOverview = WorkspaceRoster[];

/** GET /api/buddies/:buddyId */
/** Tasks are summaries (next action clipped) and runs carry no `outcome`: GET /api/buddies/runs/:id. */
export interface BuddyDetail {
  buddy: Buddy;
  tasks: TaskSummary[];
  schedules: Schedule[];
  runs: Run[];
}

/** GET /api/buddies/tasks/:taskId — comments are the task channel's posts, newest first. */
export interface TaskDetail {
  task: Task;
  channel: Channel;
  children: Task[];
  comments: Post[];
  runs: Run[];
}

/** GET /api/buddies/channels/:channelId/posts — top-level posts, each root's reply stats beside. */
export type ChannelPage = PostPage & { threads: ThreadStat[] };

/** A Buddy's latest seat in a thread: what its next reply runs on (server channels.ts). */
export type ThreadSeat = { buddyId: string; config: ConversationConfig };

/**
 * GET /api/buddies/posts/:postId/thread — replies newest first. No seats: an older backend still
 * sends them and nothing reads them; the composer asks `threads/seats` on @mention.
 */
export interface ThreadPage {
  root: Post;
  posts: Post[];
  next?: Cursor;
}

/**
 * A post on a Threads card whose body the server cut to a preview. `clippedFrom` is the full
 * length in chars; absent means the body is whole (and from older backends, always whole).
 */
export type ClippedPost = Post & { clippedFrom?: number };

export type { ChannelResponse, LiveReach } from '@unleashd/shared';

/**
 * POST /api/buddies/channels/:channelId/posts (and /direct/posts). A mention's turn starts from
 * the server's post announcement; its reply, or a notice saying why not, lands in the thread.
 */
export type PostResult = BuddyMutationResults['channel.post'];
