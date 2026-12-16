import { type ExpeditionRow, RunSchema } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { Link, useParams } from 'react-router-dom';
import { z } from 'zod';
import { listField, rowFamily } from '../../atoms/conversations';
import { useBuddyOverview } from '../../hooks/useBuddyData';
import { usePolledFetch, wire } from '../../hooks/usePolledFetch';
import { shortenHomePath } from '../../utils/directories';
import { formatTimeAgo } from '../../utils/time';
import { ExpeditionStarted } from './ExpeditionStarted';
import { expeditionsResource, isSettled } from './expedition-data';
import { activeBuddies, findWorkspace } from './roster';
import type { Run, RunInput, RunStatus } from './types';
import { initials } from './ui-contract';
import './BuddyWorkspaceActivity.css';

// What a workspace's Buddies are running now: the roster from the overview,
// each Buddy's live runs from GET /api/buddies/runs?liveInWorkspace=.

const NO_CONVERSATION_ID = '__workspace_run_without_conversation__';
const NO_RUNS: readonly Run[] = [];
const NO_EXPEDITIONS: readonly ExpeditionRow[] = [];

export function liveRunsUrl(workspaceId: string): string {
  return `/api/buddies/runs?liveInWorkspace=${encodeURIComponent(workspaceId)}`;
}

export const liveRunsResource = (workspaceId: string) =>
  wire(liveRunsUrl(workspaceId), z.array(RunSchema));

/** Why a run exists, as a label: one entry per RunInput variant. */
const RUN_KIND: Record<RunInput['kind'], string> = {
  chat: 'chat',
  post: 'post',
  deliver: 'delivery',
  message: 'message',
};

/** A live run's state; finished runs never appear in a live listing. */
const RUN_STATUS: Record<RunStatus, string> = {
  queued: 'Queued',
  running: 'Running',
  cancel_requested: 'Stopping',
  complete: 'Complete',
  failed: 'Failed',
  cancelled: 'Cancelled',
};

function RunRow({ run, available }: { run: Run; available: boolean }) {
  const conversation = useAtomValue(rowFamily(run.conversationId ?? NO_CONVERSATION_ID));
  const title = conversation?.label ?? `Run ${run.id.slice(0, 8)}`;
  const body = (
    <>
      <span className="buddy-workspace-job-dot" aria-hidden="true" />
      <span className="buddy-workspace-job-kind">{RUN_KIND[run.input.kind]}</span>
      <span className="buddy-workspace-job-title ui-truncate">{title}</span>
      <span className="buddy-workspace-job-meta ui-muted">
        {RUN_STATUS[run.status]}
        {run.startedAt ? ` · ${formatTimeAgo(new Date(run.startedAt))}` : ''}
      </span>
    </>
  );
  return run.conversationId && available ? (
    <Link className="buddy-workspace-job" to={`/chat/${encodeURIComponent(run.conversationId)}`}>
      {body}
    </Link>
  ) : (
    <div className="buddy-workspace-job">{body}</div>
  );
}

/**
 * The workspace's expeditions still in play: running, waiting on the owner, or held. A standalone
 * run has no workspace ('local'); it belongs to the workspace whose folder holds its repo, or the
 * main checkout of the git worktree it ran in (`mainRepo`, read by the server from the worktree's
 * `.git` file).
 */
const inWorkspace = (row: ExpeditionRow, workspaceId: string, rootPath?: string) =>
  row.workspaceId === workspaceId ||
  (row.workspaceId === 'local' &&
    !!rootPath &&
    [row.repo, row.mainRepo].some(
      (repo) => !!repo && (repo === rootPath || repo.startsWith(`${rootPath}/`))
    ));

function ExpeditionRows({ workspaceId, rootPath }: { workspaceId: string; rootPath?: string }) {
  const expeditions = usePolledFetch(expeditionsResource(), 10_000);
  if (expeditions.kind === 'failed')
    return (
      <p className="buddy-workspace-state ui-card ui-muted">
        Expeditions: {expeditions.error.message}
      </p>
    );
  const live = (expeditions.data ?? NO_EXPEDITIONS).filter(
    (row) => inWorkspace(row, workspaceId, rootPath) && !isSettled(row)
  );
  if (!live.length) return null;
  return (
    <section className="buddy-workspace-member ui-card" aria-label="Expeditions">
      <div className="buddy-workspace-jobs">
        {live.map((row) => (
          <ExpeditionStarted key={row.id} id={row.id} />
        ))}
      </div>
    </section>
  );
}

export function BuddyWorkspaceActivity() {
  const { workspaceId = '' } = useParams();
  const availableConversationIds = useAtomValue(listField('idSet'));
  const overview = useBuddyOverview();
  const live = usePolledFetch(liveRunsResource(workspaceId), 5_000);
  const workspace = overview.data ? findWorkspace(overview.data, workspaceId) : undefined;
  const runs = live.data ?? NO_RUNS;
  const failed = overview.kind === 'failed' ? overview : live.kind === 'failed' ? live : null;

  return (
    <main className="buddy-workspace-page">
      <header className="buddy-workspace-header">
        <Link className="buddy-workspace-back ui-muted" to="/buddies">
          ← Buddies
        </Link>
        <div className="buddy-workspace-heading-row">
          <div>
            <p className="buddy-workspace-eyebrow ui-muted">Workspace</p>
            <h1>{workspace?.name ?? 'Workspace activity'}</h1>
            {workspace && (
              <p className="buddy-workspace-path ui-muted">{shortenHomePath(workspace.rootPath)}</p>
            )}
          </div>
          {live.data && (
            <div
              className="buddy-workspace-active-summary ui-inline-row ui-muted"
              aria-live="polite"
            >
              <span className={runs.length ? 'is-running' : ''} aria-hidden="true" />
              {runs.length ? `${runs.length} running` : 'No active runs'}
            </div>
          )}
        </div>
        <p>
          <Link
            className="buddy-workspace-channels-open ui-card"
            to={`/buddies/workspaces/${encodeURIComponent(workspaceId)}/channels`}
          >
            Open channels
          </Link>
        </p>
      </header>

      {(overview.kind === 'loading' || live.kind === 'loading') && (
        <p className="buddy-workspace-state ui-card ui-muted">Loading workspace activity…</p>
      )}
      {failed && (
        <div className="buddy-workspace-state ui-card buddy-workspace-state--error" role="alert">
          <p>{failed.error.message}</p>
          <button type="button" className="ui-card ui-control" onClick={failed.refetch}>
            Retry
          </button>
        </div>
      )}
      <ExpeditionRows workspaceId={workspaceId} rootPath={workspace?.rootPath} />
      {workspace && (
        <section className="buddy-workspace-members" aria-label="Buddies and live runs">
          {activeBuddies(workspace).map((member) => {
            const own = runs.filter((run) => run.buddyId === member.id);
            return (
              <article className="buddy-workspace-member ui-card" key={member.id}>
                <div className="buddy-workspace-member-header ui-row">
                  <span className="buddy-workspace-avatar ui-inline-row" aria-hidden="true">
                    {initials(member.name)}
                  </span>
                  <div className="buddy-workspace-identity">
                    <Link className="ui-truncate" to={`/buddies/${encodeURIComponent(member.id)}`}>
                      {member.name}
                    </Link>
                    <span className="ui-muted">{member.role}</span>
                  </div>
                  <span className="buddy-workspace-member-count ui-muted">
                    {own.length ? `${own.length} active` : 'Idle'}
                  </span>
                </div>
                <div className="buddy-workspace-jobs">
                  {own.length ? (
                    own.map((run) => (
                      <RunRow
                        key={run.id}
                        run={run}
                        available={
                          !!run.conversationId && availableConversationIds.has(run.conversationId)
                        }
                      />
                    ))
                  ) : (
                    <p className="buddy-workspace-idle ui-muted">Nothing running.</p>
                  )}
                </div>
              </article>
            );
          })}
        </section>
      )}
    </main>
  );
}
