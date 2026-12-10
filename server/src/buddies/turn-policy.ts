import crypto from 'node:crypto';
import { harnessMcpCapability } from '@nbardy/agent-cli';
import type {
  BuddyContext,
  BuddyKind,
  BuddyVisibility,
  ContentPart,
  Message,
  Provider as ProviderName,
  ResolvedExecutionConfig,
} from '@unleashd/shared';
import { parseBuddyBuilderToolResult } from '@unleashd/shared';
import { BUDDY_RUN_LEASE_RENEW_MS } from '../constants/timeouts';
import type { ExecutionOutcome } from '../turns/execution-state';
import { type SessionRelativePrompt, type TurnInput, sameEitherWay } from '../turns/input';
import { type InputCarrier, encodeEntry } from '../turns/intake';
import {
  type AdoptedReview,
  type MemorySnapshot,
  NoRunPolicy,
  type PolicyAdoption,
  type TurnGate,
  type TurnPolicy,
  type WorkingMemory,
  commonToolResultParts,
} from '../turns/policy';
import { BUDDY_BUILDER_BRIEFING } from './builder';
import { type GrantRecord, REVIEWS_MEMORY, adoptedGrant } from './grants';
import { HARNESS_TURN } from './harness-steering';
import type { BuddyPolicyPort } from './policy-port';
import type { OwnedChatRun } from './runner';

// The Buddy and Buddy Builder turn policies; everything Buddy-specific goes through the port.
export type { MemorySnapshot } from '../turns/policy';

export interface BuddyTurnPolicyDependencies {
  buddies: BuddyPolicyPort;
}

/** What a Buddy policy may see and do on its conversation. */
export interface BuddyPolicyHost {
  readonly id: string;
  readonly workingDirectory: string;
  visibility(): BuddyVisibility;
  hasProcess(): boolean;
  hasStartedSession(): boolean;
  resetProcess(): void;
  releaseQueueHead(broadcast: boolean): void;
  dropPendingHead(): void;
  processQueue(): void;
  maxRuntimeReached(): void;
  send(prompt: SessionRelativePrompt, input: TurnInput): void;
  once(event: string, listener: (...args: string[]) => void): void;
  off(event: string, listener: (...args: string[]) => void): void;
}

export type MemoryGenerationInput = string | number;

/** A briefing with no generation is identified by its own hash. */
export function createMemorySnapshot(
  briefing: string | null | undefined,
  generation?: MemoryGenerationInput | null,
  working?: WorkingMemory
): MemorySnapshot | null {
  if (briefing === null || briefing === undefined) return null;
  const given = generation === null || generation === undefined ? '' : String(generation).trim();
  const hash = crypto.createHash('sha256').update(briefing, 'utf8').digest('hex');
  return Object.freeze({
    briefing,
    generation: given || `briefing-sha256:${hash}`,
    ...(working ? { working } : {}),
  });
}

// History keeps clean user text; only the provider sees the markers.
function buddyBriefedPrompt(context: BuddyContext, memory: MemorySnapshot, content: string) {
  const b64 = (text: string) => Buffer.from(text, 'utf8').toString('base64url');
  const briefing = `<!-- unleashd:buddy-memory-generation ${b64(memory.generation)} -->\n${memory.briefing}`;
  return `<!-- unleashd:buddy-context-v2 ${b64(JSON.stringify(context))} ${briefing.length} -->\n${briefing}\n<!-- /unleashd:buddy-context-v2 -->\n\n${content}`;
}

export function builderFirstTurnPrompt(
  content: string,
  firstUnstartedTurn: boolean,
  workingDirectory: string
): string {
  if (!firstUnstartedTurn) return content;
  // Fix-guard: everything hidden goes INSIDE the counted body (3c1d8d6 doubled replies,
  // task_01a10d29). Guards: markers.rs builder_envelope_strips_in_every_shape_the_server_has_written,
  // ingest-history.test.ts "a Builder first turn shows once".
  const body = `${BUDDY_BUILDER_BRIEFING}\n\nWorking directory: ${workingDirectory}`;
  return `<!-- unleashd:buddy-builder-v1 ${body.length} -->\n${body}\n<!-- /unleashd:buddy-builder-v1 -->\n\n${content}`;
}

// Buddy identity is an authority boundary: require an explicit required-MCP harness (I11).
function assertBuddyProviderSupportsMcp(provider: ProviderName): void {
  if (harnessMcpCapability(provider) === 'required') return;
  throw new Error(
    `Provider "${provider}" cannot start Buddy conversations because its harness cannot guarantee required Buddy state tools.`
  );
}

/** The Buddy Builder thread: team tools on owner input, its own briefing, no Buddy identity. */
export class BuddyBuilderTurnPolicy extends NoRunPolicy implements TurnPolicy {
  private grant: GrantRecord | null = null;

  constructor(
    private readonly host: BuddyPolicyHost,
    private readonly dependencies: BuddyTurnPolicyDependencies,
    readonly carrier: InputCarrier
  ) {
    super();
  }

  admitClaim(): void {
    throw new Error('The Buddy Builder has no chat runs');
  }
  providerPrompt(turn: { content: string; messageCount: number; hasStartedSession: boolean }) {
    return builderFirstTurnPrompt(
      turn.content,
      turn.messageCount === 0 && !turn.hasStartedSession,
      this.host.workingDirectory
    );
  }
  preflight(provider: ProviderName): void {
    assertBuddyProviderSupportsMcp(provider);
  }
  // Owner authority comes from input provenance alone (B1): only an owner input gets the tools.
  startTurn(input: TurnInput, config: ResolvedExecutionConfig) {
    this.grant = null;
    if (input.origin !== 'owner_input') return {};
    assertBuddyProviderSupportsMcp(config.provider);
    const tools = this.dependencies.buddies.builderMcpServers(this.host.id);
    this.grant = tools.grant;
    return { mcpServers: tools.servers };
  }
  adoptionRecord(): PolicyAdoption {
    return { t: 'builder', grant: this.grant };
  }
  adopt(record: PolicyAdoption): void {
    if (record.t !== 'builder')
      throw new Error(`The Buddy Builder cannot adopt a ${record.t} turn`);
    this.grant = record.grant;
  }
  spawnFailed(): void {
    this.revoke();
  }
  toolResultParts(output: unknown): ContentPart[] {
    const common = commonToolResultParts(output);
    if (common.length) return common;
    const event = parseBuddyBuilderToolResult(output);
    return event ? [{ t: 'buddy_builder_result', event }] : [];
  }
  revoke(): void {
    this.dependencies.buddies.revoke(this.host.id);
  }
  stop(): boolean {
    this.revoke();
    return true;
  }
}

// Pattern: pure-core (docs/patterns.md#pure-core)
// The provider-session fence: owner input / `buddy_post` is the thread's audience, any other turn
// its work's (task, else workspace). Strings are pre-2026-09-26 saved keys: keep them verbatim.
export function sessionAudienceKey(
  origin: TurnInput['origin'],
  conversationId: string,
  context: Pick<BuddyContext, 'buddyProjectId' | 'workspaceId'>
): string {
  if (origin === 'owner_input' || origin === 'buddy_post')
    return JSON.stringify({ kind: 'thread', threadId: conversationId });
  return context.buddyProjectId
    ? JSON.stringify({ kind: 'task', taskId: context.buddyProjectId })
    : JSON.stringify({ kind: 'workspace', workspaceId: context.workspaceId });
}

// Pattern: sum-types (docs/patterns.md#sum-types)
// A runner-owned turn's origin by placement: foreground seat `buddy_post` (B1: no owner
// authority, D9), background `buddy_message` (its work's audience).
const RETURN_ORIGIN: { readonly [V in BuddyVisibility]: TurnInput['origin'] } = {
  foreground: 'buddy_post',
  background: 'buddy_message',
};

// The run a turn executes under. The lease token is renewed on the bridge clock; the deadline is
// a separate value (24 h for a chat) that expires it as max_runtime_timeout.
export interface RunRecord {
  readonly runId: string;
  readonly leaseToken: string;
  readonly deadline: string | null;
  readonly context: BuddyContext;
}

export type BuddyPolicyAdoption =
  | { t: 'builder'; grant: GrantRecord | null }
  | {
      t: 'buddy';
      grant: GrantRecord;
      run: RunRecord;
      briefedGeneration: string | null;
      audienceKey: string | null;
    };

// The run in flight. `landed`: told once the settle landed; `release` ends the runner's `hold`.
type RunExecution = RunRecord & {
  deadlineTimer?: ReturnType<typeof setTimeout>;
  readonly landed: () => void;
  readonly release: () => void;
  lease: LeaseHold;
};

type LeaseHold = { t: 'held'; renewedAt: number } | { t: 'renewing' } | { t: 'lost' };

// A chat run waiting to start; its claim can arrive before the previous settle lands.
type Pending =
  | { t: 'claimed'; entryId: string; run: OwnedChatRun }
  | { t: 'admitted'; run: OwnedChatRun };

// Fix-guard (2026-12-07): the briefed generation was memory-only, so every restart re-sent the
// ~5k-token briefing. It rides in the saved key (`<audience>\n<generation>\n<working revision>`).
// Guard: conversation-runtime.test.ts "a restart does not re-brief a session whose memory is unchanged".
const SAVED_SEPARATOR = '\n';
// What the session last saw of the working-memory doc (content null: after a restart).
type SeenWorking = { revision: number; content: string | null };

const WORKING_NOTE_MAX = 1_500;
const WORKING_DOC_MAX = 6_000;
const clip = (text: string, max: number) =>
  text.length <= max ? text : `${text.slice(0, max)}\n… [truncated; doc_read for the rest]`;

// Fix-guard (2026-12-07): every memory-reviewer write re-sent the whole briefing (15 of 16
// re-briefs in 3 days). A resumed session gets this diff note instead (whole doc if smaller/unknown).
// Guard: conversation-runtime.test.ts "a working-memory write between resumed turns sends a diff note".
export function workingMemoryNote(
  seen: SeenWorking | null,
  now: WorkingMemory | undefined
): string | null {
  if (!seen || !now || seen.revision === now.revision) return null;
  const head = `Working memory updated (rev ${now.revision}):`;
  const whole = `${head}\n${clip(now.content, WORKING_DOC_MAX)}`;
  if (seen.content === null) return whole;
  const [before, after] = [seen.content.split('\n'), now.content.split('\n')];
  const gone = (a: string[], b: Set<string>, mark: string) =>
    a.filter((line) => !b.has(line)).map((line) => `${mark} ${line}`);
  const diff = [...gone(before, new Set(after), '-'), ...gone(after, new Set(before), '+')];
  const text = diff.join('\n');
  return text.length > now.content.length ? whole : `${head}\n${clip(text, WORKING_NOTE_MAX)}`;
}

// Whether a tool call wrote a post (Claude and Codex both report `mcp__unleashd_buddy__post`).
const isPostCall = (part: ContentPart): boolean =>
  part.t === 'tool' && /(^|__|:)post$/.test(part.name);

// Fix-guard (2026-12-07): reviewing every turn cost ~all, 15 turns in 3 days wrote nothing. Owner
// chats always review; a schedule never; any other turn only if it posted.
// Guard: conversation-runtime.test.ts "memory review follows owner chats and posting turns only".
export function reviewsTurn(
  origin: TurnInput['origin'] | null,
  messages: readonly Pick<Message, 'role' | 'body'>[]
): boolean {
  if (origin === 'owner_input' || origin === 'unknown' || origin === null) return true;
  if (origin === 'schedule') return false;
  return messages.some(
    (message) => message.body.t === 'parts' && message.body.parts.some(isPostCall)
  );
}

export interface BuddyTurnPolicySeed {
  readonly memorySnapshot: MemorySnapshot | null;
  readonly audienceKey: string | null;
}

export class BuddyTurnPolicy implements TurnPolicy {
  readonly maxRuntimeMs = null;
  private memory: MemorySnapshot | null;
  private workspaceRoot: string | null = null; // read with the briefing in `prepare`
  private providerAudienceKey: string | null = null; // persisted with the provider session
  // The generation the session was last briefed with; null (new, reset, failed spawn) re-briefs.
  private briefedMemoryGeneration: string | null = null;
  private seenWorking: SeenWorking | null = null;
  // The chat run claimed for a queued message, until `gate` admits it and `startTurn` takes it.
  private pending: Pending | null = null;
  private execution: RunExecution | null = null;
  private grant: GrantRecord | null = null;
  // The origin of the turn in flight; null for an adopted turn (always reviewed).
  private turnOrigin: TurnInput['origin'] | null = null;
  private reviewTicket: { attemptId: string; messageStart: number; context: BuddyContext } | null =
    null;
  constructor(
    private readonly kind: BuddyKind,
    private readonly host: BuddyPolicyHost,
    private readonly dependencies: BuddyTurnPolicyDependencies,
    seed: BuddyTurnPolicySeed
  ) {
    this.memory = seed.memorySnapshot;
    if (seed.audienceKey === null) return;
    const [audienceKey, briefed, revision] = seed.audienceKey.split(SAVED_SEPARATOR);
    this.providerAudienceKey = audienceKey;
    if (briefed === undefined) return;
    this.briefedMemoryGeneration = briefed;
    // Content did not survive the restart: a later edit is sent as the whole (bounded) doc.
    this.seenWorking = { revision: Number(revision ?? -1), content: null };
  }
  private get buddies(): BuddyPolicyPort {
    return this.dependencies.buddies;
  }
  get acceptsUserInput(): boolean {
    return !this.kind.context.automationRunId; // a pre-T11 automation transcript is read-only
  }
  // Pattern: durable-intake (docs/patterns.md#durable-intake). Every queued owner message is a
  // crate `chat` run; the runner's claim (handed to `admitClaim`) is the wake, and the stamp.
  readonly carrier: InputCarrier = {
    put: (conversationId, entry) =>
      this.buddies.queueChat(
        this.turnContext(),
        conversationId,
        entry.message.id,
        encodeEntry(entry)
      ),
    promote: (entry) => this.buddies.promoteChat(entry.message.id),
    cancel: (entry) => this.buddies.cancelChat(entry.message.id),
    settle: () => undefined, // the run settles through `settle`
    stamp: (entry) => this.pending?.t === 'claimed' && this.pending.entryId === entry.message.id,
  };
  admitClaim(entryId: string, run: OwnedChatRun): void {
    this.pending = { t: 'claimed', entryId, run };
    this.host.processQueue();
  }
  gate(input: TurnInput, fromQueue: boolean): TurnGate {
    // A run still armed is this turn's own, or the PREVIOUS one whose settle has not landed: an
    // owner message started under it had no run and let a RETURN start beside it (D3, 2026-10-06).
    if (this.execution) {
      if (input.inputId === this.execution.runId) return 'send';
      if (!fromQueue) return 'enqueue';
      this.host.releaseQueueHead(false);
      return 'wait';
    }
    // Chat turns queue (keeping provenance) and start only once their run is claimed.
    if (!fromQueue) return 'enqueue';
    if (this.pending?.t !== 'claimed') return 'wait';
    this.pending = { t: 'admitted', run: this.pending.run };
    return 'admitted';
  }
  // An admitted turn that never spawned settles its run, or it holds a slot until the lease expires.
  releaseUnspawned(): void {
    if (this.pending?.t !== 'admitted') return;
    const { run } = this.pending;
    this.pending = null;
    this.buddies
      .finishRun(run.id, run.claim_token, { t: 'cancelled', detail: 'Turn did not start' })
      .catch((error) => console.error('[buddies] unspawned run not settled', run.id, error));
  }
  // Stop while the head waits for its run: the message is dropped, and its run cancelled.
  dropWaitingTurn(): boolean {
    if (this.host.hasProcess() || this.pending?.t === 'claimed') return false;
    this.host.dropPendingHead();
    return true;
  }
  /** A runner-owned run's own context, else the conversation's. */
  private turnContext(): BuddyContext {
    return this.execution?.context ?? this.kind.context;
  }
  prepare(input: TurnInput): boolean {
    const context = this.turnContext();
    // A session resumes only under the same audience key; otherwise it starts fresh (history
    // stays). Guard: conversation-runtime.test.ts "session audience key: …".
    const key = sessionAudienceKey(input.origin, this.host.id, context);
    if (this.providerAudienceKey !== key && this.host.hasStartedSession()) {
      console.log(
        `[${this.host.id}] Buddy context reset: the session audience changed or is unknown`
      );
      this.host.resetProcess();
    }
    this.providerAudienceKey = key;
    const current = this.buddies.currentBriefing(context);
    this.memory = createMemorySnapshot(current.briefing, current.memoryGeneration, current.working);
    this.workspaceRoot = current.workingDirectory;
    // Re-brief only on a new generation: 2026-09-20..24 one session carried 44 briefings. Guard:
    // `resumed Buddy turns re-brief only when the memory generation changes`.
    return (this.memory?.generation ?? null) !== this.briefedMemoryGeneration;
  }
  memorySnapshot = (): MemorySnapshot | null => this.memory;
  turnDirectory = (stored: string): string => this.workspaceRoot ?? stored;
  providerPrompt(turn: {
    content: string;
    messageCount: number;
    hasStartedSession: boolean;
    refreshBriefing: boolean;
  }): string {
    const { memory } = this;
    if (!memory) return turn.content;
    if ((turn.messageCount === 0 && !turn.hasStartedSession) || turn.refreshBriefing)
      return buddyBriefedPrompt(this.kind.context, memory, turn.content);
    // The note rides in the briefing envelope, so history and ingest strip it like a briefing.
    const note = workingMemoryNote(this.seenWorking, memory.working);
    if (!note) return turn.content;
    const briefing = { generation: memory.generation, briefing: note };
    return buddyBriefedPrompt(this.kind.context, briefing, turn.content);
  }
  admitted(): void {
    // Every path leaves the provider session holding this generation.
    this.briefedMemoryGeneration = this.memory?.generation ?? null;
    this.seenWorking = this.memory?.working ? { ...this.memory.working } : null;
  }
  preflight = (provider: ProviderName): void => assertBuddyProviderSupportsMcp(provider);
  // Saved with the session: the audience fence plus what it was briefed with.
  audienceKey(): string | undefined {
    if (this.providerAudienceKey === null) return undefined;
    if (this.briefedMemoryGeneration === null) return this.providerAudienceKey;
    const revision = String(this.seenWorking?.revision ?? -1);
    return [this.providerAudienceKey, this.briefedMemoryGeneration, revision].join(SAVED_SEPARATOR);
  }
  sessionReset(): void {
    this.providerAudienceKey = null;
    this.briefedMemoryGeneration = null;
    this.seenWorking = null;
  }
  // One MCP server, one fresh grant. Owner authority only for an owner-authored input (B1).
  startTurn(input: TurnInput, config: ResolvedExecutionConfig) {
    this.turnOrigin = input.origin;
    const owned = this.pending?.t === 'admitted' ? this.pending.run : null;
    if (owned) {
      // The admitted chat run owns this turn; its deadline (never its lease) expires it.
      this.pending = null;
      const { id: runId, claim_token: leaseToken, deadline } = owned;
      const context = { ...this.turnContext(), coordinationRunId: runId };
      this.arm({ runId, leaseToken, deadline, context });
      this.armDeadline();
    }
    assertBuddyProviderSupportsMcp(config.provider);
    const harness = HARNESS_TURN[config.provider];
    const tools = this.buddies.mcpServers({
      context: this.turnContext(),
      conversationId: this.host.id,
      owner: input.origin === 'owner_input',
      subscribes: owned ? 'branch' : 'self', // an owner-typed chat run subscribes its branch
      hooks: harness.hooks,
    });
    this.grant = tools.grant;
    return { mcpServers: tools.servers, extraArgs: harness.args(tools.steering) };
  }
  /** Hold the run a turn executes under. Its lease was just claimed, or renewed at adoption. */
  private arm(run: RunRecord, landed: () => void = () => undefined): void {
    const release = this.buddies.hold(run.runId, run.leaseToken);
    this.execution = { ...run, landed, release, lease: { t: 'held', renewedAt: Date.now() } };
  }
  private disarm(): RunExecution | null {
    const { execution } = this;
    if (execution) clearTimeout(execution.deadlineTimer);
    execution?.release();
    this.execution = null;
    return execution;
  }
  // An adopted turn re-arms only while it still runs: re-arming a deadline that passed unwatched
  // sealed a finished replay as max_runtime_timeout (P1, 2026-10-01; guard:
  // execution-adoption.test.ts "finished during the gap").
  armDeadline(): void {
    const { execution } = this;
    if (!execution) throw new Error('No run to expire: arm it first');
    if (execution.deadline === null) return;
    const delay = Math.max(0, Date.parse(execution.deadline) - Date.now());
    execution.deadlineTimer = setTimeout(() => this.host.maxRuntimeReached(), delay);
    execution.deadlineTimer.unref?.();
  }
  // Every run, live or adopted, chat or runner-owned, settles through `finishRun` and resolves once
  // it landed, so the journal is kept until then.
  settle(outcome: ExecutionOutcome): Promise<void> {
    const execution = this.disarm();
    if (!execution) return Promise.resolve();
    return this.buddies
      .finishRun(execution.runId, execution.leaseToken, outcome)
      .then(execution.landed)
      .then(() => this.host.processQueue()); // the owner message `gate` held for this settle
  }
  spawned(review: { attemptId: string; messageStart: number }): void {
    const reviews = !this.grant || REVIEWS_MEMORY[this.grant.role];
    this.reviewTicket = reviews ? { ...review, context: this.turnContext() } : null;
  }
  adoptionRecord(): PolicyAdoption {
    const { execution, grant } = this;
    if (!execution || !grant)
      throw new Error('A Buddy turn without its run and grant cannot be adopted');
    const { runId, leaseToken, deadline, context } = execution;
    return {
      t: 'buddy',
      grant,
      run: { runId, leaseToken, deadline, context },
      briefedGeneration: this.briefedMemoryGeneration,
      audienceKey: this.providerAudienceKey,
    };
  }
  // This backend replaced the one that spawned the turn: the run keeps its lease and deadline.
  adopt(record: PolicyAdoption, review: AdoptedReview): void {
    if (record.t !== 'buddy') throw new Error(`A Buddy thread cannot adopt a ${record.t} turn`);
    this.grant = adoptedGrant(record.grant);
    this.briefedMemoryGeneration = record.briefedGeneration;
    this.providerAudienceKey = record.audienceKey;
    this.arm(record.run);
    this.spawned(review);
  }
  spawnFailed(): void {
    this.revoke();
    // The briefing in this prompt never reached the provider transcript.
    this.briefedMemoryGeneration = null;
    this.seenWorking = null;
  }
  toolResultParts = (output: unknown): ContentPart[] => commonToolResultParts(output);
  streamCompleted(): void {}
  // Called before completion listeners or processQueue can start another turn.
  reviewCompleted(messages: readonly Message[]): void {
    const ticket = this.reviewTicket;
    if (!ticket) return;
    const turnMessages = messages.slice(ticket.messageStart);
    if (!reviewsTurn(this.turnOrigin, turnMessages)) return;
    try {
      this.buddies.afterTurn({
        attemptId: ticket.attemptId,
        conversationId: this.host.id,
        context: { ...ticket.context },
        completedAt: new Date().toISOString(),
        messages: turnMessages,
      });
    } catch (error) {
      console.error('[buddies] Could not enqueue memory review', this.host.id, error);
    }
  }
  revoke = (): void => this.buddies.revoke(this.host.id);
  // Pattern: lease-heartbeat (docs/patterns.md#lease-heartbeat)
  // THE RENEWAL SITE, on every bridge-clock tick (heartbeats <= 30 s), at most once per
  // BUDDY_RUN_LEASE_RENEW_MS. Not provider progress: a silent hour-long think would need an
  // hour-long lease. Lease and deadline stay separate: a 24 h lease left dead holders' runs
  // `running` 9.5 h (2026-09-30); a short lease as deadline killed chats at 600 s (2026-09-10).
  // `lost`: the claim gate already ended the run; the turn continues unowned, never killed.
  // Guards: run-lease.test.ts "a heartbeating silent turn outlives its lease; …" and "a holder
  // that dies while the backend stays up is cleared within the lease time".
  bridgeAlive(): void {
    const { execution } = this;
    if (execution?.lease.t !== 'held') return;
    if (Date.now() - execution.lease.renewedAt < BUDDY_RUN_LEASE_RENEW_MS) return;
    execution.lease = { t: 'renewing' };
    void this.buddies.renewLease(execution.runId, execution.leaseToken).then((renewal) => {
      if (this.execution !== execution) return; // drained meanwhile; the settle owns it now
      const where = `[${this.host.id}] run ${execution.runId}`;
      if (renewal.kind === 'lost') {
        console.error(
          `${where} lost its lease: the claim gate ended it; the turn continues unowned`
        );
        execution.lease = { t: 'lost' };
        return;
      }
      // 'failed' retries one interval later: the lease still has four intervals to run.
      if (renewal.kind === 'failed') console.warn(`${where} lease renewal failed:`, renewal.error);
      execution.lease = { t: 'held', renewedAt: Date.now() };
    });
  }
  stop(): boolean {
    this.revoke();
    return true;
  }
  // One background turn for a claimed run: resolves once settled; rejects only if it never started.
  runCoordination(
    content: string,
    context: BuddyContext,
    leaseToken: string,
    deadline: string | null,
    owner: boolean
  ): Promise<void> {
    if (this.execution) return Promise.reject(new Error('Conversation is busy'));
    const runId = context.coordinationRunId;
    const { buddyId, workspaceId, parentBuddyConversationId } = this.kind.context;
    if (!runId || !leaseToken || context.buddyId !== buddyId || context.workspaceId !== workspaceId)
      return Promise.reject(new Error('Run identity or lease is missing'));
    const settled = new Promise<void>((landed) =>
      this.arm({ runId, leaseToken, deadline, context }, landed)
    );
    this.armDeadline();
    let refusal = 'The turn did not start';
    const heard = (message: string) => {
      refusal = message;
    };
    this.host.once('buddy-turn-failed', heard);
    try {
      // D9: owner authority only when the runner says every post is the owner's, and never in a
      // branch (task_01a1153f). Guard: buddies-v2 "B1: a seat turn holds owner authority only when …".
      const origin =
        owner && !parentBuddyConversationId ? 'owner_input' : RETURN_ORIGIN[this.host.visibility()];
      this.host.send(sameEitherWay(content), { origin, inputId: runId });
    } catch (error) {
      this.disarm();
      return Promise.reject(error);
    } finally {
      this.host.off('buddy-turn-failed', heard);
    }
    if (this.host.hasProcess()) return settled;
    this.disarm();
    return Promise.reject(new Error(refusal));
  }
}
