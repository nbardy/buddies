import { mentionsABuddy } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { type ReactNode, useEffect, useId, useMemo, useRef, useState } from 'react';
import { Link, useParams, useSearchParams } from 'react-router-dom';
import { listField, rowFamily } from '../../atoms/conversations';
import { openSetupAt } from '../../atoms/ui';
import { useBuddyOverview } from '../../hooks/useBuddyData';
import { useScrollActivity } from '../../hooks/useScrollActivity';
import { rowBuddy } from '../../utils/conversation-row';
import { Chat } from '../Chat';
import { AppSettingsDropdown } from './AppSettingsDropdown';
import { BuddyRailRow, CreatingBuddyRailRow } from './BuddyRailRow';
import { BuddySigil } from './BuddySigil';
import { ArchivedChannels, ChannelHeaderControls } from './ChannelArchive';
import type { OpenDm } from './ChannelAuthor';
import { ChannelComposer } from './ChannelComposer';
import { ChannelDmRoute } from './ChannelDm';
import { ChannelLanding } from './ChannelLanding';
import { ChannelHistory, ChannelLoader } from './ChannelLoader';
import {
  ChannelCompose,
  LeadRow,
  RefreshError,
  Replying,
  type RowContext,
  renderRow,
  renderRows,
  useBuddyCreation,
  useWorkspaceChannels,
} from './ChannelRows';
import { ChannelSearch } from './ChannelSearch';
import { ChannelStar } from './ChannelStar';
import { ChannelWorkers } from './ChannelWorkers';
import { CopyLinkButton } from './CopyLinkButton';
import {
  type ChannelHeading,
  type WorkspaceDirectory,
  arrivalOf,
  channelHeading,
  channelRequestCount,
  channelUnreadAttr,
  feedPhase,
  firstUnreadPostId,
  renderFeed,
  unreadThreadIds,
  useChannelView,
  useThreadView,
  useWorkspaceDirectory,
} from './channel-data';
import { channelLinkPath } from './channel-link';
import { plainChannelText } from './channel-text';
import { type ChannelsView, channelsHref, channelsView } from './channels-view';
import { ExpeditionsWorkspacePane, useExpeditionsScope } from './ExpeditionsView';
import { HighlightRow } from './HighlightRow';
import { NewChannelForm } from './NewChannelForm';
import { TaskFilter } from './TaskFilter';
import { TaskPage } from './TaskPage';
import { ThreadResize, useThreadPaneStyle } from './ThreadResize';
import { ThreadsPane } from './ThreadsPane';
import type { ChannelUnread } from './types';
import { initials } from './ui-contract';
import { NEW_WORKSPACE_PATH } from './workspace-home';
import './ChannelBrowser.css';

const NO_THREADS: ReadonlySet<string> = new Set();

type Follow = ReturnType<typeof useChannelView>['follow'];

// The scrolling transcript both panes share (scroll-activity tint included).
function Scroller({ follow, children }: { follow: Follow; children: ReactNode }) {
  const activity = useScrollActivity();
  return (
    <div
      className="channel-browser-scroll ui-stack ui-scroll-quiet"
      data-scrolling={activity['data-scrolling']}
      ref={follow.scrollRef}
      onScroll={(event) => {
        follow.onScroll(event);
        activity.onScroll();
      }}
    >
      {children}
    </div>
  );
}

function ThreadPane(props: {
  entry: ChannelUnread;
  heading: ChannelHeading;
  rootId: string;
  context: RowContext;
  onClose(): void;
}) {
  const { entry, heading, rootId, context } = props;
  const channelId = entry.channel.id;
  const style = useThreadPaneStyle();
  const paneId = useId();
  const paneRef = useRef<HTMLElement>(null);
  const { linkedPostId, directory } = context;
  const { thread, root, replying, replyRows, follow, onPosted, older } = useThreadView(
    channelId,
    rootId,
    linkedPostId,
    directory.buddyNames
  );
  return (
    <aside
      id={paneId}
      ref={paneRef}
      className="channel-thread ui-stack"
      aria-label="Thread"
      style={style}
    >
      <ThreadResize paneId={paneId} paneRef={paneRef} label="Resize thread" />
      <header className="channel-thread-header ui-row">
        <div>
          <h2>Thread</h2>
          <p>
            {heading.mark}
            {heading.name}
          </p>
        </div>
        <div className="channel-thread-header-actions ui-row">
          <CopyLinkButton
            className="channel-browser-header-action"
            path={channelLinkPath(context.workspaceId, { kind: 'thread', channelId, rootId })}
            label="Copy link to thread"
          />
          <button
            type="button"
            onClick={props.onClose}
            aria-label="Close thread"
            title="Close thread"
          >
            ✕
          </button>
        </div>
      </header>
      <Scroller follow={follow}>
        <RefreshError state={thread.latest} what="Thread" className="channel-browser-error" />
        {thread.latest.kind === 'loading' && <ChannelLoader label="Loading thread…" />}
        {root && (
          <>
            <ol className="channel-browser-messages channel-thread-root">
              <LeadRow post={root} context={context} />
            </ol>
            <div className="channel-thread-divider ui-muted ui-row">
              <span>Replies</span>
            </div>
            <ChannelHistory {...older} />
          </>
        )}
        <ol className="channel-browser-messages">
          {replyRows.map((row) => renderRow(row, context))}
        </ol>
        {replying !== undefined && (
          <div className="channel-thread-replying">
            <Replying note={replying} />
          </div>
        )}
      </Scroller>
      <ChannelCompose channel={entry.channel}>
        <ChannelComposer
          key={rootId}
          channelId={channelId}
          rootId={rootId}
          placeholder={root ? `Reply to ${plainChannelText(root.body).slice(0, 40)}…` : 'Reply…'}
          references={directory.references}
          submit="enter"
          autoFocus
          onPosted={onPosted}
        />
      </ChannelCompose>
    </aside>
  );
}

function ChannelPane({
  entry,
  base,
  threadId,
  taskFilter,
  channelNames,
  onThread,
  onTaskFilter,
}: {
  entry: ChannelUnread;
  base: Omit<RowContext, 'place'>;
  threadId: string | null;
  taskFilter: string | null;
  channelNames: ReadonlyMap<string, string>;
  onThread: (rootId: string | null) => void;
  onTaskFilter: (taskId: string | null) => void;
}) {
  const { workspaceId, directory } = base;
  const channelId = entry.channel.id;
  const heading = channelHeading(entry.channel.kind, directory.buddyNames);
  const title = `${heading.mark}${heading.name}`;
  const { feed, responding, posts, rows, follow, onPosted, older } = useChannelView(
    channelId,
    entry.unread > 0,
    directory.buddyNames
  );
  // What was unread when the owner arrived; this visit's read marks never move it.
  const [arrival] = useState(() => arrivalOf(entry));
  const [opened, setOpened] = useState<ReadonlySet<string>>(NO_THREADS);
  const unreadThreads = useMemo(() => {
    const unread = unreadThreadIds(feed.threads, arrival);
    for (const rootId of [...opened, threadId]) if (rootId !== null) unread.delete(rootId);
    return unread;
  }, [feed.threads, arrival, opened, threadId]);
  const firstUnread = useMemo(
    () => (feed.posts === null ? null : firstUnreadPostId(feed.posts, arrival)),
    [feed.posts, arrival]
  );
  const openThread = (rootId: string | null) => {
    if (rootId !== null) setOpened((was) => new Set([...was, rootId]));
    onThread(rootId);
  };
  const context: RowContext = {
    ...base,
    place: { kind: 'channel', openThread, responding, threads: feed.threads, unreadThreads },
  };
  return (
    <div className="channel-browser-panes" data-thread={threadId ? 'open' : undefined}>
      <section className="channel-browser-pane ui-stack" aria-label={title}>
        <header className="channel-browser-pane-header ui-row" data-channel-header>
          <div className="channel-browser-pane-title">
            <h2>
              <span aria-hidden="true">{heading.mark}</span>
              {heading.name}
            </h2>
          </div>
          <ChannelSearch
            workspaceId={workspaceId}
            channelNames={channelNames}
            buddyNames={directory.buddyNames}
          />
          <div className="channel-browser-pane-actions ui-row">
            <ChannelHeaderControls channel={entry.channel} description={heading.about}>
              <TaskFilter
                className="channel-browser-task-filter"
                posts={feed.posts}
                taskFilter={taskFilter}
                tasks={directory.taskById}
                onTaskFilter={onTaskFilter}
              />
            </ChannelHeaderControls>
            <CopyLinkButton
              className="channel-browser-header-action channel-header-copy"
              path={channelLinkPath(workspaceId, { kind: 'channel', channelId })}
              label="Copy link to channel"
            />
          </div>
        </header>
        {taskFilter !== null ? (
          <TaskPage
            key={taskFilter}
            taskId={taskFilter}
            workspaceId={workspaceId}
            channelId={channelId}
            directory={directory}
            submit="enter"
          />
        ) : (
          <>
            <Scroller follow={follow}>
              <RefreshError state={feed.latest} what="Posts" className="channel-browser-error" />
              {renderFeed(feedPhase(feed.latest.kind, posts), {
                loading: () => <ChannelLoader label={`Loading ${title}…`} />,
                failed: () => null,
                empty: () => (
                  <div className="channel-browser-empty ui-muted ui-row">
                    <strong>
                      {heading.mark}
                      {heading.name}
                    </strong>
                    <span>No posts yet. Say hello, or @mention a Buddy to ask it something.</span>
                  </div>
                ),
                posts: () => (
                  <>
                    <ChannelHistory {...older} />
                    <ol className="channel-browser-messages">
                      {renderRows(rows, context, firstUnread)}
                    </ol>
                  </>
                ),
              })}
            </Scroller>
            <ChannelCompose channel={entry.channel}>
              <ChannelComposer
                channelId={channelId}
                rootId={null}
                placeholder={`Message ${title}`}
                references={directory.references}
                submit="enter"
                onPosted={(result) => {
                  onPosted();
                  // Mentioning a Buddy opens the thread its reply (or why not) will land in.
                  if (mentionsABuddy(result.post.body)) openThread(result.post.id);
                }}
              />
            </ChannelCompose>
          </>
        )}
      </section>
      {threadId && (
        <ThreadPane
          key={threadId}
          entry={entry}
          heading={heading}
          rootId={threadId}
          context={{ ...base, place: { kind: 'thread' } }}
          onClose={() => onThread(null)}
        />
      )}
    </div>
  );
}

// Workspace switcher: the name at the top left opens a menu of every workspace with channels,
// the workspace activity page and New workspace.
function WorkspaceSwitcher({
  workspaceId,
  workspaceName,
  activeExpeditions,
}: {
  workspaceId: string;
  workspaceName: string;
  activeExpeditions: number;
}) {
  const workspaces = useBuddyOverview().data ?? [];
  const [open, setOpen] = useState(false);
  const rootRef = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!open) return;
    const close = (event: MouseEvent | KeyboardEvent) => {
      const outside = !rootRef.current?.contains(event.target as Node);
      if (event instanceof KeyboardEvent ? event.key === 'Escape' : outside) setOpen(false);
    };
    document.addEventListener('mousedown', close);
    document.addEventListener('keydown', close);
    return () => {
      document.removeEventListener('mousedown', close);
      document.removeEventListener('keydown', close);
    };
  }, [open]);
  const item = (to: string, className: string, label: string) => (
    <Link role="menuitem" className={className} to={to} onClick={() => setOpen(false)}>
      {label}
    </Link>
  );
  return (
    <div className="channel-browser-switcher" ref={rootRef}>
      <button
        type="button"
        className="channel-browser-workspace ui-row"
        aria-haspopup="menu"
        aria-expanded={open}
        onClick={() => setOpen((value) => !value)}
      >
        <BuddySigil name={workspaceName} className="channel-browser-workspace-emblem" />
        <h1>{workspaceName}</h1>
        <span className="channel-browser-caret" aria-hidden="true">
          ⇅
        </span>
      </button>
      {open && (
        <div className="channel-browser-switcher-menu" role="menu">
          <ul>
            {workspaces.map((workspace) => (
              <li key={workspace.id}>
                <Link
                  role="menuitem"
                  to={`/buddies/workspaces/${encodeURIComponent(workspace.id)}/channels`}
                  aria-current={workspace.id === workspaceId ? 'page' : undefined}
                  onClick={() => setOpen(false)}
                >
                  <span className="channel-browser-workspace-mark" aria-hidden="true">
                    {initials(workspace.name).slice(0, 1)}
                  </span>
                  {workspace.name}
                  {workspace.id === workspaceId && (
                    <span className="channel-browser-switcher-check ui-muted" aria-hidden="true">
                      ✓
                    </span>
                  )}
                </Link>
              </li>
            ))}
          </ul>
          {item(
            '/expeditions',
            'channel-browser-switcher-activity',
            activeExpeditions > 0
              ? `All expeditions (${activeExpeditions} running)`
              : 'All expeditions'
          )}
          {item(
            `/buddies/workspaces/${encodeURIComponent(workspaceId)}`,
            'channel-browser-switcher-activity',
            'Workspace activity'
          )}
          {item(NEW_WORKSPACE_PATH, 'channel-browser-switcher-new', '+ New workspace')}
        </div>
      )}
    </div>
  );
}

const railLabel = (mark: string, name: string) => (
  <>
    <span className="channel-browser-hash ui-muted" aria-hidden="true">
      {mark}
    </span>
    <span className="channel-browser-channel-name ui-truncate">{name}</span>
  </>
);

const addButton = (label: string, onClick: () => void, disabled = false) => (
  <button
    type="button"
    className="channel-browser-rail-add ui-muted"
    onClick={onClick}
    disabled={disabled}
    title={label}
    aria-label={label}
  >
    +
  </button>
);

// Desktop's main pane per view. A channel, thread or Task filter all render the channel pane
// (desktop shows a thread beside its channel); Home is the scrollable channel directory.
const channelKinds: ReadonlySet<ChannelsView['kind']> = new Set(['channel', 'thread', 'task']);

// Full-screen Slack layout, mounted OUTSIDE the app shell (App.tsx): the channel rail replaces the
// conversations sidebar. Selection lives in the URL (channels-view.ts) so reload, Back and
// permalinks keep the reader's place; selecting anything drops `post` (the highlight belongs to
// the link that was opened). `?dm=` is the owner's ongoing chat with a Buddy, not a channel.
export function ChannelBrowser({
  workspaceId,
  directory,
  availableConversationIds,
}: {
  workspaceId: string;
  directory: WorkspaceDirectory;
  availableConversationIds: ReadonlySet<string>;
}) {
  const { inbox, archived, rail, find, generalChannelId } = useWorkspaceChannels(workspaceId);
  const [params, setParams] = useSearchParams();
  const [creating, setCreating] = useState(false);
  const railScroll = useScrollActivity();
  const selected = find(params.get('channel')) ?? rail.channels[0] ?? null;
  const select = (next: { channel: string; thread: string | null; task?: string | null }) =>
    setParams({
      channel: next.channel,
      ...(next.task ? { task: next.task } : {}),
      ...(next.thread ? { thread: next.thread } : {}),
    });
  // The Task filter names each post's channel; DMs by their Buddy, like the rail.
  const channelNames = useMemo(
    () =>
      new Map(
        (inbox.data?.channels ?? []).map(({ channel }) => {
          const heading = channelHeading(channel.kind, directory.buddyNames);
          return [channel.id, `${heading.mark}${heading.name}`] as const;
        })
      ),
    [inbox.data, directory.buddyNames]
  );
  // One URL grammar for both shells (channels-view.ts). An open DM, a Buddy's workers or the
  // Threads view replaces the channel in the main pane; picking a channel closes it.
  const view = channelsView(params.toString());
  const dm = view.kind === 'dm' ? view.conversationId : null;
  const openDm: OpenDm = (conversationId) => setParams({ dm: conversationId });
  const dmBuddyId = rowBuddy(useAtomValue(rowFamily(dm ?? '')))?.buddyId;
  const current = view.kind === 'workers' ? view.buddyId : dmBuddyId;
  const buddies = useBuddyCreation(openDm, workspaceId, directory.activeMembers);
  const { counts: expeditionCounts, globalCounts: globalExpeditionCounts } = useExpeditionsScope({
    kind: 'workspace',
    workspaceId,
    workspaceName: directory.workspaceName,
    rootPath: directory.rootPath,
  });
  const base = {
    workspaceId,
    directory,
    availableConversationIds,
    linkedPostId: params.get('post'),
    openDm,
  };
  return (
    // biome-ignore lint/a11y/useSemanticElements: a labelled group of content, not a form control set; <fieldset> brings form borders and padding.
    <div className="channel-browser" role="group" aria-label="Channels">
      {buddies.dialog}
      <nav className="channel-browser-rail ui-stack">
        <header className="channel-browser-rail-header ui-stack">
          <div className="channel-browser-rail-header-row ui-row">
            <WorkspaceSwitcher
              workspaceId={workspaceId}
              workspaceName={directory.workspaceName}
              activeExpeditions={globalExpeditionCounts.active}
            />
            <AppSettingsDropdown />
          </div>
        </header>
        <div className="channel-browser-rail-scroll ui-scroll-quiet" {...railScroll}>
          <ul className="channel-browser-channels channel-browser-rail-views">
            <li>
              <button
                type="button"
                aria-current={view.kind === 'home' || view.kind === 'landing' ? 'page' : undefined}
                onClick={() => setParams({ view: 'home' })}
                title="Pinned projects, recent threads and what needs you"
              >
                {railLabel('⌂', 'Home')}
              </button>
            </li>
            <li>
              <button
                type="button"
                data-unread={channelUnreadAttr(inbox.data?.unreadThreads)}
                aria-current={view.kind === 'threads' ? 'page' : undefined}
                onClick={() => setParams({ view: 'threads' })}
                title="Threads you started or replied in"
              >
                {railLabel('≡', 'Threads')}
              </button>
            </li>
            <li>
              <button
                type="button"
                aria-current={view.kind === 'expeditions' ? 'page' : undefined}
                onClick={() => setParams({ view: 'expeditions' })}
                title="Expeditions in this workspace"
              >
                {railLabel('◎', 'Expeditions')}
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
              </button>
            </li>
          </ul>
          <div className="channel-browser-rail-section-row ui-row">
            <Link
              className="channel-browser-rail-section ui-muted"
              to={channelsHref(workspaceId, { kind: 'home' })}
              aria-current={view.kind === 'home' ? 'page' : undefined}
            >
              Channels
            </Link>
            {addButton('New channel', () => setCreating(true))}
          </div>
          {creating && (
            <NewChannelForm
              workspaceId={workspaceId}
              autoFocus
              onCancel={() => setCreating(false)}
              onCreated={(channelId) => {
                setCreating(false);
                void inbox.refetch();
                select({ channel: channelId, thread: null });
              }}
            />
          )}
          <RefreshError state={inbox} what="Channels" />
          {inbox.data && rail.channels.length === 0 ? (
            <p className="channel-browser-rail-empty ui-muted">No channels yet.</p>
          ) : (
            <ul className="channel-browser-channels">
              {rail.channels.map((entry) => {
                const heading = channelHeading(entry.channel.kind, directory.buddyNames);
                const requests = channelRequestCount(inbox.data, entry.channel.id);
                const here =
                  channelKinds.has(view.kind) && selected?.channel.id === entry.channel.id;
                return (
                  <HighlightRow
                    key={entry.channel.id}
                    current={here}
                    buttonsRight={<ChannelStar channelId={entry.channel.id} name={heading.name} />}
                  >
                    <button
                      type="button"
                      data-unread={channelUnreadAttr(entry.unread)}
                      aria-current={here ? 'page' : undefined}
                      onClick={() => select({ channel: entry.channel.id, thread: null })}
                      title={heading.about}
                    >
                      {railLabel(heading.mark, heading.name)}
                      {/* The red count is only what waits on the owner: requests in a DM. */}
                      {requests > 0 && (
                        <span
                          className="channel-browser-badge"
                          role="img"
                          aria-label={`${requests} requests waiting on you`}
                        >
                          {requests}
                        </span>
                      )}
                    </button>
                  </HighlightRow>
                );
              })}
            </ul>
          )}
          <div className="channel-browser-rail-section-row ui-row">
            <h3 className="channel-browser-rail-section ui-muted">Buddies</h3>
            {addButton('New Buddy', buddies.start, buddies.state.kind === 'pending')}
          </div>
          {buddies.state.kind === 'failed' && (
            <p className="channel-browser-rail-empty ui-muted" role="alert">
              {buddies.state.message}
            </p>
          )}
          {directory.activeMembers.length === 0 && !buddies.creating ? (
            <p className="channel-browser-rail-empty ui-muted">No Buddies yet.</p>
          ) : (
            <ul className="channel-browser-buddies">
              {buddies.creating && (
                <CreatingBuddyRailRow
                  conversationId={buddies.creating.id}
                  openDm={openDm}
                  current={dm === buddies.creating.id}
                />
              )}
              {buddies.roster.map((member) => (
                <BuddyRailRow
                  key={member.id}
                  member={member}
                  workspaceId={workspaceId}
                  openDm={openDm}
                  current={member.id === current}
                />
              ))}
            </ul>
          )}
        </div>
        <button
          type="button"
          className="channel-browser-rail-connect ui-row ui-muted"
          onClick={() => openSetupAt('connect-mobile')}
          title="Open Buddies on your phone"
        >
          <span aria-hidden="true">▯</span>
          Connect mobile
        </button>
      </nav>
      <main className="channel-browser-main">{mainPane()}</main>
    </div>
  );

  function mainPane(): ReactNode {
    switch (view.kind) {
      case 'home':
      case 'landing':
        // The workspace Home, with the archived channels the rail does not list below it.
        return (
          <section className="channel-browser-pane ui-stack" aria-label="Home">
            <div className="channel-browser-scroll ui-stack">
              <ChannelLanding
                workspaceId={workspaceId}
                directory={directory}
                inbox={inbox.data}
                generalChannelId={generalChannelId}
                frame="desktop"
              />
              <ArchivedChannels workspaceId={workspaceId} channels={archived} />
            </div>
          </section>
        );
      case 'workers':
        return (
          <ChannelWorkers
            buddyId={view.buddyId}
            buddyName={directory.buddyNames[view.buddyId] ?? 'Buddy'}
            workspaceId={workspaceId}
          />
        );
      case 'dm':
        return (
          <ChannelDmRoute
            key={view.conversationId}
            conversationId={view.conversationId}
            available={availableConversationIds.has(view.conversationId)}
            directory={directory}
            frame="desktop"
            backTo={null}
            onConversation={openDm}
            composeShell={(composer) => composer}
            other={
              <section className="channel-browser-dm" aria-label="Direct message">
                <Chat id={view.conversationId} />
              </section>
            }
          />
        );
      case 'threads':
        return <ThreadsPane key={workspaceId} {...base} />;
      case 'expeditions':
        return (
          <ExpeditionsWorkspacePane
            key={workspaceId}
            workspaceId={workspaceId}
            workspaceName={directory.workspaceName}
            rootPath={directory.rootPath}
          />
        );
      case 'task':
        return (
          <TaskPage
            key={view.taskId}
            taskId={view.taskId}
            channelId={view.channelId}
            workspaceId={workspaceId}
            directory={directory}
            submit="enter"
          />
        );
      case 'channel':
      case 'thread':
        return selected ? (
          <ChannelPane
            key={selected.channel.id}
            entry={selected}
            base={base}
            threadId={params.get('thread')}
            taskFilter={params.get('task')}
            channelNames={channelNames}
            onThread={(thread) =>
              select({ channel: selected.channel.id, thread, task: params.get('task') })
            }
            onTaskFilter={(task) =>
              select({ channel: selected.channel.id, thread: params.get('thread'), task })
            }
          />
        ) : (
          <div className="channel-browser-empty ui-muted ui-row">
            <strong>{inbox.data ? 'No channels yet' : 'Loading channels…'}</strong>
            {inbox.data && (
              <button
                type="button"
                className="channel-browser-empty-action"
                onClick={() => setCreating(true)}
              >
                Create the first channel
              </button>
            )}
          </div>
        );
    }
  }
}

// The desktop route: the full-screen Slack surface for one workspace.
export function WorkspaceSlack() {
  const { workspaceId = '' } = useParams();
  return (
    <ChannelBrowser
      workspaceId={workspaceId}
      directory={useWorkspaceDirectory(workspaceId)}
      availableConversationIds={useAtomValue(listField('idSet'))}
    />
  );
}
