import {
  type ConversationConfig,
  type ConversationDetail,
  DirectChainSchema,
} from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { type ReactNode, type RefObject, useEffect, useRef, useState } from 'react';
import { Link } from 'react-router-dom';
import {
  interruptAndSend,
  loadEarlierMessages,
  queueMessage,
  readConversation,
  retryConversationDetails,
  setConversationDone,
} from '../../atoms/actions';
import { setConversationConfig } from '../../atoms/commands';
import {
  baseOf,
  commandFor,
  detailOf,
  groupsFamily,
  messagesOf,
  queueOf,
  rowFamily,
  streamFamily,
  transcriptFamily,
} from '../../atoms/conversations';
import { useConversationBodies } from '../../hooks/useConversationBodies';
import { useConversationDraft } from '../../hooks/useConversationDraft';
import { uploadFilesWithDrainRetry } from '../../hooks/usePendingAttachments';
import { usePolledFetch, wire } from '../../hooks/usePolledFetch';
import { useProviderCatalog } from '../../hooks/useProviderCatalog';
import { TypingDots } from '../../ui/TypingDots';
import { rowBuddy } from '../../utils/conversation-row';
import { ConfigOverlay } from '../../views/config/ConfigOverlay';
import { modelSummary } from '../../views/config/config-options';
import { buddyWrite, errorText } from './api';
import { BuddyAbout } from './BuddyAboutCard';
import { BuddySigil } from './BuddySigil';
import type { OpenDm } from './ChannelAuthor';
import { AttachButton, ComposerHint, type ComposerSubmit, useAutosize } from './ChannelComposer';
import { ChannelHistory, ChannelLoader } from './ChannelLoader';
import { ChannelMarkdown } from './ChannelMarkdown';
import { dayRow } from './ChannelRows';
import { CopyLinkButton } from './CopyLinkButton';
import {
  type OlderEdge,
  type WorkspaceDirectory,
  clockTime,
  useFollowBottom,
} from './channel-data';
import { type DmRow, dmRows, lastOwnerText, startFailureText, tailRows } from './channel-dm';
import { channelLinkPath } from './channel-link';
import { mediaMarkdown } from './channel-text';
import { HarnessPicker } from './HarnessPicker';
import { ReplyStatus } from './ReplyStatus';
import './ChannelComposer.css';
import './ChannelDm.css';

// A Buddy DM inside Channels (493c1c7), drawn as a thread with a channel-style composer. It is
// still the Buddy's ongoing owner conversation: "New chat" starts the next generation, earlier
// ones stay above a divider, and a failed turn offers a retry here or on another harness.
// Desktop and phone differ only in the pane's class names; the rows are the channel transcript's.
export type DmFrame = 'desktop' | 'mobile';

// Pattern: table-driven (docs/patterns.md#table-driven)
const FRAMES = {
  desktop: {
    pane: 'channel-browser-pane ui-stack',
    header: 'channel-browser-pane-header ui-row',
    heading: 'channel-browser-pane-title',
    scroll: 'channel-browser-scroll ui-stack',
    error: 'channel-browser-error',
    note: 'channel-dm-replying channel-browser-replying ui-row ui-muted',
  },
  mobile: {
    pane: 'mobile-channel ui-stack',
    header: 'mobile-channel-header ui-row',
    heading: 'mobile-channel-header__heading',
    scroll: 'mobile-channel__scroll',
    error: 'mobile-channel__error',
    note: 'mobile-channel__replying channel-browser-replying ui-inline-row ui-muted',
  },
} as const;

// Fix guard: an open drew every generation's whole history (2026-10-05: 331 rows, 0.7-1.2 s of
// long tasks per open). The open chat draws its newest DM_ROW_WINDOW rows and reveals more on
// scroll-up; earlier chats load only on "Show earlier chats". Guard: channel-dm.test.tsx.
const DM_ROW_WINDOW = 40;
const CONTINUATION = 'channel-browser-message channel-browser-message--continuation';
const MORE_ROWS: OlderEdge = { kind: 'more' };

export const directChainUrl = (buddyId: string) =>
  `/api/buddies/${encodeURIComponent(buddyId)}/direct/chain`;
/** GET /api/buddies/:buddyId/direct/chain: live DM generations, oldest first. */
export const directChainResource = (buddyId: string) =>
  wire(directChainUrl(buddyId), DirectChainSchema);

// Fix guard: marking the visible DM done before its replacement arrived collapsed the channel
// while creation was pending (channel-dm.test.tsx); ChannelDm hides older ones once it arrives.
export const startNewDirectChat = async (
  buddyId: string,
  input: { config: ConversationConfig; message?: string }
) => (await buddyWrite('direct.new', { buddyId }, input)).conversationId;

// The header's model pick is the Buddy's default: new @mention seats start from the profile
// (channels.ts profileConfig), so a pick that only changed this DM would be forgotten there.
const saveBuddyDefault = (buddyId: string, { provider, model, reasoning }: ConversationConfig) =>
  buddyWrite(
    'buddy.update',
    { buddyId },
    {
      provider,
      model: model.mode === 'explicit' ? model.modelId : null,
      reasoningEffort: reasoning.mode === 'explicit' ? reasoning.effort : null,
    }
  );

type Buddy = { buddyId: string; name: string; role: string; linkPath: string };

const DM_ROW_GRACE_MS = 5_000;
/** When each DM id was first seen missing from a loaded list; module scope so remounts keep it. */
const dmMissingSince = new Map<string, number>();
const markMissing = (conversationId: string): number => {
  const since = dmMissingSince.get(conversationId) ?? Date.now();
  dmMissingSince.set(conversationId, since);
  return since;
};

/** Buddy DMs and Builder setup chats both open inside Channels, on either shell. */
export function ChannelDmRoute(props: {
  conversationId: string;
  /** Whether the client holds the conversation (desktop waits for it). */
  available: boolean;
  directory: WorkspaceDirectory;
  frame: DmFrame;
  /** The phone's Back; the desktop pane has the rail instead. */
  backTo: string | null;
  onConversation: OpenDm;
  /** The phone wraps the composer in its fullscreen frame. */
  composeShell(composer: ReactNode, title: string): ReactNode;
  /** A conversation that is neither a DM nor a Builder chat. */
  other: ReactNode;
}) {
  const { conversationId, directory } = props;
  const row = useAtomValue(rowFamily(conversationId));
  const bodies = useConversationBodies(conversationId);
  const buddy = rowBuddy(row);
  // Fix-guard: an id absent from a fully loaded list (a channel id in ?dm=, a deleted chat)
  // spun on "Opening DM…" forever. But a DM created over HTTP (builder.open, a new direct chat)
  // is navigated to before its row patch arrives on the socket, so "not found" waits out a grace
  // instead of flashing a role=alert on every create. `bodies.missingStatus` owns list/pagination/
  // retry gating. Guard: channel-dm.test.tsx.
  const missing = row === null && bodies.missingStatus === 'not-found';
  const missingSince = missing ? markMissing(conversationId) : null;
  const [, wake] = useState(0);
  useEffect(() => {
    if (missingSince === null) return;
    const left = missingSince + DM_ROW_GRACE_MS - Date.now();
    if (left <= 0) return;
    const timer = setTimeout(() => wake((n) => n + 1), left);
    return () => clearTimeout(timer);
  }, [missingSince]);
  if (row === null && bodies.missingStatus === 'retry') {
    return (
      <div className="empty-state ui-muted" role="alert">
        <p>{bodies.error}</p>
        <button
          type="button"
          className="channel-inline-action"
          onClick={() => void retryConversationDetails(conversationId)}
        >
          Retry
        </button>
        {props.backTo !== null && <Link to={props.backTo}>Back</Link>}
      </div>
    );
  }
  if (missingSince !== null && Date.now() - missingSince >= DM_ROW_GRACE_MS) {
    return (
      <div className="empty-state ui-muted" role="alert">
        <p>Conversation not found.</p>
        {props.backTo !== null && <Link to={props.backTo}>Back</Link>}
      </div>
    );
  }
  if (!props.available || row === null) return <ChannelLoader label="Opening DM…" />;
  // Pattern: fix-guards (docs/patterns.md#fix-guards)
  // Builder was routed to the legacy chat on both shells. It shares DM history and composition
  // without a Buddy's chain or defaults (`buddy: null`). Guard: channel-dm.test.tsx.
  if (row.kind.t === 'builder') return <ChannelDm {...props} bodies={bodies} buddy={null} />;
  if (buddy === null) return props.other;
  const member = directory.activeMembers.find((entry) => entry.id === buddy.buddyId);
  const linkPath = channelLinkPath(directory.workspaceId, { kind: 'dm', conversationId });
  return (
    <ChannelDm
      {...props}
      bodies={bodies}
      buddy={{
        buddyId: buddy.buddyId,
        name: member?.name ?? 'Buddy',
        role: member?.role ?? 'Direct message',
        linkPath,
      }}
    />
  );
}

function ChannelDm({
  conversationId,
  directory,
  frame,
  backTo,
  onConversation,
  composeShell,
  bodies,
  buddy,
}: Parameters<typeof ChannelDmRoute>[0] & {
  bodies: ReturnType<typeof useConversationBodies>;
  buddy: Buddy | null;
}) {
  const f = FRAMES[frame];
  const mobile = frame === 'mobile';
  const name = buddy?.name ?? 'Buddy Builder';
  const row = useAtomValue(rowFamily(conversationId));
  const transcript = useAtomValue(transcriptFamily(conversationId));
  const groups = useAtomValue(groupsFamily(conversationId));
  const command = useAtomValue(commandFor(conversationId)).config;
  const { catalog } = useProviderCatalog();
  const [modelOpen, setModelOpen] = useState(false);
  const [limit, setLimit] = useState(DM_ROW_WINDOW);
  const [earlierShown, setEarlierShown] = useState(false);
  // A pick on another harness cannot change this chat (a started session keeps its provider), so
  // it waits here until "New convo" confirms it.
  const [harnessDraft, setHarnessDraft] = useState<ConversationConfig | null>(null);
  const [defaultError, setDefaultError] = useState<string | null>(null);
  const messages = messagesOf(transcript);
  const queue = queueOf(transcript);
  // `limit` is in the count so a revealed page restores the held scroll position (hold()).
  const follow = useFollowBottom(messages.length + queue.length + limit, groups, null);
  const chain = usePolledFetch(buddy && directChainResource(buddy.buddyId), 15_000);
  const generations = chain.data?.generations ?? [conversationId];
  const latest = generations.at(-1) ?? conversationId;
  useEffect(() => {
    // Fix guard: wait for the new row before hiding older sidebar generations; marking them
    // during the POST collapsed the DM while the new row was still pending.
    if (row === null || latest !== conversationId || chain.data === null) return;
    for (const id of chain.data.generations.slice(0, -1))
      if (readConversation(id)?.done === false) setConversationDone(id, true);
  }, [row, latest, conversationId, chain.data]);
  // An earlier generation shows alone, with a way to the latest. The latest shows alone too until
  // "Show earlier chats" mounts (and so loads) the ones before it.
  const timeline = latest === conversationId ? generations : [conversationId];
  const firstShown = earlierShown ? 0 : timeline.length - 1;
  const detail = detailOf(transcript);
  const config = detail?.config.config ?? null;
  const summary = config ? modelSummary(config, catalog, true) : null;
  const saving = command?.state.tag === 'sent';
  const retryText = lastOwnerText(messages);
  const newChat = async (
    buddyId: string,
    input: { config: ConversationConfig; message?: string }
  ) => {
    const next = await startNewDirectChat(buddyId, input);
    await chain.refetch();
    follow.pin();
    onConversation(next);
  };
  const closeModel = () => {
    setModelOpen(false);
    setHarnessDraft(null);
    setDefaultError(null);
  };
  const pickModel = (next: ConversationConfig) => {
    if (!detail || config === null) return;
    setDefaultError(null);
    const otherHarness = buddy !== null && next.provider !== config.provider;
    setHarnessDraft(otherHarness ? next : null);
    if (otherHarness) return;
    const patch = { kind: 'replace', config: next } as const;
    setConversationConfig({ conversationId, expectedRevision: detail.config.revision, patch });
    if (buddy)
      saveBuddyDefault(buddy.buddyId, next).catch((cause: unknown) =>
        setDefaultError(errorText(cause))
      );
  };
  const note = (tone: 'info' | 'error', text: string | null | false) =>
    text ? [{ tone, text }] : [];
  const link = buddy && (
    <CopyLinkButton
      className="channel-browser-header-action"
      path={buddy.linkPath}
      label="Copy link to DM"
    />
  );
  const actions = (
    <>
      {buddy && latest === conversationId && messages.length + queue.length > 0 && config && (
        <button
          type="button"
          className="channel-inline-action"
          title={`Start a fresh chat with ${name} to save token cost. Saved Buddy memories carry forward; this chat remains above it.`}
          onClick={() => void newChat(buddy.buddyId, { config })}
        >
          Refresh context
        </button>
      )}
      <button
        type="button"
        className="channel-dm-model channel-inline-action ui-truncate"
        title={
          buddy ? 'Set the default model for this DM and every @mention of this Buddy' : undefined
        }
        aria-label={
          buddy ? `Default model for ${name}: ${summary ?? 'loading'}` : 'Buddy Builder model'
        }
        aria-haspopup="dialog"
        aria-expanded={modelOpen}
        disabled={config === null}
        onClick={() => setModelOpen(true)}
      >
        Model: {summary ?? 'Loading'}
        {saving && buddy ? ' …' : ''} ▾
      </button>
    </>
  );
  return (
    <section
      className={f.pane}
      aria-label={buddy ? `Direct message with ${name}` : 'Buddy Builder conversation'}
    >
      <header className={f.header} style={mobile ? { flexWrap: 'wrap' } : undefined}>
        {backTo !== null && (
          <Link className="mobile-channel-header__back" to={backTo} aria-label="Back">
            ‹
          </Link>
        )}
        <div className={f.heading} style={mobile ? { flex: 1 } : undefined}>
          {mobile ? <h1 className="ui-truncate">{name}</h1> : <h2>{name}</h2>}
        </div>
        {buddy && (
          <BuddyAbout
            buddyId={buddy.buddyId}
            name={name}
            role={buddy.role}
            facts={summary ? [summary] : []}
          />
        )}
        {mobile && link}
        {mobile ? (
          <div className="mobile-channel-header__dm-actions ui-row">{actions}</div>
        ) : (
          actions
        )}
        {!mobile && link}
      </header>
      {modelOpen && (
        <ConfigOverlay
          presentation={mobile ? 'sheet' : 'popover'}
          value={harnessDraft ?? config}
          onClose={closeModel}
          onChange={pickModel}
          holdOpen={harnessDraft !== null}
          picker={{
            disabled: saving,
            // A setup chat cannot change harness once it has started.
            providerDisabled: buddy ? undefined : (row?.messageCount ?? 0) > 0,
            defaults: 'inline',
            providerFilter: (id) =>
              catalog?.providers.some((p) => p.id === id && p.supportsRequiredMcp) ?? false,
          }}
          notes={[
            ...note(
              'info',
              buddy !== null &&
                'This is the default model for this DM and every @mention of this Buddy.'
            ),
            ...note(
              'info',
              harnessDraft !== null &&
                'Changing the harness clears this chat’s context and starts a new convo. Saved Buddy memory persists.'
            ),
            ...note('info', buddy !== null && saving && 'Saving…'),
            ...note('error', command?.state.tag === 'rejected' && command.state.message),
            ...note('error', defaultError),
          ]}
          actions={
            buddy &&
            harnessDraft && (
              <button
                type="button"
                className="channel-composer-model-done"
                onClick={() =>
                  saveBuddyDefault(buddy.buddyId, harnessDraft)
                    .then(() => newChat(buddy.buddyId, { config: harnessDraft }))
                    .then(closeModel, (cause: unknown) => setDefaultError(errorText(cause)))
                }
              >
                New convo
              </button>
            )
          }
        />
      )}
      <div className={f.scroll} ref={follow.scrollRef} onScroll={follow.onScroll}>
        {bodies.error && (
          <p className={f.error} role="alert">
            {bodies.error}
          </p>
        )}
        <div className="channel-dm-timeline" ref={follow.contentRef}>
          {timeline.slice(firstShown).map((id, index) => (
            <DmGeneration
              key={id}
              conversationId={id}
              previousId={firstShown + index > 0 ? timeline[firstShown + index - 1] : null}
              shared={{ f, name, directory, scrollRef: follow.scrollRef }}
              limit={id === conversationId ? limit : Number.POSITIVE_INFINITY}
              onReachTop={() => {
                follow.hold();
                setLimit((n) => n + DM_ROW_WINDOW);
              }}
              top={
                firstShown > 0 && (
                  <button
                    type="button"
                    className="channel-inline-action"
                    onClick={() => setEarlierShown(true)}
                  >
                    Show {firstShown} earlier {firstShown === 1 ? 'chat' : 'chats'}
                  </button>
                )
              }
              onRetryWithModel={
                buddy && id === conversationId && retryText !== null
                  ? (next) => newChat(buddy.buddyId, { config: next, message: retryText })
                  : undefined
              }
            />
          ))}
        </div>
        {latest !== conversationId && (
          <button
            type="button"
            className="channel-inline-action"
            onClick={() => onConversation(latest)}
          >
            Latest chat
          </button>
        )}
      </div>
      {composeShell(
        <DmComposer
          conversationId={conversationId}
          placeholder={buddy ? `Message ${name}` : 'Describe the Buddy or team you need'}
          submit={mobile ? 'button' : 'enter'}
          ready={row !== null}
          running={row !== null && row.run !== 'idle'}
          onSent={follow.pin}
        />,
        name
      )}
    </section>
  );
}

type Shared = {
  f: (typeof FRAMES)[DmFrame];
  name: string;
  directory: WorkspaceDirectory;
  scrollRef: RefObject<HTMLDivElement | null>;
};

function DmGeneration({
  conversationId,
  previousId,
  shared: { f, name, directory, scrollRef },
  limit,
  onReachTop,
  top,
  onRetryWithModel,
}: {
  conversationId: string;
  /** The generation before this one; null for the first, which has no divider. */
  previousId: string | null;
  shared: Shared;
  /** Rows drawn from the end; Infinity draws every row. */
  limit: number;
  onReachTop(): void;
  /** Drawn above the rows once none are held back. */
  top: ReactNode;
  onRetryWithModel?(config: ConversationConfig): Promise<unknown>;
}) {
  useConversationBodies(conversationId);
  const groups = useAtomValue(groupsFamily(conversationId));
  const transcript = useAtomValue(transcriptFamily(conversationId));
  const stream = useAtomValue(streamFamily(conversationId));
  const generation = useAtomValue(rowFamily(conversationId));
  const { catalog } = useProviderCatalog();
  const detail = detailOf(transcript);
  const config = detail?.config.config ?? null;
  // The previous generation's detail alone (~1 KB): its config names the divider's harness change
  // without loading that chat's whole history.
  const before = usePolledFetch<ConversationDetail>(
    previousId && `/api/conversations/${encodeURIComponent(previousId)}`,
    0
  ).data?.config.config;
  const summary = (c: ConversationConfig) => modelSummary(c, catalog, true);
  const changedTo =
    config && before && (config.provider !== before.provider || summary(config) !== summary(before))
      ? `${config.provider} · ${summary(config)}`
      : null;
  const cause = detail?.latestAttempt?.terminalCause;
  const pending = generation !== null && generation.run !== 'idle';
  const rows = dmRows(
    groups,
    queueOf(transcript),
    previousId !== null && generation
      ? {
          at: new Date(generation.createdAt),
          label: changedTo
            ? `New chat · harness and model changed to ${changedTo}`
            : 'Context refreshed · New chat',
        }
      : undefined,
    config && cause === 'spawn_failed'
      ? startFailureText(config.provider)
      : cause === 'out_of_tokens'
        ? 'This harness is out of tokens. Retry or choose another harness.'
        : cause === 'provider_error'
          ? 'The provider could not complete this reply.'
          : undefined,
    pending
  );
  const retryText = lastOwnerText(messagesOf(transcript));
  const shown = tailRows(rows, limit);
  const olderOnServer = baseOf(transcript) > 0;
  const last = rows.at(-1);
  const markdown = (row: Extract<DmRow, { body: unknown }>) => (
    <ChannelMarkdown body={row.body} buddyNames={directory.buddyNames} tasks={directory.taskById} />
  );
  const view = (row: DmRow) => {
    switch (row.kind) {
      case 'day':
        return dayRow(row.key, row.label);
      case 'notice':
        return (
          <li key={row.key} className="channel-dm-notice">
            {row.label}
          </li>
        );
      case 'failure':
        return (
          <li key={row.key} className={CONTINUATION}>
            <div className="channel-browser-message-content">
              <ReplyStatus
                message={row.label}
                pending={row.retrying}
                retry={
                  row === last && retryText !== null
                    ? () => queueMessage(conversationId, retryText)
                    : undefined
                }
              >
                {row === last && config && onRetryWithModel && (
                  <HarnessPicker
                    label="Retry with model…"
                    note="Choose another harness to retry your last message in a new chat. Saved Buddy memory carries forward."
                    confirm="Retry"
                    seed={null}
                    excluded={config.provider}
                    buddy
                    placement="above"
                    onConfirm={onRetryWithModel}
                  />
                )}
              </ReplyStatus>
            </div>
          </li>
        );
      case 'lead': {
        const author = row.author === 'buddy' ? name : 'You';
        return (
          <li key={row.key} className="channel-browser-message channel-browser-message--lead">
            <BuddySigil className="channel-browser-avatar" name={author} />
            <div className="channel-browser-message-content">
              <div className="channel-browser-message-heading">
                <span className="channel-browser-author">{author}</span>
                <time dateTime={row.at}>{clockTime(row.at)}</time>
              </div>
              {markdown(row)}
            </div>
          </li>
        );
      }
      case 'continuation':
        return (
          <li key={row.key} className={CONTINUATION}>
            <div className="channel-browser-message-content">{markdown(row)}</div>
          </li>
        );
    }
  };
  return (
    <>
      {shown.length < rows.length ? (
        // Keyed by the window so each revealed page observes the sentinel afresh.
        <ChannelHistory
          key={shown.length}
          edge={MORE_ROWS}
          scrollRef={scrollRef}
          onReach={onReachTop}
        />
      ) : olderOnServer ? (
        // Newest page first: the rows we hold are all drawn, and older ones are still on the
        // server. Reaching the top fetches the page before them (onReachTop holds the scroll).
        <ChannelHistory
          key={`earlier-${baseOf(transcript)}`}
          edge={MORE_ROWS}
          scrollRef={scrollRef}
          onReach={() => {
            onReachTop();
            void loadEarlierMessages(conversationId);
          }}
        />
      ) : (
        top
      )}
      {rows.length === 0 && previousId === null ? (
        <p className={f.note}>Send a message to start the conversation.</p>
      ) : (
        <ol className="channel-browser-messages">{shown.map(view)}</ol>
      )}
      {pending &&
        stream.length === 0 &&
        !rows.some((row) => row.kind === 'failure' && row.retrying) && (
          <p className={f.note}>
            <TypingDots />
            <span>{name} is replying…</span>
          </p>
        )}
    </>
  );
}

// The thread's chat box, sending into the DM conversation instead of posting to a channel. Same
// field, attach and Send; attachments land as the image markdown a post uses.
function DmComposer(props: {
  conversationId: string;
  placeholder: string;
  submit: ComposerSubmit;
  ready: boolean;
  running: boolean;
  onSent(): void;
}) {
  const { conversationId, placeholder, running } = props;
  const [text, setText] = useState('');
  const [uploading, setUploading] = useState(0);
  const [problem, setProblem] = useState<string | null>(null);
  const textareaRef = useRef<HTMLTextAreaElement>(null);
  const draft = useConversationDraft({
    conversationId,
    textareaRef,
    controlled: true,
    autoFocus: false,
    maxHeight: 240,
    onDraftLoaded: setText,
  });
  useAutosize(textareaRef, text);
  const change = (next: string) => {
    setText(next);
    draft.setDraft(next);
  };
  const upload = (files: File[]) => {
    if (files.length === 0) return;
    setProblem(null);
    setUploading((count) => count + 1);
    uploadFilesWithDrainRetry(conversationId, files)
      .then((result) => {
        const media = result.files.map(mediaMarkdown).join('\n');
        change(text.trim() ? `${text}\n${media}` : media);
      })
      .catch((cause: unknown) => setProblem(errorText(cause)))
      .finally(() => setUploading((count) => count - 1));
  };
  const blocked = !props.ready || uploading > 0 || text.trim().length === 0;
  const send = (mode: 'queue' | 'interrupt') => {
    if (blocked) return;
    const body = text.trim();
    draft.clear();
    setText('');
    setProblem(null);
    props.onSent();
    (mode === 'interrupt' ? interruptAndSend : queueMessage)(conversationId, body).catch(
      (cause: unknown) => {
        setProblem(errorText(cause));
        change(body);
      }
    );
  };
  const enter = props.submit === 'enter';
  return (
    <div className="channel-composer">
      <div className="channel-composer-field">
        <textarea
          ref={textareaRef}
          rows={1}
          value={text}
          placeholder={placeholder}
          aria-label={placeholder}
          onChange={(event) => change(event.target.value)}
          onPaste={(event) => {
            const files = [...event.clipboardData.files];
            if (files.length === 0) return;
            event.preventDefault();
            upload(files);
          }}
          onKeyDown={(event) => {
            const { nativeEvent, ctrlKey, metaKey, altKey, shiftKey, key } = event;
            if (!enter || nativeEvent.isComposing || ctrlKey || metaKey || altKey) return;
            // Preserve Shift+Enter for multiline drafts; queueing must not consume it.
            // Guard: channel-dm.test.tsx and the read-only DM keyboard browser check.
            if (key === 'Tab' && shiftKey) {
              if (blocked) return;
              event.preventDefault();
              send('queue');
            } else if (key === 'Enter' && !shiftKey) {
              event.preventDefault();
              send(running ? 'interrupt' : 'queue');
            }
          }}
        />
      </div>
      <div className="channel-composer-bar ui-row">
        <AttachButton
          label="Attach images or video"
          accept="image/png,image/jpeg,image/gif,image/webp,video/mp4,video/webm,video/quicktime"
          onFiles={upload}
        />
        <ComposerHint problem={problem} uploading={uploading} />
        {running && (
          <button
            type="button"
            className="channel-inline-action"
            onClick={() => send('queue')}
            disabled={blocked}
            title="Send after the current reply finishes"
          >
            {enter ? 'Queue · Shift+Tab' : 'Queue'}
          </button>
        )}
        <button
          type="button"
          className="channel-composer-send"
          onClick={() => send(running ? 'interrupt' : 'queue')}
          title={running ? 'Interrupt the current reply and send this message' : 'Send message'}
          disabled={blocked}
        >
          {running ? (enter ? 'Interrupt · Enter' : 'Interrupt') : 'Send'}
        </button>
      </div>
    </div>
  );
}
