import { type ReactNode, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { ChannelComposer } from './ChannelComposer';
import { ChannelLoader } from './ChannelLoader';
import { LeadRow, RefreshError, Replying, type RowContext, renderRow } from './ChannelRows';
import {
  channelHeading,
  channelRows,
  joinNames,
  threadFeed,
  useChannelFeed,
  useChannelResponding,
  useMarkRead,
  useWithOutbox,
} from './channel-data';
import { channelLinkPath } from './channel-link';
import { type ThreadCard, participantNames, useThreadsView } from './threads-view';
import './ThreadsPane.css';

type Threads = ReturnType<typeof useThreadsView>;

// Slack's Threads view (product/buddies/THREADS_VIEW_2026-09-28.md): every thread the owner
// started or replied in, unread first, each card its root, a fold, the new replies and a reply
// box. Mount keyed by workspace: the held order is per visit. Both shells render this body.
export function ThreadsBody(props: {
  threads: Threads;
  errorClassName: string;
  empty: ReactNode;
  renderCard(card: ThreadCard, onPosted: () => void): ReactNode;
}) {
  const { view, followed } = props.threads;
  const refetch = () => void followed.refetch();
  return (
    <>
      <RefreshError state={followed} what="Threads" className={props.errorClassName} />
      {view === null ? (
        <ChannelLoader label="Loading threads…" />
      ) : view.cards.length === 0 ? (
        props.empty
      ) : (
        <ol className="threads-list ui-stack">
          {view.cards.map((card) => props.renderCard(card, refetch))}
        </ol>
      )}
      {props.threads.more && (
        <button type="button" className="threads-pill ui-control" onClick={props.threads.showMore}>
          Show more threads
        </button>
      )}
    </>
  );
}

export function ThreadsUpdatedPill({ threads: { view, resort } }: { threads: Threads }) {
  return view !== null && view.updated > 0 ? (
    <button type="button" className="threads-pill ui-control ui-badge--accent" onClick={resort}>
      {view.updated} {view.updated === 1 ? 'thread' : 'threads'} updated · Show
    </button>
  ) : null;
}

export const newRepliesText = ({ view }: Threads) =>
  view !== null && view.newReplies > 0
    ? `${view.newReplies} new ${view.newReplies === 1 ? 'reply' : 'replies'}`
    : null;

/** One card's shared wiring: heading, participants, who is replying, its rows, the read mark. */
export function useThreadCard(
  { thread, posts }: ThreadCard,
  buddyNames: Readonly<Record<string, string>>
) {
  const rootId = thread.root.id;
  const channelId = thread.channel.id;
  useMarkRead(
    { kind: 'thread', rootId },
    thread.tail.kind === 'unread',
    posts.at(-1)?.id ?? rootId
  );
  const replying = useChannelResponding(channelId, buddyNames).get(rootId);
  // channelRows reads newest-first, like every feed.
  const rows = useMemo(() => channelRows([...posts].reverse()), [posts]);
  const heading = channelHeading(thread.channel.kind, buddyNames);
  const people = joinNames(participantNames(thread, buddyNames));
  return { channelId, rootId, heading, people, replying, rows };
}

export function ThreadsPane(props: Omit<RowContext, 'place' | 'linkedPostId'>) {
  const base = { ...props, linkedPostId: null };
  const threads = useThreadsView(base.workspaceId);
  const newReplies = newRepliesText(threads);
  return (
    <section className="channel-browser-pane ui-stack" aria-label="Threads">
      <header className="channel-browser-pane-header ui-row" data-channel-header>
        <div className="channel-browser-pane-title">
          <h2>Threads</h2>
          {newReplies && <p className="ui-muted">{newReplies}</p>}
        </div>
      </header>
      <ThreadsUpdatedPill threads={threads} />
      <div className="channel-browser-scroll ui-stack">
        <ThreadsBody
          threads={threads}
          errorClassName="channel-browser-error"
          empty={
            <div className="channel-browser-empty ui-muted ui-row">
              <span>Threads you start or reply in show up here.</span>
            </div>
          }
          renderCard={(card, onPosted) => (
            <ThreadCardView key={card.thread.root.id} card={card} base={base} onPosted={onPosted} />
          )}
        />
      </div>
    </section>
  );
}

function ThreadCardView(props: {
  card: ThreadCard;
  base: Omit<RowContext, 'place'>;
  onPosted(): void;
}) {
  const { card, base } = props;
  const { thread } = card;
  const { channelId, rootId, heading, people, replying, rows } = useThreadCard(
    card,
    base.directory.buddyNames
  );
  const [expanded, setExpanded] = useState(false);
  const threadPath = channelLinkPath(base.workspaceId, { kind: 'thread', channelId, rootId });
  const context: RowContext = { ...base, place: { kind: 'card', unread: card.unread } };
  return (
    <li className="threads-card ui-card ui-surface ui-stack">
      <header className="threads-header ui-row">
        <Link className="threads-head" to={threadPath} title="Open thread">
          {heading.mark}
          {heading.name}
        </Link>
        {thread.channel.archivedAt && <span className="ui-muted">archived</span>}
        <span className="ui-muted ui-truncate">{people}</span>
        <Link className="threads-fold threads-open" to={threadPath}>
          Open thread ›
        </Link>
      </header>
      <ol className="channel-browser-messages">
        <LeadRow post={thread.root} context={context} />
      </ol>
      {expanded ? (
        <ExpandedReplies
          channelId={channelId}
          rootId={rootId}
          path={threadPath}
          context={context}
        />
      ) : (
        <>
          {card.hidden > 0 && (
            <button type="button" className="threads-fold" onClick={() => setExpanded(true)}>
              View {card.hidden} previous {card.hidden === 1 ? 'reply' : 'replies'}
            </button>
          )}
          <ol className="channel-browser-messages">{rows.map((row) => renderRow(row, context))}</ol>
        </>
      )}
      {replying !== undefined && <Replying text={replying} />}
      {!thread.channel.archivedAt && (
        <ChannelComposer
          channelId={channelId}
          rootId={rootId}
          placeholder="Reply…"
          references={base.directory.references}
          submit="enter"
          onPosted={props.onPosted}
        />
      )}
    </li>
  );
}

// "View N previous replies" opens the thread inside the card: its newest page, oldest first.
// A longer thread links out to the full pane rather than paging inside a card.
function ExpandedReplies(props: {
  channelId: string;
  rootId: string;
  path: string;
  context: RowContext;
}) {
  const thread = useChannelFeed(threadFeed(props.rootId, null));
  const replies = useWithOutbox(props.channelId, props.rootId, thread.posts);
  const rows = useMemo(() => channelRows(replies ?? []), [replies]);
  return (
    <>
      {thread.edge.kind === 'more' && (
        <Link className="threads-fold" to={props.path}>
          Earlier replies are in the thread
        </Link>
      )}
      {replies === null && <ChannelLoader label="Loading replies…" />}
      <ol className="channel-browser-messages">
        {rows.map((row) => renderRow(row, props.context))}
      </ol>
    </>
  );
}
