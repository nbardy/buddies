import { type ExpeditionRow, expeditionState } from '@unleashd/shared';
import { useMemo } from 'react';
import { Link, type To, useSearchParams } from 'react-router-dom';
import { useBuddyOverview } from '../../hooks/useBuddyData';
import { usePolledFetch } from '../../hooks/usePolledFetch';
import { formatTimeAgo } from '../../utils/time';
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
import { PageNav } from './PageNav';
import './ChannelLanding.css';
import './ExpeditionsView.css';

const NO_ROWS: readonly ExpeditionRow[] = [];
const NO_WORKSPACES: readonly WorkspaceRef[] = [];
const FILTERS: readonly { id: ExpeditionsFilter; label: string }[] = [
  { id: 'running', label: 'Running' },
  { id: 'all', label: 'All' },
];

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
  // No "N active": the card's state word already says Running, and the count is what fits.
  const parts = [`${c.settled}/${c.total} steps`];
  if (c.failed > 0) parts.push(`${c.failed} failed`);
  return parts.join(' · ');
}

/**
 * One expedition as a card on the Home's surface (`.landing-card`): the board's list and the
 * workspace home strip both render it, so the two stop drifting apart.
 */
function ExpeditionCard({
  row,
  workspaces,
  to,
  selected = false,
  showProject,
}: {
  row: ExpeditionRow;
  workspaces: readonly WorkspaceRef[];
  to: To;
  selected?: boolean;
  showProject: boolean;
}) {
  const state = expeditionState(row);
  const tone = expeditionTone(state);
  const project = expeditionProjectLabel(row, workspaces);
  const touched = row.updatedAt ?? row.at;
  return (
    <Link
      className="expedition-card landing-card ui-stack"
      to={to}
      aria-current={selected ? 'true' : undefined}
    >
      <span className="expedition-card-head ui-row">
        <span className={`expeditions-dot expedition-tone--${tone}`} aria-hidden="true" />
        <span className="expedition-card-goal">{row.goal || row.id}</span>
      </span>
      <span className="expedition-card-meta ui-row ui-muted">
        <span className={`expedition-card-state expedition-tone--${tone}`}>
          {EXPEDITION_STATE_SHORT[state]}
        </span>
        {showProject && <span className="expedition-card-project">{project.name}</span>}
        <span className="expedition-card-steps ui-truncate">{rowStepSummary(row)}</span>
        {!row.proposal && <span>{formatUsd(row.spend)}</span>}
        <time className="expedition-card-time" dateTime={new Date(touched).toISOString()}>
          {formatTimeAgo(new Date(touched))}
        </time>
      </span>
    </Link>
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
      <h2 className="expeditions-inspector-goal ui-truncate" title={row.goal || undefined}>
        {row.goal || row.id}
      </h2>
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

  const nextSearch = (patch: { filter?: ExpeditionsFilter; expedition?: string | null }) => {
    const next = new URLSearchParams(params);
    if (patch.filter !== undefined) next.set('filter', patch.filter);
    if (patch.expedition === null) next.delete('expedition');
    else if (patch.expedition !== undefined) next.set('expedition', patch.expedition);
    return next;
  };
  const updateParams = (patch: { filter?: ExpeditionsFilter; expedition?: string | null }) =>
    setParams(nextSearch(patch));

  const showProject = scope.kind === 'all';
  const showDetailOnlyOnMobile = frame === 'mobile' && selectedRow !== null;

  return (
    <div className="expeditions-board ui-stack" data-frame={frame}>
      <RefreshError state={expeditions} what="Expeditions" className="expeditions-error" />
      {!showDetailOnlyOnMobile && (
        <div className="expeditions-toolbar ui-row">
          <fieldset className="expeditions-filters ui-row" aria-label="Show">
            {FILTERS.map((option) => (
              <button
                key={option.id}
                type="button"
                aria-pressed={filter === option.id}
                className="ui-choice expeditions-filter"
                onClick={() => updateParams({ filter: option.id })}
              >
                {option.label}
                <span className="ui-muted">
                  {option.id === 'running' ? counts.active : counts.total}
                </span>
              </button>
            ))}
          </fieldset>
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
                <Link to={{ search: `?${nextSearch({ filter: 'all' })}` }}>Show all</Link>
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
            <div className="expeditions-list-pane ui-stack ui-scroll-quiet">
              {[
                { label: 'Active', rows: activeRows },
                { label: 'History', rows: pastRows },
              ].map(
                (group) =>
                  group.rows.length > 0 && (
                    <section key={group.label} className="expeditions-group ui-stack">
                      <header className="ui-section__header">
                        <h3 className="ui-section__title">{group.label}</h3>
                        <span className="ui-section__meta">{group.rows.length}</span>
                      </header>
                      <ol className="expeditions-list ui-stack">
                        {group.rows.map((row) => (
                          <li key={row.id}>
                            <ExpeditionCard
                              row={row}
                              workspaces={workspaces}
                              to={{ search: `?${nextSearch({ expedition: row.id })}` }}
                              selected={selectedRow?.id === row.id}
                              showProject={showProject}
                            />
                          </li>
                        ))}
                      </ol>
                    </section>
                  )
              )}
            </div>
          )}
          {selectedRow && (
            <section
              className="expeditions-inspector ui-scroll-quiet"
              aria-label="Expedition detail"
            >
              {frame === 'mobile' && (
                <Link
                  className="expeditions-back ui-muted"
                  to={{ search: `?${nextSearch({ expedition: null })}` }}
                >
                  ← Expeditions
                </Link>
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
          <Link className="landing-more" to="/expeditions">
            All running{globalCounts.active > 0 ? ` (${globalCounts.active})` : ''} →
          </Link>
        </div>
      </header>
      <ExpeditionsBoard scope={scope} frame="desktop" defaultFilter="all" />
    </section>
  );
}

export const ALL_EXPEDITIONS: ExpeditionsScope = { kind: 'all' };

export const allExpeditionsSubtitle = (counts: { active: number; total: number }) =>
  counts.active > 0
    ? `${counts.active} running across workspaces · ${counts.total} total`
    : `${counts.total} total across workspaces`;

/** Desktop cross-workspace page at `/expeditions` (phones: `AllExpeditionsMobile`). */
export function AllExpeditionsPage() {
  const { counts } = useExpeditionsScope(ALL_EXPEDITIONS);
  return (
    <div className="expeditions-page ui-stack">
      <header className="expeditions-page-header ui-row">
        <div className="expeditions-page-heading ui-stack">
          <h1>All expeditions</h1>
          <p className="ui-muted">{allExpeditionsSubtitle(counts)}</p>
        </div>
        <PageNav />
      </header>
      <main className="expeditions-page-main ui-stack">
        <ExpeditionsBoard scope={ALL_EXPEDITIONS} frame="desktop" defaultFilter="running" />
      </main>
    </div>
  );
}

/** Compact live strip on WorkspaceHome (`/`) when any expedition is active across workspaces. */
export function RunningExpeditionsStrip() {
  const { rows, workspaces } = useExpeditionsScope(ALL_EXPEDITIONS);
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
      <ol className="expeditions-list ui-stack">
        {live.slice(0, 5).map((row) => (
          <li key={row.id}>
            <ExpeditionCard
              row={row}
              workspaces={workspaces}
              to={`/expeditions?expedition=${encodeURIComponent(row.id)}`}
              showProject
            />
          </li>
        ))}
      </ol>
    </section>
  );
}
