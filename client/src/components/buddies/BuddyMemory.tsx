import { DocRevisionSchema, DocSchema } from '@unleashd/shared';
import { type ReactNode, useEffect, useMemo, useRef, useState } from 'react';
import { Link, useLocation } from 'react-router-dom';
import { z } from 'zod';
import {
  type UsePolledFetchResult,
  checkWire,
  usePolledFetch,
  wire,
} from '../../hooks/usePolledFetch';
import { formatTimeAgo } from '../../utils/time';
import { BuddyApiError, buddyApi, buddyWrite, errorText } from './api';
import { BuddySoulConflict } from './BuddySoulConflict';
import { ChannelMarkdown } from './ChannelMarkdown';
import type { ChannelTask } from './channel-text';
import { readMemoryDoc } from './memory-doc';
import { type SoulMergeBlock, mergeSoulDraft } from './soul-merge';
import type { Doc, DocKind, DocRevision, DocScope, MemoryReview, MemoryReviewList } from './types';
import { ActionError, useBuddyAction } from './useBuddyAction';
import './BuddyMemory.css';
import './BuddySoulConflict.css';

/**
 * The server's write bounds: working and long-term memory have caps (crate docs.rs
 * `DocKind::cap`); soul and shared docs the route's 40,000 (shared DocWriteSchema).
 */
const DOC_MAX_CHARACTERS = 40_000;
const docMaxCharacters = (kind: DocKind): number =>
  kind === 'working' ? 2_000 : kind === 'long_term' ? 4_000 : DOC_MAX_CHARACTERS;

/** A memory doc names no Buddies or Tasks; stable empties keep ChannelMarkdown's memo warm. */
const NO_NAMES: Readonly<Record<string, string>> = {};
const NO_TASKS: ReadonlyMap<string, ChannelTask> = new Map();

/**
 * What a draft is based on. A doc that was never written is revision 0 with no
 * content — the contract's base for a first write, not a default.
 */
type DocBase = { revision: number; content: string };
const baseOf = (doc: Doc | null): DocBase =>
  doc === null ? { revision: 0, content: '' } : { revision: doc.revision, content: doc.content };

type Draft = { base: DocBase; content: string };

const docUrl = (buddyId: string, kind: DocKind) =>
  `/api/buddies/${encodeURIComponent(buddyId)}/docs/${kind}`;

/** Which doc an editor reads and writes, as the route names it (`scope`, `scopeId`, `name`). */
type DocAddress = { scope: DocScope['kind']; scopeId?: string; name: string };
const PORTABLE: DocAddress = { scope: 'buddy', name: '' };

/** One doc on the page: where it lives and how it is introduced. */
type DocTarget = {
  buddyId: string;
  kind: DocKind;
  address: DocAddress;
  label: string;
  hint: string;
};

/** A stored doc's address. Buddy scope has no id; the others carry theirs. */
export function addressOf(doc: Doc): DocAddress {
  switch (doc.scope.kind) {
    case 'buddy':
      return { scope: 'buddy', name: doc.name };
    case 'workspace':
      return { scope: 'workspace', scopeId: doc.scope.workspaceId, name: doc.name };
  }
}

const SCOPE_LABEL: { [K in DocScope['kind']]: string } = {
  buddy: 'This Buddy',
  workspace: 'Workspace',
};

export const readUrl = (buddyId: string, kind: DocKind, address: DocAddress) =>
  `${docUrl(buddyId, kind)}?${new URLSearchParams(Object.entries(address)).toString()}`;

/**
 * The three portable docs. `kind` doubles as the section's anchor, so
 * `/buddies/:id/memory#working` lands on working memory (the About card links there).
 */
type PortableKind = Exclude<DocKind, 'shared'>;
const PORTABLE_KINDS: readonly PortableKind[] = ['soul', 'working', 'long_term'];
const PORTABLE_DOC: { [K in PortableKind]: { label: string; hint: string } } = {
  soul: { label: 'Soul', hint: 'Who this Buddy is. New turns read the saved revision.' },
  working: {
    label: 'Working memory',
    hint: 'What the Buddy is in the middle of: a FIFO of entries, the oldest evicted past 2,000 characters.',
  },
  long_term: { label: 'Long-term memory', hint: 'What the Buddy keeps across work.' },
};

const updatedAgo = (doc: Doc) => formatTimeAgo(new Date(doc.updatedAt));

/** An instant as "3m ago", the full local time on hover. */
const Ago = ({ at, prefix = '' }: { at: string; prefix?: string }) => (
  <time dateTime={at} title={new Date(at).toLocaleString()}>
    {prefix}
    {formatTimeAgo(new Date(at))}
  </time>
);

const Alert = ({ children }: { children: ReactNode }) => (
  <p className="buddy-panel__error" role="alert">
    {children}
  </p>
);

/** A doc's saved revisions, newest first; read only while the disclosure is open. */
function DocRevisions({ docId }: { docId: string }) {
  const revisions = usePolledFetch(
    wire(`/api/buddies/docs/${encodeURIComponent(docId)}/revisions`, z.array(DocRevisionSchema)),
    0
  );
  switch (revisions.kind) {
    case 'idle':
    case 'loading':
      return <p className="buddy-panel__empty">Loading history…</p>;
    case 'failed':
      return <Alert>{revisions.error.message}</Alert>;
    case 'ready':
    case 'stale':
      return <DocRevisionList revisions={revisions.data} />;
  }
}

export function DocRevisionList({ revisions }: { revisions: readonly DocRevision[] }) {
  return (
    <ol className="buddy-memory__history" aria-label="Revision history">
      {[...revisions].reverse().map((revision) => (
        <li key={revision.revision}>
          <div className="buddy-memory__meta ui-inline-row ui-muted">
            <strong>Revision {revision.revision}</strong>
            <Ago at={revision.createdAt} />
            <span>{revision.author}</span>
          </div>
          <p className="buddy-memory__reason">{revision.reason}</p>
          <details>
            <summary>Content</summary>
            <p className="buddy-post-list__body">{revision.content}</p>
          </details>
        </li>
      ))}
    </ol>
  );
}

function DocHistory({ docId }: { docId: string }) {
  const [open, setOpen] = useState(false);
  return (
    <details
      className="buddy-memory__disclosure"
      onToggle={(event) => setOpen(event.currentTarget.open)}
    >
      <summary>History</summary>
      {open && <DocRevisions docId={docId} />}
    </details>
  );
}

/** Markdown in the reading measure. */
function Prose({ body }: { body: string }) {
  const message = useMemo(() => ({ t: 'text' as const, text: body }), [body]);
  return (
    <div className="buddy-memory__prose">
      <ChannelMarkdown body={message} buddyNames={NO_NAMES} tasks={NO_TASKS} />
    </div>
  );
}

/** A doc as it reads: its preamble, then each dated entry with the date beside it. */
function DocReading({ content, hint }: { content: string; hint: string }) {
  const reading = readMemoryDoc(content);
  if (!reading.preamble && reading.entries.length === 0) {
    return <p className="buddy-panel__empty">{hint} Nothing written yet.</p>;
  }
  return (
    <>
      {reading.preamble && <Prose body={reading.preamble} />}
      {reading.entries.length > 0 && (
        <ol className="buddy-memory__timeline">
          {reading.entries.map((entry) => (
            <li key={entry.date}>
              <time className="ui-muted" dateTime={entry.date}>
                {entry.label}
              </time>
              <Prose body={entry.body} />
            </li>
          ))}
        </ol>
      )}
    </>
  );
}

/**
 * The doc's edit form, with optimistic concurrency: a stale base answers 409
 * `[revision_conflict]`, and the draft is three-way merged against the saved text
 * instead of being overwritten or thrown away. Mounted only while editing, so
 * Cancel discards the draft by unmounting it.
 */
function BuddyDocEditor({
  buddyId,
  kind,
  address,
  label,
  hint,
  saved: stored,
  refetch,
  onSaved,
  onCancel,
}: DocTarget & {
  saved: Doc | null;
  refetch: () => Promise<void>;
  onSaved: (notice: string) => void;
  onCancel: () => void;
}) {
  const url = readUrl(buddyId, kind, address);
  const [draft, setDraft] = useState<Draft | null>(null);
  const [conflict, setConflict] = useState<{ saved: DocBase; blocks: SoulMergeBlock[] } | null>(
    null
  );
  const [reason, setReason] = useState('');
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const current: Draft = draft ?? { base: baseOf(stored), content: baseOf(stored).content };
  const dirty = current.content !== current.base.content;
  const maxCharacters = docMaxCharacters(kind);
  const tooLong = current.content.length > maxCharacters;

  async function save(edited: Draft) {
    setBusy(true);
    setNotice(null);
    try {
      const saved = await buddyWrite(
        'doc.write',
        { buddyId, kind },
        {
          ...address,
          content: edited.content,
          baseRevision: edited.base.revision,
          reason,
        }
      );
      setDraft({ base: baseOf(saved), content: saved.content });
      setReason('');
      await refetch();
      onSaved(`${label} saved as revision ${saved.revision}.`);
    } catch (cause) {
      if (cause instanceof BuddyApiError && cause.status === 409) {
        const saved = baseOf(checkWire(url, DocSchema.nullable(), await buddyApi<unknown>(url)));
        setDraft(edited);
        setConflict({
          saved,
          blocks: mergeSoulDraft(edited.base.content, edited.content, saved.content),
        });
      } else {
        setNotice(errorText(cause));
      }
    } finally {
      setBusy(false);
    }
  }

  return (
    <>
      {conflict ? (
        <BuddySoulConflict
          label={label}
          maxCharacters={maxCharacters}
          blocks={conflict.blocks}
          baseRevision={current.base.revision}
          savedRevision={conflict.saved.revision}
          onContinue={(content) => {
            setDraft({ base: conflict.saved, content });
            setConflict(null);
            setNotice('Combined draft ready. Review or edit it, then save.');
          }}
          onCancel={() => {
            setConflict(null);
            setNotice(
              'Your original draft is preserved. Saving will check for newer changes again.'
            );
          }}
        />
      ) : (
        <form
          className="buddy-panel__form buddy-memory__editor"
          onSubmit={(event) => {
            event.preventDefault();
            void save(current);
          }}
        >
          <p className="buddy-panel__hint">{hint}</p>
          <textarea
            aria-label={`${label} content`}
            rows={16}
            value={current.content}
            disabled={busy}
            onChange={(event) => setDraft({ ...current, content: event.target.value })}
          />
          <small className="ui-muted" role={tooLong ? 'alert' : undefined}>
            {current.content.length.toLocaleString()} / {maxCharacters.toLocaleString()} characters
          </small>
          <label>
            Reason for change
            <input
              aria-label={`${label} change reason`}
              required
              value={reason}
              disabled={busy}
              onChange={(event) => setReason(event.target.value)}
            />
          </label>
          <div className="buddy-panel__actions">
            <button type="submit" disabled={busy || !dirty || tooLong || !reason.trim()}>
              {busy ? 'Saving…' : `Save ${label.toLowerCase()}`}
            </button>
            <button type="button" disabled={busy} onClick={onCancel}>
              Cancel
            </button>
          </div>
        </form>
      )}
      {notice && <output>{notice}</output>}
    </>
  );
}

/** Scroll this section into view when the URL's hash names it, once its doc has loaded. */
function useAnchorScroll(anchor: string | undefined, loaded: boolean) {
  const { hash } = useLocation();
  const ref = useRef<HTMLElement>(null);
  useEffect(() => {
    if (loaded && anchor !== undefined && hash === `#${anchor}`) {
      ref.current?.scrollIntoView({ block: 'start' });
    }
  }, [anchor, hash, loaded]);
  return ref;
}

/**
 * One doc, read first: rendered markdown with a quiet meta line; Edit swaps in the
 * editor, History opens the revision timeline. Mounted with a Buddy key so a
 * switched Buddy cannot inherit a draft.
 */
function BuddyDoc({ anchor, ...target }: DocTarget & { anchor?: string }) {
  const { label, hint } = target;
  const doc = usePolledFetch(
    wire(readUrl(target.buddyId, target.kind, target.address), DocSchema.nullable()),
    0
  );
  const [editing, setEditing] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const loaded = doc.kind === 'ready' || doc.kind === 'stale';
  const ref = useAnchorScroll(anchor, loaded);
  const author = doc.data ? readMemoryDoc(doc.data.content).authoredBy : null;

  return (
    <section ref={ref} id={anchor} className="buddy-memory__doc" aria-label={label}>
      <header className="buddy-memory__head ui-row">
        <h3>{label}</h3>
        {doc.data && (
          <span className="buddy-memory__meta ui-inline-row ui-muted">
            <span>Revision {doc.data.revision}</span>
            <Ago at={doc.data.updatedAt} prefix="updated " />
            {author && <span>by {author}</span>}
          </span>
        )}
        {loaded && !editing && (
          <button
            type="button"
            className="buddy-memory__edit ui-card ui-control"
            onClick={() => {
              setNotice(null);
              setEditing(true);
            }}
          >
            {doc.data ? 'Edit' : 'Write'}
          </button>
        )}
      </header>
      {doc.kind === 'failed' && <Alert>{doc.error.message}</Alert>}
      {doc.kind === 'stale' && <Alert>Could not refresh: {doc.error.message}</Alert>}
      {(doc.kind === 'idle' || doc.kind === 'loading') && (
        <p className="buddy-panel__empty">Loading…</p>
      )}
      {loaded &&
        (editing ? (
          <BuddyDocEditor
            {...target}
            saved={doc.data}
            refetch={doc.refetch}
            onSaved={(text) => {
              setEditing(false);
              setNotice(text);
            }}
            onCancel={() => setEditing(false)}
          />
        ) : (
          <DocReading content={doc.data?.content ?? ''} hint={hint} />
        ))}
      {notice && <output className="ui-muted">{notice}</output>}
      {doc.data && <DocHistory key={doc.data.id} docId={doc.data.id} />}
    </section>
  );
}

/** One index row, linking to its section. */
function IndexRow({ anchor, label, meta }: { anchor: string; label: string; meta: ReactNode }) {
  const { hash } = useLocation();
  return (
    <li>
      <Link to={`#${anchor}`} aria-current={hash === `#${anchor}` ? 'location' : undefined}>
        <span>{label}</span>
        <small className="ui-muted">{meta}</small>
      </Link>
    </li>
  );
}

/** A portable doc's index row: its revision and age. */
function IndexLink({ buddyId, kind }: { buddyId: string; kind: PortableKind }) {
  const doc = usePolledFetch(wire(readUrl(buddyId, kind, PORTABLE), DocSchema.nullable()), 0);
  const meta = doc.data ? `r${doc.data.revision} · ${updatedAgo(doc.data)}` : '—';
  return <IndexRow anchor={kind} label={PORTABLE_DOC[kind].label} meta={meta} />;
}

function MemoryIndex({ buddyId, shared }: { buddyId: string; shared: readonly Doc[] | null }) {
  return (
    <nav className="buddy-memory__index" aria-label="Memory docs">
      <ol>
        {PORTABLE_KINDS.map((kind) => (
          <IndexLink key={kind} buddyId={buddyId} kind={kind} />
        ))}
        <IndexRow anchor="shared" label="Shared docs" meta={shared ? shared.length : '—'} />
      </ol>
    </nav>
  );
}

export function DocCard({ buddyId, doc }: { buddyId: string; doc: Doc }) {
  const [open, setOpen] = useState(false);
  return (
    <details
      className="buddy-work-disclosure"
      onToggle={(event) => setOpen(event.currentTarget.open)}
    >
      <summary>
        <strong>{doc.name}</strong>
        <span>
          {SCOPE_LABEL[doc.scope.kind]} · Revision {doc.revision} · updated {updatedAgo(doc)}
        </span>
      </summary>
      {open && (
        <BuddyDoc
          buddyId={buddyId}
          kind={doc.kind}
          address={addressOf(doc)}
          label={doc.name}
          hint={`${SCOPE_LABEL[doc.scope.kind]} doc.`}
        />
      )}
    </details>
  );
}

/** A first write: a shared doc for this Buddy or its whole workspace. */
function NewDocForm({ buddyId, workspaceId }: { buddyId: string; workspaceId: string }) {
  const [shareWith, setShareWith] = useState<'buddy' | 'workspace'>('buddy');
  const [name, setName] = useState('');
  const [content, setContent] = useState('');
  const action = useBuddyAction(async () => {});
  const scope: DocAddress =
    shareWith === 'workspace'
      ? { scope: 'workspace', scopeId: workspaceId, name: name.trim() }
      : { scope: 'buddy', name: name.trim() };
  return (
    <form
      className="buddy-panel__form"
      aria-label="New doc"
      onSubmit={(event) => {
        event.preventDefault();
        void action
          .run('create', () =>
            buddyWrite(
              'doc.write',
              { buddyId, kind: 'shared' },
              {
                ...scope,
                content,
                baseRevision: 0,
                reason: 'Created by the owner',
              }
            )
          )
          .then((ok) => {
            if (!ok) return;
            setName('');
            setContent('');
          });
      }}
    >
      <label>
        Shared with
        <select
          value={shareWith}
          onChange={(event) => setShareWith(event.target.value as typeof shareWith)}
        >
          <option value="buddy">This Buddy</option>
          <option value="workspace">The workspace</option>
        </select>
      </label>
      <label>
        Name
        <input value={name} onChange={(event) => setName(event.target.value)} />
      </label>
      <textarea
        aria-label="New doc content"
        rows={4}
        maxLength={DOC_MAX_CHARACTERS}
        value={content}
        onChange={(event) => setContent(event.target.value)}
      />
      <button type="submit" disabled={action.busy || !name.trim()}>
        Create
      </button>
      <ActionError state={action.state} />
    </form>
  );
}

/** Shared docs (named, any scope): each opens into its reading view. */
function SharedDocs({
  buddyId,
  workspaceId,
  docs,
}: {
  buddyId: string;
  workspaceId: string;
  docs: UsePolledFetchResult<Doc[]>;
}) {
  return (
    <section id="shared" className="buddy-memory__doc" aria-label="Shared docs">
      <header className="buddy-memory__head ui-row">
        <h3>Shared docs</h3>
      </header>
      {docs.kind === 'failed' && <Alert>{docs.error.message}</Alert>}
      {docs.data?.length === 0 && <p className="buddy-panel__empty">None yet.</p>}
      {docs.data && docs.data.length > 0 && (
        <div>
          {docs.data.map((doc) => (
            <DocCard key={doc.id} buddyId={buddyId} doc={doc} />
          ))}
        </div>
      )}
      <details className="buddy-memory__disclosure">
        <summary>New shared doc</summary>
        <NewDocForm key={buddyId} buddyId={buddyId} workspaceId={workspaceId} />
      </details>
    </section>
  );
}

/** One receipt in a line: what the last review or refine did. */
function reviewSummary(review: MemoryReview): string {
  const what = review.mode === 'refine' ? 'Refine' : 'Review';
  switch (review.status) {
    case 'complete':
      if (review.mode === 'refine' && review.characters) {
        const { before, after } = review.characters.longTerm;
        return `${what} by ${review.model}: long-term ${before} to ${after} characters from ${review.evicted.length} evicted entries${review.trigger ? ` (${review.trigger})` : ''}.`;
      }
      return `${what} by ${review.model}: ${review.writes.working} working, ${review.writes.longTerm} long-term revisions${review.evicted.length ? `, ${review.evicted.length} entries evicted` : ''}.`;
    case 'failed':
      return `${what} failed: ${review.error ?? 'no reviewer read the memory'}`;
    case 'skipped':
      return `${what} skipped: ${review.error ?? 'nothing to review'}`;
    case 'interrupted':
      return `${what} interrupted: ${review.error ?? 'the server stopped during it'}`;
  }
}

/** What a refine did with the entries working memory evicted: kept, let go, and which they were. */
function RefineDetail({ review }: { review: MemoryReview }) {
  const lists: [string, string[]][] = [
    ['Evicted from working', review.evicted],
    ['Promoted to long-term', review.promoted],
    ['Discarded', review.discarded],
  ];
  return (
    <details className="buddy-memory__disclosure">
      <summary>Last refine: evicted, promoted and discarded entries</summary>
      {lists.map(([title, items]) => (
        <div key={title}>
          <strong>
            {title} ({items.length})
          </strong>
          {items.length > 0 && (
            <ul>
              {[...new Set(items)].map((item) => (
                <li key={item}>{item}</li>
              ))}
            </ul>
          )}
        </div>
      ))}
    </details>
  );
}

/**
 * The last memory review, and the owner's refine: working memory is a FIFO that evicts its oldest
 * entries; the refine promotes what is durable from them into long-term memory and compresses it.
 * Earlier text stays in History.
 */
function MemoryUpkeep({ buddyId }: { buddyId: string }) {
  const reviews = usePolledFetch<MemoryReviewList>(
    `/api/buddies/${encodeURIComponent(buddyId)}/memory-reviews?limit=10`,
    15_000
  );
  const action = useBuddyAction(reviews.refetch);
  const [started, setStarted] = useState(false);
  const last = reviews.data?.reviews[0];
  const lastRefine = reviews.data?.reviews.find(
    (r) => r.mode === 'refine' && r.status === 'complete'
  );
  // Offered only once the server says it can run one (a copied store executes nothing).
  const refused = reviews.data ? reviews.data.refineRefused : 'Loading…';
  return (
    <section className="buddy-memory__meta ui-inline-row ui-muted" aria-label="Memory upkeep">
      {last ? (
        <span>
          <Ago at={last.at} /> {reviewSummary(last)}
        </span>
      ) : (
        <span>No memory review yet.</span>
      )}
      <button
        type="button"
        disabled={action.busy || refused !== null}
        title={refused ?? 'Refine long-term memory from the entries working memory evicted'}
        onClick={() =>
          void action
            .run('refine', () => buddyWrite('memory.refine', {}, { buddyId }))
            .then(setStarted)
        }
      >
        Refine memory
      </button>
      {started && <span role="status">Refine started; it reports here when done.</span>}
      <ActionError state={action.state} />
      {lastRefine && <RefineDetail review={lastRefine} />}
    </section>
  );
}

/** A portable doc (soul, working or long-term memory). Key it by Buddy and kind. */
const PortableDoc = ({ buddyId, kind }: { buddyId: string; kind: PortableKind }) => (
  <BuddyDoc
    buddyId={buddyId}
    kind={kind}
    address={PORTABLE}
    {...PORTABLE_DOC[kind]}
    anchor={kind}
  />
);

/**
 * The Buddy's portable docs (soul, working and long-term memory), then its shared docs,
 * behind a compact index. Every doc reads first and keeps its revision history.
 * Detailed notes are agent_notes/*.md files in the workspace.
 */
export function BuddyMemory({ buddyId, workspaceId }: { buddyId: string; workspaceId: string }) {
  const shared = usePolledFetch(wire(`${docUrl(buddyId, 'shared')}?all=1`, z.array(DocSchema)), 0);
  return (
    <section className="buddy-memory" aria-label="Memory">
      <MemoryIndex buddyId={buddyId} shared={shared.data} />
      <MemoryUpkeep key={buddyId} buddyId={buddyId} />
      <div className="buddy-memory__docs">
        {PORTABLE_KINDS.map((kind) => (
          <PortableDoc key={`${buddyId}:${kind}`} buddyId={buddyId} kind={kind} />
        ))}
        <SharedDocs buddyId={buddyId} workspaceId={workspaceId} docs={shared} />
      </div>
    </section>
  );
}

/** A focused memory tab: the one doc, read first, with its history. */
export function BuddyMemoryDoc({
  buddyId,
  kind,
}: {
  buddyId: string;
  kind: 'working' | 'long_term';
}) {
  return (
    <section className="buddy-memory buddy-memory--single" aria-label={PORTABLE_DOC[kind].label}>
      <div className="buddy-memory__docs">
        <PortableDoc key={`${buddyId}:${kind}`} buddyId={buddyId} kind={kind} />
      </div>
    </section>
  );
}
