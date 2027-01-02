import { type ExpeditionRow, type ExpeditionState, expeditionState } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { type CSSProperties, type FormEvent, useId, useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import { listField } from '../../atoms/conversations';
import { usePolledFetch } from '../../hooks/usePolledFetch';
import '../../ui/chat-activity.css';
import { shortenHomePath } from '../../utils/directories';
import { formatTimeAgo } from '../../utils/time';
import type { ComposerSubmit } from './ChannelComposer';
import { channelsHref } from './channels-view';
import { ExpeditionChat } from './ExpeditionChat';
import {
  EXPEDITION_STATE,
  EXPEDITION_STATE_SHORT,
  type WorkspaceRef,
  answerExpedition,
  approveExpedition,
  declineExpedition,
  expeditionProjectLabel,
  expeditionResource,
  expeditionStepCounts,
  expeditionTone,
  formatUsd,
  isSettled,
  pauseExpedition,
  resumeExpedition,
} from './expedition-data';
import { ModalDialog } from './ModalDialog';
import './ExpeditionStarted.css';

// The chip a Buddy's expedition leaves in a channel or on the Activity panel (the sibling of
// WorkersStarted), plus the shared `ExpeditionDetail` surface reused by the Expeditions view.
// A closed chip follows its run slowly until the run is over (a poll starts no process); an open
// modal or selected detail pane follows it closely.

type Question = ExpeditionRow['questions'][number];
type Step = ExpeditionRow['steps'][number];
type StepFilter = 'all' | 'active' | 'failed' | 'passed';

/**
 * One glyph per state, so a run reads at a glance: play, pause, check, stop, and a flag when it
 * needs the owner (an approval or an answer). Owner, 2027-01-02: cards did not say whether a run
 * was running, waiting for approval or done.
 */
function ExpeditionGlyph({ state }: { state: ExpeditionState }) {
  const shape = (() => {
    switch (state) {
      case 'running':
        return <path d="M3.5 2v8l7-4z" fill="currentColor" />;
      case 'proposed':
      case 'waiting':
        return <path d="M3 11V1.5h6.5L8 4l1.5 2.5H3" fill="currentColor" stroke="currentColor" />;
      case 'paused':
      case 'held':
        return <path d="M3 2h2v8H3zM7 2h2v8H7z" fill="currentColor" />;
      case 'done':
        return <path d="M2 6.5 4.5 9 10 3" fill="none" stroke="currentColor" strokeWidth="1.8" />;
      case 'stopped':
        return <rect x="2.5" y="2.5" width="7" height="7" rx="1" fill="currentColor" />;
      case 'declined':
        return <path d="m3 3 6 6M9 3 3 9" stroke="currentColor" strokeWidth="1.8" />;
      case 'unknown':
        return <circle cx="6" cy="6" r="3.5" fill="none" stroke="currentColor" strokeWidth="1.5" />;
    }
  })();
  return (
    <svg width="11" height="11" viewBox="0 0 12 12" aria-hidden="true">
      {shape}
    </svg>
  );
}

export function ExpeditionStateBadge({
  row,
}: {
  row: Pick<ExpeditionRow, 'status' | 'questions'>;
}) {
  const state = expeditionState(row);
  const tone = expeditionTone(state);
  return (
    <span className={`expedition-pill expedition-tone--${tone} ui-inline-row`}>
      <ExpeditionGlyph state={state} />
      {EXPEDITION_STATE_SHORT[state]}
    </span>
  );
}

/**
 * The run's status line on every card (the board, the Home strip, the chip in a channel): glyph,
 * state word, a thin bar and "3 of 8" steps settled. The total is the steps the plan has begun, so
 * it can grow as the run goes; the tooltip carries the remaining count.
 */
export function ExpeditionProgress({ row }: { row: ExpeditionRow }) {
  const state = expeditionState(row);
  const counts = expeditionStepCounts(row);
  const words =
    counts.total > 0
      ? `${counts.settled} of ${counts.total} steps done, ${counts.total - counts.settled} remaining`
      : undefined;
  return (
    <span
      className={`expedition-progress expedition-tone--${expeditionTone(state)} ui-inline-row`}
      title={words}
    >
      <ExpeditionGlyph state={state} />
      <strong>{EXPEDITION_STATE_SHORT[state]}</strong>
      {counts.total > 0 && (
        <>
          <span
            className="expedition-progress-bar"
            role="progressbar"
            aria-label="Steps done"
            aria-valuemin={0}
            aria-valuemax={counts.total}
            aria-valuenow={counts.settled}
            aria-valuetext={words}
            style={{ '--done': `${(counts.settled / counts.total) * 100}%` } as CSSProperties}
          />
          <span className="ui-muted">
            {counts.settled} of {counts.total}
          </span>
          {counts.failed > 0 && (
            <span className="expedition-tone--failed">{counts.failed} failed</span>
          )}
        </>
      )}
    </span>
  );
}

function AnswerForm({
  id,
  question,
  refetch,
}: {
  id: string;
  question: Question;
  refetch: () => Promise<void>;
}) {
  const [text, setText] = useState('');
  const [sending, setSending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const send = async (value: string | boolean) => {
    setSending(true);
    setError(null);
    try {
      await answerExpedition(id, question.key, value);
      setText('');
      await refetch();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setSending(false);
    }
  };
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (text.trim()) void send(text);
  };
  return (
    <form className="expedition-question ui-card ui-stack" onSubmit={submit}>
      <p>{question.question}</p>
      {question.kind === 'confirm' ? (
        <div className="ui-row expedition-actions">
          <button
            type="button"
            className="ui-card ui-control"
            disabled={sending}
            onClick={() => void send(true)}
          >
            Yes
          </button>
          <button
            type="button"
            className="ui-card ui-control"
            disabled={sending}
            onClick={() => void send(false)}
          >
            No
          </button>
        </div>
      ) : (
        <div className="ui-row expedition-actions">
          <input
            className="expedition-answer-input ui-card"
            aria-label="Your answer"
            value={text}
            disabled={sending}
            onChange={(e) => setText(e.target.value)}
          />
          <button type="submit" className="ui-card ui-control" disabled={sending || !text.trim()}>
            Answer
          </button>
        </div>
      )}
      {error && (
        <p className="ui-muted" role="alert">
          {error}
        </p>
      )}
    </form>
  );
}

const stepTone = (state: string) => {
  if (state === 'running' || state === 'queued') return 'running';
  if (state === 'failed' || state === 'errored') return 'failed';
  if (state === 'passed') return 'passed';
  return 'muted';
};

function StepRow({ step, available }: { step: Step; available: boolean }) {
  const tone = stepTone(step.state);
  const main = (
    <div className="expedition-step-main">
      <span className={`expedition-step-dot expedition-tone--${tone}`} aria-hidden="true" />
      <span className="expedition-step-key ui-truncate" title={step.key}>
        {step.key}
      </span>
      <span className="expedition-step-who ui-muted ui-truncate" title={step.who}>
        {step.who}
      </span>
      <span className={`expedition-step-state expedition-tone--${tone}`}>
        {step.state}
        {step.attempt ? ` · try ${step.attempt}` : ''}
      </span>
      <span className="expedition-step-cost ui-muted">
        {step.cost > 0 ? `$${step.cost.toFixed(2)}` : '—'}
        {available && <span aria-hidden="true"> ›</span>}
      </span>
    </div>
  );
  const why = step.why?.trim();
  const content = (
    <>
      {main}
      {why && (
        <p className="expedition-step-why ui-muted" title={why}>
          {why}
        </p>
      )}
    </>
  );
  return step.conversationId && available ? (
    <Link
      className="expedition-step expedition-step--link ui-stack"
      to={`/chat/${encodeURIComponent(step.conversationId)}`}
    >
      {content}
    </Link>
  ) : (
    <div className="expedition-step ui-stack">{content}</div>
  );
}

/**
 * What the owner decides on while a Buddy's proposal waits: the goal, what it starts from, what it
 * may spend, the models of its first steps. Nothing runs before Approve; Approve names the plan's
 * hash, so a plan changed since the card was written is refused, not started.
 */
function Proposal({
  row,
  proposal,
  refetch,
  showGoal = true,
}: {
  row: ExpeditionRow;
  proposal: NonNullable<ExpeditionRow['proposal']>;
  refetch: () => Promise<void>;
  showGoal?: boolean;
}) {
  const [sending, setSending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const { preview } = proposal;
  const state = expeditionState(row);
  const models = [...new Set(preview.firstWave.map((step) => step.who))];
  const decide = async (act: () => Promise<void>) => {
    setSending(true);
    setError(null);
    try {
      await act();
      await refetch();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setSending(false);
    }
  };
  return (
    <section className="expedition-proposal ui-card ui-stack" aria-label="Proposal">
      {showGoal ? (
        <p>{preview.goal}</p>
      ) : (
        <div className="expedition-detail-top ui-row">
          <ExpeditionStateBadge row={row} />
          <span className="expedition-detail-id ui-muted">{row.id}</span>
        </div>
      )}
      <dl className="expedition-facts">
        <dt className="ui-section__title">Budget</dt>
        <dd>
          {preview.budget.usd !== undefined ? `$${preview.budget.usd.toFixed(2)}` : 'Uncapped'} over{' '}
          {preview.budget.hours} h
          {preview.costUsd !== undefined ? `, up to $${preview.costUsd.toFixed(2)} a step` : ''}
        </dd>
        <dt className="ui-section__title">Models</dt>
        <dd>{models.join(', ') || 'chosen as the plan runs'}</dd>
        {preview.start && (
          <>
            <dt className="ui-section__title">Starts</dt>
            <dd>{preview.start.line}</dd>
          </>
        )}
        <dt className="ui-section__title">Leader</dt>
        <dd>
          {row.managerName && preview.leader === `buddy:${row.managerId}`
            ? row.managerName
            : preview.leader}
        </dd>
      </dl>
      <section aria-label="First steps">
        {preview.firstWave.length ? (
          preview.firstWave.map((step) => (
            <div className="expedition-step ui-stack" key={step.key}>
              <div className="expedition-step-main">
                <span className="expedition-step-dot expedition-tone--muted" aria-hidden="true" />
                <span className="expedition-step-key ui-truncate">{step.key}</span>
                <span className="expedition-step-who ui-muted ui-truncate">{step.who}</span>
                <span className="expedition-step-state">first</span>
                <span className="expedition-step-cost ui-muted">
                  {step.usd !== undefined ? `≤ $${step.usd.toFixed(2)}` : '—'}
                </span>
              </div>
            </div>
          ))
        ) : (
          <p className="ui-muted expedition-note">Its steps appear once it runs.</p>
        )}
      </section>
      {state === 'proposed' ? (
        <div className="ui-row expedition-actions">
          <button
            type="button"
            className="ui-card ui-control ui-raised expedition-control-btn expedition-control-btn--primary"
            disabled={sending}
            onClick={() => void decide(() => approveExpedition(row.id, proposal.hash))}
          >
            Approve
          </button>
          <button
            type="button"
            className="ui-card ui-control ui-raised expedition-control-btn"
            disabled={sending}
            onClick={() => void decide(() => declineExpedition(row.id))}
          >
            Decline
          </button>
        </div>
      ) : (
        <p className="ui-muted">
          {state === 'declined' ? 'You declined this proposal.' : EXPEDITION_STATE[state]}
        </p>
      )}
      {error && (
        <p className="ui-muted" role="alert">
          {error}
        </p>
      )}
    </section>
  );
}

function orderStepsForReview(steps: readonly Step[], filter: StepFilter): Step[] {
  const filtered = steps.filter((step) => {
    if (filter === 'active') return step.state === 'running' || step.state === 'queued';
    if (filter === 'failed') return step.state === 'failed' || step.state === 'errored';
    if (filter === 'passed') return step.state === 'passed';
    return true;
  });
  // Keep running/queued steps pinned at top so live work is immediately visible on long runs.
  const active: Step[] = [];
  const rest: Step[] = [];
  for (const step of filtered) {
    if (step.state === 'running' || step.state === 'queued') active.push(step);
    else rest.push(step);
  }
  return [...active, ...rest.reverse()];
}

/**
 * Full live detail body for one expedition: proposal approval or run telemetry, Pause/Resume
 * controls, pending owner questions, and filterable step list with transcript links.
 */
export function ExpeditionDetail({
  row,
  refetch,
  workspaces = [],
  showWorkspaceLink = false,
  showProposalGoal = true,
  submit = 'enter',
}: {
  row: ExpeditionRow;
  refetch: () => Promise<void>;
  workspaces?: readonly WorkspaceRef[];
  showWorkspaceLink?: boolean;
  showProposalGoal?: boolean;
  /** How the chat's composer sends: Enter on desktop, its button on a phone. */
  submit?: ComposerSubmit;
}) {
  const ids = useAtomValue(listField('idSet'));
  const [stepFilter, setStepFilter] = useState<StepFilter>('all');
  const [showDetails, setShowDetails] = useState(false);
  const detailsId = useId();
  const [controlBusy, setControlBusy] = useState(false);
  const [controlError, setControlError] = useState<string | null>(null);
  const state = expeditionState(row);
  const counts = useMemo(() => expeditionStepCounts(row), [row]);
  const visibleSteps = useMemo(
    () => orderStepsForReview(row.steps, stepFilter),
    [row.steps, stepFilter]
  );
  const project = expeditionProjectLabel(row, workspaces);
  const chat = <ExpeditionChat row={row} submit={submit} refetch={refetch} />;
  const canPause = state === 'running' || state === 'waiting';
  const canResume = state === 'paused' || state === 'held';
  const runControl = async (act: () => Promise<void>) => {
    setControlBusy(true);
    setControlError(null);
    try {
      await act();
      await refetch();
    } catch (e) {
      setControlError(e instanceof Error ? e.message : String(e));
    } finally {
      setControlBusy(false);
    }
  };

  if (row.proposal) {
    return (
      <div className="expedition-detail ui-stack">
        <div className="expedition-detail-info ui-stack">
          <Proposal
            row={row}
            proposal={row.proposal}
            refetch={refetch}
            showGoal={showProposalGoal}
          />
        </div>
        {chat}
      </div>
    );
  }

  const activeCount = counts.running + counts.queued;
  const stepTabs: readonly { id: StepFilter; label: string; count: number }[] = [
    { id: 'all', label: 'All', count: counts.total },
    ...(activeCount > 0 ? [{ id: 'active' as const, label: 'Running', count: activeCount }] : []),
    ...(counts.failed > 0
      ? [{ id: 'failed' as const, label: 'Failed', count: counts.failed }]
      : []),
    ...(counts.passed > 0
      ? [{ id: 'passed' as const, label: 'Passed', count: counts.passed }]
      : []),
  ];

  // The chat is the page: one small header, the stats and steps behind Details, and the chat
  // filling the rest with its composer always in view. Owner, 2026-12-30: "make the chat the
  // vertical full space, small header always, hide all that info" (the composer had scrolled away).
  return (
    <div className="expedition-detail ui-stack">
      <div className="expedition-detail-top ui-row">
        <ExpeditionStateBadge row={row} />
        <button
          type="button"
          className="expedition-details-toggle ui-control"
          aria-expanded={showDetails}
          aria-controls={detailsId}
          onClick={() => setShowDetails((open) => !open)}
        >
          {showDetails ? 'Hide details' : 'Details'}
        </button>
        {(canPause || canResume) && (
          <div className="expedition-detail-controls ui-row">
            {canPause && (
              <button
                type="button"
                className="ui-card ui-control ui-raised expedition-control-btn"
                disabled={controlBusy}
                onClick={() => void runControl(() => pauseExpedition(row.id))}
              >
                Pause
              </button>
            )}
            {canResume && (
              <button
                type="button"
                className="ui-card ui-control ui-raised expedition-control-btn"
                disabled={controlBusy}
                onClick={() => void runControl(() => resumeExpedition(row.id))}
              >
                Resume
              </button>
            )}
          </div>
        )}
      </div>
      {controlError && (
        <p className="expedition-control-error" role="alert">
          {controlError}
        </p>
      )}
      {row.questions.map((q) => (
        <AnswerForm key={q.key} id={row.id} question={q} refetch={refetch} />
      ))}
      <div id={detailsId} className="expedition-detail-info ui-stack" hidden={!showDetails}>
        <span className="expedition-detail-id ui-muted">{row.id}</span>
        <dl className="expedition-stats">
          <div className="expedition-stat ui-stack">
            <dt className="ui-section__title">Workspace</dt>
            <dd className="ui-truncate" title={row.repo ?? undefined}>
              {showWorkspaceLink && project.workspaceId ? (
                <Link
                  to={channelsHref(project.workspaceId, {
                    kind: 'expeditions',
                    expeditionId: row.id,
                  })}
                >
                  {project.name}
                </Link>
              ) : (
                project.name
              )}
              {row.repo && <span className="ui-muted"> · {shortenHomePath(row.repo)}</span>}
            </dd>
          </div>
          {row.managerName && (
            <div className="expedition-stat ui-stack">
              <dt className="ui-section__title">Leader</dt>
              <dd className="ui-truncate">
                <Link to={`/buddies/${encodeURIComponent(row.managerId)}`}>{row.managerName}</Link>
              </dd>
            </div>
          )}
          <div className="expedition-stat ui-stack">
            <dt className="ui-section__title">Spend</dt>
            <dd>
              {formatUsd(row.spend)}{' '}
              <span className="ui-muted">
                {row.budget.usd !== undefined ? `of ${formatUsd(row.budget.usd)} · ` : '· '}
                {row.budget.hours}h
              </span>
            </dd>
          </div>
          <div className="expedition-stat ui-stack">
            <dt className="ui-section__title">Steps</dt>
            <dd>
              {counts.settled}/{counts.total}
              {counts.running > 0 && <span className="ui-muted"> · {counts.running} active</span>}
            </dd>
          </div>
          <div className="expedition-stat ui-stack">
            <dt className="ui-section__title">Started</dt>
            <dd>{formatTimeAgo(new Date(row.at))}</dd>
          </div>
          {row.updatedAt && (
            <div className="expedition-stat ui-stack">
              <dt className="ui-section__title">Updated</dt>
              <dd>{formatTimeAgo(new Date(row.updatedAt))}</dd>
            </div>
          )}
        </dl>
        {row.reason && <p className="expedition-reason ui-muted">{row.reason}</p>}
        <section className="expedition-steps-section ui-stack" aria-label="Steps">
          <header className="expedition-steps-head ui-row">
            <h3 className="ui-section__title">Steps</h3>
            {counts.total > 0 && stepTabs.length > 1 && (
              <fieldset className="expedition-step-filters ui-row" aria-label="Filter steps">
                {stepTabs.map((tab) => (
                  <button
                    key={tab.id}
                    type="button"
                    aria-pressed={stepFilter === tab.id}
                    className="ui-choice expedition-step-filter"
                    onClick={() => setStepFilter(tab.id)}
                  >
                    {tab.label}
                    <span className="ui-muted">{tab.count}</span>
                  </button>
                ))}
              </fieldset>
            )}
          </header>
          <div className="expedition-steps ui-card">
            {visibleSteps.length ? (
              visibleSteps.map((step) => (
                <StepRow
                  key={step.key}
                  step={step}
                  available={!!step.conversationId && ids.has(step.conversationId)}
                />
              ))
            ) : (
              <p className="ui-muted expedition-note">
                {counts.total === 0 ? 'No steps yet.' : 'No matching steps.'}
              </p>
            )}
          </div>
        </section>
      </div>
      {chat}
    </div>
  );
}

export function ExpeditionStarted({ id }: { id: string }) {
  const [open, setOpen] = useState(false);
  const [over, setOver] = useState(false);
  const run = usePolledFetch(expeditionResource(id), open ? 3_000 : over ? 0 : 10_000);
  const row = run.data;
  const isOver = row ? isSettled(row) : run.kind === 'failed';
  if (isOver !== over) setOver(isOver);
  const label = row
    ? `Expedition: ${row.goal}`
    : run.kind === 'failed'
      ? 'Expedition unavailable'
      : 'Expedition';
  return (
    <>
      <button
        type="button"
        className="chat-activity-toggle worker-launch-toggle expedition-toggle ui-raised"
        aria-haspopup="dialog"
        aria-expanded={open}
        onClick={() => setOpen(true)}
      >
        <span className="ui-truncate">{label}</span>
        {row && (
          <span className="worker-launch-summary">
            <ExpeditionProgress row={row} />
          </span>
        )}
        <span aria-hidden="true">›</span>
      </button>
      {open && (
        <ModalDialog
          className="ui-card ui-stack expedition-overlay"
          label={label}
          onClose={() => setOpen(false)}
        >
          <header className="ui-row expedition-header">
            <strong className="ui-truncate" title={label}>
              {label}
            </strong>
            <button type="button" onClick={() => setOpen(false)}>
              Close
            </button>
          </header>
          {run.kind === 'loading' && <p className="ui-muted">Loading expedition…</p>}
          {(run.kind === 'failed' || run.kind === 'stale') && (
            <p role="alert">{run.error.message}</p>
          )}
          {row && <ExpeditionDetail row={row} refetch={run.refetch} />}
        </ModalDialog>
      )}
    </>
  );
}
