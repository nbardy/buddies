import type { ConversationDetail } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { type ReactNode, useState } from 'react';
import { Link } from 'react-router-dom';
import { buddyRailFamily, channelRailFamily } from '../../atoms/channel-rail';
import { listField } from '../../atoms/conversations';
import { type PolledState, usePolledFetch } from '../../hooks/usePolledFetch';
import { TypingDots } from '../../ui/TypingDots';
import { ActionTooltip } from './ActionTooltip';
import { AuthorAvatar } from './BuddySigil';
import { useNewBuddy } from './buddy-direct-actions';
import { useArchivedChannels } from './ChannelArchive';
import { ChannelAuthor, type OpenDm } from './ChannelAuthor';
import { ChannelPostContent, EditedMark } from './ChannelPostContent';
import { ConversationEye } from './ConversationEye';
import { CopyLinkButton } from './CopyLinkButton';
import {
  type ChannelRow,
  type ReplyingNote,
  type WorkspaceDirectory,
  authorName,
  clockTime,
  isGroupDm,
  postPurposeLabel,
  postPurposeTag,
  useWarmChannelPosts,
  useWorkspaceInbox,
} from './channel-data';
import { channelLinkPath, postLink } from './channel-link';
import { GroupDmNotice } from './GroupDmNotice';
import type { Buddy, Channel, ChannelUnread, Post, ThreadStat } from './types';
import { WorkspaceTeamDialog } from './WorkspaceTeamForm';
// The rows' styles live with the channel browser; imported here too so a surface that renders rows
// without it (the /expeditions chat) is styled: without this its posts showed a full-size avatar
// and a boxed author name (2026-12-30).
import './ChannelBrowser.css';

// ── Shared by both shells (G3: mobile may import components/buddies/) ───────────────────────────

/**
 * One workspace's channels as both shells list them: the inbox, archived channels, the
 * starred-first rail, and everything a channel route may open (public, DMs, then archived).
 */
export function useWorkspaceChannels(workspaceId: string) {
  const inbox = useWorkspaceInbox(workspaceId);
  const archived = useArchivedChannels(workspaceId).data ?? [];
  const rail = useAtomValue(channelRailFamily(workspaceId));
  useWarmChannelPosts(rail.channels);
  const listed: ChannelUnread[] = [
    ...rail.channels,
    ...rail.direct,
    ...archived.map((channel) => ({ channel, unread: 0 })),
  ];
  // The Home composer posts to #general; a workspace without one gets no composer.
  const general = rail.channels.find(
    ({ channel }) => channel.kind.type === 'public' && channel.kind.name === 'general'
  );
  const find = (id: string | null) => listed.find((entry) => entry.channel.id === id) ?? null;
  return { inbox, archived, rail, find, generalChannelId: general?.channel.id ?? null };
}

/** The rail's New Buddy (a Builder chat; the team dialog when there are no Buddies yet). */
export function useBuddyCreation(openDm: OpenDm, workspaceId: string, members: readonly Buddy[]) {
  const newBuddy = useNewBuddy(openDm, workspaceId);
  const [team, setTeam] = useState(false);
  // The newest unfinished Buddy Builder chat, surfaced in the rail as "Creating buddy".
  const creating = useAtomValue(listField('builders')).find((entry) => !entry.done);
  const roster = useAtomValue(buddyRailFamily(members));
  return {
    state: newBuddy.state,
    creating,
    roster,
    start: () => (members.length === 0 ? setTeam(true) : newBuddy.start()),
    dialog: team && (
      <WorkspaceTeamDialog workspaceId={workspaceId} onClose={() => setTeam(false)} />
    ),
  };
}

export function RefreshError(props: {
  state: PolledState<unknown>;
  what: string;
  className?: string;
}) {
  const { state } = props;
  return state.kind === 'failed' || state.kind === 'stale' ? (
    <p className={props.className} role="alert">
      {props.what} could not refresh: {state.error.message}
    </p>
  ) : null;
}

/** A group DM is read-only; an archived channel takes no posts; anything else gets `children`. */
export function ChannelCompose({ channel, children }: { channel?: Channel; children: ReactNode }) {
  if (channel && isGroupDm(channel.kind)) return <GroupDmNotice />;
  return channel?.archivedAt ? null : children;
}

/** The data attributes every transcript row carries, in both shells. */
// Only a Threads card tints this visit's new replies (`place.unread`).
export const postAttrs = (post: Post, { linkedPostId, place }: AttrContext) => ({
  'data-purpose': postPurposeTag(post),
  'data-post-id': post.id,
  'data-linked': post.id === linkedPostId ? 'true' : undefined,
  'data-unread': place.kind === 'card' && place.unread?.has(post.id) ? 'true' : undefined,
});
type AttrContext = {
  linkedPostId: string | null;
  place: { kind: string; unread?: ReadonlySet<string> };
};

export function PostPurpose({ post, className }: { post: Post; className: string }) {
  const label = postPurposeLabel(post);
  return label === null ? null : (
    <span className={className} data-purpose={postPurposeTag(post)}>
      {label}
    </span>
  );
}

// ── Desktop rows: the channel, thread, Task filter and Threads panes ────────────────────────────

// Where a row renders decides its thread affordance: D = Channel(open a thread, who is replying)
// ⊕ Thread(already inside one) ⊕ Task(posts from any channel, linked to their own) ⊕ Card.
export type RowPlace =
  | {
      kind: 'channel';
      openThread(rootId: string): void;
      responding: ReadonlyMap<string, ReplyingNote>;
      threads: ReadonlyMap<string, ThreadStat>;
      unreadThreads: ReadonlySet<string>;
    }
  | { kind: 'thread' }
  | { kind: 'task'; channelNames: ReadonlyMap<string, string> }
  // A Threads view card: inside one thread, with this visit's new replies tinted.
  | { kind: 'card'; unread: ReadonlySet<string> };

export type RowContext = {
  workspaceId: string;
  // The post a permalink named (`?post=`); its row is highlighted.
  linkedPostId: string | null;
  directory: WorkspaceDirectory;
  availableConversationIds: ReadonlySet<string>;
  openDm: OpenDm;
  place: RowPlace;
};

// Which conversation, of several running as one Buddy, wrote the post. A link only when the
// client still holds the thread (AGENTS.md: open affordances are availability-checked).
function InstanceTag({
  conversationId,
  available,
}: {
  conversationId: string;
  available: boolean;
}) {
  const [inspect, setInspect] = useState(false);
  const detail = usePolledFetch<ConversationDetail>(
    `/api/conversations/${encodeURIComponent(conversationId)}`,
    0,
    available && inspect
  );
  const settings = detail.data?.config;
  let text =
    available && detail.kind !== 'failed'
      ? 'Loading conversation settings…'
      : 'Conversation settings unavailable';
  if (settings) {
    const resolved = settings.resolution.status === 'resolved' ? settings.resolution.value : null;
    const { provider, model, reasoning } = settings.config;
    const modelName = model.mode === 'explicit' ? model.modelId : resolved?.modelId;
    const effort = reasoning.mode === 'explicit' ? reasoning.effort : resolved?.reasoningEffort;
    const observed = detail.data?.latestTurn.observedModel;
    text = [
      'Conversation settings',
      `Harness · ${provider}`,
      `Model · ${modelName ?? 'Provider default'}${model.mode === 'default' && modelName ? ' (default)' : ''}`,
      `Effort · ${reasoning.mode === 'disabled' ? 'Disabled' : (effort ?? 'Provider default')}${reasoning.mode === 'default' && effort ? ' (default)' : ''}`,
      ...(observed && observed !== modelName ? [`Latest reported model · ${observed}`] : []),
    ].join('\n');
  }
  const trigger = {
    className: 'channel-browser-instance ui-muted',
    onPointerEnter: () => setInspect(true),
    onFocus: () => setInspect(true),
  };
  const label = `conv ${conversationId.slice(0, 8)}`;
  return (
    <ActionTooltip text={text}>
      {available ? (
        <Link {...trigger} to={`/chat/${encodeURIComponent(conversationId)}`}>
          {label}
        </Link>
      ) : (
        // biome-ignore lint/a11y/noNoninteractiveTabindex: the tooltip trigger must take keyboard focus
        <span {...trigger} tabIndex={0}>
          {label}
        </span>
      )}
    </ActionTooltip>
  );
}

// The Task filter names each post's channel, linked to the post in its own channel; a reply also
// sent to the channel names the thread it belongs to.
function PostMeta({ post, context }: { post: Post; context: RowContext }) {
  const { place } = context;
  const broadcast = post.broadcast && post.rootId !== undefined;
  return (
    <>
      {broadcast && place.kind === 'task' && (
        <span className="channel-browser-instance ui-muted">replied to a thread</span>
      )}
      {broadcast && place.kind === 'channel' && (
        <button
          type="button"
          className="channel-browser-instance channel-browser-broadcast ui-muted"
          onClick={() => place.openThread(post.rootId as string)}
        >
          replied to a thread
        </button>
      )}
      {place.kind === 'task' && (
        <Link
          className="channel-browser-instance ui-muted"
          to={channelLinkPath(context.workspaceId, postLink(post))}
        >
          {place.channelNames.get(post.channelId) ?? 'another channel'}
        </Link>
      )}
      <PostPurpose post={post} className="channel-browser-purpose" />
    </>
  );
}

export function Replying({ note, className = '' }: { note: ReplyingNote; className?: string }) {
  return (
    <span
      className={`channel-browser-replying ui-inline-row ui-muted ${className}`}
      aria-live="polite"
    >
      <TypingDots />
      {/* One truncating item: a long silence notice once crushed the Buddy's name into a
          one-word column (post_01a2c265). `ui-truncate`'s overflow lets the item shrink. */}
      <span className="ui-truncate" title={note.silence?.text}>
        {note.text}
        {note.silence && (
          <Link to={`/chat/${encodeURIComponent(note.silence.conversationId)}`}>
            {' · '}
            {note.silence.text}
          </Link>
        )}
      </span>
    </span>
  );
}

// "N replies · Last reply 10:42" under a channel root, bold with a dot while it has unread
// replies, plus the live replying indicator (T22).
function ThreadSummary({ post, context: { place } }: { post: Post; context: RowContext }) {
  if (place.kind !== 'channel') return null;
  const replying = place.responding.get(post.id);
  const stat = place.threads.get(post.id);
  if (stat === undefined && replying === undefined) return null;
  const unread = place.unreadThreads.has(post.id);
  return (
    <div className="channel-browser-thread-summary ui-row">
      {stat === undefined ? (
        <button type="button" onClick={() => place.openThread(post.id)}>
          <strong>Open thread</strong>
        </button>
      ) : (
        <button
          type="button"
          data-unread={unread || undefined}
          onClick={() => place.openThread(post.id)}
        >
          {unread && (
            <span className="channel-browser-thread-unread" role="img" aria-label="New replies" />
          )}
          <strong>
            {stat.replies} {stat.replies === 1 ? 'reply' : 'replies'}
          </strong>
          <span>Last reply {clockTime(stat.lastReplyAt)}</span>
        </button>
      )}
      {replying !== undefined && <Replying note={replying} />}
    </div>
  );
}

// Slack's hover toolbar, pinned to the message's top-right corner, straddling its top edge.
function MessageActions({
  post,
  context,
  hostRef,
}: RowProps & { hostRef(el: HTMLElement | null): void }) {
  const { place } = context;
  return (
    <div
      className="channel-browser-message-actions"
      role="toolbar"
      aria-label="Message actions"
      ref={hostRef}
    >
      <ConversationEye post={post} className="channel-browser-message-action" linkState={null} />
      {place.kind === 'channel' && (
        <button
          type="button"
          className="channel-browser-message-action"
          onClick={() => place.openThread(post.rootId ?? post.id)}
          title="Reply in thread"
          aria-label="Reply in thread"
        >
          <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
            <path
              d="M2.5 4.5a2 2 0 0 1 2-2h7a2 2 0 0 1 2 2v5a2 2 0 0 1-2 2H7l-3 2.5v-2.5h0a2 2 0 0 1-1.5-2z"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.5"
              strokeLinejoin="round"
            />
          </svg>
        </button>
      )}
      <CopyLinkButton
        className="channel-browser-message-action"
        path={channelLinkPath(context.workspaceId, postLink(post))}
        label="Copy link to message"
      />
    </div>
  );
}

type RowProps = { post: Post; context: RowContext };

/**
 * One transcript row in both shells: the avatar (lead) or `gutter`, the author line (lead) or
 * inline meta, the body, then `children`. `meta` follows the time and "edited" mark.
 */
export function PostFrame(props: {
  post: Post;
  context: AttrContext & { directory: WorkspaceDirectory };
  lead: boolean;
  openDm: OpenDm;
  meta: ReactNode;
  /** Between the author and the time (desktop's instance tag). */
  tag?: ReactNode;
  gutter?: ReactNode;
  toolsHost: HTMLElement | null;
  children?: ReactNode;
  after?: ReactNode;
}) {
  const { post, context } = props;
  const { buddyNames } = context.directory;
  return (
    <li
      className={`channel-browser-message channel-browser-message--${props.lead ? 'lead' : 'continuation'}`}
      {...postAttrs(post, context)}
    >
      {props.lead ? (
        <AuthorAvatar
          author={post.author}
          className="channel-browser-avatar"
          name={authorName(post.author, buddyNames)}
        />
      ) : (
        props.gutter
      )}
      <div className="channel-browser-message-content">
        {props.lead ? (
          <div className="channel-browser-message-heading">
            <ChannelAuthor
              className="channel-browser-author"
              author={post.author}
              buddyNames={buddyNames}
              openDm={props.openDm}
            />
            {props.tag}
            {postTime(post)}
            <EditedMark post={post} />
            {props.meta}
          </div>
        ) : (
          <span className="channel-browser-inline-meta">
            <EditedMark post={post} />
            {props.meta}
          </span>
        )}
        <ChannelPostContent post={post} directory={context.directory} toolsHost={props.toolsHost} />
        {props.children}
      </div>
      {props.after}
    </li>
  );
}

const postTime = (post: Post, className?: string) => (
  <time
    className={className}
    dateTime={post.createdAt}
    title={new Date(post.createdAt).toLocaleString()}
  >
    {clockTime(post.createdAt)}
  </time>
);

function PostRow({
  post,
  context,
  lead,
  children,
}: RowProps & { lead: boolean; children?: ReactNode }) {
  const [toolsHost, setToolsHost] = useState<HTMLElement | null>(null);
  return (
    <PostFrame
      post={post}
      context={context}
      lead={lead}
      openDm={context.openDm}
      tag={
        post.conversationId && (
          <InstanceTag
            conversationId={post.conversationId}
            available={context.availableConversationIds.has(post.conversationId)}
          />
        )
      }
      gutter={postTime(post, 'channel-browser-gutter-time ui-muted')}
      meta={<PostMeta post={post} context={context} />}
      toolsHost={toolsHost}
      after={<MessageActions post={post} context={context} hostRef={setToolsHost} />}
    >
      <ThreadSummary post={post} context={context} />
      {children}
    </PostFrame>
  );
}

export const LeadRow = (props: RowProps & { children?: ReactNode }) => <PostRow {...props} lead />;

// Slack's "New messages" line above the first post unread on arrival (T22): the day rule, in red.
export const dayRow = (key: string, label: string, extra = '') => (
  <li key={key} className={`channel-browser-day${extra} ui-row`} aria-label={label}>
    <span>{label}</span>
  </li>
);

export function renderRow(row: ChannelRow, context: RowContext) {
  switch (row.kind) {
    case 'day':
      return dayRow(row.key, row.label);
    case 'lead':
    case 'continuation':
      return <PostRow key={row.key} post={row.post} context={context} lead={row.kind === 'lead'} />;
  }
}

export const renderRows = (
  rows: readonly ChannelRow[],
  context: RowContext,
  firstUnread: string | null
) =>
  rows.flatMap((row) =>
    row.kind !== 'day' && row.post.id === firstUnread
      ? [
          dayRow('new-messages', 'New messages', ' channel-browser-new-messages'),
          renderRow(row, context),
        ]
      : [renderRow(row, context)]
  );
