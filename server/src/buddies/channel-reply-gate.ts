import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ExecuteCommandRequest } from '@nbardy/agent-cli';
import { PI_RESTRICTED_FLAGS, executeCommand } from '@nbardy/agent-cli';
import type { ConversationConfig, Provider, ResolvedExecutionConfig } from '@unleashd/shared';
import { runDetached } from './detached-cli';

// The thread follow-up gate: a bare CLI run on the Buddy's seat model (no MCP, tools or retained
// session files; a scratch cwd). Only `<yes>`/`<no>`; anything else, or rambling past
// GATE_MAX_CHARS (stopped early), is `unparseable`, so the Buddy stays silent.

export type GateVerdict =
  | { kind: 'respond' }
  | { kind: 'pass' }
  | { kind: 'unparseable'; output: string }
  | { kind: 'failed'; reason: string };

// `config`: the Buddy's seat config in the thread, never a profile harness that may be down.
export type ReplyGate = (input: {
  config: ConversationConfig;
  prompt: string;
}) => Promise<GateVerdict>;

const GATE_MAX_CHARS = 32;
const GATE_TIMEOUT_MS = 90_000;

export function parseGateVerdict(output: string): GateVerdict {
  switch (output.trim()) {
    case '<yes>':
      return { kind: 'respond' };
    case '<no>':
      return { kind: 'pass' };
    case '': // a harness failure, not a `<no>`: the visible notice of any failed gate
      return { kind: 'failed', reason: 'no answer' };
    default:
      return { kind: 'unparseable', output };
  }
}

// Pattern: table-driven (docs/patterns.md#table-driven)
/** Read-only, no-persistence flags per harness (gate and memory reviewer): a persisted gate
 * transcript would be imported by the disk adapters as a conversation. */
export const RESTRICTED_FLAGS = {
  claude: ['--setting-sources', '', '--no-session-persistence'],
  codex: ['--ephemeral', '--ignore-user-config', '--ignore-rules', '-s', 'read-only'],
  muse: [
    '--no-session-log',
    '--no-foreign-personal-context',
    '--disable-shell',
    '--disable-write',
    '--disable-web-tools',
  ],
  cursor: ['--mode', 'ask'],
};

const GATE_HARNESSES: Record<
  Provider,
  { args: (directory: string) => string[]; effort: boolean } | null
> = {
  claude: { args: () => ['--tools', '', ...RESTRICTED_FLAGS.claude], effort: true },
  codex: { args: () => RESTRICTED_FLAGS.codex, effort: true },
  muse: { args: () => RESTRICTED_FLAGS.muse, effort: true },
  // Cursor: `--mode ask` is read-only (a tool.use ends the gate); the scratch cwd needs `--trust`
  // or it refuses to start; runDetached deletes its transcript; effort lives in the model id.
  cursor: { args: () => [...RESTRICTED_FLAGS.cursor, '--trust'], effort: false },
  pi: { args: () => [...PI_RESTRICTED_FLAGS], effort: true },
  opencode: null,
  // A tool-free agent, state in scratch. Guard: "Antigravity follow-ups gate on the seat model".
  gemini: { args: antigravityGateArgs, effort: true },
};

function antigravityGateArgs(directory: string): string[] {
  const agent = path.join(directory, '.agents', 'agents', 'reply-gate');
  fs.mkdirSync(agent, { recursive: true });
  fs.writeFileSync(
    path.join(agent, 'agent.md'),
    [
      '---',
      'name: reply-gate',
      'description: Decide whether to reply to a thread message using the supplied context.',
      'tools: []',
      'skills: []',
      'subagent: false',
      'commandExecutionPolicy: off',
      '---',
      'Use only the supplied context. Answer with exactly <yes> or <no>.',
      '',
    ].join('\n')
  );
  return [
    '--gemini-dir',
    path.join(directory, 'state'),
    '--include-default-customizations=false',
    '--agent',
    'reply-gate',
  ];
}

async function runGate(
  execute: typeof executeCommand,
  request: ExecuteCommandRequest
): Promise<GateVerdict> {
  const deadline = AbortSignal.timeout(GATE_TIMEOUT_MS);
  let output = '';
  let providerError = '';
  let violation: GateVerdict | null = null;
  const result = await runDetached(execute, request, deadline, (event, stop) => {
    if (event.type === 'text.delta') output += event.text;
    if (event.type === 'error' || event.type === 'out_of_tokens') providerError = event.message;
    // Guard: buddies-v2 "native child events cannot bypass restricted Buddy runs".
    const broken =
      event.type === 'tool.use'
        ? `(called tool ${event.name})`
        : event.type === 'subagent.state'
          ? `(sub-agent ${event.operation})`
          : output.length > GATE_MAX_CHARS
            ? output
            : null;
    if (broken !== null) {
      violation ??= { kind: 'unparseable', output: broken };
      stop();
    }
  });
  if (violation) return violation;
  if (deadline.aborted)
    return { kind: 'failed', reason: `no answer within ${GATE_TIMEOUT_MS / 1000}s` };
  const completion = result();
  if (completion.reason !== 'success')
    return {
      kind: 'failed',
      reason: `gate run ended: ${completion.reason}${providerError ? ` (${providerError})` : ''}`,
    };
  return parseGateVerdict(output);
}

export function createCliReplyGate(ports: {
  resolveExecution(config: ConversationConfig): Promise<ResolvedExecutionConfig>;
  execute?: typeof executeCommand;
}): ReplyGate {
  return async ({ config, prompt }) => {
    const execution = await ports.resolveExecution(config);
    const gate = GATE_HARNESSES[execution.provider];
    if (!gate)
      return { kind: 'failed', reason: `no reply gate for provider ${execution.provider}` };
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'unleashd-reply-gate-'));
    try {
      return await runGate(ports.execute ?? executeCommand, {
        harness: execution.provider,
        mode: 'conversation',
        prompt,
        cwd: directory,
        model: execution.modelId,
        ...(gate.effort ? { reasoningEffort: execution.reasoningEffort } : {}),
        yolo: false,
        detached: true,
        extraArgs: gate.args(directory),
      } as ExecuteCommandRequest);
    } finally {
      fs.rmSync(directory, { recursive: true, force: true });
    }
  };
}
