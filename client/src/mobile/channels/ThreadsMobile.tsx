import { Link } from 'react-router-dom';
import { Replying } from '../../components/buddies/ChannelRows';
import type { WorkspaceDirectory } from '../../components/buddies/channel-data';
import { channelsHref } from '../../components/buddies/channels-view';
import {
  ThreadsBody,
  ThreadsUpdatedPill,
  newRepliesText,
  useThreadCard,
} from '../../components/buddies/ThreadsPane';
import { type ThreadCard, useThreadsView } from '../../components/buddies/threads-view';
import { MobileEmptyPanel, MobilePage } from '../components/MobileUI';
import { ChannelComposerMobile } from './ChannelComposerMobile';
import { Row, type RowContext } from './ChannelRowsMobile';

// The Threads view on a phone (product/buddies/THREADS_VIEW_2026-09-28.md): the desktop pane's
// cards in one column, with the tab bar kept (a list page, not a conversation). "View N previous
// replies" opens the thread screen: a card on a phone is too narrow to page inside.
export function ThreadsScreen({
  workspaceId,
  directory,
}: {
  workspaceId: string;
  directory: WorkspaceDirectory;
}) {
  const threads = useThreadsView(workspaceId);
  return (
    <MobilePage
      title="Threads"
      className="threads-mobile"
      subtitle={newRepliesText(threads) ?? directory.workspaceName}
      headerAside={
        <Link className="threads-fold" to={channelsHref(workspaceId, { kind: 'home' })}>
          Channels
        </Link>
      }
    >
      <ThreadsUpdatedPill threads={threads} />
      <ThreadsBody
        threads={threads}
        errorClassName="mobile-channel__error"
        empty={<MobileEmptyPanel>Threads you start or reply in show up here.</MobileEmptyPanel>}
        renderCard={(card, onPosted) => (
          <ThreadCardMobile
            key={card.thread.root.id}
            card={card}
            workspaceId={workspaceId}
            directory={directory}
            onPosted={onPosted}
          />
        )}
      />
    </MobilePage>
  );
}

function ThreadCardMobile(props: {
  card: ThreadCard;
  workspaceId: string;
  directory: WorkspaceDirectory;
  onPosted(): void;
}) {
  const { card, directory } = props;
  const { thread } = card;
  const { channelId, rootId, heading, people, replying, rows } = useThreadCard(
    card,
    directory.buddyNames
  );
  const context: RowContext = {
    directory,
    place: { kind: 'card', unread: card.unread },
    linkedPostId: null,
  };
  const href = channelsHref(props.workspaceId, {
    kind: 'thread',
    channelId,
    rootId,
    linkedPostId: null,
  });
  return (
    <li className="threads-card ui-card ui-surface ui-stack">
      <Link className="threads-head ui-row" to={href} title={`${heading.mark}${heading.name}`}>
        <strong className="ui-truncate">
          {heading.mark}
          {heading.name}
        </strong>
        <span className="threads-fold threads-open">Open ›</span>
      </Link>
      <p className="threads-participants ui-muted ui-truncate">
        {thread.channel.archivedAt && 'Archived · '}
        {people}
      </p>
      <ol className="channel-browser-messages">
        <Row row={{ kind: 'lead', key: rootId, post: thread.root }} context={context} />
      </ol>
      {card.hidden > 0 && (
        <Link className="threads-fold" to={href}>
          View {card.hidden} previous {card.hidden === 1 ? 'reply' : 'replies'}
        </Link>
      )}
      <ol className="channel-browser-messages">
        {rows.map((row) => (
          <Row key={row.key} row={row} context={context} />
        ))}
      </ol>
      {replying !== undefined && <Replying className="mobile-channel__replying" text={replying} />}
      {!thread.channel.archivedAt && (
        <ChannelComposerMobile
          title={`Thread in ${heading.mark} ${heading.name}`}
          channelId={channelId}
          rootId={rootId}
          placeholder="Reply…"
          references={directory.references}
          submit="button"
          onPosted={props.onPosted}
        />
      )}
    </li>
  );
}
