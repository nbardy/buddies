/**
 * client/src/components/buddies/types.ts
 *
 * The Buddy owner API's shapes. Every domain type and route envelope is generated from the Rust
 * wire types (`@unleashd/shared`, shared/src/generated/wire.ts; crates/unleashd-wire), so a Rust
 * rename fails the client build instead of drifting. Pure types: mobile may import this file
 * (gate G3).
 */
import type {
  BuddyMutationResults,
  Post,
  TaskDetailResponse,
  WorkspaceRoster,
} from '@unleashd/shared';

// Pattern: one-type-source (docs/patterns.md#one-type-source)
export type {
  Actor,
  Buddy,
  BuddyDetail,
  Channel,
  ChannelKind,
  ChannelPage,
  ChannelResponse,
  ChannelUnread,
  Cursor,
  Doc,
  DocKind,
  DocRevision,
  DocScope,
  FollowedThread,
  FollowedThreads,
  Inbox,
  LiveReach,
  MemoryReview,
  MemoryReviewList,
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
  ThreadPage,
  ThreadSeat,
  ThreadStat,
  Workspace,
  WorkspaceRoster,
} from '@unleashd/shared';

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

/** GET /api/buddies/overview: one entry per workspace (`WorkspaceRoster`). */
export type BuddyOverview = WorkspaceRoster[];

/** GET /api/buddies/tasks/:taskId: the crate's task detail plus the task's runs. */
export type TaskDetail = TaskDetailResponse;

/**
 * A post on a Threads card whose body the server cut to a preview. `clippedFrom` is the full
 * length in chars; absent means the body is whole (and from older backends, always whole).
 */
export type ClippedPost = Post & { clippedFrom?: number };

/**
 * POST /api/buddies/channels/:channelId/posts (and /direct/posts). A mention's turn starts from
 * the server's post announcement; its reply, or a notice saying why not, lands in the thread.
 */
export type PostResult = BuddyMutationResults['channel.post'];
