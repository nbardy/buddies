import { type RunStatus, WorkerLaunchSchema } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { useState } from 'react';
import { Link } from 'react-router-dom';
import { z } from 'zod';
import { listField } from '../../atoms/conversations';
import { usePolledFetch, wire } from '../../hooks/usePolledFetch';
import { channelLinkPath } from './channel-link';
import '../../ui/chat-activity.css';
import { ModalDialog } from './ModalDialog';

export function WorkersStarted({
  parentId,
  label,
  statuses,
}: {
  parentId: string;
  label?: string;
  statuses?: RunStatus[];
}) {
  const [open, setOpen] = useState(false);
  const workers = usePolledFetch(
    wire(`/api/buddies/runs/${encodeURIComponent(parentId)}/workers`, z.array(WorkerLaunchSchema)),
    open ? 2000 : 0,
    open || !statuses
  );
  const available = useAtomValue(listField('idSet'));
  const states =
    (open || !statuses ? workers.data?.map((worker) => worker.status) : undefined) ??
    statuses ??
    [];
  const count = states.length;
  const title = count
    ? `I started ${count} worker${count === 1 ? '' : 's'}`
    : (label ?? 'Workers started');
  const counts = new Map<string, number>();
  for (const status of states) counts.set(status, (counts.get(status) ?? 0) + 1);
  const summary = [...counts].map(([status, n]) => `${n} ${status}`).join(', ');
  return (
    <>
      <button
        type="button"
        className="chat-activity-toggle worker-launch-toggle ui-raised"
        aria-haspopup="dialog"
        aria-expanded={open}
        onClick={() => setOpen(true)}
      >
        <svg
          width="14"
          height="14"
          viewBox="0 0 16 16"
          aria-hidden="true"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.4"
        >
          <circle cx="4" cy="3" r="1.6" />
          <circle cx="12" cy="7" r="1.6" />
          <circle cx="12" cy="13" r="1.6" />
          <path d="M4 5v5a3 3 0 0 0 3 3h3M4 6a3 3 0 0 0 3 1h3" />
        </svg>
        {title}
        {summary && <span className="worker-launch-summary">{summary}</span>}
        <span aria-hidden="true">›</span>
      </button>
      {open && (
        <ModalDialog
          className="channel-task-overlay ui-card ui-stack"
          label={title}
          onClose={() => setOpen(false)}
        >
          <div className="ui-stack">
            <header className="ui-row">
              <strong>{title}</strong>
              <button type="button" onClick={() => setOpen(false)}>
                Close
              </button>
            </header>
            {(workers.kind === 'failed' || workers.kind === 'stale') && (
              <p role="alert">{workers.error.message}</p>
            )}
            {!workers.data && workers.kind !== 'failed' && <p>Loading workers…</p>}
            {workers.data?.map(
              ({
                name,
                purpose,
                status,
                conversationId,
                errorCode,
                error,
                config,
                ran,
                workspaceId,
                requestId,
                channelId,
                rootId,
              }) => (
                <article className="ui-stack ui-card" key={requestId}>
                  <strong>
                    {name} · {status}
                  </strong>
                  <span>{purpose}</span>
                  {config && (
                    <span>{[config.provider, config.model].filter(Boolean).join(' · ')}</span>
                  )}
                  {ran && (
                    <span title="The model and effort the turn actually ran, after the family moved to its newest model">
                      Ran {[ran.model, ran.reasoningEffort].filter(Boolean).join(' · ')}
                    </span>
                  )}
                  {(errorCode || error) && (
                    <span>{[errorCode, error].filter(Boolean).join(' · ')}</span>
                  )}
                  <Link
                    to={channelLinkPath(workspaceId, {
                      kind: 'reply',
                      channelId,
                      rootId,
                      postId: requestId,
                    })}
                  >
                    Open request
                  </Link>
                  {conversationId && available.has(conversationId) && (
                    <Link to={`/chat/${encodeURIComponent(conversationId)}`}>
                      Open conversation
                    </Link>
                  )}
                </article>
              )
            )}
          </div>
        </ModalDialog>
      )}
    </>
  );
}
