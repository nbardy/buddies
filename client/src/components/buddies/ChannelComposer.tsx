import type { ConversationConfig, OwnerPostMentionConfig } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import {
  type ClipboardEvent,
  type MouseEvent,
  type ReactNode,
  type RefObject,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from 'react';
import { outboxDrop, outboxSending, outboxSent } from '../../atoms/channel-outbox';
import { emojiUsageAtom, recordEmojiUse } from '../../atoms/emoji-usage';
import { useConversationDraft } from '../../hooks/useConversationDraft';
import { useProviderCatalog } from '../../hooks/useProviderCatalog';
import { newId } from '../../utils/ids';
import { buddyUpload, buddyWrite, errorText } from './api';
import { BuddySigil } from './BuddySigil';
import { ChannelModelPicker } from './ChannelModelPicker';
import { useThreadSeats } from './channel-data';
import {
  type ChannelReference,
  type MentionChoice,
  type ThreadSeats,
  channelDraftId,
  choiceLabel,
  mediaMarkdown,
  mentionChoice,
  rankReferences,
} from './channel-text';
import {
  type DraftEdit,
  type DraftMark,
  activeTrigger,
  ambiguousNames,
  copyPayload,
  decodeChannelDraft,
  draftView,
  encodeChannelDraft,
  foreignMentions,
  inputEdit,
  mentionedBuddies,
  pastedBody,
  pickReference,
  rosterOf,
  sendBody,
  shownOffset,
  spliceDraft,
} from './composer-draft';
import { type EmojiChoice, activeEmojiQuery, rankEmoji } from './emoji-completion';
import type { Post, PostResult } from './types';
import './ChannelComposer.css';

const MAX_TEXTAREA_HEIGHT = 240;
const NO_CHOICES: ReadonlyMap<string, ConversationConfig> = new Map();
const NO_SEATS: ThreadSeats = { kind: 'loaded', seats: [] };

// submit: 'enter' (desktop: Enter sends, Shift+Enter breaks a line) or 'button' (touch: Return
// is a newline, as in Slack mobile; Send sends).
export type ComposerSubmit = 'enter' | 'button';

/** Fit the textarea to its text (re-measured on width changes: a long reply target can wrap). */
export function useAutosize(
  ref: RefObject<HTMLTextAreaElement | null>,
  text: string,
  placeholder = '',
  mirror?: RefObject<HTMLDivElement | null>
) {
  // biome-ignore lint/correctness/useExhaustiveDependencies: text and placeholder trigger re-measurement
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    const fit = () => {
      node.style.height = 'auto';
      node.style.height = `${Math.min(node.scrollHeight, MAX_TEXTAREA_HEIGHT)}px`;
      if (!node.value) node.scrollTop = 0;
      if (mirror?.current) mirror.current.scrollTop = node.scrollTop;
    };
    fit();
    let width = node.clientWidth;
    const observer = new ResizeObserver(() => {
      if (node.clientWidth === width) return;
      width = node.clientWidth;
      fit();
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, [text, placeholder]);
}

export function AttachButton(props: {
  label: string;
  accept?: string;
  onFiles(files: File[]): void;
}) {
  const input = useRef<HTMLInputElement>(null);
  return (
    <>
      <button
        type="button"
        className="channel-composer-attach"
        onClick={() => input.current?.click()}
        title={props.label}
        aria-label={props.label}
      >
        +
      </button>
      <input
        ref={input}
        type="file"
        accept={props.accept}
        multiple
        hidden
        onChange={(event) => {
          props.onFiles([...(event.target.files ?? [])]);
          event.target.value = '';
        }}
      />
    </>
  );
}

/** The bar's status line: a problem, then an upload in flight, then `children`. */
export function ComposerHint(props: {
  problem: string | null;
  uploading: number;
  children?: ReactNode;
}) {
  return (
    <span className="channel-composer-hint ui-truncate ui-muted">
      {props.problem ? (
        <span className="channel-composer-problem" role="alert">
          {props.problem}
        </span>
      ) : props.uploading > 0 ? (
        'Uploading…'
      ) : (
        props.children
      )}
    </span>
  );
}

/**
 * The owner's composer: posts as the owner. The @ menu fuzzy-finds Buddies (a pick is a mention,
 * which starts that Buddy's reply); pasted or dropped files upload into the channel at the caret.
 * Each mentioned Buddy gets a chip opening the harness/model picker for its reply, sent beside the
 * post (mentionConfigs) and kept as its seat in the thread (channels.ts); in a thread the chip
 * opens on the latest seat. Unsent text survives navigation through useConversationDraft, one
 * draft per channel and thread, stored as the post's Markdown (composer-draft.ts).
 */
export function ChannelComposer(
  props: (
    | { channelId: string; prepareDestination?: undefined }
    | {
        channelId: null;
        prepareDestination(): Promise<{ channelId: string; rootId: string }>;
        draftId: string;
      }
  ) & {
    draftId?: string;
    placeholder: string;
    /** The thread this composer replies in; null posts at the top level. */
    rootId: string | null;
    references: readonly ChannelReference[];
    /** Focus the textarea on mount: the desktop thread pane, opened by a Reply click. */
    autoFocus?: boolean;
    submit: ComposerSubmit;
    mentionPlacement?: 'above' | 'below';
    onPosted(result: PostResult): void;
    editPost?: Post;
    onCancel?(): void;
  }
) {
  const { channelId, placeholder, rootId, references, submit, onPosted, editPost, onCancel } =
    props;
  // The draft: the post body in its stored Markdown form. `view` is what the textarea shows.
  const [raw, setRaw] = useState(editPost?.body ?? '');
  const [saving, setSaving] = useState(false);
  const usage = useAtomValue(emojiUsageAtom);
  const [caret, setCaret] = useState(0);
  const [highlight, setHighlight] = useState(0);
  const [dismissedAt, setDismissedAt] = useState<number | null>(null);
  const [uploading, setUploading] = useState(0);
  const [problem, setProblem] = useState<string | null>(null);
  const [dragging, setDragging] = useState(false);
  const [choices, setChoices] = useState(NO_CHOICES);
  const [choosingFor, setChoosingFor] = useState<string | null>(null);
  const { catalog } = useProviderCatalog();
  const textareaRef = useRef<HTMLTextAreaElement>(null);
  const highlightRef = useRef<HTMLDivElement>(null);
  const roster = useMemo(() => rosterOf(references), [references]);
  const view = useMemo(() => draftView(raw, roster), [raw, roster]);
  const text = view.display;
  // The POST and an upload settle after later renders; they read the draft as it is then.
  const viewRef = useRef(view);
  viewRef.current = view;
  const draft = useConversationDraft({
    conversationId: editPost
      ? `edit-post:${editPost.id}`
      : (props.draftId ?? channelDraftId(channelId as string, rootId)),
    textareaRef,
    controlled: true,
    autoFocus: props.autoFocus ?? false,
    maxHeight: MAX_TEXTAREA_HEIGHT,
    onDraftLoaded: (stored) => {
      const restored =
        stored === '' && editPost ? { text: editPost.body } : decodeChannelDraft(stored);
      setRaw(restored.text);
      setChoices(new Map(restored.mentionConfigs?.map(({ buddyId, config }) => [buddyId, config])));
      setCaret(draftView(restored.text, roster).display.length);
    },
  });
  useAutosize(textareaRef, text, placeholder, highlightRef);

  const trigger = activeTrigger(view, caret);
  const emojiTrigger = trigger ? null : activeEmojiQuery(text, caret);
  const activeStart = trigger?.start ?? emojiTrigger?.start;
  const emojiQuery = emojiTrigger && emojiTrigger.start !== dismissedAt ? emojiTrigger.query : null;
  const emojiMatches = useMemo(
    () => (emojiQuery === null ? [] : rankEmoji(emojiQuery, usage)),
    [emojiQuery, usage]
  );
  const selectedEmoji = emojiMatches[Math.min(highlight, emojiMatches.length - 1)];
  const query = trigger !== null && trigger.start !== dismissedAt ? trigger.query : null;
  const matches = useMemo(
    () => (query === null ? [] : rankReferences(query, references)),
    [query, references]
  );
  const selected = matches[Math.min(highlight, matches.length - 1)];
  const mentions = useMemo(() => mentionedBuddies(view, references), [view, references]);
  // Lazy: a card's composer asks for seats only once the draft holds or is typing an @mention.
  const { seats, retry: retrySeats } = useThreadSeats(
    rootId,
    trigger !== null || mentions.length > 0
  );
  const ambiguous = useMemo(() => ambiguousNames(view, roster), [view, roster]);
  const foreign = useMemo(() => foreignMentions(view), [view]);
  // Pattern: one-definition (docs/patterns.md#one-definition)
  // A mention initializes the bottom picker from the thread, not an independent default.
  // Guard: explicit thread choice survives a failed attempt; desktop/phone model captures.
  const selections = mentions.map((buddy) => ({
    buddy,
    choice: mentionChoice(buddy, choices, rootId === null ? NO_SEATS : seats),
  }));
  const choosing = selections.find(({ buddy }) => buddy.id === choosingFor);
  // The model picker and the @ menu share the space above the composer.
  const showMentionPicker = query !== null && matches.length > 0 && !choosing;
  const showEmojiPicker = emojiMatches.length > 0 && !choosing;
  const optionCount = showEmojiPicker ? emojiMatches.length : matches.length;
  const blocked =
    saving ||
    uploading > 0 ||
    foreign.length > 0 ||
    selections.some(({ choice }) => choice.kind === 'loading');

  const saveDraft = (body: string, picks: ReadonlyMap<string, ConversationConfig>) =>
    draft.setDraft(
      encodeChannelDraft({
        text: body,
        mentionConfigs: [...picks].map(([buddyId, config]) => ({ buddyId, config })),
      })
    );
  const changeChoices = (next: ReadonlyMap<string, ConversationConfig>) => {
    setChoices(next);
    saveDraft(raw, next);
  };

  // Every change to the draft comes through here as a splice of the display text.
  const apply = (edit: DraftEdit) => {
    setRaw(edit.raw);
    saveDraft(edit.raw, choices);
    const shown = shownOffset(draftView(edit.raw, roster), edit.caret);
    setCaret(shown);
    setHighlight(0);
    setDismissedAt(null);
    // React's onSelect fires during the same keydown (Enter in the @ menu) with the DOM caret from
    // BEFORE the edit, and the menu stayed open after a pick. Re-assert the caret after the DOM.
    requestAnimationFrame(() => {
      const node = textareaRef.current;
      if (!node) return;
      node.setSelectionRange(shown, shown);
      setCaret(shown);
    });
  };
  const pick = (reference: ChannelReference) => {
    if (!trigger) return;
    apply(pickReference(view, trigger, reference));
    textareaRef.current?.focus();
  };
  const pickEmoji = (choice: EmojiChoice) => {
    if (!emojiTrigger) return;
    apply(spliceDraft(view, emojiTrigger.start, caret, `${choice.emoji} `));
    recordEmojiUse(choice.emoji);
    textareaRef.current?.focus();
  };
  const copySelection = (event: ClipboardEvent<HTMLTextAreaElement>, cut: boolean) => {
    const { selectionStart, selectionEnd } = event.currentTarget;
    if (selectionStart === selectionEnd) return;
    const payload = copyPayload(view, selectionStart, selectionEnd);
    event.clipboardData.setData('text/plain', payload.text);
    event.clipboardData.setData('text/html', payload.html);
    event.preventDefault();
    if (cut) apply(spliceDraft(view, selectionStart, selectionEnd, ''));
  };
  const upload = (files: readonly File[]) => {
    if (files.length === 0) return;
    setProblem(null);
    setUploading((count) => count + 1);
    const form = new FormData();
    for (const file of files) form.append('files', file);
    const uploaded =
      props.channelId === null
        ? props.prepareDestination().then(({ channelId }) => buddyUpload(channelId, form))
        : buddyUpload(props.channelId, form);
    void uploaded
      .then((result) => {
        const snippet = result.files.map(mediaMarkdown).join('\n');
        const current = viewRef.current;
        const at = textareaRef.current?.selectionStart ?? current.display.length;
        const before = current.display.slice(0, at);
        const spacer = before.length === 0 || /\s$/.test(before) ? '' : '\n';
        apply(spliceDraft(current, at, at, `${spacer}${snippet}\n`));
      })
      .catch((cause: unknown) => setProblem(errorText(cause)))
      .finally(() => setUploading((count) => count - 1));
  };
  const restore = (body: string, picks: ReadonlyMap<string, ConversationConfig>) => {
    setRaw(body);
    setCaret(draftView(body, roster).display.length);
    setChoices(picks);
  };

  // Optimistic: the post lands in the channel outbox and the composer clears the moment Send is
  // pressed (waiting for the POST made Send feel broken). A failed POST takes the post back out
  // and returns the text, unless the owner has already started a new message.
  const send = async () => {
    const body = sendBody(view, roster);
    if (!body || blocked) return;
    if (editPost) {
      setSaving(true);
      setProblem(null);
      void buddyWrite(
        'post.edit',
        { postId: editPost.id },
        { body, baseRevision: editPost.editRevision ?? 1 }
      )
        .then((post) => {
          draft.clear();
          onPosted({ post });
        })
        .catch((cause: unknown) => setProblem(errorText(cause)))
        .finally(() => setSaving(false));
      return;
    }
    const mentionConfigs = selections.flatMap(({ buddy, choice }): OwnerPostMentionConfig[] =>
      choice.kind === 'chosen' ? [{ buddyId: buddy.id, config: choice.config }] : []
    );
    const unsent = { raw: view.raw, choices };
    let target: { channelId: string; rootId: string | null } = { channelId: '', rootId };
    if (props.channelId === null) {
      setSaving(true);
      setProblem(null);
      try {
        target = await props.prepareDestination();
      } catch (cause) {
        setProblem(errorText(cause));
        return;
      } finally {
        setSaving(false);
      }
    } else target.channelId = props.channelId;
    const key = newId();
    const createdAt = new Date().toISOString();
    outboxSending({ kind: 'sending', key, ...target, body, createdAt });
    draft.clear();
    restore('', NO_CHOICES);
    setChoosingFor(null);
    setProblem(null);
    const reply = target.rootId === null ? {} : { replyToId: target.rootId };
    void buddyWrite(
      'channel.post',
      { channelId: target.channelId },
      { key, body, mentionConfigs, ...reply }
    )
      .then((result) => {
        outboxSent(key, result.post);
        onPosted(result);
      })
      .catch((cause: unknown) => {
        outboxDrop(new Set([key]));
        setProblem(errorText(cause));
        if (viewRef.current.raw.trim().length > 0) return;
        restore(unsent.raw, unsent.choices);
        saveDraft(unsent.raw, unsent.choices);
      });
  };

  const closeChoosing = () => {
    setChoosingFor(null);
    if (submit === 'enter') textareaRef.current?.focus();
  };
  // A mention is picked on mousedown, an emoji on click; neither takes focus from the field.
  const pickerItem = (key: string, chosen: boolean, index: number, body: ReactNode, on: object) => (
    <li key={key}>
      <button
        type="button"
        data-selected={chosen || undefined}
        {...on}
        onMouseEnter={() => setHighlight(index)}
      >
        {body}
      </button>
    </li>
  );

  return (
    <div
      className="channel-composer"
      data-mention-placement={props.mentionPlacement ?? 'above'}
      data-dragging={dragging || undefined}
      onDragOver={(event) => {
        if (!event.dataTransfer.types.includes('Files')) return;
        event.preventDefault();
        setDragging(true);
      }}
      onDragLeave={() => setDragging(false)}
      onDrop={(event) => {
        if (event.dataTransfer.files.length === 0) return;
        event.preventDefault();
        setDragging(false);
        upload([...event.dataTransfer.files]);
      }}
    >
      {choosing && (
        <ChannelModelPicker
          label={`Model for ${choosing.buddy.label}`}
          catalog={catalog}
          value={'config' in choosing.choice ? choosing.choice.config : null}
          onChange={(config) => changeChoices(new Map(choices).set(choosing.buddy.id, config))}
          onClose={closeChoosing}
          providerFilter={(id) =>
            catalog?.providers.some((p) => p.id === id && p.supportsRequiredMcp) ?? false
          }
          header={
            <div className="channel-composer-model-head ui-row ui-muted">
              <BuddySigil className="channel-composer-mention-sigil" name={choosing.buddy.label} />
              <div className="channel-composer-model-title ui-stack">
                <strong>Reply settings</strong>
                <span>{choosing.buddy.label}</span>
              </div>
            </div>
          }
          note={
            choosing.choice.kind === 'seat'
              ? 'Updates this thread’s current harness, model, and thinking level.'
              : 'Applies to future replies in this thread.'
          }
          actions={
            <>
              <button
                type="button"
                onClick={() => {
                  const next = new Map(choices);
                  next.delete(choosing.buddy.id);
                  changeChoices(next);
                }}
                disabled={choosing.choice.kind !== 'chosen'}
                aria-label="Discard this unsent model change"
              >
                Reset
              </button>
              <button type="button" className="channel-composer-model-done" onClick={closeChoosing}>
                Done
              </button>
            </>
          }
        />
      )}
      {showMentionPicker && (
        <ul className="channel-composer-picker" aria-label="Mention a Buddy">
          {matches.map((reference, index) =>
            pickerItem(
              `${reference.kind}:${reference.id}`,
              reference === selected,
              index,
              <>
                <BuddySigil className="channel-composer-picker-icon" name={reference.label} />
                <span className="channel-composer-picker-label ui-truncate">{reference.label}</span>
                <span className="channel-composer-picker-detail ui-truncate ui-muted">
                  {reference.detail}
                </span>
              </>,
              {
                onMouseDown: (event: MouseEvent) => {
                  event.preventDefault();
                  pick(reference);
                },
              }
            )
          )}
        </ul>
      )}
      {showEmojiPicker && (
        <ul className="channel-composer-picker" aria-label="Choose an emoji">
          {emojiMatches.map((choice, index) =>
            pickerItem(
              choice.name,
              choice === selectedEmoji,
              index,
              <>
                <span className="channel-composer-picker-icon" aria-hidden="true">
                  {choice.emoji}
                </span>
                <span className="channel-composer-picker-label ui-truncate">:{choice.name}:</span>
              </>,
              {
                onMouseDown: (event: MouseEvent) => event.preventDefault(),
                onClick: () => pickEmoji(choice),
              }
            )
          )}
        </ul>
      )}
      <div className="channel-composer-field">
        {text.length > 0 && (
          <div ref={highlightRef} className="channel-composer-highlight" aria-hidden="true">
            <ComposerHighlight text={text} marks={view.marks} />
          </div>
        )}
        <textarea
          ref={textareaRef}
          className={text.length > 0 ? 'channel-composer-mirrored' : undefined}
          rows={1}
          value={text}
          readOnly={channelId === null && saving}
          placeholder={placeholder}
          aria-label={placeholder}
          onScroll={(event) => {
            if (highlightRef.current)
              highlightRef.current.scrollTop = event.currentTarget.scrollTop;
          }}
          onChange={(event) => {
            const { value, selectionStart } = event.target;
            const change = inputEdit(view.display, value, selectionStart);
            apply(spliceDraft(view, change.start, change.end, change.replacement));
          }}
          onSelect={(event) => setCaret(event.currentTarget.selectionStart)}
          onCopy={(event) => copySelection(event, false)}
          onCut={(event) => copySelection(event, true)}
          onPaste={(event) => {
            const files = [...event.clipboardData.files];
            if (files.length > 0) {
              event.preventDefault();
              upload(files);
              return;
            }
            const plain = event.clipboardData.getData('text/plain');
            const body = pastedBody(plain, event.clipboardData.getData('text/html'), roster);
            // Nothing in it to interpret: the browser pastes and onChange diffs it like typing.
            if (body === plain) return;
            event.preventDefault();
            const { selectionStart, selectionEnd } = event.currentTarget;
            apply(spliceDraft(view, selectionStart, selectionEnd, body));
          }}
          onKeyDown={(event) => {
            const { key } = event;
            if (event.nativeEvent.isComposing) return;
            if (showMentionPicker || showEmojiPicker) {
              if (key === 'ArrowDown' || key === 'ArrowUp') {
                event.preventDefault();
                const step = key === 'ArrowDown' ? 1 : -1;
                setHighlight((index) => (index + step + optionCount) % optionCount);
                return;
              }
              if ((key === 'Enter' || key === 'Tab') && (selectedEmoji || selected)) {
                event.preventDefault();
                if (showEmojiPicker && selectedEmoji) pickEmoji(selectedEmoji);
                else if (selected) pick(selected);
                return;
              }
              if (key === 'Escape' && activeStart !== undefined) {
                event.preventDefault();
                setDismissedAt(activeStart);
                return;
              }
            }
            if (submit === 'enter' && key === 'Enter' && !event.shiftKey) {
              event.preventDefault();
              void send();
            }
          }}
        />
      </div>
      <div className="channel-composer-bar ui-row">
        <AttachButton label="Attach files" onFiles={upload} />
        {!editPost && mentions.length > 0 && (
          <div className="channel-composer-mentions ui-row">
            {selections.map(({ buddy, choice }) => (
              <button
                key={buddy.id}
                type="button"
                className="channel-composer-mention ui-inline-row"
                data-chosen={choice.kind === 'chosen' || undefined}
                aria-haspopup="dialog"
                aria-expanded={buddy.id === choosingFor}
                disabled={['unreported', 'loading', 'no-agent'].includes(choice.kind)}
                data-no-agent={choice.kind === 'no-agent' || undefined}
                title={MENTION_TITLE[choice.kind](buddy.label)}
                onPointerDown={(event) => event.preventDefault()}
                // A failed seat read has no model to pick from: the chip is its retry. Opening
                // keeps the mobile keyboard and draft open while choosing reply settings.
                onClick={() =>
                  choice.kind === 'failed'
                    ? retrySeats()
                    : setChoosingFor(buddy.id === choosingFor ? null : buddy.id)
                }
              >
                <BuddySigil className="channel-composer-mention-sigil" name={buddy.label} />
                <span className="channel-composer-mention-name ui-truncate">{buddy.label}</span>
                <span className="channel-composer-mention-model ui-muted">
                  {choiceLabel(choice, catalog)}
                </span>
              </button>
            ))}
          </div>
        )}
        <ComposerHint problem={problem} uploading={uploading}>
          {foreign.length > 0 ? (
            `${foreign[0]} is not a Buddy in this workspace; edit it to mention someone else`
          ) : ambiguous.length > 0 ? (
            `${ambiguous[0]} names more than one Buddy; pick one from the @ menu`
          ) : mentions.length > 0 ? null : submit === 'enter' ? (
            <>
              <kbd>@</kbd> mention a Buddy
              <span className="channel-composer-keys">
                {' '}
                · <kbd>⇧⏎</kbd> new line
              </span>
            </>
          ) : (
            <>
              <kbd>@</kbd> Mention
            </>
          )}
        </ComposerHint>
        {onCancel && (
          <button
            type="button"
            onClick={() => {
              draft.clear();
              onCancel();
            }}
            disabled={saving}
          >
            Cancel
          </button>
        )}
        <button
          type="button"
          className="channel-composer-send"
          onClick={send}
          disabled={blocked || text.trim().length === 0}
        >
          {editPost ? (saving ? 'Saving…' : 'Save') : 'Send'}
        </button>
      </div>
    </div>
  );
}

// Pattern: table-driven (docs/patterns.md#table-driven)
const MENTION_TITLE: Record<MentionChoice['kind'], (label: string) => string> = {
  loading: () => 'Loading this thread’s reply model',
  failed: () =>
    'Could not read this thread’s reply model. Click to retry; Send still works and the server picks the seat.',
  unreported: () => 'This Buddy runs on a harness the picker does not know',
  'no-agent': (label) =>
    `No agent is installed, so ${label} cannot reply. Install Claude Code or Codex from Setup.`,
  chosen: (label) => `Choose the harness and model for ${label}’s reply`,
  seat: (label) => `Choose the harness and model for ${label}’s reply`,
  profile: (label) => `Choose the harness and model for ${label}’s reply`,
};

function ComposerHighlight({ text, marks }: { text: string; marks: readonly DraftMark[] }) {
  const parts: ReactNode[] = [];
  let cursor = 0;
  for (const [index, mark] of marks.entries()) {
    if (mark.start > cursor) parts.push(text.slice(cursor, mark.start));
    parts.push(
      <mark key={index} data-kind={mark.foreign ? 'foreign' : mark.kind}>
        {text.slice(mark.start, mark.end)}
      </mark>
    );
    cursor = mark.end;
  }
  if (cursor < text.length) parts.push(text.slice(cursor));
  if (text.endsWith('\n')) parts.push(<br key="trail" />);
  return parts;
}
