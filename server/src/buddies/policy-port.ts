import type { McpServerSpec } from '@nbardy/agent-cli';
import type { BuddyContext } from '@unleashd/shared';
import { TURN_MAX_RUNTIME_MS } from '../constants/timeouts';
import type { ExecutionOutcome } from '../turns/execution-state';
import type { Briefings, ResolvedBuddyConversation } from './briefing';
import type { GrantRecord, Grants, Subscribes, TurnGrant } from './grants';
import type { HookSet, SteeringEndpoint } from './harness-steering';
import { MCP_SERVER_NAME } from './mcp';
import type { CompletedBuddyTurn, MemoryReviewer } from './memory-review';
import type { LeaseRenewal, Runner } from './runner';

/** The narrow interface BuddyTurnPolicy (turn-policy.ts) calls for everything Buddy-specific. */
export interface BuddyPolicyPort {
  currentBriefing(context: BuddyContext): ResolvedBuddyConversation;
  /** A queued owner message becomes a `chat` run named by the message id (idempotent). */
  queueChat(context: BuddyContext, conversationId: string, turnId: string, body: string): void;
  promoteChat(turnId: string): void;
  cancelChat(turnId: string): void;
  /** One server, one fresh grant. `owner` only for an owner-authored input (B1). */
  mcpServers(turn: {
    context: BuddyContext;
    conversationId: string;
    owner: boolean;
    subscribes: Subscribes;
    hooks: HookSet;
  }): BuddyTurnTools;
  builderMcpServers(conversationId: string): TurnTools;
  /** The turn's holder is alive: push its run's lease forward (Pattern: lease-heartbeat). */
  renewLease(runId: string, leaseToken: string): Promise<LeaseRenewal>;
  /** This turn executes `runId`: the claim gate renews it first, until the release. */
  hold(runId: string, leaseToken: string): () => void;
  /** Settle a run (revoking its grants); resolves once landed or already ended (lease_lost). */
  finishRun(runId: string, leaseToken: string, outcome: ExecutionOutcome): Promise<void>;
  revoke(conversationId: string): void;
  /** After a successful turn whose role reviews memory (grants.ts REVIEWS_MEMORY). */
  afterTurn(turn: CompletedBuddyTurn): void;
}

/** One turn's MCP servers and the grant they carry (kept so the turn can be adopted). */
export interface TurnTools {
  servers: Record<string, McpServerSpec>;
  grant: GrantRecord;
}

/** A Buddy worker turn's tools, plus where its harness hook reports native tool uses. */
export interface BuddyTurnTools extends TurnTools {
  steering: SteeringEndpoint;
}

export function createBuddyPolicyPort(deps: {
  runner: Runner;
  grants: Grants;
  briefings: Briefings;
  reviewer: MemoryReviewer;
  spec(grant: TurnGrant): McpServerSpec;
  steering(): SteeringEndpoint;
}): BuddyPolicyPort {
  const { runner, grants } = deps;
  // A chat deadline shorter than the turn budget (a 600 s claim lease) killed healthy owner chats
  // on 2026-09-10. The lease is a separate heartbeat and is NOT checked here. Guard: buddies-v2.
  if (runner.chatDeadlineMs < TURN_MAX_RUNTIME_MS)
    throw new Error(`Buddy chat deadline ${runner.chatDeadlineMs} ms < TURN_MAX_RUNTIME_MS`);
  // A new turn's grant replaces whatever this conversation still held.
  const tools = (conversationId: string, grant: TurnGrant, owner = false): TurnTools => {
    if (owner) grants.promoteToOwner(conversationId);
    return { servers: { [MCP_SERVER_NAME]: deps.spec(grant) }, grant: grants.record(grant.token) };
  };
  return {
    currentBriefing: (context) => deps.briefings.current(context),
    queueChat: (...args) => runner.queueChat(...args),
    promoteChat: (turnId) => runner.promoteChat(turnId),
    cancelChat: (turnId) => runner.cancelChat(turnId),
    mcpServers({ context, conversationId, owner, subscribes, hooks }) {
      grants.revokeConversation(conversationId);
      const { buddyId, workspaceId, coordinationRunId } = context;
      const runId = coordinationRunId ?? null;
      const issued = { role: 'worker', buddyId, workspaceId, conversationId, runId } as const;
      const grant = grants.issueBuddy({ ...issued, subscribes, hooks });
      return { ...tools(conversationId, grant, owner), steering: deps.steering() };
    },
    builderMcpServers(conversationId) {
      grants.revokeConversation(conversationId);
      return tools(conversationId, grants.issueBuilder(conversationId));
    },
    renewLease: (runId, leaseToken) => runner.renew(runId, leaseToken),
    hold: (runId, leaseToken) => runner.hold(runId, leaseToken),
    finishRun: (runId, leaseToken, outcome) => runner.finishRun(runId, leaseToken, outcome),
    revoke: (conversationId) => grants.revokeConversation(conversationId),
    afterTurn: (turn) => deps.reviewer.enqueue(turn),
  };
}
