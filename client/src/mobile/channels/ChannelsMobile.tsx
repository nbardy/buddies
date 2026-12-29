import { useAtomValue } from 'jotai';
import { type ReactNode, useState } from 'react';
import { Link, Navigate, useLocation, useNavigate, useParams } from 'react-router-dom';
import { setConversationDone } from '../../atoms/actions';
import { ActionTooltip } from '../../components/buddies/ActionTooltip';
import { AppSettingsDropdown } from '../../components/buddies/AppSettingsDropdown';
import { BuddyBackgroundLink } from '../../components/buddies/BuddyBackgroundLink';
import { BuddySigil } from '../../components/buddies/BuddySigil';
import { useBuddyDirectActions } from '../../components/buddies/buddy-direct-actions';
import { ArchivedChannels } from '../../components/buddies/ChannelArchive';
import { ChannelDmRoute } from '../../components/buddies/ChannelDm';
import { ChannelLanding } from '../../components/buddies/ChannelLanding';
import { ChannelHistory, ChannelLoader } from '../../components/buddies/ChannelLoader';
import {
  ChannelCompose,
  RefreshError,
  Replying,
  useBuddyCreation,
  useWorkspaceChannels,
} from '../../components/buddies/ChannelRows';
import { BuddyStar, ChannelStar } from '../../components/buddies/ChannelStar';
import { ChannelWorkers } from '../../components/buddies/ChannelWorkers';
import {
  type ChannelHeading,
  type WorkspaceDirectory,
  channelHeading,
  channelRequestCount,
  channelUnreadAttr,
  feedPhase,
  renderFeed,
  useChannelView,
  useThreadView,
  useWorkspaceDirectory,
} from '../../components/buddies/channel-data';
import { channelLinkPath } from '../../components/buddies/channel-link';
import { channelsHref, channelsView } from '../../components/buddies/channels-view';
import { useExpeditionsScope } from '../../components/buddies/ExpeditionsView';
import { HighlightRow } from '../../components/buddies/HighlightRow';
import { NewChannelForm } from '../../components/buddies/NewChannelForm';
import { TaskFilter } from '../../components/buddies/TaskFilter';
import { TaskPage } from '../../components/buddies/TaskPage';
import type { Buddy } from '../../components/buddies/types';
import { WakeIcon, WakeIndicator } from '../../components/buddies/WakeIndicator';
import { NEW_WORKSPACE_PATH } from '../../components/buddies/workspace-home';
import {
  buddyWorkspaceActivityAtom,
  overviewWorkspaces,
} from '../../components/buddies/workspace-order';
import { useBuddyOverview } from '../../hooks/useBuddyData';
import { mobileConversationRouteState } from '../../utils/conversation-route-state';
import { MobileEmptyPanel, MobilePage, MobileSection } from '../components/MobileUI';
import { ChannelComposerMobile, MobileChannelComposeFrame } from './ChannelComposerMobile';
import { Row, type RowContext, ScreenHeader, useChannelsDm } from './ChannelRowsMobile';
import { ExpeditionsScreen } from './ExpeditionsMobile';
import { ThreadsScreen } from './ThreadsMobile';

// Channels on a phone, following Slack's mobile app: one screen at a time (Home with the tab
// bar; Channel, Thread, Task and DM full height). Same URL as desktop (channels-view.ts), so a
// link opens the right place on either device. Desktop hover affordances become visible taps
// (docs/mobile-ui.md: hover needs a touch counterpart).

type Screen = ReturnType<typeof useWorkspaceChannels> & {
  workspaceId: string;
  directory: WorkspaceDirectory;
};

export function ChannelsMobile() {
  const { workspaceId = '' } = useParams();
  const view = channelsView(useLocation().search);
  const directory = useWorkspaceDirectory(workspaceId);
  const s: Screen = { ...useWorkspaceChannels(workspaceId), workspaceId, directory };
  switch (view.kind) {
    case 'workers':
      return (
        <ChannelWorkers
          buddyId={view.buddyId}
          buddyName={directory.buddyNames[view.buddyId] ?? 'Buddy'}
          workspaceId={workspaceId}
        />
      );
    case 'home':
      return <ChannelsHome s={s} />;
    case 'landing':
      return (
        <MobilePage title="Home" subtitle={directory.workspaceName}>
          <ChannelLanding
            workspaceId={workspaceId}
            directory={directory}
            inbox={s.inbox.data}
            generalChannelId={s.generalChannelId}
            frame="mobile"
          />
        </MobilePage>
      );
    case 'threads':
      return <ThreadsScreen key={workspaceId} workspaceId={workspaceId} directory={directory} />;
    case 'expeditions':
      return (
        <ExpeditionsScreen key={workspaceId} workspaceId={workspaceId} directory={directory} />
      );
    case 'channel':
      return <ChannelScreen key={view.channelId} channelId={view.channelId} s={s} />;
    case 'thread':
      return <ThreadScreen key={view.rootId} {...view} s={s} />;
    case 'task':
      return (
        <TaskPage
          key={view.taskId}
          taskId={view.taskId}
          channelId={view.channelId}
          workspaceId={workspaceId}
          directory={directory}
          submit="button"
        />
      );
    case 'dm':
      return <DmScreen key={view.conversationId} conversationId={view.conversationId} s={s} />;
  }
}

// Both Buddy DMs and Builder setup chats use the channel screen, preserving Back.
function DmScreen({ conversationId, s }: { conversationId: string; s: Screen }) {
  const location = useLocation();
  const navigate = useNavigate();
  const back = new URLSearchParams(location.search);
  back.delete('dm');
  const backSearch = back.size ? `?${back}` : '';
  return (
    <ChannelDmRoute
      conversationId={conversationId}
      available
      directory={s.directory}
      frame="mobile"
      backTo={`${location.pathname}${backSearch}`}
      onConversation={(next) => {
        back.set('dm', next);
        void navigate(`${location.pathname}?${back}`, { replace: true });
      }}
      composeShell={(composer, title) => (
        <MobileChannelComposeFrame title={title}>{composer}</MobileChannelComposeFrame>
      )}
      other={
        <Navigate
          replace
          to={`/chat/${encodeURIComponent(conversationId)}`}
          state={mobileConversationRouteState({ ...location, search: backSearch })}
        />
      }
    />
  );
}

const LOADING_HEADING: ChannelHeading = { mark: '#', name: 'channel', about: '' };

// A Home list row's label: its mark, then its name.
const label = (mark: ReactNode, name: string) => (
  <>
    <span className="mobile-channels-row__hash" aria-hidden="true">
      {mark}
    </span>
    <span className="mobile-channels-row__name ui-truncate">{name}</span>
  </>
);

// ── Home ────────────────────────────────────────────────────────────────────

function ChannelsHome({ s }: { s: Screen }) {
  const overview = useBuddyOverview();
  const workspaces = overviewWorkspaces(overview.data, useAtomValue(buddyWorkspaceActivityAtom));
  const [switching, setSwitching] = useState(false);
  const [creating, setCreating] = useState(false);
  const { workspaceId, directory } = s;
  const { counts: expeditionCounts } = useExpeditionsScope({
    kind: 'workspace',
    workspaceId,
    workspaceName: directory.workspaceName,
    rootPath: directory.rootPath,
  });
  const inbox = s.inbox.data;
  const href = (view: Parameters<typeof channelsHref>[1]) => channelsHref(workspaceId, view);
  // The workspace name IS the switcher, as on desktop's rail (owner, 2026-10-12).
  return (
    <MobilePage
      className="mobile-channels-home"
      title={
        <button
          type="button"
          className="mobile-channels-switcher ui-row ui-control"
          aria-haspopup="true"
          aria-expanded={switching}
          onClick={() => setSwitching((value) => !value)}
        >
          <BuddySigil name={directory.workspaceName} className="mobile-channels-switcher__emblem" />
          <span className="ui-truncate">{directory.workspaceName}</span>
          <span className="mobile-channels-switcher__caret" aria-hidden="true">
            ⇅
          </span>
        </button>
      }
      headerAside={<AppSettingsDropdown />}
    >
      {switching && (
        <ul className="mobile-channels-list mobile-channels-workspaces">
          {workspaces.map((workspace) => (
            <li key={workspace.id}>
              <Link
                className="mobile-channels-row ui-row"
                to={channelsHref(workspace.id, { kind: 'home' })}
                replace
                aria-current={workspace.id === workspaceId ? 'page' : undefined}
                onClick={() => setSwitching(false)}
              >
                <span className="mobile-channels-row__mark" aria-hidden="true">
                  {workspace.name.slice(0, 1).toUpperCase()}
                </span>
                <span className="mobile-channels-row__name ui-truncate">{workspace.name}</span>
                {workspace.id === workspaceId && <span aria-hidden="true">✓</span>}
              </Link>
            </li>
          ))}
          <li>
            <Link
              className="mobile-channels-row ui-row mobile-channels-row--add"
              to={NEW_WORKSPACE_PATH}
            >
              {label('+', 'New workspace')}
            </Link>
          </li>
        </ul>
      )}
      <ul className="mobile-channels-list">
        <li>
          <Link className="mobile-channels-row ui-row" to={href({ kind: 'landing' })}>
            {label('⌂', 'Home')}
          </Link>
        </li>
        <li>
          <Link
            className="mobile-channels-row ui-row"
            data-unread={channelUnreadAttr(inbox?.unreadThreads)}
            to={href({ kind: 'threads' })}
          >
            {label('≡', 'Threads')}
          </Link>
        </li>
        <li>
          <Link className="mobile-channels-row ui-row" to={href({ kind: 'expeditions' })}>
            {label('◎', 'Expeditions')}
            {expeditionCounts.needsAttention > 0 ? (
              <span
                className="channel-browser-badge"
                role="img"
                aria-label={`${expeditionCounts.needsAttention} expeditions waiting on you`}
              >
                {expeditionCounts.needsAttention}
              </span>
            ) : expeditionCounts.active > 0 ? (
              <span
                className="expeditions-rail-count"
                role="img"
                aria-label={`${expeditionCounts.active} active expeditions`}
              >
                {expeditionCounts.active}
              </span>
            ) : null}
          </Link>
        </li>
      </ul>
      <MobileSection title="Channels">
        <ul className="mobile-channels-list">
          {s.rail.channels.map((entry) => {
            const heading = channelHeading(entry.channel.kind, directory.buddyNames);
            const requests = channelRequestCount(inbox, entry.channel.id);
            return (
              <HighlightRow
                key={entry.channel.id}
                buttonsRight={<ChannelStar channelId={entry.channel.id} name={heading.name} />}
              >
                <Link
                  className="mobile-channels-row ui-row"
                  data-unread={channelUnreadAttr(entry.unread)}
                  to={href({ kind: 'channel', channelId: entry.channel.id })}
                >
                  {label(heading.mark, heading.name)}
                  {requests > 0 && (
                    <span
                      className="channel-browser-badge"
                      role="img"
                      aria-label={`${requests} requests waiting on you`}
                    >
                      {requests}
                    </span>
                  )}
                </Link>
              </HighlightRow>
            );
          })}
          <li>
            {creating ? (
              <NewChannelForm
                workspaceId={workspaceId}
                onCancel={() => setCreating(false)}
                onCreated={() => {
                  setCreating(false);
                  void s.inbox.refetch();
                }}
              />
            ) : (
              <button
                type="button"
                className="mobile-channels-row ui-row mobile-channels-row--add"
                onClick={() => setCreating(true)}
              >
                {label('+', 'Add channel')}
              </button>
            )}
          </li>
        </ul>
        {inbox === null && <MobileEmptyPanel>Loading channels…</MobileEmptyPanel>}
      </MobileSection>
      <ArchivedChannels workspaceId={workspaceId} channels={s.archived} />
      <MobileSection title="Buddies" meta="Tap to message · ☀ to wake">
        <BuddySection members={directory.activeMembers} workspaceId={workspaceId} />
      </MobileSection>
    </MobilePage>
  );
}

// The rail's '+' and "Creating buddy" row (desktop e9e3426), as touch rows: New Buddy starts a
// Buddy Builder chat in the channel screen; × archives that setup chat.
function BuddySection({
  members,
  workspaceId,
}: {
  members: readonly Buddy[];
  workspaceId: string;
}) {
  const openDm = useChannelsDm();
  const { state, creating, roster, start, dialog } = useBuddyCreation(openDm, workspaceId, members);
  return (
    <ul className="mobile-channels-list">
      {dialog && <li>{dialog}</li>}
      <li>
        <button
          type="button"
          className="mobile-channels-row ui-row mobile-channels-row--add"
          disabled={state.kind === 'pending'}
          onClick={start}
        >
          {label('+', 'New Buddy')}
        </button>
        {state.kind === 'failed' && (
          <p className="mobile-channel__error" role="alert">
            {state.message}
          </p>
        )}
      </li>
      {creating && (
        <li className="mobile-channels-buddy ui-row">
          <button
            type="button"
            className="mobile-channels-row ui-row"
            onClick={() => openDm(creating.id)}
          >
            <BuddySigil className="mobile-channels-row__sigil" name="Creating buddy" />
            <em className="mobile-channels-row__name ui-truncate">Creating buddy</em>
          </button>
          <button
            type="button"
            className="mobile-channels-wake ui-muted ui-control"
            aria-label="Archive Buddy setup"
            onClick={() => setConversationDone(creating.id, true)}
          >
            ×
          </button>
        </li>
      )}
      {roster.map((member) => (
        <BuddyRow key={member.id} member={member} />
      ))}
    </ul>
  );
}

// Slack's DM row: tapping the Buddy opens its one ongoing DM (inside Channels, so Back returns
// here). Wake is a visible button, since touch has no hover; its progress dots and the done
// check replace the icon in the same 44px slot (a sibling there shifted the row).
function BuddyRow({ member }: { member: Buddy }) {
  const openDm = useChannelsDm();
  const location = useLocation();
  const direct = useBuddyDirectActions(member.id);
  const { action } = direct;
  const wake = `Wake ${member.name}: catch up on the channels and act`;
  return (
    <HighlightRow
      buttonsRight={
        <>
          <span className="mobile-channels-wake-slot">
            <ActionTooltip text={`Wake up ${member.name}: catch up on the channels and act`}>
              <button
                type="button"
                className="mobile-channels-wake ui-muted ui-control"
                aria-label={wake}
                disabled={action.kind === 'pending'}
                onClick={direct.wake}
              >
                <WakeIcon />
              </button>
            </ActionTooltip>
            {direct.woken && (
              <WakeIndicator
                key={direct.woken.attempt}
                conversationId={direct.woken.conversationId}
                name={member.name}
                className="mobile-channels-wake-status ui-muted"
                doneClassName="mobile-channels-wake-done"
                linkState={mobileConversationRouteState(location)}
              />
            )}
          </span>
          <BuddyStar buddyId={member.id} name={member.name} />
          <BuddyBackgroundLink
            buddyId={member.id}
            workspaceId={member.workspaceId}
            name={member.name}
          />
        </>
      }
      className="mobile-channels-buddy"
      data-worker-row="mobile"
      data-failed={action.kind === 'failed' || undefined}
    >
      <button
        type="button"
        className="mobile-channels-row ui-row"
        disabled={action.kind === 'pending'}
        onClick={() => direct.openDm(openDm)}
      >
        <BuddySigil className="mobile-channels-row__sigil" name={member.name} />
        <span className="mobile-channels-row__stack ui-stack">
          <span className="mobile-channels-row__name ui-truncate">{member.name}</span>
          <span className="mobile-channels-row__detail ui-truncate ui-muted">
            {action.kind === 'failed' ? action.message : member.role}
          </span>
        </span>
      </button>
    </HighlightRow>
  );
}

// ── Channel and thread ──────────────────────────────────────────────────────

function ChannelScreen({ channelId, s }: { channelId: string; s: Screen }) {
  const { workspaceId, directory } = s;
  const navigate = useNavigate();
  const entry = s.find(channelId);
  const heading = entry
    ? channelHeading(entry.channel.kind, directory.buddyNames)
    : LOADING_HEADING;
  const { feed, responding, posts, rows, follow, onPosted, older } = useChannelView(
    channelId,
    entry !== null && entry.unread > 0,
    directory.buddyNames
  );
  const context: RowContext = {
    directory,
    place: {
      kind: 'channel',
      threadHref: (rootId) =>
        channelsHref(workspaceId, { kind: 'thread', channelId, rootId, linkedPostId: null }),
      responding,
      threads: feed.threads,
    },
    linkedPostId: null,
  };
  const title = `${heading.mark} ${heading.name}`;
  return (
    <div className="mobile-channel ui-stack">
      <ScreenHeader
        backTo={channelsHref(workspaceId, { kind: 'home' })}
        title={title}
        onTop={follow.top}
        channel={entry?.channel}
        subtitle={heading.about}
        settings={
          <TaskFilter
            className="mobile-channel__task-filter"
            posts={feed.posts}
            taskFilter={null}
            tasks={directory.taskById}
            onTaskFilter={(taskId) =>
              taskId !== null &&
              navigate(channelsHref(workspaceId, { kind: 'task', channelId, taskId }))
            }
          />
        }
        link={{
          path: channelLinkPath(workspaceId, { kind: 'channel', channelId }),
          label: 'Copy link to channel',
        }}
      />
      <div className="mobile-channel__scroll" ref={follow.scrollRef} onScroll={follow.onScroll}>
        <RefreshError state={feed.latest} what="Posts" className="mobile-channel__error" />
        {renderFeed(feedPhase(feed.latest.kind, posts), {
          loading: () => <ChannelLoader label={`Loading ${title}…`} />,
          failed: () => null,
          empty: () => (
            <MobileEmptyPanel>No posts yet. @mention a Buddy to ask it something.</MobileEmptyPanel>
          ),
          posts: () => (
            <>
              <ChannelHistory {...older} />
              <ol className="channel-browser-messages">
                {rows.map((row) => (
                  <Row key={row.key} row={row} context={context} />
                ))}
              </ol>
            </>
          ),
        })}
      </div>
      <ChannelCompose channel={entry?.channel}>
        <ChannelComposerMobile
          title={title}
          channelId={channelId}
          rootId={null}
          placeholder={`Message ${heading.mark}${heading.name}`}
          references={directory.references}
          submit="button"
          onPosted={onPosted}
        />
      </ChannelCompose>
    </div>
  );
}

function ThreadScreen(props: {
  channelId: string;
  rootId: string;
  linkedPostId: string | null;
  s: Screen;
}) {
  const { channelId, rootId, linkedPostId, s } = props;
  const { workspaceId, directory } = s;
  const entry = s.find(channelId);
  const heading = entry
    ? channelHeading(entry.channel.kind, directory.buddyNames)
    : LOADING_HEADING;
  const { thread, root, replying, replyRows, follow, onPosted, older } = useThreadView(
    channelId,
    rootId,
    linkedPostId,
    directory.buddyNames
  );
  const context: RowContext = { directory, place: { kind: 'thread' }, linkedPostId };
  return (
    <div className="mobile-channel ui-stack">
      <ScreenHeader
        backTo={channelsHref(workspaceId, { kind: 'channel', channelId })}
        title="Thread"
        onTop={follow.top}
        subtitle={`${heading.mark} ${heading.name}`}
        link={{
          path: channelLinkPath(workspaceId, { kind: 'thread', channelId, rootId }),
          label: 'Copy link to thread',
        }}
      />
      <div className="mobile-channel__scroll" ref={follow.scrollRef} onScroll={follow.onScroll}>
        <RefreshError state={thread.latest} what="Thread" className="mobile-channel__error" />
        {thread.latest.kind === 'loading' && <ChannelLoader label="Loading thread…" />}
        {root && (
          <>
            <ol className="channel-browser-messages">
              <Row row={{ kind: 'lead', key: root.id, post: root }} context={context} />
            </ol>
            <div className="channel-thread-divider ui-row ui-muted">
              <span>Replies</span>
            </div>
            <ChannelHistory {...older} />
          </>
        )}
        <ol className="channel-browser-messages">
          {replyRows.map((row) => (
            <Row key={row.key} row={row} context={context} />
          ))}
        </ol>
        {replying !== undefined && (
          <Replying className="mobile-channel__replying" note={replying} />
        )}
      </div>
      <ChannelCompose channel={entry?.channel}>
        <ChannelComposerMobile
          title={`Thread in ${heading.mark} ${heading.name}`}
          channelId={channelId}
          rootId={rootId}
          placeholder="Reply…"
          references={directory.references}
          submit="button"
          onPosted={onPosted}
        />
      </ChannelCompose>
    </div>
  );
}
