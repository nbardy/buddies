import type {
  ConversationDetail,
  ConversationRow,
  Message,
  RowCursor,
  RowPatch,
  ServerMessage,
} from '@unleashd/shared';
import {
  ConversationDetailSchema,
  ConversationListPageSchema,
  MessagePageSchema,
  applyDetailPatch,
  applyRowPatch,
  decodeRows,
} from '@unleashd/shared';
import { archivedBuddyIdsAtom, hideArchivedBuddy } from './buddy-visibility';
import {
  dropCommandsFor,
  reconcileCommandsOnHello,
  rejectSends,
  sendMessageCommand,
  sendNow,
  settleAccepted,
  settleConfig,
  settleCreate,
  settleRejected,
} from './commands';
import {
  type LoadedTranscript,
  type Socket,
  type Transcript,
  connectionAtom,
  conversationListMetaAtom,
  defaultCwdOf,
  forgetConversationAtoms,
  loadedOf,
  releaseTranscriptDerived,
  rowStore,
  rowsAtom,
  streamStore,
  transcriptStore,
} from './conversations';
import { invalidateBuddyResources, invalidateChannelResources } from './resources';
import {
  captureRestartRecoveryQueue,
  clearRestartRecovery,
  removeRestartRecoveryAtom,
} from './restart-recovery';
import { jotaiStore } from './store';
import { DRAFT_KEY_PREFIX, PENDING_FILES_KEY_PREFIX, removeSeenIndex } from './ui';

// =============================================================================
// Chunk buffer
//
// Text chunks arrive 100-200x per response (1-20 chars each). They accumulate
// here, outside state, and flush once per animation frame into the streaming
// conversation's own atom.
// =============================================================================

const chunkBuffer: Map<string, string> = new Map();
let chunkFlushScheduled = false;
const transcriptRequests = new Map<string, Promise<void>>();
// Bumped on every `hello`: a response started under an older socket epoch is
// dropped instead of overwriting state the new epoch already delivered.
let connectionEpoch = 0;
// Bumped per id on every `rewritten` patch. A first load already in flight
// (transcript `loading`) was read from the history the server just replaced;
// without this it landed as `loaded` and, when the replaced history had the
// same count, the open view never refetched it (final review 2026-09-26).
const historyGeneration = new Map<string, number>();

// =============================================================================
// Reads (snapshots for event handlers; never a subscription)
// =============================================================================

export function readConversation(id: string): ConversationRow | null {
  return jotaiStore.get(rowsAtom).get(id) ?? null;
}

function readTranscript(id: string): Transcript {
  return jotaiStore.get(transcriptStore.byKey(id));
}

function readLoaded(id: string): LoadedTranscript | null {
  return loadedOf(readTranscript(id));
}

export function readConversationDetail(id: string): ConversationDetail | null {
  return readLoaded(id)?.detail ?? null;
}

export function readConversationMessages(id: string): readonly Message[] {
  return readLoaded(id)?.messages ?? [];
}

// =============================================================================
// Writes. Each names the ids it touches, so only those per-id atoms and the
// list index move.
// =============================================================================

// Pattern: parse-dont-validate (docs/patterns.md#parse-dont-validate)
// An archived Buddy's rows never enter the store, so no reader filters them
// (until T19 every rowFamily read and three list views re-checked the set).
function admitted(rows: readonly ConversationRow[]): ConversationRow[] {
  const archived = jotaiStore.get(archivedBuddyIdsAtom);
  if (archived.size === 0) return rows as ConversationRow[];
  return rows.filter((row) => !(row.kind.t === 'buddy' && archived.has(row.kind.buddyId)));
}

function putRows(rows: readonly ConversationRow[]): void {
  const admit = admitted(rows);
  if (admit.length === 0) return;
  jotaiStore.set(rowStore.patch, { set: admit.map((row) => [row.id, row] as const), remove: [] });
}

function removeConversations(ids: readonly string[]): void {
  if (ids.length === 0) return;
  jotaiStore.set(rowStore.patch, { set: [], remove: ids });
  jotaiStore.set(transcriptStore.patch, { set: [], remove: ids });
  for (const id of ids) loadedOrder.delete(id);
}

// Fix-guard (2026-10-08 audit: a threads tab reached ~17GB): a tab kept the full transcript of every
// conversation it ever opened until the socket reconnected. Past this many, the least recently
// written ones go back to `absent`; the open view's `useConversationBodies` reloads on demand.
// Above PREFETCH_CONVERSATION_LIMIT (12) so warming never evicts the open chat.
// Guard: client/test/transcript-eviction.test.ts.
const LOADED_TRANSCRIPT_LIMIT = 24;
/** Loaded ids, least recently written first (a Set iterates in insertion order). */
const loadedOrder = new Set<string>();

function putTranscript(id: string, transcript: Transcript): void {
  jotaiStore.set(transcriptStore.patch, { set: [[id, transcript]], remove: [] });
  loadedOrder.delete(id);
  if (transcript.tag !== 'loaded') return;
  loadedOrder.add(id);
  evictStaleTranscripts(id);
}

/** Ids a mounted view is showing (useConversationBodies) and how many views hold each. */
const viewedTranscripts = new Map<string, number>();
export function setTranscriptViewed(id: string, viewed: boolean): void {
  if (viewed) viewedTranscripts.set(id, (viewedTranscripts.get(id) ?? 0) + 1);
  else {
    const next = (viewedTranscripts.get(id) ?? 0) - 1;
    if (next > 0) viewedTranscripts.set(id, next);
    else viewedTranscripts.delete(id);
  }
}

/** A viewed chat, a streaming reply or an in-flight load is never evicted from under its reader. */
function evictStaleTranscripts(justWritten: string): void {
  let over = loadedOrder.size - LOADED_TRANSCRIPT_LIMIT;
  for (const id of loadedOrder) {
    if (over <= 0) return;
    if (id === justWritten || viewedTranscripts.has(id)) continue;
    if (jotaiStore.get(streamStore.byKey(id)) !== '' || transcriptRequests.has(id)) continue;
    loadedOrder.delete(id);
    jotaiStore.set(transcriptStore.patch, { set: [], remove: [id] });
    releaseTranscriptDerived(id);
    over -= 1;
  }
}

// =============================================================================
// On-demand bodies: detail + message pages (protocol v3)
// =============================================================================

const MESSAGE_PAGE_LIMIT = 500;
// Perceived speed: a conversation opens on its newest TAIL_PAGE messages and backfills
// EARLIER_PAGE at a time while the reader scrolls up (the whole 4877-message chat used to gate
// the first paint). A page is tens of KB, so one round trip.
const TAIL_PAGE = 200;
const EARLIER_PAGE = 300;

class HttpError extends Error {
  readonly status: number;
  constructor(status: number, url: string) {
    super(`Request ${url} failed with HTTP ${status}`);
    this.status = status;
  }
}

async function fetchJson<T>(
  url: string,
  schema: {
    safeParse(value: unknown): { success: true; data: T } | { success: false; error: Error };
  }
): Promise<T> {
  const response = await fetch(url);
  if (!response.ok) throw new HttpError(response.status, url);
  const parsed = schema.safeParse(await response.json());
  if (!parsed.success) throw new Error(`Invalid response from ${url}: ${parsed.error.message}`);
  return parsed.data;
}

function messagesUrl(id: string, afterSeq: number): string {
  return `/api/conversations/${encodeURIComponent(id)}/messages?afterSeq=${afterSeq}&limit=${MESSAGE_PAGE_LIMIT}`;
}

/**
 * Every message with seq > afterSeq, paged. Restarts from the beginning when
 * the server's epoch moves mid-read (its history was replaced, not appended).
 */
async function readMessagesAfter(
  id: string,
  afterSeq: number
): Promise<{ epoch: number; messages: Message[] }> {
  // Fix-guard (perf audit 2026-12-14): pages were awaited one after another (10 round trips,
  // ~1.2 s for 4877 messages). The first page names `total`, so every later page is requested at
  // once. Guard: client/test/read-messages-parallel.test.ts.
  const first = await fetchJson(messagesUrl(id, afterSeq), MessagePageSchema);
  const messages: Message[] = [...first.messages];
  if (first.messages.length === 0) return { epoch: first.epoch, messages };
  const cursors: number[] = [];
  for (
    let cursor = afterSeq + first.messages.length;
    cursor + 1 < first.total;
    cursor += MESSAGE_PAGE_LIMIT
  ) {
    cursors.push(cursor);
  }
  const rest = await Promise.all(
    cursors.map((cursor) => fetchJson(messagesUrl(id, cursor), MessagePageSchema))
  );
  // Fix-guard (review 2026-12-14): the parallel cursors assume full pages, and the client reads
  // messages[i] as seq i, so a short page must never leave a silent gap. Only pages that start
  // exactly where the previous one ended are joined; anything after a gap is read one page at a
  // time, as before. Guard: "a short page is read on sequentially" in read-messages-parallel.
  let cursor = afterSeq + first.messages.length;
  for (const page of rest) {
    if (page.epoch !== first.epoch) return readMessagesAfter(id, -1);
    if (page.afterSeq !== cursor) break;
    messages.push(...page.messages);
    cursor += page.messages.length;
  }
  let total = first.total;
  while (cursor + 1 < total) {
    const page = await fetchJson(messagesUrl(id, cursor), MessagePageSchema);
    if (page.epoch !== first.epoch) return readMessagesAfter(id, -1);
    if (page.messages.length === 0) break;
    messages.push(...page.messages);
    cursor += page.messages.length;
    total = page.total;
  }
  return { epoch: first.epoch, messages };
}

/**
 * The newest page of history (`base` = seq of its first message), tagged with the `rewritten`
 * generation it was read under. Older pages come from loadEarlierMessages.
 */
async function readCurrentHistory(
  id: string
): Promise<{ generation: number; epoch: number; base: number; messages: Message[] }> {
  const generation = historyGeneration.get(id) ?? 0;
  const page = await fetchJson(
    `/api/conversations/${encodeURIComponent(id)}/messages?tail=${TAIL_PAGE}`,
    MessagePageSchema
  );
  return { generation, epoch: page.epoch, base: page.afterSeq + 1, messages: page.messages };
}

function dedupe(id: string, start: () => Promise<void>): Promise<void> {
  const existing = transcriptRequests.get(id);
  if (existing) return existing;
  const request = start().finally(() => {
    // An old epoch may settle after reconnect installed a newer request.
    if (transcriptRequests.get(id) === request) transcriptRequests.delete(id);
  });
  transcriptRequests.set(id, request);
  return request;
}

/**
 * Open a conversation: its detail and every message body. Deduped in flight
 * and epoch-guarded against reconnect. The outcome lands in the transcript
 * atom (`loaded` or `failed`), so a remount shows it without refetching.
 */
export function loadConversationDetails(conversationId: string): Promise<void> {
  return dedupe(conversationId, async () => {
    const requestEpoch = connectionEpoch;
    const hadRow = readConversation(conversationId) !== null;
    if (!readLoaded(conversationId)) putTranscript(conversationId, { tag: 'loading' });
    try {
      const [detail, first] = await Promise.all([
        fetchJson(
          `/api/conversations/${encodeURIComponent(conversationId)}`,
          ConversationDetailSchema
        ),
        readCurrentHistory(conversationId),
      ]);
      let body = first;
      while (body.generation !== (historyGeneration.get(conversationId) ?? 0)) {
        body = await readCurrentHistory(conversationId);
      }
      if (requestEpoch !== connectionEpoch) return;
      // Only hydrate a row we did not already hold; if a row existed and vanished mid-flight,
      // it was deleted and must never be resurrected.
      if (!hadRow && detail.row && !readConversation(conversationId)) {
        putRows([detail.row]);
      }
      if (!readConversation(conversationId)) {
        if (!hadRow) {
          putTranscript(conversationId, {
            tag: 'failed',
            error: 'Conversation not found',
            notFound: true,
          });
        }
        return;
      }
      // Fix guard: a terminal attempt patch can arrive after detail GET but before
      // history resolves; retaining it in `loading` prevents stale recovery/status.
      const loading = readTranscript(conversationId);
      reconcileStream(conversationId, body.messages.at(-1));
      const currentDetail =
        loading.tag === 'loading' && loading.latestAttempt !== undefined
          ? { ...detail, latestAttempt: loading.latestAttempt }
          : detail;
      putTranscript(conversationId, {
        tag: 'loaded',
        epoch: body.epoch,
        base: body.base,
        messages: body.messages,
        detail: currentDetail,
      });
    } catch (cause) {
      if (requestEpoch !== connectionEpoch || (hadRow && !readConversation(conversationId))) return;
      putTranscript(conversationId, {
        tag: 'failed',
        error: cause instanceof Error ? cause.message : String(cause),
        notFound: cause instanceof HttpError && cause.status === 404,
      });
    }
  });
}

/** Clear a failed transcript state and reload its detail + history. */
export function retryConversationDetails(conversationId: string): Promise<void> {
  if (readTranscript(conversationId).tag === 'failed') {
    putTranscript(conversationId, { tag: 'absent' });
  }
  return loadConversationDetails(conversationId);
}

/** Fetch the next older page of conversation rows into `rowsAtom`. */
export async function loadMoreConversations(limit = 500): Promise<void> {
  const meta = jotaiStore.get(conversationListMetaAtom);
  if (!meta.hasMore || !meta.nextCursor || meta.loadingMore) return;
  const requestEpoch = connectionEpoch;
  jotaiStore.set(conversationListMetaAtom, { ...meta, loadingMore: true });
  try {
    const page = await fetchJson(
      `/api/conversations?limit=${limit}&beforeActivityAt=${encodeURIComponent(String(meta.nextCursor.activityAt))}&beforeId=${encodeURIComponent(meta.nextCursor.id)}`,
      ConversationListPageSchema
    );
    if (requestEpoch !== connectionEpoch) return;
    putRows(decodeRows(page));
    jotaiStore.set(conversationListMetaAtom, {
      totalRows: page.totalRows,
      hasMore: page.hasMore,
      nextCursor: page.nextCursor,
      loadingMore: false,
    });
  } catch (error) {
    if (requestEpoch !== connectionEpoch) return;
    console.warn('[WS] Could not load older conversations:', error);
    jotaiStore.set(conversationListMetaAtom, {
      ...jotaiStore.get(conversationListMetaAtom),
      loadingMore: false,
    });
  }
}

const earlierRequests = new Map<string, Promise<void>>();

/**
 * Prepend the page of history just before the oldest message we hold (scroll-up backfill). A
 * no-op once `base` is 0 or while one is in flight. Dropped when the history moved under it: the
 * epoch changed, or another read already changed `base`.
 */
export function loadEarlierMessages(conversationId: string): Promise<void> {
  const current = readLoaded(conversationId);
  if (!current || current.base === 0) return Promise.resolve();
  const running = earlierRequests.get(conversationId);
  if (running) return running;
  const requestEpoch = connectionEpoch;
  const request = (async () => {
    const page = await fetchJson(
      `/api/conversations/${encodeURIComponent(conversationId)}/messages?beforeSeq=${current.base}&limit=${EARLIER_PAGE}`,
      MessagePageSchema
    );
    const latest = readLoaded(conversationId);
    if (requestEpoch !== connectionEpoch || !latest) return;
    if (page.epoch !== latest.epoch || latest.base !== current.base) return;
    // Fix-guard: seq of messages[i] is base + i, so a page that does not end exactly at `base`
    // would silently shift every later message. Reload instead of splicing.
    if (page.afterSeq + 1 + page.messages.length !== latest.base) {
      putTranscript(conversationId, { tag: 'absent' });
      return;
    }
    putTranscript(conversationId, {
      ...latest,
      base: page.afterSeq + 1,
      messages: [...page.messages, ...latest.messages],
    });
  })()
    .catch((error) => {
      console.warn(`[WS] Could not load earlier history for ${conversationId}:`, error);
    })
    .finally(() => {
      earlierRequests.delete(conversationId);
    });
  earlierRequests.set(conversationId, request);
  return request;
}

/**
 * Every message of the history, older pages included, for the actions that need the whole thread
 * (Copy thread, Fork). Throws when a page cannot be loaded: a partial thread must never pass as
 * the whole one.
 */
export async function loadFullHistory(conversationId: string): Promise<readonly Message[]> {
  for (;;) {
    const before = readLoaded(conversationId);
    if (!before) throw new Error('The conversation is not loaded.');
    if (before.base === 0) return before.messages;
    await loadEarlierMessages(conversationId);
    const after = readLoaded(conversationId);
    if (!after || after.base >= before.base) throw new Error('Could not load the earlier history.');
  }
}

/**
 * Page in only what changed: the last message we hold (a streamed reply may
 * have grown) and everything after it. A different epoch means the history
 * was replaced, so the whole transcript reloads. A failed refresh leaves the
 * previous history on screen; the next moved count retries.
 */
export function refreshTranscript(conversationId: string): Promise<void> {
  const current = readLoaded(conversationId);
  if (!current) return loadConversationDetails(conversationId);
  return dedupe(conversationId, async () => {
    const requestEpoch = connectionEpoch;
    const keep = Math.max(0, current.messages.length - 1);
    // Absolute seq: messages[0] is `base`, not 0, once the history is read newest page first.
    const keepSeq = current.base + keep;
    const tail = await readMessagesAfter(conversationId, keepSeq - 1);
    if (requestEpoch !== connectionEpoch) return;
    const latest = readLoaded(conversationId);
    if (tail.epoch !== current.epoch || !latest) {
      putTranscript(conversationId, { tag: 'absent' });
      transcriptRequests.delete(conversationId);
      await loadConversationDetails(conversationId);
      return;
    }
    // An older page may have been prepended while the tail was in flight: re-derive the cut from
    // the seq, not from `keep`.
    const cut = Math.max(0, keepSeq - latest.base);
    reconcileStream(conversationId, tail.messages.at(-1) ?? latest.messages.at(cut - 1));
    // Structural sharing: the kept prefix keeps its message objects, so only
    // the tail groups rebuild (T05's tail regroup).
    putTranscript(conversationId, {
      ...latest,
      epoch: tail.epoch,
      messages: [...latest.messages.slice(0, cut), ...tail.messages],
    });
  }).catch((error) => {
    console.warn(`[WS] Could not refresh history for ${conversationId}:`, error);
  });
}

function flushChunkBuffer(): void {
  chunkFlushScheduled = false;
  if (chunkBuffer.size === 0) return;
  const pending = new Map(chunkBuffer);
  chunkBuffer.clear();
  // Only the streaming conversations' own atoms: the list never sees chunks.
  const updates: Array<readonly [string, string]> = [];
  for (const [id, text] of pending) {
    if (readLoaded(id)?.messages.at(-1)?.role !== 'assistant') continue;
    updates.push([id, jotaiStore.get(streamStore.byKey(id)) + text]);
  }
  if (updates.length > 0) jotaiStore.set(streamStore.patch, { set: updates, remove: [] });
}

// Fix-guard (2026-10-08 audit: a threads tab reached ~17GB): the flush rode requestAnimationFrame
// alone, and browsers never fire it in a hidden tab. The server sends every conversation's chunks
// to every tab, so a background tab buffered all agents' streamed text without bound. The timer
// fires in hidden tabs (throttled to ~1s); whichever of frame/timer comes first flushes, and
// flushChunkBuffer drops text for conversations that are not streaming here.
// Guard: client/test/chunk-flush-hidden.test.ts.
const CHUNK_FLUSH_FALLBACK_MS = 100;

function scheduleChunkFlush(): void {
  if (chunkFlushScheduled) return;
  chunkFlushScheduled = true;
  const flushIfPending = () => {
    if (chunkFlushScheduled) flushChunkBuffer();
  };
  requestAnimationFrame(flushIfPending);
  setTimeout(flushIfPending, CHUNK_FLUSH_FALLBACK_MS);
}

// =============================================================================
// Connection
// =============================================================================

export function setSocket(socket: Socket): void {
  jotaiStore.set(connectionAtom, { ...jotaiStore.get(connectionAtom), socket });
}

/**
 * The socket delivered another protocol's greeting (a v2 `init`): the backend
 * has not reloaded yet. Keep every row; useWebSocket reconnects.
 */
export function noteProtocolMismatch(serverVersion: number): void {
  jotaiStore.set(connectionAtom, {
    ...jotaiStore.get(connectionAtom),
    server: { tag: 'skew', serverVersion },
  });
}

/**
 * The server closed the socket because it speaks a newer protocol: this tab
 * runs code from before the swap. Keep the rows; UpdateBanner asks for a reload.
 */
export function noteClientOutdated(serverVersion: number): void {
  jotaiStore.set(connectionAtom, {
    socket: { tag: 'closed' },
    server: { tag: 'outdated', serverVersion },
  });
}

// =============================================================================
// Public actions — called by components
// =============================================================================

/**
 * Hide or unhide a conversation. Not optimistic: the server writes the record
 * and broadcasts a `done` patch, which is what moves the row. Callers disable
 * the control while disconnected.
 */
export function setConversationDone(conversationId: string, done: boolean): void {
  sendNow({ type: 'set_conversation_done', conversationId, done });
}

/**
 * End all work on a conversation. WebSocket messages are processed in order,
 * so pending work is cleared before the active provider process is stopped.
 */
export function endConversation(conversationId: string): void {
  if (!readConversation(conversationId)) return;
  sendNow({ type: 'clear_queue', conversationId });
  sendNow({ type: 'stop_conversation', conversationId });
}

export function interruptAndSend(conversationId: string, content: string): Promise<void> {
  if (!readConversation(conversationId))
    return Promise.reject(new Error(`Conversation ${conversationId} not found`));
  return sendMessageCommand(conversationId, content, 'interrupt');
}

export function queueMessage(conversationId: string, content: string): Promise<void> {
  return sendMessageCommand(conversationId, content, 'queue');
}

export async function resumeInterruptedMessages(
  conversationId: string,
  messages: readonly string[]
): Promise<void> {
  for (const content of messages) await queueMessage(conversationId, content);
}

export function cancelQueuedMessage(conversationId: string, messageId: string): void {
  sendNow({ type: 'cancel_queued_message', conversationId, messageId });
}

export function promoteQueuedMessage(conversationId: string, messageId: string): void {
  sendNow({ type: 'promote_queued_message', conversationId, messageId });
}

export function clearQueue(conversationId: string): void {
  sendNow({ type: 'clear_queue', conversationId });
}

// =============================================================================
// WebSocket message handlers — one clean handler per ServerMessage variant.
// The dispatcher stays thin (CLAUDE.md D1); work lives in handlers (D2).
// =============================================================================

function handleHello(data: Extract<ServerMessage, { type: 'hello' }>): void {
  jotaiStore.set(archivedBuddyIdsAtom, new Set(data.archivedBuddyIds));
  connectionEpoch += 1;
  transcriptRequests.clear();
  const rows = admitted(decodeRows(data));

  // During startup the server sends an early, possibly empty, hello and
  // hydrates disk conversations via later `rows` batches. Keep the prior
  // epoch's rows until that load completes; otherwise a reload makes the
  // sidebar flash empty and can evict the open conversation while its
  // replacement server is still restoring it.
  const next = data.loading
    ? new Map(jotaiStore.get(rowsAtom))
    : new Map<string, ConversationRow>();
  for (const row of rows) next.set(row.id, row);

  jotaiStore.set(connectionAtom, {
    ...jotaiStore.get(connectionAtom),
    server: { tag: 'v3', defaultCwd: data.defaultCwd, loadComplete: !data.loading },
  });
  jotaiStore.set(conversationListMetaAtom, {
    totalRows: data.totalRows ?? null,
    hasMore: data.hasMore ?? false,
    nextCursor: data.nextCursor ?? null,
    loadingMore: false,
  });
  jotaiStore.set(rowsAtom, next);
  // Bodies belong to the previous epoch; the open view reloads them.
  jotaiStore.set(transcriptStore.all, new Map());
  loadedOrder.clear();
  chunkBuffer.clear();
  jotaiStore.set(streamStore.all, new Map());
  reconcileCommandsOnHello((id) => next.has(id));
}

function handleRows(data: Extract<ServerMessage, { type: 'rows' }>): void {
  const rows = decodeRows(data);
  putRows(rows);
  // A moved messageCount on a loaded transcript is picked up by the view that
  // shows it (useConversationBodies pages in the tail), not here.
  if (rows.some((row) => row.kind.t === 'buddy')) invalidateBuddyResources();
}

function handleRemoved(data: Extract<ServerMessage, { type: 'removed' }>): void {
  for (const id of data.ids) forgetConversation(id);
}

function forgetConversation(id: string): void {
  // Read before the delete: the Buddy views that cache this conversation can
  // only be identified while the row is still here.
  const deleted = readConversation(id);
  removeConversations([id]);
  if (deleted?.kind.t === 'buddy') invalidateBuddyResources();
  dropCommandsFor(id);
  localStorage.removeItem(`${DRAFT_KEY_PREFIX}${id}`);
  localStorage.removeItem(`${PENDING_FILES_KEY_PREFIX}${id}`);
  clearRestartRecovery(id);
  removeRestartRecoveryAtom(id);
  removeSeenIndex(id);
  forgetConversationAtoms(id);
}

function isOlderCursor(a: RowCursor, b: RowCursor): boolean {
  return a.activityAt < b.activityAt || (a.activityAt === b.activityAt && a.id < b.id);
}

function handleReady(data: Extract<ServerMessage, { type: 'ready' }>): void {
  const authoritative = new Set(data.conversationIds);
  removeConversations(
    Array.from(jotaiStore.get(rowsAtom).keys()).filter((id) => !authoritative.has(id))
  );
  const prevMeta = jotaiStore.get(conversationListMetaAtom);
  const incomingCursor = data.nextCursor ?? null;
  const nextCursor =
    prevMeta.nextCursor !== null &&
    incomingCursor !== null &&
    isOlderCursor(prevMeta.nextCursor, incomingCursor)
      ? prevMeta.nextCursor
      : incomingCursor;
  jotaiStore.set(conversationListMetaAtom, {
    totalRows: data.totalRows ?? prevMeta.totalRows,
    hasMore: data.hasMore ?? prevMeta.hasMore,
    nextCursor,
    loadingMore: prevMeta.loadingMore,
  });
  const connection = jotaiStore.get(connectionAtom);
  jotaiStore.set(connectionAtom, {
    ...connection,
    server: { tag: 'v3', defaultCwd: defaultCwdOf(connection.server), loadComplete: true },
  });
}

// Pattern: patches-not-snapshots (docs/patterns.md#patches-not-snapshots)
function handlePatch(data: Extract<ServerMessage, { type: 'patch' }>): void {
  const row = readConversation(data.id);
  if (row) {
    const next = applyRowPatch(row, data.patch);
    if (next !== row) putRows([next]);
  }
  const loaded = readLoaded(data.id);
  if (loaded) {
    const detail = applyDetailPatch(loaded.detail, data.patch);
    if (detail !== loaded.detail) putTranscript(data.id, { ...loaded, detail });
  } else if (data.patch.t === 'attempt') {
    const transcript = readTranscript(data.id);
    if (transcript.tag === 'loading') {
      putTranscript(data.id, { ...transcript, latestAttempt: data.patch.latestAttempt });
    }
  }
  patchEffects(data.id, data.patch);
}

/** What a patch means beyond the field it sets (one handler per variant). */
function patchEffects(id: string, patch: RowPatch): void {
  switch (patch.t) {
    case 'run':
      runChanged(id, patch.run);
      return;
    case 'config':
      if (patch.commandId !== null) settleConfig(patch.commandId);
      return;
    case 'queue':
      captureRestartRecoveryQueue(id, patch.queue);
      return;
    case 'rewritten':
      historyReplaced(id);
      return;
    case 'activity':
    case 'done':
    case 'label':
    case 'session':
    case 'subagent':
    case 'turn':
    case 'attempt':
      return;
  }
}

function runChanged(id: string, run: ConversationRow['run']): void {
  if (run === 'streaming') return;
  // Flush pending chunks first, or a pending rAF re-adds the text we drop.
  flushChunkBuffer();
  // Streaming stopped: the transcript already holds the committed text
  // (chunks and `message_complete` mirror the server's fold).
  jotaiStore.set(streamStore.patch, { set: [], remove: [id] });
}

/**
 * The server replaced this history (same count possible, so bodiesStep would
 * not notice): drop a loaded copy to `absent` and the view that shows it
 * reloads it (useConversationBodies). The WS spine itself never fetches bodies.
 */
function historyReplaced(id: string): void {
  historyGeneration.set(id, (historyGeneration.get(id) ?? 0) + 1);
  if (!readLoaded(id)) return;
  putTranscript(id, { tag: 'absent' });
}

function handleAck(data: Extract<ServerMessage, { type: 'ack' }>): void {
  switch (data.result.t) {
    case 'created':
      creationAcknowledged(data.commandId, decodeRows(data.result.rows));
      return;
    case 'accepted':
      settleAccepted(data.commandId);
      return;
    case 'rejected':
      settleRejected(data.commandId, data.result.error);
      return;
  }
}

function creationAcknowledged(commandId: string, rows: readonly ConversationRow[]): void {
  putRows(rows);
  settleCreate(commandId);
  // A new conversation's bodies are empty; its detail (config) is one request.
  for (const row of rows) void loadConversationDetails(row.id);
  // A Buddy's detail bundle carries its conversation list, so a new Buddy
  // thread makes every cached Buddy view one row out of date.
  if (rows.some((row) => row.kind.t === 'buddy')) invalidateBuddyResources();
}

function handleMessageEvent(data: Extract<ServerMessage, { type: 'message' }>): void {
  if (data.role === 'assistant' && data.body.t === 'parts') {
    // A typed part follows any pending text chunks in the same provider stream.
    // Guard: a tool frame must not hide the prose until message_complete.
    flushChunkBuffer();
    commitStream(data.conversationId);
  }
  // Bodies are kept only for loaded transcripts; the row's activity patch
  // (sent with every message) carries the count for everyone else.
  const loaded = readLoaded(data.conversationId);
  if (!loaded) return;
  // A duplicate assistant record; the live one is already growing.
  if (
    data.role === 'assistant' &&
    data.body.t === 'text' &&
    data.body.text === '' &&
    loaded.messages.at(-1)?.body.t === 'text' &&
    loaded.messages.at(-1)?.role === 'assistant'
  )
    return;
  putTranscript(data.conversationId, {
    ...loaded,
    messages: [...loaded.messages, { role: data.role, body: data.body, timestamp: new Date() }],
  });
}

/**
 * A history read landed while a reply streams. The server's copy of the reply already holds the
 * chunks it folded before answering, and the stream atom still holds them too, so the view drew
 * them twice (withStreamingTail) and the next tool frame committed the double (#bugfixes
 * 2026-09-29: every Codex DM reply showed each paragraph twice, glued, "…local workBy …").
 * Keep only the chunks the server copy does not have yet; guard: stream-history-refresh.test.ts.
 */
function reconcileStream(id: string, after: Message | undefined): void {
  flushChunkBuffer();
  const streamed = jotaiStore.get(streamStore.byKey(id));
  if (!streamed) return;
  const before = readLoaded(id)?.messages.at(-1);
  const shown = before?.role === 'assistant' && before.body.t === 'text' ? before.body.text : '';
  const server = after?.role === 'assistant' && after.body.t === 'text' ? after.body.text : null;
  // The server moved past this text record (or rewrote it): its snapshot is the whole reply.
  const already = server?.startsWith(shown) ? server.slice(shown.length) : null;
  const rest =
    already !== null && streamed.startsWith(already) ? streamed.slice(already.length) : '';
  jotaiStore.set(
    streamStore.patch,
    rest ? { set: [[id, rest]], remove: [] } : { set: [], remove: [id] }
  );
}

/**
 * Fold buffered stream text into the last assistant message.
 * Without `reason` (segment commit): only folds non-empty text into a text tail.
 * With `reason` (completion): also stamps completion metadata even when `streamed` is empty.
 */
function commitStream(id: string, reason?: NonNullable<Message['completionReason']>): void {
  const loaded = readLoaded(id);
  const last = loaded?.messages.at(-1);
  const streamed = jotaiStore.get(streamStore.byKey(id));
  if (!loaded || !last) return;
  if (reason === undefined ? last.body.t !== 'text' || !streamed : last.role !== 'assistant') {
    return;
  }
  const updated: Message = {
    ...last,
    body: last.body.t === 'text' ? { t: 'text', text: last.body.text + streamed } : last.body,
    ...(reason !== undefined && {
      completedAt: last.completedAt ?? new Date(),
      completionReason: last.completionReason ?? reason,
    }),
  };
  putTranscript(id, { ...loaded, messages: [...loaded.messages.slice(0, -1), updated] });
  jotaiStore.set(streamStore.patch, { set: [], remove: [id] });
}

function handleChunk(data: Extract<ServerMessage, { type: 'chunk' }>): void {
  if (data.text.length === 0) return;
  chunkBuffer.set(data.conversationId, (chunkBuffer.get(data.conversationId) ?? '') + data.text);
  scheduleChunkFlush();
}

function handleError(data: Extract<ServerMessage, { type: 'error' }>): void {
  console.error('Server error:', data.message);
  // A generic protocol error must not strand the composer waiting forever or
  // discard the submitted draft.
  rejectSends(new Error(data.message));
}

function handleMessageComplete(data: Extract<ServerMessage, { type: 'message_complete' }>): void {
  // message_complete can arrive in the same tick as the last chunk, before rAF.
  flushChunkBuffer();
  commitStream(data.conversationId, data.reason ?? 'success');
  const remaining = readConversationDetail(data.conversationId)?.queue.filter(
    (message) => message.status === 'pending'
  );
  if (remaining?.length) captureRestartRecoveryQueue(data.conversationId, remaining);
  else clearRestartRecovery(data.conversationId);
}

function handleBuddyArchived(buddyId: string): void {
  hideArchivedBuddy(buddyId);
  const ids = Array.from(jotaiStore.get(rowsAtom).values())
    .filter((row) => row.kind.t === 'buddy' && row.kind.buddyId === buddyId)
    .map((row) => row.id);
  removeConversations(ids);
}

// =============================================================================
// Thin dispatcher (D1)
// =============================================================================

export function handleMessage(data: ServerMessage): void {
  switch (data.type) {
    case 'buddy_archived':
      handleBuddyArchived(data.buddyId);
      return;
    case 'buddies_changed':
      invalidateBuddyResources();
      return;
    case 'channel_changed':
      invalidateChannelResources(data.channelId, data.threads);
      return;
    case 'hello':
      handleHello(data);
      return;
    case 'rows':
      handleRows(data);
      return;
    case 'removed':
      handleRemoved(data);
      return;
    case 'ready':
      handleReady(data);
      return;
    case 'patch':
      handlePatch(data);
      return;
    case 'ack':
      handleAck(data);
      return;
    case 'message':
      handleMessageEvent(data);
      return;
    case 'chunk':
      handleChunk(data);
      return;
    case 'error':
      handleError(data);
      return;
    case 'message_complete':
      handleMessageComplete(data);
      return;
  }
}
