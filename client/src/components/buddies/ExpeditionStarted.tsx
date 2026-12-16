import { type ExpeditionRow, expeditionState } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { type FormEvent, useState } from 'react';
import { Link } from 'react-router-dom';
import { listField } from '../../atoms/conversations';
import { usePolledFetch } from '../../hooks/usePolledFetch';
import '../../ui/chat-activity.css';
import { formatTimeAgo } from '../../utils/time';
import {
  EXPEDITION_STATE,
  answerExpedition,
  approveExpedition,
  declineExpedition,
  expeditionResource,
  isSettled,
} from './expedition-data';
import { ModalDialog } from './ModalDialog';
import './ExpeditionStarted.css';

// The chip a Buddy's expedition leaves in a channel or on the Activity panel (the sibling of
// WorkersStarted): one line of status, and a modal with the read-only overview (steps, step
// transcripts) and the owner's Answer control while a question is pending. A closed chip follows
// its run slowly until the run is over (a poll starts no process); an open modal follows it closely.

type Question = ExpeditionRow['questions'][number];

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

function StepRow({
  step,
  available,
}: {
  step: ExpeditionRow['steps'][number];
  available: boolean;
}) {
  const body = (
    <>
      <span className="expedition-step-key ui-truncate">{step.key}</span>
      <span className="expedition-step-who ui-muted ui-truncate">{step.who}</span>
      <span className="expedition-step-state">
        {step.state}
        {step.attempt ? ` · try ${step.attempt}` : ''}
      </span>
      <span className="ui-muted">${step.cost.toFixed(2)}</span>
    </>
  );
  return step.conversationId && available ? (
    <Link className="expedition-step" to={`/chat/${encodeURIComponent(step.conversationId)}`}>
      {body}
    </Link>
  ) : (
    <div className="expedition-step">{body}</div>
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
}: {
  row: ExpeditionRow;
  proposal: NonNullable<ExpeditionRow['proposal']>;
  refetch: () => Promise<void>;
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
      <p>{preview.goal}</p>
      <dl className="expedition-facts">
        <dt>Budget</dt>
        <dd>
          ${preview.budget.usd.toFixed(2)} over {preview.budget.hours} h, up to $
          {preview.costUsd.toFixed(2)} a step
        </dd>
        <dt>Models</dt>
        <dd>{models.join(', ') || 'chosen as the plan runs'}</dd>
        {preview.start && (
          <>
            <dt>Starts</dt>
            <dd>{preview.start.line}</dd>
          </>
        )}
        <dt>Leader</dt>
        <dd>
          {row.managerName && preview.leader === `buddy:${row.managerId}`
            ? row.managerName
            : preview.leader}
        </dd>
      </dl>
      <section aria-label="First steps">
        {preview.firstWave.length ? (
          preview.firstWave.map((step) => (
            <div className="expedition-step" key={step.key}>
              <span className="expedition-step-key ui-truncate">{step.key}</span>
              <span className="expedition-step-who ui-muted ui-truncate">{step.who}</span>
              <span className="expedition-step-state">first</span>
              <span className="ui-muted">≤ ${step.usd.toFixed(2)}</span>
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
            className="ui-card ui-control"
            disabled={sending}
            onClick={() => void decide(() => approveExpedition(row.id, proposal.hash))}
          >
            Approve
          </button>
          <button
            type="button"
            className="ui-card ui-control"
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

/** "step 3/7": steps that have settled over the steps the run has begun. */
const progress = (row: ExpeditionRow) =>
  `step ${row.steps.filter((s) => !['running', 'queued'].includes(s.state)).length}/${row.steps.length}`;

export function ExpeditionStarted({ id }: { id: string }) {
  const [open, setOpen] = useState(false);
  const ids = useAtomValue(listField('idSet'));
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
  const state = row ? EXPEDITION_STATE[expeditionState(row)] : '';
  const summary = row ? (row.proposal ? state : `${progress(row)} · ${state}`) : '';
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
        {summary && <span className="worker-launch-summary">{summary}</span>}
        <span aria-hidden="true">›</span>
      </button>
      {open && (
        <ModalDialog
          className="channel-task-overlay ui-card ui-stack expedition-overlay"
          label={label}
          onClose={() => setOpen(false)}
        >
          <header className="ui-row expedition-header">
            <strong>{label}</strong>
            <button type="button" onClick={() => setOpen(false)}>
              Close
            </button>
          </header>
          {run.kind === 'loading' && <p className="ui-muted">Loading expedition…</p>}
          {(run.kind === 'failed' || run.kind === 'stale') && (
            <p role="alert">{run.error.message}</p>
          )}
          {row?.proposal && <Proposal row={row} proposal={row.proposal} refetch={run.refetch} />}
          {row && !row.proposal && (
            <>
              <p className="expedition-meta ui-muted">
                {row.managerName && (
                  <Link to={`/buddies/${encodeURIComponent(row.managerId)}`}>
                    {row.managerName}
                  </Link>
                )}
                <span>started {formatTimeAgo(new Date(row.at))}</span>
                {row.updatedAt && <span>updated {formatTimeAgo(new Date(row.updatedAt))}</span>}
                <span>
                  ${row.spend.toFixed(2)} of ${row.budget.usd.toFixed(2)}
                </span>
                <span>{summary}</span>
              </p>
              {row.reason && <p className="ui-muted">{row.reason}</p>}
              {row.questions.map((q) => (
                <AnswerForm key={q.key} id={row.id} question={q} refetch={run.refetch} />
              ))}
              <section className="ui-card expedition-steps" aria-label="Steps">
                {row.steps.length ? (
                  row.steps.map((step) => (
                    <StepRow
                      key={step.key}
                      step={step}
                      available={!!step.conversationId && ids.has(step.conversationId)}
                    />
                  ))
                ) : (
                  <p className="ui-muted expedition-note">No steps yet.</p>
                )}
              </section>
            </>
          )}
        </ModalDialog>
      )}
    </>
  );
}
