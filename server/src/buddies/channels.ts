import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import type { Buddy, Cursor, Post, Responding } from '@unleashd/buddies-core';
import {
  type ChannelResponse,
  type ChannelThreads,
  type ConversationConfig,
  type InstalledAgent,
  type LiveReach,
  NO_AGENT_INSTALLED,
  type ReplyRetryResult,
  type ThreadSeat,
  type ThreadSeatsResult,
  WAKE_MESSAGE,
  configFromProviderPreferences,
  isHarnessRetryFailure,
  mentionedIds,
} from '@unleashd/shared';
import type { ConversationRuntime } from '../conversations/runtime';
import type { BackgroundWork, TurnActivity } from '../turns/background-work';
import { profileExecution } from './briefing';
import {
  type LiveConversation,
  type StableConversationPorts,
  memoSlots,
  openConversation,
  scanGenerations,
  stableConversationId,
} from './buddy-conversation-slots';
import type { ReplyGate } from './channel-reply-gate';
import { type BuddiesCore, OWNER } from './core';
import type { BuddyEvents } from './events';
import type { HookSet } from './harness-steering';
import { runConfigOfPick } from './worker-config';

// Thread seats and DM chats choose WHERE a delivery replies; the crate owns waking and admission.
// A seat is one resumed conversation per thread and Buddy; only a PROVIDER change opens a new
// generation (2026-09-29). NO HOP BOUND (owner 2026-10-03): Buddies decide when to stop.

export type { ChannelResponse, ThreadSeat } from '@unleashd/shared';

type Slots = Pick<StableConversationPorts, 'slot'>;
type SeatRequest = { kind: 'keep' } | { kind: 'chosen'; config: ConversationConfig };
type Choice = {
  seats: Awaited<ReturnType<typeof scanGenerations>>;
  explicit: boolean;
  config: ConversationConfig | null;
};

const THREAD_PAGE = 200;
const RUNNING_STATE = { working: 'replying', background: 'background' } as const satisfies Record<
  TurnActivity['t'],
  ChannelResponse['state']
>;
const HOOKS_REACH: { readonly [H in HookSet as H['t']]: (hooks: H) => LiveReach } = {
  stable: () => ({ kind: 'next_step' }),
  none: ({ harness }) => ({ kind: 'buddy_tool_only', harness }),
  unrecorded: () => ({ kind: 'spawned_before_live_delivery' }),
};

// A busy delivery names the live seat's recorded capability, including a second seat of the same
// thread. Guard: idle-background-delivery.test.ts.
function reachOf(
  queued: Responding,
  rows: readonly Responding[],
  liveHooks: (id: string) => HookSet | null
): LiveReach {
  if (queued.picked) return { kind: 'model_pick' };
  const seats = rows
    .filter(
      (r) => r.running && r.buddyId === queued.buddyId && r.threadRootId === queued.threadRootId
    )
    .map((r) => r.conversationId);
  for (const seat of [queued.conversationId, ...seats]) {
    const hooks = seat ? liveHooks(seat) : null;
    if (hooks) return HOOKS_REACH[hooks.t](hooks as never);
  }
  return { kind: 'turn_not_live' };
}

export const threadConversationId = (rootId: string, buddyId: string, generation: number) =>
  stableConversationId(`channel-thread:${rootId}:${buddyId}:${generation}`);
export const directConversationId = (workspaceId: string, buddyId: string, generation: number) =>
  stableConversationId(`dm:${workspaceId}:${buddyId}:${generation}`);

export interface ChannelsPorts {
  core: BuddiesCore;
  events: BuddyEvents;
  /** Which seats are idle on background work, for the status line (turns/background-work.ts). */
  backgroundWork: BackgroundWork;
  conversations: StableConversationPorts;
  /** The agent an unpinned Buddy runs (providers/installed-agent.ts), read per resolution. */
  installedAgent(): InstalledAgent;
  /** A post landed or who is replying changed: push `channel_changed`. */
  channelChanged(channelId: string, threads: ChannelThreads): void;
  /** The hooks of the live Buddy turn in a conversation, null when none is live (grants.ts). */
  liveHooks(conversationId: string): HookSet | null;
  /** The thread follow-up gate (runner.ts `followUpGate`), resolved like the seat's own turn. */
  gate: ReplyGate;
}

export type Channels = ReturnType<typeof createChannels>;

export function createChannels(ports: ChannelsPorts) {
  const { core, conversations } = ports;
  const keep: SeatRequest = { kind: 'keep' };

  // Every created post pushes its channel; so does a delivery starting or ending (runner.ts).
  ports.events.on((event) => {
    if (event.kind === 'posted')
      ports.channelChanged(event.channel.id, [event.post.rootId ?? event.post.id]);
    // Who is replying lives under the channel's /responding key; no thread's posts moved.
    if (event.kind === 'responding')
      ports.channelChanged(event.channelId, event.rootId ? [event.rootId] : []);
  });

  /** Null when the Buddy may act in the workspace, else why not. */
  async function ineligible(buddyId: string, workspaceId: string): Promise<string | null> {
    const buddy = (await core.listBuddies(workspaceId)).find((b) => b.id === buddyId);
    if (!buddy) return 'Buddy is outside this workspace';
    return buddy.status === 'active' ? null : 'Buddy is not active';
  }

  /** Every post in a thread, root first (keyset pages, newest first, reversed). */
  async function wholeThread(root: Post): Promise<Post[]> {
    const replies: Post[] = [];
    for (let before: Cursor | undefined; ; ) {
      const page = await core.listPosts(
        OWNER,
        { kind: 'thread', rootId: root.id },
        before,
        THREAD_PAGE
      );
      replies.push(...page.posts);
      if (!page.next) return [root, ...replies.reverse()];
      before = page.next;
    }
  }

  // A `no-agent` profile throws inside the reply's try: a visible reply_failed notice, no spawn
  // (fresh-install trial 2026-10-05: an empty bubble).
  const profileConfig = (buddy: Buddy): ConversationConfig => {
    const execution = profileExecution(buddy, ports.installedAgent());
    if (execution.kind === 'no-agent') throw new Error(NO_AGENT_INSTALLED);
    return configFromProviderPreferences(execution);
  };

  // Pattern: one-definition (docs/patterns.md#one-definition)
  // A Buddy may post from a DM or worker, not its seat: follow its latest reply's model. Reads every
  // distinct conversation at once (threads request storm, 2026-10-23). Guard: latest thread reply model.
  async function threadModel(thread: Post[], buddyId: string, slots: Slots) {
    const ids = new Set<string>();
    for (const post of thread.slice().reverse())
      if (
        post.purpose !== 'reply_failed' &&
        post.author.kind === 'buddy' &&
        post.author.id === buddyId &&
        post.conversationId
      )
        ids.add(post.conversationId);
    for (const slot of await Promise.all([...ids].map((id) => slots.slot(id))))
      if (slot.kind === 'live') return slot.config;
    return null;
  }

  // What the thread already decided: the owner's pick, an explicit override, the latest reply's
  // model, or its seat. Null config: only then does the profile decide (so a `no-agent` profile
  // cannot fail a thread read, 2026-10-05).
  async function threadChoice(
    rootId: string,
    buddyId: string,
    request: SeatRequest,
    thread?: Post[],
    slots: Slots = conversations
  ): Promise<Choice> {
    const seats = await scanGenerations(slots, (g) => threadConversationId(rootId, buddyId, g));
    // Pattern: one-write-path (docs/patterns.md#one-write-path): the record owns intent; a failed
    // explicit pick lost to an older post (2026-10-04). Guard: explicit thread choice survives a failed attempt.
    const override = seats.current?.provenance === 'user';
    if (request.kind === 'chosen') return { seats, explicit: true, config: request.config };
    if (override) return { seats, explicit: true, config: seats.current!.config };
    const root = thread ?? (await wholeThread(await core.getPost(OWNER, rootId)));
    const history = await threadModel(root, buddyId, slots);
    return { seats, explicit: false, config: history ?? seats.current?.config ?? null };
  }

  async function seatConfig(buddyId: string, choice: Choice): Promise<LiveConversation> {
    const { current, next } = choice.seats;
    const config = choice.config ?? profileConfig(await core.getBuddy(buddyId));
    return {
      conversationId:
        current?.config.provider === config.provider ? current.conversationId : next(),
      config,
      provenance: choice.explicit ? 'user' : 'legacy_inferred',
    };
  }

  /** The owner's DM generations with a Buddy (the newest live one is the current chat). */
  async function directSeats(buddyId: string, admit = true) {
    const { workspaceId } = await core.getBuddy(buddyId);
    const refused = admit && (await ineligible(buddyId, workspaceId));
    if (refused) throw new Error(refused);
    const seats = await scanGenerations(conversations, (g) =>
      directConversationId(workspaceId, buddyId, g)
    );
    const open = (conversationId: string, config: ConversationConfig | undefined) =>
      openConversation(conversations, {
        context: { buddyId, workspaceId },
        conversationId,
        commandId: `buddy-dm-${conversationId}`,
        config,
      });
    return { ...seats, open };
  }

  async function directConversation(buddyId: string): Promise<ConversationRuntime> {
    const { current, next, open } = await directSeats(buddyId);
    return open(current?.conversationId ?? next(), current?.config);
  }

  function enqueued(conversation: ConversationRuntime, message: string, prefix: string) {
    conversation.enqueueMessage(message, {
      origin: 'owner_input',
      inputId: `${prefix}-${randomUUID()}`,
    });
    return { conversationId: conversation.id };
  }

  /** Picker/retry projection of the same choice that drives execution. */
  async function seatsOf(rootId: string, slots: Slots): Promise<ThreadSeat[]> {
    const root = await core.getPost(OWNER, rootId);
    if (root.rootId) return [];
    const thread = await wholeThread(root);
    const buddyIds = new Set(
      thread.flatMap((p) => [
        ...(p.author.kind === 'buddy' ? [p.author.id] : []),
        ...mentionedIds(p.body),
      ])
    );
    const seats = await Promise.all(
      [...buddyIds].map(async (buddyId) => {
        const { config } = await threadChoice(rootId, buddyId, keep, thread, slots);
        return config ? [{ buddyId, config }] : [];
      })
    );
    return seats.flat();
  }

  return {
    /** Resolve a delivery on the thread choice; retain a matching subscribed context. No-agent
     * resolution fails visibly before anything spawns. */
    async openSeat(input: {
      buddyId: string;
      workspaceId: string;
      rootId: string;
      pick: ConversationConfig | undefined;
      subscribedConversationId?: string;
    }): Promise<string> {
      const { buddyId, rootId, pick, subscribedConversationId: subscribed } = input;
      // Request returns keep their requester model (guard: tracked workers return to parent model).
      if (!pick && subscribed && (await core.getPost(OWNER, rootId)).request.state !== 'none')
        return subscribed;
      const choice = await threadChoice(
        rootId,
        buddyId,
        pick ? { kind: 'chosen', config: pick } : keep
      );
      // Pattern: one-definition (docs/patterns.md#one-definition): keep a matching follower only; a
      // stale Claude worker bypassed a Sol pick (10-08). Guard: a stale subscribed conversation
      // cannot resurrect Claude after a Codex pick fails.
      if (!pick && subscribed) {
        const slot = await conversations.slot(subscribed);
        if (
          slot.kind === 'live' &&
          (!choice.config || isDeepStrictEqual(slot.config, choice.config))
        )
          return subscribed;
      }
      const seat = await seatConfig(buddyId, choice);
      const conversation = await openConversation(conversations, {
        context: { buddyId, workspaceId: input.workspaceId },
        conversationId: seat.conversationId,
        commandId: `channel-thread-${seat.conversationId}`,
        config: seat.config,
        provenance: seat.provenance,
      });
      await conversations.reconfigure(conversation, seat.config, seat.provenance);
      return conversation.id;
    },

    /** Gate on the same thread choice as its reply, even when the profile harness is down. */
    async askGate(input: { buddyId: string; rootId: string; prompt: string }) {
      const choice = await threadChoice(input.rootId, input.buddyId, keep);
      const seat = await seatConfig(input.buddyId, choice);
      return ports.gate({ config: seat.config, prompt: input.prompt });
    },

    /** Picker/retry projection of the same choice that drives execution. */
    threadSeats: (rootId: string): Promise<ThreadSeat[]> =>
      seatsOf(rootId, memoSlots(conversations)),

    /** Seats for many roots in one request (the Threads view): one slot read per id, in parallel. */
    async threadSeatsBatch(rootIds: readonly string[]): Promise<Record<string, ThreadSeatsResult>> {
      const slots = memoSlots(conversations);
      const settled = await Promise.allSettled(rootIds.map((id) => seatsOf(id, slots)));
      return Object.fromEntries(
        settled.map((result, i): [string, ThreadSeatsResult] => [
          rootIds[i],
          result.status === 'fulfilled'
            ? { kind: 'seats', seats: result.value }
            : {
                kind: 'failed',
                message: result.reason instanceof Error ? result.reason.message : 'unreadable',
              },
        ])
      );
    },

    /** Buddies replying in this channel, for "X is replying…": its queued and running deliveries. */
    async responding(channelId: string): Promise<ChannelResponse[]> {
      const rows = await core.responding(channelId);
      return rows.map(({ threadRootId, buddyId, startedAt, running, waiting }, i) => ({
        channelId,
        threadRootId,
        buddyId,
        startedAt,
        // A running seat whose model is idle on background jobs says so, never "replying".
        state: running
          ? RUNNING_STATE[ports.backgroundWork.activityOf({ buddyId, rootId: threadRootId }).t]
          : 'queued',
        waiting,
        ...(waiting?.kind === 'conversation_busy'
          ? { reach: reachOf(rows[i], rows, ports.liveHooks) }
          : {}),
      }));
    },

    /** Retry a harness failure on the owner's pick, keeping the notice. Same-provider retries
     * resume; provider changes open a seat. Duplicate clicks coalesce in retry_delivery. */
    async retryReply(failed: Post, config: ConversationConfig): Promise<ReplyRetryResult> {
      if (failed.purpose !== 'reply_failed' || failed.author.kind !== 'buddy' || !failed.replyToId)
        throw new Error('Only a failed Buddy reply can be retried');
      if (!isHarnessRetryFailure(failed.body))
        throw new Error('Only an out-of-tokens or provider-error failure can be retried');
      const buddyId = failed.author.id;
      const channel = await core.openChannel(OWNER, { kind: 'id', id: failed.channelId });
      const reason = await ineligible(buddyId, channel.workspaceId);
      if (reason) return { buddyId, status: 'rejected', reason };
      await core.retryDelivery(OWNER, failed.replyToId, buddyId, runConfigOfPick(config));
      return { buddyId, status: 'started' };
    },

    /** The owner's DM generations with a Buddy, oldest first; the newest is the current chat. */
    async directChain(buddyId: string): Promise<{ buddyId: string; generations: string[] }> {
      return { buddyId, generations: (await directSeats(buddyId, false)).live };
    },

    /** New DM generation without handoff; earlier chats stay visible. A message retries on a
     * different harness; otherwise config defaults to the current chat's. */
    async newDirect(
      buddyId: string,
      input: { config?: ConversationConfig; message?: string }
    ): Promise<{ conversationId: string }> {
      const { current, next, open } = await directSeats(buddyId);
      if (input.message && input.config?.provider === current?.config.provider)
        throw new Error(
          `Pick a different harness. ${input.config?.provider} is the one that failed.`
        );
      const conversation = await open(next(), input.config ?? current?.config);
      if (!input.message) return { conversationId: conversation.id };
      return enqueued(conversation, input.message, 'retry');
    },

    /** The owner's ongoing chat with a Buddy (not a channel DM): open it. */
    async openDirect(buddyId: string): Promise<{ conversationId: string }> {
      return { conversationId: (await directConversation(buddyId)).id };
    },

    /** Queue the wake-up check in that chat, after any turn already running there. */
    async wake(buddyId: string): Promise<{ conversationId: string }> {
      return enqueued(await directConversation(buddyId), WAKE_MESSAGE, 'wake');
    },
  };
}
