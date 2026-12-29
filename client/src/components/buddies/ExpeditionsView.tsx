import { type ExpeditionRow, expeditionState } from '@unleashd/shared';
import { useMemo } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import { useBuddyOverview } from '../../hooks/useBuddyData';
import { usePolledFetch } from '../../hooks/usePolledFetch';
import { formatTimeAgo } from '../../utils/time';
import { ConfigDropdown } from '../ConfigDropdown';
import { ChannelLoader } from './ChannelLoader';
import { RefreshError } from './ChannelRows';
import { ExpeditionDetail } from './ExpeditionStarted';
import {
  EXPEDITION_STATE_SHORT,
  type WorkspaceRef,
  expeditionInWorkspace,
  expeditionProjectLabel,
  expeditionResource,
  expeditionStepCounts,
  expeditionTone,
  expeditionsResource,
  formatUsd,
  isSettled,
  sortExpeditions,
  summarizeExpeditions,
} from './expedition-data';
import './ExpeditionsView.css';

const NO_ROWS: readonly ExpeditionRow[] = [];
const NO_WORKSPACES: readonly WorkspaceRef[] = [];

export type ExpeditionsScope =
  | { kind: 'all' }
  | { kind: 'workspace'; workspaceId: string; workspaceName: string; rootPath: string | null };

export type ExpeditionsFilter = 'running' | 'all';

/** Cached expeditions list + workspace-aware counts shared across rails, headers and views. */
export function useExpeditionsScope(scope: ExpeditionsScope) {
  const expeditions = usePolledFetch(expeditionsResource(), 10_000);
  const overview = useBuddyOverview(30_000);
  const workspaces: readonly WorkspaceRef[] = overview.data ?? NO_WORKSPACES;
  const allRows = expeditions.data ?? NO_ROWS;
  const scopedRows = useMemo(() => {
    const matching =
      scope.kind === 'all'
        ? allRows
        : allRows.filter((row) =>
            expeditionInWorkspace(row, scope.workspaceId, scope.rootPath, workspaces)
          );
    return sortExpeditions(matching);
  }, [allRows, scope, workspaces]);
  const counts = useMemo(() => summarizeExpeditions(scopedRows), [scopedRows]);
  const globalCounts = useMemo(() => summarizeExpeditions(allRows), [allRows]);
  return { expeditions, workspaces, rows: scopedRows, counts, globalCounts };
}

function rowStepSummary(row: ExpeditionRow): string {
  if (row.proposal) {
    const wave = row.proposal.preview.firstWave.length;
    return wave > 0 ? `${wave} first-wave ${wave === 1 ? 'step' : 'steps'}` : 'Proposal';
  }
  const c = expeditionStepCounts(row);
  if (c.total === 0) return 'No steps yet';
  const parts = [`${c.settled}/${c.total} steps`];
  if (c.running > 0) parts.unshift(`${c.running} active`);
  if (c.failed > 0) parts.push(`${c.failed} failed`);
  return parts.join(' · ');
}

function ExpeditionListItem({
  row,
  workspaces,
  selected,
  showProject,
  onSelect,
}: {
  row: ExpeditionRow;
  workspaces: readonly WorkspaceRef[];
  selected: boolean;
  showProject: boolean;
  onSelect: () => void;
}) {
  const state = expeditionState(row);
  const tone = expeditionTone(state);
  const project = expeditionProjectLabel(row, workspaces);
  const touched = row.updatedAt ?? row.at;
  return (
    <li className="expeditions-item">
      <button
        type="button"
        className="expeditions-row ui-stack ui-control"
        aria-current={selected ? 'true' : undefined}
        onClick={onSelect}
      >
        <div className="expeditions-row-head ui-row">
          <span className={`expeditions-dot expeditions-dot--${tone}`} aria-hidden="true" />
          <span className="expeditions-row-goal">{row.goal || row.id}</span>
        </div>
        <div className="expeditions-row-meta ui-row ui-muted">
          <span className={`expeditions-row-state expeditions-row-state--${tone}`}>
            {EXPEDITION_STATE_SHORT[state]}
          </span>
          {showProject && <span className="expeditions-row-project">{project.name}</span>}
          <span>{rowStepSummary(row)}</span>
          {!row.proposal && <span>{formatUsd(row.spend)}</span>}
          <span className="expeditions-row-time">{formatTimeAgo(new Date(touched))}</span>
        </div>
      </button>
    </li>
  );
}

function LiveSelectedDetail({
  fallback,
  workspaces,
  showWorkspaceLink,
  frame,
  onMutated,
}: {
  fallback: ExpeditionRow;
  workspaces: readonly WorkspaceRef[];
  showWorkspaceLink: boolean;
  frame: 'desktop' | 'mobile';
  onMutated: () => Promise<void>;
}) {
  const settled = isSettled(fallback);
  const live = usePolledFetch(expeditionResource(fallback.id), settled ? 0 : 3_000);
  const row = live.data ?? fallback;
  const refetch = async () => {
    await Promise.all([live.refetch(), onMutated()]);
  };
  return (
    <div className="expeditions-inspector-body ui-stack">
      <h3 className="expeditions-inspector-goal">{row.goal || row.id}</h3>
      {(live.kind === 'failed' || live.kind === 'stale') && (
        <p className="expedition-control-error" role="alert">
          {live.error.message}
        </p>
      )}
      <ExpeditionDetail
        row={row}
        refetch={refetch}
        workspaces={workspaces}
        showWorkspaceLink={showWorkspaceLink}
        showProposalGoal={false}
        submit={frame === 'desktop' ? 'enter' : 'button'}
      />
    </div>
  );
}

/**
 * Shared expeditions list + live detail inspector for both the workspace view
 * (`?view=expeditions`) and the cross-workspace "All expeditions running" view (`/expeditions`).
 */
export function ExpeditionsBoard({
  scope,
  frame,
  defaultFilter,
}: {
  scope: ExpeditionsScope;
  frame: 'desktop' | 'mobile';
  defaultFilter: ExpeditionsFilter;
}) {
  const { expeditions, workspaces, rows, counts } = useExpeditionsScope(scope);
  const [params, setParams] = useSearchParams();
  const filterParam = params.get('filter');
  const filter: ExpeditionsFilter =
    filterParam === 'running' || filterParam === 'all' ? filterParam : defaultFilter;
  const selectedParam = params.get('expedition');

  const visibleRows = useMemo(
    () => (filter === 'running' ? rows.filter((row) => !isSettled(row)) : rows),
    [rows, filter]
  );
  const activeRows = useMemo(() => visibleRows.filter((row) => !isSettled(row)), [visibleRows]);
  const pastRows = useMemo(() => visibleRows.filter((row) => isSettled(row)), [visibleRows]);

  const selectedRow = useMemo(() => {
    if (selectedParam) {
      return (
        visibleRows.find((row) => row.id === selectedParam) ??
        rows.find((row) => row.id === selectedParam) ??
        null
      );
    }
    return frame === 'desktop' ? (visibleRows[0] ?? null) : null;
  }, [selectedParam, visibleRows, rows, frame]);

  const updateParams = (patch: { filter?: ExpeditionsFilter; expedition?: string | null }) => {
    const next = new URLSearchParams(params);
    if (patch.filter !== undefined) next.set('filter', patch.filter);
    if (patch.expedition === null) next.delete('expedition');
    else if (patch.expedition !== undefined) next.set('expedition', patch.expedition);
    setParams(next);
  };

  const showProject = scope.kind === 'all';
  const showDetailOnlyOnMobile = frame === 'mobile' && selectedRow !== null;

  return (
    <div className="expeditions-board ui-stack" data-frame={frame}>
      <RefreshError state={expeditions} what="Expeditions" className="expeditions-error" />
      {!showDetailOnlyOnMobile && (
        <div className="expeditions-toolbar ui-row">
          <div className="expeditions-filters ui-row" role="tablist" aria-label="Expedition filter">
            <button
              type="button"
              role="tab"
              aria-selected={filter === 'running'}
              className="expeditions-filter ui-control"
              onClick={() => updateParams({ filter: 'running' })}
            >
              Running <span className="ui-muted">{counts.active}</span>
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={filter === 'all'}
              className="expeditions-filter ui-control"
              onClick={() => updateParams({ filter: 'all' })}
            >
              All <span className="ui-muted">{counts.total}</span>
            </button>
          </div>
          {counts.needsAttention > 0 && (
            <span className="expeditions-attention-note">
              {counts.needsAttention} waiting on you
            </span>
          )}
        </div>
      )}

      {expeditions.kind === 'loading' && rows.length === 0 ? (
        <ChannelLoader label="Loading expeditions…" />
      ) : visibleRows.length === 0 && !selectedRow ? (
        <div className="expeditions-empty ui-stack ui-muted">
          <strong>
            {filter === 'running'
              ? scope.kind === 'all'
                ? 'No expeditions running right now'
                : `No active expeditions in ${scope.workspaceName}`
              : scope.kind === 'all'
                ? 'No expeditions yet'
                : `No expeditions in ${scope.workspaceName} yet`}
          </strong>
          <p>
            {filter === 'running' && counts.total > 0 ? (
              <>
                There {counts.total === 1 ? 'is 1 completed run' : `are ${counts.total} past runs`}.{' '}
                <button
                  type="button"
                  className="expeditions-inline-link"
                  onClick={() => updateParams({ filter: 'all' })}
                >
                  Show all
                </button>
              </>
            ) : scope.kind === 'workspace' ? (
              <>
                Ask a Buddy to propose an expedition plan, or check{' '}
                <Link to="/expeditions">All expeditions running</Link>.
              </>
            ) : (
              'Ask a Buddy to propose an expedition plan, or start one with the expedition CLI.'
            )}
          </p>
        </div>
      ) : (
        <div className="expeditions-split">
          {!showDetailOnlyOnMobile && (
            <div className="expeditions-list-pane ui-scroll-quiet">
              {activeRows.length > 0 && (
                <section className="expeditions-group" aria-label="Active expeditions">
                  {pastRows.length > 0 && (
                    <h3 className="expeditions-group-title ui-muted">
                      Active ({activeRows.length})
                    </h3>
                  )}
                  <ol className="expeditions-list">
                    {activeRows.map((row) => (
                      <ExpeditionListItem
                        key={row.id}
                        row={row}
                        workspaces={workspaces}
                        selected={selectedRow?.id === row.id}
                        showProject={showProject}
                        onSelect={() => updateParams({ expedition: row.id })}
                      />
                    ))}
                  </ol>
                </section>
              )}
              {pastRows.length > 0 && (
                <section className="expeditions-group" aria-label="Completed and stopped">
                  <h3 className="expeditions-group-title ui-muted">History ({pastRows.length})</h3>
                  <ol className="expeditions-list">
                    {pastRows.map((row) => (
                      <ExpeditionListItem
                        key={row.id}
                        row={row}
                        workspaces={workspaces}
                        selected={selectedRow?.id === row.id}
                        showProject={showProject}
                        onSelect={() => updateParams({ expedition: row.id })}
                      />
                    ))}
                  </ol>
                </section>
              )}
            </div>
          )}
          {selectedRow && (
            <section
              className="expeditions-inspector ui-scroll-quiet"
              aria-label="Expedition detail"
            >
              {frame === 'mobile' && (
                <button
                  type="button"
                  className="expeditions-back ui-control ui-muted"
                  onClick={() => updateParams({ expedition: null })}
                >
                  ← Expeditions
                </button>
              )}
              <LiveSelectedDetail
                key={selectedRow.id}
                fallback={selectedRow}
                workspaces={workspaces}
                showWorkspaceLink={scope.kind === 'all'}
                frame={frame}
                onMutated={expeditions.refetch}
              />
            </section>
          )}
        </div>
      )}
    </div>
  );
}

/** Desktop workspace pane rendered inside ChannelBrowser when `?view=expeditions`. */
export function ExpeditionsWorkspacePane({
  workspaceId,
  workspaceName,
  rootPath,
}: {
  workspaceId: string;
  workspaceName: string;
  rootPath: string | null;
}) {
  const scope: ExpeditionsScope = { kind: 'workspace', workspaceId, workspaceName, rootPath };
  const { counts, globalCounts } = useExpeditionsScope(scope);
  return (
    <section className="channel-browser-pane ui-stack" aria-label="Expeditions">
      <header className="channel-browser-pane-header ui-row" data-channel-header>
        <div className="channel-browser-pane-title">
          <h2>Expeditions</h2>
          <p className="ui-muted">
            {counts.active > 0
              ? `${counts.active} active · ${counts.total} total`
              : `${counts.total} total in ${workspaceName}`}
          </p>
        </div>
        <div />
        <div className="channel-browser-pane-actions ui-row">
          <Link className="expeditions-all-link ui-card" to="/expeditions">
            All running{globalCounts.active > 0 ? ` (${globalCounts.active})` : ''} →
          </Link>
        </div>
      </header>
      <ExpeditionsBoard scope={scope} frame="desktop" defaultFilter="all" />
    </section>
  );
}

const GLOBAL_NAV = [
  { to: '/', label: 'Workspaces' },
  { to: '/chats', label: 'Chats' },
  { to: '/buddies', label: 'Buddies' },
] as const;

const ALL_SCOPE: ExpeditionsScope = { kind: 'all' };

/** Cross-workspace "All expeditions running" page at `/expeditions`. */
export function AllExpeditionsPage({ frame }: { frame: 'desktop' | 'mobile' }) {
  const { counts } = useExpeditionsScope(ALL_SCOPE);
  return (
    <div className="expeditions-page ui-stack" data-frame={frame}>
      <header className="expeditions-page-header ui-row">
        <div className="expeditions-page-heading ui-stack">
          <h1>All expeditions</h1>
          <p className="ui-muted">
            {counts.active > 0
              ? `${counts.active} running across workspaces · ${counts.total} total`
              : `${counts.total} total across workspaces`}
          </p>
        </div>
        {frame === 'desktop' && (
          <nav className="expeditions-page-nav ui-row" aria-label="Pages">
            {GLOBAL_NAV.map((item) => (
              <Link key={item.to} className="ui-muted" to={item.to}>
                {item.label}
              </Link>
            ))}
            <ConfigDropdown />
          </nav>
        )}
      </header>
      <main className="expeditions-page-main ui-stack">
        <ExpeditionsBoard scope={ALL_SCOPE} frame={frame} defaultFilter="running" />
      </main>
    </div>
  );
}

/** Compact live strip on WorkspaceHome (`/`) when any expedition is active across workspaces. */
export function RunningExpeditionsStrip() {
  const { rows, workspaces } = useExpeditionsScope(ALL_SCOPE);
  const live = useMemo(() => rows.filter((row) => !isSettled(row)), [rows]);
  if (live.length === 0) return null;
  return (
    <section className="landing-section ui-stack" aria-label="Running expeditions">
      <div className="landing-section-head ui-row">
        <h2>Running expeditions</h2>
        <span className="landing-count">{live.length}</span>
        <Link className="landing-more" to="/expeditions">
          All expeditions →
        </Link>
      </div>
      <ul className="expeditions-home-list landing-card">
        {live.slice(0, 5).map((row) => {
          const state = expeditionState(row);
          const tone = expeditionTone(state);
          const project = expeditionProjectLabel(row, workspaces);
          return (
            <li key={row.id}>
              <Link
                className="expeditions-home-row ui-row"
                to={`/expeditions?expedition=${encodeURIComponent(row.id)}`}
              >
                <span className={`expeditions-dot expeditions-dot--${tone}`} aria-hidden="true" />
                <span className="expeditions-home-copy ui-stack">
                  <span className="expeditions-home-goal ui-truncate">{row.goal || row.id}</span>
                  <span className="expeditions-home-meta ui-muted ui-truncate">
                    {project.name} · {EXPEDITION_STATE_SHORT[state]} · {rowStepSummary(row)}
                    {!row.proposal ? ` · ${formatUsd(row.spend)}` : ''}
                  </span>
                </span>
                <span className="ui-muted" aria-hidden="true">
                  ›
                </span>
              </Link>
            </li>
          );
        })}
      </ul>
    </section>
  );
}
