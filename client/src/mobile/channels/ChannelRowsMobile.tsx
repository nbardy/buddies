import type { ReactNode } from 'react';
import { Link, useLocation, useNavigate } from 'react-router-dom';
import { AuthorAvatar } from '../../components/buddies/BuddySigil';
import { ChannelHeaderControls } from '../../components/buddies/ChannelArchive';
import { ChannelAuthor, type OpenDm } from '../../components/buddies/ChannelAuthor';
import { TypingDots } from '../../components/buddies/ChannelMarkdown';
import { ChannelPostContent, EditedMark } from '../../components/buddies/ChannelPostContent';
import { PostPurpose, postAttrs } from '../../components/buddies/ChannelRows';
import { ConversationEye } from '../../components/buddies/ConversationEye';
import { CopyLinkButton } from '../../components/buddies/CopyLinkButton';
import {
  type ChannelRow,
  type WorkspaceDirectory,
  authorName,
  clockTime,
} from '../../components/buddies/channel-data';
import type { Channel, Post, ThreadStat } from '../../components/buddies/types';
import { mobileConversationRouteState } from '../../utils/conversation-route-state';

// The mobile transcript's rows and screen header, shared by the channel, thread and Threads
// screens. A Buddy DM stays inside Channels (493c1c7): the current query is kept, so Back
// (dropping `dm`) returns to the channel, thread or Home it was opened from.
export function useChannelsDm(): OpenDm {
  const navigate = useNavigate();
  const location = useLocation();
  return (conversationId) => {
    const params = new URLSearchParams(location.search);
    params.set('dm', conversationId);
    void navigate(`${location.pathname}?${params}`);
  };
}

// Where a row sits: D = Channel (its thread link, who is replying) ⊕ Thread (inside it already)
// ⊕ Card (a Threads view card, new replies tinted).
export type RowContext = {
  directory: WorkspaceDirectory;
  place:
    | {
        kind: 'channel';
        threadHref(rootId: string): string;
        responding: ReadonlyMap<string, string>;
        threads: ReadonlyMap<string, ThreadStat>;
      }
    | { kind: 'thread' }
    | { kind: 'card'; unread: ReadonlySet<string> };
  // The reply a permalink named (`?post=`); its row is highlighted.
  linkedPostId: string | null;
};

// Every channel root shows its thread entry in the footer, always visible (not focus-gated): the
// count and last reply from the channel feed's thread stats, "Thread" otherwise.
function PostFooter({ post, place }: { post: Post; place: RowContext['place'] }) {
  if (place.kind !== 'channel') return null;
  const replying = place.responding.get(post.id);
  const stat = place.threads.get(post.id);
  return (
    <div className="mobile-channel-post__footer mobile-channel-post__footer--root ui-row">
      <Link
        className="mobile-channel-post__reply ui-inline-row ui-muted"
        to={place.threadHref(post.rootId ?? post.id)}
      >
        {stat === undefined ? (
          'Thread'
        ) : (
          <>
            {stat.replies} {stat.replies === 1 ? 'reply' : 'replies'} · Last reply{' '}
            {clockTime(stat.lastReplyAt)}
          </>
        )}
      </Link>
      {replying !== undefined && (
        <span className="mobile-channel-post__replying">
          <TypingDots /> {replying}
        </span>
      )}
    </div>
  );
}

export function Row({ row, context }: { row: ChannelRow; context: RowContext }) {
  const openDm = useChannelsDm();
  // Back from the conversation page returns to this channel screen.
  const linkState = mobileConversationRouteState(useLocation());
  if (row.kind === 'day')
    return (
      <li className="mobile-channel-day">
        <span>{row.label}</span>
      </li>
    );
  const { post } = row;
  const { buddyNames } = context.directory;
  const meta = (
    <>
      <EditedMark post={post} />
      <PostPurpose post={post} className="mobile-channel-post__purpose" />
      <ConversationEye
        post={post}
        className="mobile-channel-post__reply ui-inline-row ui-muted"
        linkState={linkState}
      />
    </>
  );
  return (
    <li
      className={`mobile-channel-post mobile-channel-post--${row.kind}`}
      {...postAttrs(post, context)}
    >
      {row.kind === 'lead' && (
        <AuthorAvatar
          author={post.author}
          className="mobile-channel-post__avatar"
          name={authorName(post.author, buddyNames)}
        />
      )}
      <div className="mobile-channel-post__content">
        {row.kind === 'lead' ? (
          <div className="mobile-channel-post__heading">
            <ChannelAuthor
              className="mobile-channel-post__author"
              author={post.author}
              buddyNames={buddyNames}
              openDm={openDm}
            />
            <time dateTime={post.createdAt}>{clockTime(post.createdAt)}</time>
            {meta}
          </div>
        ) : (
          meta
        )}
        <ChannelPostContent post={post} directory={context.directory} toolsHost={null} />
        <PostFooter post={post} place={context.place} />
      </div>
    </li>
  );
}

export function MobileReplying({ text }: { text: string }) {
  return (
    <p className="mobile-channel__replying">
      <TypingDots /> {text}
    </p>
  );
}

export function ScreenHeader(props: {
  backTo: string;
  title: string;
  subtitle: string;
  link: { path: string; label: string };
  channel?: Channel;
  settings?: ReactNode;
  onTop: () => void;
}) {
  const { title } = props;
  return (
    <header className="mobile-channel-header ui-row" data-channel-header>
      <Link className="mobile-channel-header__back" to={props.backTo} aria-label="Back">
        ‹
      </Link>
      <div className="mobile-channel-header__heading">
        <h1>
          <button
            type="button"
            className="mobile-channel-header__top"
            aria-label={`Scroll ${title} to top`}
            onClick={props.onTop}
          >
            {title}
          </button>
        </h1>
      </div>
      {props.channel && (
        <ChannelHeaderControls channel={props.channel} description={props.subtitle}>
          {props.settings}
        </ChannelHeaderControls>
      )}
      <CopyLinkButton
        className="mobile-channel-header__link channel-header-copy ui-muted"
        path={props.link.path}
        label={props.link.label}
      />
    </header>
  );
}
