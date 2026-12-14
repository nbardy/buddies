// The types contract.test.mjs validates owner API responses against. Generated into
// generated/buddy-types.schema.json by ts-json-schema-generator (the test regenerates it when
// any input file changes). Domain types are the crate's (`index.d.ts`, the one the client
// compiles against); route envelopes are the client's own, imported, so the schema cannot drift
// from what the client reads. A renamed client type is `interface New extends Old {}`: the
// generator drops renamed re-exports, and an alias of a name the crate also exports resolves to
// the crate's type.
import type { DirectChain as ClientDirectChain } from '../../client/src/components/buddies/ChannelDm';
import type { TaskDetail as ClientTaskDetail } from '../../client/src/components/buddies/types';
import type { Channel, Post } from '../../crates/unleashd-buddies/index.d.ts';

export type {
  BuddyDetail,
  BuddyOverview,
  ChannelPage,
  ThreadPage,
} from '../../client/src/components/buddies/types';
export type * from '../../crates/unleashd-buddies/index.d.ts';
export type { ChannelResponse } from '../../shared/src/buddy-api';

/** GET /tasks/:id: the crate's `TaskDetail` plus the task's `runs` (the client's envelope). An
 *  interface, not an alias: the alias resolved to the crate's same-named `TaskDetail`. */
export interface TaskDetailResponse extends ClientTaskDetail {}
export interface DirectChainResponse extends ClientDirectChain {}

/** GET /workspaces/:id/search (ChannelSearch.tsx keeps its `SearchResults` private). */
export interface SearchResults {
  channels: Channel[];
  posts: Post[];
}
