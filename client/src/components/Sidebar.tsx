import type { ConversationConfig } from '@unleashd/shared';
import { createDefaultConversationConfig } from '@unleashd/shared';
import { useAtom, useAtomValue } from 'jotai';
import { useCallback, useEffect, useMemo, useState } from 'react';
import { Link, useLocation, useMatch, useNavigate } from 'react-router-dom';
import {
  loadMoreConversations,
  readConversation,
  readConversationDetail,
  setConversationDone,
} from '../atoms/actions';
import {
  type BuddySidebarItemData,
  buddySidebarAtom,
  buddySidebarOverviewAtom,
} from '../atoms/buddy-sidebar';
import { createConversation } from '../atoms/commands';
import {
  commandsAtom,
  connectionAtom,
  conversationListMetaAtom,
  listField,
  pendingCreatesOf,
} from '../atoms/conversations';
import { openSetupAt, prefsAtom, toggleGalleryCollapsed } from '../atoms/ui';
import { useBuddyOverview } from '../hooks/useBuddyData';
import { usePolledFetch } from '../hooks/usePolledFetch';
import { useProviderCatalog } from '../hooks/useProviderCatalog';
import { useScrollActivity } from '../hooks/useScrollActivity';
import { shortenHomePath } from '../utils/directories';
import { getProjectColor } from '../utils/projectColors';
import { ConversationRow, type RowDoneHandler } from '../views/conversation-row/ConversationRow';
import {
  type DirectoryStart,
  NewConversationForm,
} from '../views/new-conversation/NewConversationForm';
import { useBuddyDirectActions } from './buddies/buddy-direct-actions';
import { buddyTabPath } from './buddies/buddy-tabs';
import { createBuddyViaBuilder } from './buddies/create-buddy-builder';
import { expeditionsResource, summarizeExpeditions } from './buddies/expedition-data';
import { anyUnread, ownerUnreadTotal, useOwnerUnread } from './buddies/owner-unread';
import { DmIcon, WakeIcon, WakeIndicator } from './buddies/WakeIndicator';
import './Sidebar.css';
import { SearchView } from '../views/search/SearchView';

function SidebarFolderIcon() {
  return (
    <svg
      className="sidebar-folder-icon"
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M3 7V5h6l2 2h10v12H3Z" />
    </svg>
  );
}

function SidebarBuddyIcon() {
  return (
    <svg
      className="sidebar-buddy-icon"
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <circle cx="12" cy="8" r="4" />
      <path d="M4 21v-2a8 8 0 0 1 16 0v2" />
    </svg>
  );
}

function SearchIcon({ size, className }: { size: number; className?: string }) {
  return (
    <svg
      role="img"
      aria-hidden="true"
      className={className}
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
    >
      <circle cx="7" cy="7" r="5.5" stroke="currentColor" strokeWidth="2" />
      <line
        x1="11"
        y1="11"
        x2="14.5"
        y2="14.5"
        stroke="currentColor"
        strokeWidth="2"
        strokeLinecap="round"
      />
    </svg>
  );
}

type PendingCreation = ReturnType<typeof pendingCreatesOf>[number];

function PendingCreationRow({
  creation,
  active = false,
  onClick,
}: {
  creation: PendingCreation;
  active?: boolean;
  onClick?: () => void;
}) {
  const line = (
    <div className="conversation-row__line ui-row">
      {onClick && (
        <span className="conversation-row__folder ui-truncate">
          {creation.args.workingDirectory.split('/').filter(Boolean).pop() ?? '/'}
        </span>
      )}
      <span className="conversation-row__title ui-truncate">
        {creation.state.tag === 'rejected'
          ? `Failed: ${creation.state.message}`
          : `Starting ${creation.args.config.provider}…`}
      </span>
      <span className="conversation-row__dot" data-status="queued" />
    </div>
  );
  const className = `conversation-row conversation-row--sidebar ui-row pending-creation${
    active ? ' conversation-row--active' : ''
  }`;
  if (onClick) {
    return (
      <button type="button" className={className} onClick={onClick}>
        {line}
      </button>
    );
  }
  return <div className={className}>{line}</div>;
}

function SidebarSectionHeader({
  label,
  title,
  count,
  accentBorder,
  onToggle,
  onLabelClick,
  addAction,
}: {
  label: string;
  title?: string;
  count: number;
  accentBorder?: boolean;
  onToggle: () => void;
  onLabelClick?: () => void;
  addAction?: { label: string; disabled: boolean; onClick: () => void };
}) {
  return (
    <div
      className="folder-group-header ui-control ui-row"
      style={accentBorder ? { borderLeftColor: 'var(--ai)' } : undefined}
      onClick={onToggle}
    >
      {onLabelClick ? (
        <button
          type="button"
          className="folder-group-name ui-truncate folder-group-name-button"
          onClick={(event) => {
            event.stopPropagation();
            onLabelClick();
          }}
        >
          {label}
        </button>
      ) : (
        <span className="folder-group-name ui-truncate" title={title}>
          {label}
        </span>
      )}
      {addAction && (
        <button
          type="button"
          className="folder-group-add-btn ui-control ui-row folder-group-add-btn--section"
          aria-label={addAction.label}
          title={addAction.label}
          disabled={addAction.disabled}
          onClick={(event) => {
            event.stopPropagation();
            addAction.onClick();
          }}
        >
          +
        </button>
      )}
      <span className="folder-group-count ui-muted">{count || ''}</span>
    </div>
  );
}

const DEFAULT_START: DirectoryStart = { t: 'default' };

// Fix-guard (perf audit 2026-12-14): every folder group with a conversation in the last 7 days was
// mounted (hundreds of throwaway worktree dirs, ~17K DOM nodes). Newest groups first; the rest
// sit behind a button. Guard: client/test/sidebar-folder-window.test.tsx.
export const VISIBLE_FOLDER_GROUPS = 30;

export function Sidebar() {
  const { recent: recentGroups, olderIds } = useAtomValue(listField('folders'));
  const listMeta = useAtomValue(conversationListMetaAtom);
  const pendingCreations = pendingCreatesOf(useAtomValue(commandsAtom));
  // The route owns the active id (06-target-client §1.4).
  const activeConversationId = useMatch('/chat/:id')?.params.id ?? null;
  const wsStatus = useAtomValue(connectionAtom).socket.tag;

  const { galleryCollapsedProjects } = useAtomValue(prefsAtom);

  const builderIds = useAtomValue(listField('builders'))
    .filter((entry) => !entry.done)
    .map((entry) => entry.id);
  const collapsedSet = useMemo(() => new Set(galleryCollapsedProjects), [galleryCollapsedProjects]);

  const [showSearch, setShowSearch] = useState(false);
  const [searchFilterDir, setSearchFilterDir] = useState<string | undefined>(undefined);
  // Null = closed; otherwise where the form's directory field starts.
  const [picker, setPicker] = useState<DirectoryStart | null>(null);
  const [creating, setCreating] = useState(false);
  const { catalog } = useProviderCatalog();
  const [isOpeningBuddyBuilder, setIsOpeningBuddyBuilder] = useState(false);
  const [buddyBuilderError, setBuddyBuilderError] = useState<string | null>(null);
  const { data: buddyOverview } = useBuddyOverview(30_000);
  const [, setBuddyOverview] = useAtom(buddySidebarOverviewAtom);
  useEffect(() => {
    if (buddyOverview) setBuddyOverview(buddyOverview);
  }, [buddyOverview, setBuddyOverview]);
  const {
    groups: buddySidebarGroups,
    buddyCount,
    channels: channelsWorkspaces,
  } = useAtomValue(buddySidebarAtom);
  const ownerUnread = useOwnerUnread().data;
  const expeditionCounts = summarizeExpeditions(
    usePolledFetch(expeditionsResource(), 10_000).data ?? []
  );
  const runningCountByFolder = useAtomValue(listField('runningByFolder'));
  // Keys are disjoint: `buddy:<ws>:<id>`, a directory path, `__builder__`, `__older__`.
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set());
  const toggleExpanded = (key: string) =>
    setExpanded((prev) => {
      const next = new Set(prev);
      if (!next.delete(key)) next.add(key);
      return next;
    });
  const [showAllFolders, setShowAllFolders] = useState(false);
  // The open chat's folder stays mounted even past the window, so opening a chat from search or a
  // link still shows and highlights its row (review 2026-12-14; guard: sidebar-folder-window).
  const shownGroups = showAllFolders
    ? recentGroups
    : recentGroups.filter(
        (group, i) =>
          i < VISIBLE_FOLDER_GROUPS ||
          (activeConversationId !== null && group.activeIds.includes(activeConversationId))
      );
  const listScroll = useScrollActivity();
  const navigate = useNavigate();
  const location = useLocation();

  const handleNewConversation = useCallback(() => setPicker(DEFAULT_START), []);

  const handleNewBuddyBuilder = useCallback(async () => {
    setIsOpeningBuddyBuilder(true);
    setBuddyBuilderError(null);
    try {
      const conversationId = await createBuddyViaBuilder();
      void navigate(`/chat/${conversationId}?helper=buddies`);
    } catch (cause) {
      setBuddyBuilderError(cause instanceof Error ? cause.message : String(cause));
    } finally {
      setIsOpeningBuddyBuilder(false);
    }
  }, [navigate]);

  const handleNewBuddyConversation = useCallback(
    (item: BuddySidebarItemData) => {
      // Reuse existing new-conversation flow but seed buddyContext so the
      // new thread is owned by that buddy — mirrors BuddiesDashboard talk().
      const latestConversation = item.latestConversation
        ? readConversation(item.latestConversation.id)
        : null;
      const workingDirectory =
        latestConversation?.cwd ??
        item.pendingCreation?.args.workingDirectory ??
        item.workingDirectory;
      // Seed the harness from this buddy's latest thread so a provider/model
      // picked there sticks for the next thread; the catalog default otherwise.
      // (The dashboard talk() path seeds from the saved Execution profile.)
      const seedConfig =
        (latestConversation && readConversationDetail(latestConversation.id)?.config.config) ??
        createDefaultConversationConfig(
          (catalog?.providers[0]?.id ?? 'claude') as ConversationConfig['provider']
        );
      // Direct create — reuses pending-creations createConversation + buddyContext shape
      const id = createConversation({
        workingDirectory,
        config: seedConfig,
        kind: {
          t: 'buddy',
          context: { buddyId: item.buddyId, workspaceId: item.workspaceId, buddyProjectId: null },
        },
      });
      void navigate(`/chat/${id}`);
    },
    [catalog, navigate]
  );

  // Global shortcuts: Shift+Space opens New Conversation; Cmd/Ctrl+P (or K) opens search.
  // Skipped when focus is in an input/textarea so typing isn't hijacked.
  useEffect(() => {
    const handleKeyDown = (e: KeyboardEvent) => {
      const tag = (e.target as HTMLElement).tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA') return;
      if (e.shiftKey && e.code === 'Space') {
        e.preventDefault();
        handleNewConversation();
      } else if ((e.metaKey || e.ctrlKey) && ['k', 'p'].includes(e.key.toLowerCase())) {
        e.preventDefault();
        setSearchFilterDir(undefined);
        setShowSearch(true);
      }
    };
    window.addEventListener('keydown', handleKeyDown);
    return () => window.removeEventListener('keydown', handleKeyDown);
  }, [handleNewConversation]);

  const handleCancel = () => {
    if (!creating) setPicker(null);
  };

  // Stable callback: rows are memoized per id, so a new function identity
  // here would re-render every row on every Sidebar render.
  const pathname = location.pathname;
  const handleDone = useCallback(
    (id: string) => {
      setConversationDone(id, true);
      if (pathname.includes(id)) {
        void navigate('/chats');
      }
    },
    [navigate, pathname]
  );
  const onDone = wsStatus === 'open' ? handleDone : null;

  return (
    <div className="sidebar ui-stack">
      <div className="sidebar-header ui-stack">
        {/* biome-ignore lint/a11y/useSemanticElements: a labelled group of content, not a form control set; <fieldset> brings form borders and padding. */}
        <div className="sidebar-actions" role="group" aria-label="Quick actions">
          <button
            type="button"
            className="sidebar-search-field ui-row ui-card"
            aria-label="Search Buddies and conversations"
            onClick={() => {
              setSearchFilterDir(undefined);
              setShowSearch(true);
            }}
            title="Search Buddies and conversations (Cmd/Ctrl+P)"
          >
            <SearchIcon size={12} className="sidebar-search-field-icon" />
            <span className="sidebar-search-field-label ui-truncate">search</span>
            <span className="sidebar-search-field-shortcut ui-card ui-muted">⌘P</span>
          </button>
          <button
            type="button"
            className="sidebar-new-btn ui-inline-row ui-card"
            onClick={handleNewConversation}
            aria-label="New conversation"
            title="New conversation (Shift+Space)"
          >
            <span>new</span>
            <span className="sidebar-new-btn-plus">+</span>
          </button>
        </div>

        {picker && (
          <div className="new-conv-overlay ui-row" onClick={handleCancel}>
            <div className="new-conv-modal ui-stack" onClick={(e) => e.stopPropagation()}>
              <h3 className="new-conv-title">New Conversation</h3>
              <NewConversationForm
                layout="modal"
                start={picker}
                onBusyChange={setCreating}
                onCreated={(conversationId) => {
                  setPicker(null);
                  setCreating(false);
                  void navigate(`/chat/${conversationId}`);
                }}
              />
            </div>
          </div>
        )}

        {showSearch && (
          <SearchView
            presentation="palette"
            folder={searchFilterDir ?? ''}
            onClose={() => setShowSearch(false)}
          />
        )}
      </div>

      <div className="conversations-list ui-scroll-quiet" {...listScroll}>
        {pendingCreations
          .filter((creation) => creation.args.kind.t !== 'buddy')
          .map((creation) => (
            <PendingCreationRow
              key={creation.conversationId}
              creation={creation}
              active={creation.conversationId === activeConversationId}
              onClick={() => navigate(`/chat/${creation.conversationId}`)}
            />
          ))}
        <div className="sidebar-section">
          <div className="folder-group">
            <div
              className={`folder-group-header ui-control ui-row sidebar-channels-row ${location.pathname === '/expeditions' ? 'active' : ''}`}
            >
              <Link
                className="folder-group-name ui-truncate sidebar-project-link ui-row"
                to="/expeditions"
                aria-current={location.pathname === '/expeditions' ? 'page' : undefined}
                title="All expeditions running"
              >
                <span className="folder-group-name ui-truncate">◎ Expeditions</span>
              </Link>
              {expeditionCounts.needsAttention > 0 ? (
                <span
                  className="sidebar-channels-badge"
                  role="img"
                  aria-label={`${expeditionCounts.needsAttention} expeditions waiting on you`}
                >
                  {expeditionCounts.needsAttention}
                </span>
              ) : expeditionCounts.active > 0 ? (
                <span className="folder-group-count ui-muted">{expeditionCounts.active}</span>
              ) : null}
            </div>
          </div>
        </div>
        {channelsWorkspaces.length > 0 && (
          <div className="sidebar-section">
            <div className="folder-group">
              <SidebarSectionHeader
                label="Channels"
                count={channelsWorkspaces.length}
                onToggle={() => toggleGalleryCollapsed('__channels__')}
                onLabelClick={() => {
                  void navigate(
                    `/buddies/workspaces/${encodeURIComponent(channelsWorkspaces[0].workspaceId)}/channels`
                  );
                }}
              />
              {!collapsedSet.has('__channels__') &&
                channelsWorkspaces.map((project) => {
                  const path = `/buddies/workspaces/${encodeURIComponent(project.workspaceId)}/channels`;
                  const isActive = location.pathname === path;
                  const unread = ownerUnreadTotal(ownerUnread, project.workspaceId);
                  return (
                    <div
                      key={project.workspaceId}
                      className={`folder-group-header ui-control ui-row sidebar-channels-row ${isActive ? 'active' : ''}`}
                    >
                      <Link
                        className="folder-group-name ui-truncate sidebar-project-link ui-row"
                        to={path}
                        aria-current={isActive ? 'page' : undefined}
                        data-unread={anyUnread(unread) || undefined}
                        title={`${project.name} channels`}
                      >
                        <span className="folder-group-name ui-truncate"># {project.name}</span>
                      </Link>
                      {unread.requests > 0 && (
                        <span
                          className="sidebar-channels-badge"
                          role="img"
                          aria-label={`${unread.requests} requests waiting on you`}
                        >
                          {unread.requests}
                        </span>
                      )}
                    </div>
                  );
                })}
            </div>
          </div>
        )}
        <div className="sidebar-section">
          <div className="folder-group folder-group--buddies">
            <SidebarSectionHeader
              label="Buddies"
              count={buddyCount}
              accentBorder
              onToggle={() => toggleGalleryCollapsed('__buddies__')}
              onLabelClick={() => void navigate('/buddies')}
              addAction={{
                label: 'Create a new Buddy',
                disabled: isOpeningBuddyBuilder,
                onClick: () => void handleNewBuddyBuilder(),
              }}
            />
            {buddyBuilderError && (
              <div className="sidebar-buddy-error" role="alert">
                {buddyBuilderError}
              </div>
            )}
            {!collapsedSet.has('__buddies__') && buddyCount === 0 && (
              <div className="folder-group-all-done ui-muted">No Buddies yet</div>
            )}
            {!collapsedSet.has('__buddies__') &&
              buddySidebarGroups.map((group) => {
                if (group.kind === 'builder')
                  return (
                    <div key={group.key} className="folder-group folder-group--builder">
                      <SidebarSectionHeader
                        label="Buddy Builder"
                        title="Buddy Builder conversations"
                        count={builderIds.length}
                        accentBorder
                        onToggle={() => toggleGalleryCollapsed('__builder__')}
                        addAction={{
                          label: 'Start a new Buddy Builder conversation',
                          disabled: isOpeningBuddyBuilder,
                          onClick: () => void handleNewBuddyBuilder(),
                        }}
                      />
                      {!collapsedSet.has('__builder__') && (
                        <SidebarRows
                          ids={builderIds}
                          expanded={expanded.has('__builder__')}
                          onToggle={() => toggleExpanded('__builder__')}
                          activeId={activeConversationId}
                          folder="hidden"
                          onDone={onDone}
                        />
                      )}
                    </div>
                  );
                const project = group.project;
                const projectKey = `buddy-project:${project.workspaceId}`;
                const isProjectCollapsed = collapsedSet.has(projectKey);
                return (
                  <div key={project.workspaceId} className="sidebar-buddy-project">
                    <div className="folder-group-header ui-control ui-row sidebar-buddy-project-header sidebar-project-divider">
                      <Link
                        className="sidebar-project-link ui-row"
                        to={`/buddies/workspaces/${encodeURIComponent(project.workspaceId)}`}
                        title={`Open ${project.name} workspace activity`}
                      >
                        <SidebarFolderIcon />
                        <span className="folder-group-name ui-truncate">{project.name}</span>
                      </Link>
                      <button
                        type="button"
                        className="sidebar-project-toggle ui-row"
                        aria-label={`${isProjectCollapsed ? 'Expand' : 'Collapse'} ${project.name}`}
                        aria-expanded={!isProjectCollapsed}
                        onClick={() => toggleGalleryCollapsed(projectKey)}
                      >
                        <span className="sidebar-project-rule" aria-hidden="true" />
                        <FolderRunningStatus count={project.runningCount} />
                        <span className="folder-group-count ui-muted">{project.items.length}</span>
                        <span className="sidebar-project-chevron ui-muted" aria-hidden="true">
                          {isProjectCollapsed ? '›' : '⌄'}
                        </span>
                      </button>
                    </div>
                    {!isProjectCollapsed &&
                      project.items.map((item) => {
                        const buddyKey = `buddy:${project.workspaceId}:${item.buddyId}`;
                        const convs = item.conversations;
                        const buddyPath = `/buddies/${encodeURIComponent(item.buddyId)}`;
                        const isBuddyActive =
                          location.pathname === buddyPath ||
                          location.pathname.startsWith(`${buddyPath}/`);
                        return (
                          <div key={item.buddyId} className="buddy-subgroup">
                            <div
                              className={`folder-group-header ui-control ui-row folder-group-header--buddy ${isBuddyActive ? 'active' : ''}`}
                            >
                              <Link
                                className="sidebar-buddy-row-link"
                                to={buddyPath}
                                aria-label={`Open ${item.buddyName}`}
                                aria-current={isBuddyActive ? 'page' : undefined}
                              />
                              <button
                                type="button"
                                className="folder-group-add-btn ui-control ui-row"
                                aria-label={`New conversation with ${item.buddyName}`}
                                title={`New conversation with ${item.buddyName}`}
                                onClick={(e) => {
                                  e.stopPropagation();
                                  handleNewBuddyConversation(item);
                                }}
                              >
                                +
                              </button>
                              <SidebarBuddyIcon />
                              <span
                                className="folder-group-name ui-truncate sidebar-buddy-link"
                                title={item.buddyName}
                              >
                                {item.buddyName}
                              </span>
                              <BuddyRunningStatus item={item} />
                              <SidebarBuddyActions item={item} />
                            </div>

                            {convs.length > 0 ? (
                              <SidebarRows
                                ids={convs.map((entry) => entry.id)}
                                expanded={expanded.has(buddyKey)}
                                onToggle={() => toggleExpanded(buddyKey)}
                                activeId={activeConversationId}
                                folder="hidden"
                                onDone={onDone}
                              />
                            ) : item.pendingCreation ? (
                              <PendingCreationRow creation={item.pendingCreation} />
                            ) : item.backgroundConversationCount === 0 ? (
                              <div className="folder-group-all-done ui-muted">
                                No conversations yet
                              </div>
                            ) : null}
                          </div>
                        );
                      })}
                  </div>
                );
              })}
          </div>
        </div>
        {recentGroups.length > 0 && (
          <div className="sidebar-section">
            {shownGroups.map((group) => {
              const isCollapsed = collapsedSet.has(group.directory);
              const dirDisplay = shortenHomePath(group.directory);
              const projectColor = getProjectColor(group.directory);
              const runningCount = runningCountByFolder.get(group.directory) ?? 0;
              // Done rows are already out; the group keeps its position.
              const activeConvs = group.activeIds;

              return (
                <div key={group.directory} className="folder-group">
                  <div
                    className="folder-group-header ui-control ui-row sidebar-project-divider"
                    onClick={() => toggleGalleryCollapsed(group.directory)}
                    style={{ borderLeftColor: projectColor }}
                  >
                    <SidebarFolderIcon />
                    <span className="folder-group-name ui-truncate" title={group.directory}>
                      {dirDisplay}
                    </span>
                    <span className="sidebar-project-rule" aria-hidden="true" />
                    <button
                      type="button"
                      className="folder-group-add-btn ui-control ui-row"
                      aria-label={`Search in ${dirDisplay}`}
                      title={`Search in ${dirDisplay}`}
                      onClick={(e) => {
                        e.stopPropagation();
                        setSearchFilterDir(group.directory);
                        setShowSearch(true);
                      }}
                    >
                      <SearchIcon size={10} />
                    </button>
                    <button
                      type="button"
                      className="folder-group-add-btn ui-control ui-row"
                      title={`New conversation in ${dirDisplay}`}
                      onClick={(e) => {
                        e.stopPropagation();
                        setPicker({ t: 'chosen', path: group.directory });
                      }}
                    >
                      +
                    </button>
                    <FolderRunningStatus count={runningCount} />
                    <span className="folder-group-count ui-muted">{activeConvs.length || ''}</span>
                  </div>
                  {!isCollapsed &&
                    (activeConvs.length > 0 ? (
                      <SidebarRows
                        ids={activeConvs}
                        expanded={expanded.has(group.directory)}
                        onToggle={() => toggleExpanded(group.directory)}
                        activeId={activeConversationId}
                        folder="hidden"
                        onDone={onDone}
                      />
                    ) : (
                      <div className="folder-group-all-done ui-muted">
                        All conversations marked done
                      </div>
                    ))}
                </div>
              );
            })}
            {recentGroups.length > VISIBLE_FOLDER_GROUPS && (
              <button
                type="button"
                className="show-more-btn ui-muted"
                onClick={() => setShowAllFolders((all) => !all)}
              >
                {showAllFolders
                  ? 'show fewer folders'
                  : `show ${recentGroups.length - shownGroups.length} more folders`}
              </button>
            )}
          </div>
        )}

        {olderIds.length > 0 && (
          <div className="sidebar-section">
            <div className="sidebar-section-header ui-muted">Older</div>
            <SidebarRows
              ids={olderIds}
              expanded={expanded.has('__older__')}
              onToggle={() => toggleExpanded('__older__')}
              activeId={activeConversationId}
              folder="badge"
              onDone={onDone}
            />
          </div>
        )}
        {listMeta.hasMore && (
          <button
            type="button"
            className="show-more-btn ui-muted"
            disabled={listMeta.loadingMore}
            onClick={() => void loadMoreConversations()}
          >
            {listMeta.loadingMore ? 'Loading older…' : 'Load older'}
          </button>
        )}
      </div>
      <button
        type="button"
        className="sidebar-connect-mobile ui-row ui-muted"
        onClick={() => openSetupAt('connect-mobile')}
        title="Open Buddies on your phone"
      >
        <span aria-hidden="true">▯</span>
        Connect mobile
      </button>
    </div>
  );
}

// DM + Wake on hover, after the running counts so those links stay clickable.
// DM opens the ongoing owner chat with this Buddy (history kept); Wake has it
// catch up on the workspace channels inside that chat (buddy-direct-actions.ts).
function SidebarBuddyActions({ item }: { item: BuddySidebarItemData }) {
  const navigate = useNavigate();
  const direct = useBuddyDirectActions(item.buddyId);
  const { action } = direct;
  return (
    <>
      {direct.woken && (
        <WakeIndicator
          key={direct.woken.attempt}
          conversationId={direct.woken.conversationId}
          name={item.buddyName}
          className="sidebar-buddy-wake ui-inline-row ui-muted"
          doneClassName="sidebar-buddy-wake-done"
        />
      )}
      <span
        className="sidebar-buddy-actions"
        data-failed={action.kind === 'failed' || undefined}
        title={action.kind === 'failed' ? action.message : undefined}
      >
        <button
          type="button"
          aria-label={`Message ${item.buddyName}`}
          title={`Message ${item.buddyName}`}
          disabled={action.kind === 'pending'}
          onClick={(event) => {
            event.stopPropagation();
            direct.openDm((conversationId) =>
              navigate(`/chat/${encodeURIComponent(conversationId)}`)
            );
          }}
        >
          <DmIcon />
        </button>
        <button
          type="button"
          aria-label={`Wake ${item.buddyName}`}
          title={`Wake ${item.buddyName}: catch up on the channels and act`}
          disabled={action.kind === 'pending'}
          onClick={(event) => {
            event.stopPropagation();
            direct.wake();
          }}
        >
          <WakeIcon />
        </button>
      </span>
    </>
  );
}

function BuddyRunningStatus({ item }: { item: BuddySidebarItemData }) {
  const link = (to: string, count: number, kind: string, hint: string, icon: string) => (
    <Link
      to={to}
      className={`ui-inline-row${count ? ' sidebar-buddy-running-active' : ''}`}
      aria-label={`${count} ${kind} running for ${item.buddyName}`}
      title={`${count} ${kind} running${hint}`}
    >
      <svg
        width="12"
        height="12"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.5"
        aria-hidden="true"
      >
        <path d={icon} />
      </svg>
      {count}
    </Link>
  );
  return (
    <span className="sidebar-buddy-running ui-inline-row ui-muted">
      {link(
        buddyTabPath(item.buddyId, 'conversations'),
        item.foregroundRunningCount,
        'foreground conversations',
        '',
        'M4 4h16v12H9l-5 4V4Z'
      )}
      <span aria-hidden="true">/</span>
      {link(
        buddyTabPath(item.buddyId, 'background'),
        item.backgroundRunningCount,
        'background tasks',
        ' · View background conversations',
        'M4 16H2V2h14v2M7 7h15v15H7Z'
      )}
    </span>
  );
}

// The first three rows of a list, then a show more/less toggle.
function SidebarRows({
  ids,
  expanded,
  onToggle,
  activeId,
  folder,
  onDone,
}: {
  ids: readonly string[];
  expanded: boolean;
  onToggle: () => void;
  activeId: string | null;
  folder: 'badge' | 'hidden';
  onDone: RowDoneHandler;
}) {
  return (
    <>
      {(expanded ? ids : ids.slice(0, 3)).map((id) => (
        <ConversationRow
          variant="sidebar"
          key={id}
          id={id}
          active={id === activeId}
          folder={folder}
          onDone={onDone}
        />
      ))}
      {ids.length > 3 && (
        <button
          type="button"
          className="show-more-btn ui-muted"
          onClick={(e) => {
            e.stopPropagation();
            onToggle();
          }}
        >
          {expanded ? 'show less' : `show ${ids.length - 3} more`}
        </button>
      )}
    </>
  );
}

function FolderRunningStatus({ count }: { count: number }) {
  if (count === 0) return null;
  const label = `${count} running`;
  return (
    <span
      className="folder-group-running ui-inline-row"
      role="img"
      aria-label={`${label} in this project`}
      title={label}
    >
      <span className="conversation-row__dot" data-status="running" aria-hidden="true" />
      <span>{label}</span>
    </span>
  );
}
