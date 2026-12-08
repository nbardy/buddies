import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import {
  type ExecuteCommandRequest,
  type ExecutionHandle,
  type UnifiedAgentEvent,
  attachExecution,
  executeCommand,
  killExecution,
  readPid,
} from '@nbardy/agent-cli';
import { priceUsd, turnUsage } from '../providers/pricing';
import type { RunTurnOutcome, RunTurnRequest } from '../turns/run-turn';
import { modelOf } from './call';
import { labelled } from './ports';
import type { Beat, CallDeps } from './types';

// The expedition CLI's turns, with no server: one agent-cli execution journal per turn key under
// `<run>/turns/<sha256(key)>/`, so a runner killed mid-turn (SIGINT detach, SIGKILL, reboot of the
// runner only) is followed again from byte 0 by the next runner, never spawned twice. Inherited
// from run-turn.ts: the key is the idempotency key, and a different request under a known key is
// an error, not a second turn (T14).
//
// turns/<h>/request.json   { request, conversationId, startedAt }   written before the spawn
// turns/<h>/journal/       agent-cli's execution journal (pid, stdout, stderr, exit.json)
// turns/<h>/stopping.json  why this runner ended it ('cancel' | 'timeout'), before the signal
// turns/<h>/outcome.json   the settled RunTurnOutcome; every later runTurn returns it

type Started = { request: RunTurnRequest; conversationId: string; startedAt: number };
type Stopping = { why: 'cancel' | 'timeout' };

const write = (file: string, value: unknown) => {
  fs.writeFileSync(`${file}.tmp`, JSON.stringify(value), { mode: 0o600 });
  fs.renameSync(`${file}.tmp`, file);
};
const read = <T>(file: string): T | undefined => {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8')) as T;
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === 'ENOENT') return undefined;
    throw e;
  }
};

/** Runs agents beside the owner's work at background priority; `EXPEDITION_QOS=off` opts out.
 * `taskpolicy -c utility` + nice 10, as agent-build does, not `-b`, which also throttles network. */
export function qosPrefix(
  env: NodeJS.ProcessEnv = process.env,
  platform: NodeJS.Platform = process.platform
): string[] {
  const qos = env.EXPEDITION_QOS ?? 'utility';
  if (qos === 'off') return [];
  if (qos !== 'utility' && qos !== 'background')
    throw new Error(`EXPEDITION_QOS must be utility, background or off, not ${qos}`);
  const nice = ['nice', '-n', '10'];
  return platform === 'darwin' && fs.existsSync('/usr/sbin/taskpolicy')
    ? ['/usr/sbin/taskpolicy', '-c', qos, ...nice]
    : nice;
}

/** Folds one execution's events into a turn outcome, emitting beats as it goes. */
async function follow(
  handle: ExecutionHandle,
  beat: ((b: Beat) => void) | undefined,
  seat: { provider: string; model: string }
) {
  let text = '',
    final: string | undefined,
    error: string | undefined,
    tools = 0,
    last: string | undefined;
  const usages: Extract<UnifiedAgentEvent, { type: 'usage' }>['usage'][] = [];
  const pulse = () => {
    const usage = turnUsage(usages);
    const priced =
      usage.t === 'reported'
        ? priceUsd(seat.provider as Parameters<typeof priceUsd>[0], seat.model, {
            ...usage.tokens,
            reportedCostUsd: 0,
          })
        : undefined;
    beat?.({
      at: Date.now(),
      phase: 'running',
      pid: handle.pid,
      tools,
      ...(usage.t === 'reported'
        ? {
            tokens: {
              in: usage.tokens.input + usage.tokens.cacheRead + usage.tokens.cacheWrite,
              out: usage.tokens.output,
            },
          }
        : {}),
      ...(priced?.t === 'priced' ? { usd: priced.usd } : {}),
      ...(last ? { last } : {}),
    });
  };
  pulse();
  for await (const e of handle.events) {
    switch (e.type) {
      case 'text.delta':
        text += e.text;
        last = text.slice(-160).trim();
        pulse();
        break;
      case 'tool.use':
        if (e.phase !== 'completed') tools++;
        last = (e.displayText ?? e.name).slice(0, 160);
        pulse();
        break;
      case 'usage':
        usages.push(e.usage);
        pulse();
        break;
      case 'error':
        error = e.message;
        break;
      case 'turn.complete':
        if (e.text !== undefined) final = e.text;
        break;
      default:
        break;
    }
  }
  const completion = await handle.completed;
  return { completion, text: final ?? text, error, usage: turnUsage(usages) };
}

export function createStandaloneDeps(runFolder: string): CallDeps {
  const root = path.join(runFolder, 'turns');
  type Active = { promise?: Promise<RunTurnOutcome>; handle?: ExecutionHandle };
  const active = new Map<string, Active>();
  const dir = (key: string) => path.join(root, createHash('sha256').update(key).digest('hex'));
  const settle = (key: string, outcome: RunTurnOutcome): RunTurnOutcome => {
    const existing = read<RunTurnOutcome>(path.join(dir(key), 'outcome.json'));
    if (existing) return existing; // a cancel already settled it
    write(path.join(dir(key), 'outcome.json'), outcome);
    return outcome;
  };
  const failed = (s: Started, cause: string, detail: string): RunTurnOutcome =>
    settle(s.request.key, {
      t: 'failed',
      cause,
      detail,
      usage: turnUsage([]),
      conversationId: s.conversationId,
    });

  async function drive(
    s: Started,
    entry: Active,
    beat?: (b: Beat) => void
  ): Promise<RunTurnOutcome> {
    const r = s.request,
      at = dir(r.key),
      journal = path.join(at, 'journal');
    let handle: ExecutionHandle;
    if (readPid(journal) !== null) handle = attachExecution(journal);
    else if (fs.existsSync(path.join(at, 'spawning')))
      // Died between the request and the spawn's pid: there may be a process nobody can follow.
      // Never respawn under the same key; the engine retries it as a new attempt (transport).
      return failed(
        s,
        'runner_lost',
        'The runner stopped before this turn had a journaled process'
      );
    else {
      fs.writeFileSync(path.join(at, 'spawning'), '');
      try {
        handle = executeCommand({
          harness: r.provider,
          mode: 'conversation',
          prompt: r.prompt,
          cwd: r.cwd,
          model: r.model,
          ...(r.effort ? { reasoningEffort: r.effort } : {}),
          ...(r.capabilities ? { capabilities: r.capabilities } : { yolo: false }),
          journalDir: journal,
        } as ExecuteCommandRequest);
      } catch (error) {
        return failed(s, 'spawn_failed', String(error));
      }
    }
    entry.handle = handle;
    // The deadline counts from the first spawn, across adoptions.
    const timer = setTimeout(
      labelled('expedition-turn-deadline', () => {
        write(path.join(at, 'stopping.json'), { why: 'timeout' } satisfies Stopping);
        handle.stop();
        killExecution(handle.pid, journal);
      }),
      Math.max(0, s.startedAt + r.maxRuntimeMs - Date.now())
    );
    try {
      const seen = await follow(handle, beat, r);
      const stopping = read<Stopping>(path.join(at, 'stopping.json'));
      const base = { usage: seen.usage, conversationId: s.conversationId };
      const { reason } = seen.completion;
      return settle(
        r.key,
        stopping?.why === 'cancel'
          ? { t: 'cancelled', ...base }
          : stopping?.why === 'timeout'
            ? {
                t: 'failed',
                cause: 'max_runtime_timeout',
                detail: `Stopped after ${r.maxRuntimeMs} ms`,
                ...base,
              }
            : reason === 'success'
              ? { t: 'complete', text: seen.text, ...base }
              : reason === 'out_of_tokens'
                ? { t: 'failed', cause: 'out_of_tokens', detail: seen.error ?? reason, ...base }
                : reason === 'killed'
                  ? { t: 'failed', cause: 'process_killed', detail: seen.error ?? reason, ...base }
                  : { t: 'failed', cause: 'process_exit', detail: seen.error ?? reason, ...base }
      );
    } catch (error) {
      return failed(s, 'runner_lost', `Lost the execution journal: ${error}`);
    } finally {
      clearTimeout(timer);
    }
  }

  return {
    async resolve(who) {
      if (who.startsWith('buddy:'))
        throw new Error(
          `${who}: a standalone expedition has no Buddies. Name a concrete seat instead, e.g. claude:claude-sonnet-5-5:high, codex:gpt-6.1-sol:low or gemini:<model>.`
        );
      return modelOf(who);
    },
    async runTurn(request, beat) {
      if (
        !request.key ||
        !Number.isSafeInteger(request.maxRuntimeMs) ||
        request.maxRuntimeMs <= 0 ||
        request.maxRuntimeMs > 2_147_483_647
      )
        throw new RangeError('A key and a positive timer-safe maxRuntimeMs are required');
      const r = JSON.parse(JSON.stringify(request)) as RunTurnRequest;
      const at = dir(r.key);
      const started = read<Started>(path.join(at, 'request.json'));
      if (started && !isDeepStrictEqual(started.request, r))
        throw new Error(`Different request for turn key ${r.key}`);
      const running = active.get(r.key);
      if (running?.promise) return running.promise;
      const settled = read<RunTurnOutcome>(path.join(at, 'outcome.json'));
      if (settled) return settled;
      const s = started ?? { request: r, conversationId: randomUUID(), startedAt: Date.now() };
      if (!started) {
        fs.mkdirSync(at, { recursive: true, mode: 0o700 });
        write(path.join(at, 'request.json'), s);
      }
      // Registered before drive() runs, so a cancel during the spawn finds the handle.
      const entry: Active = {};
      active.set(r.key, entry);
      entry.promise = drive(s, entry, beat).finally(() => active.delete(r.key));
      return entry.promise;
    },
    async cancelTurn(key) {
      const at = dir(key);
      const started = read<Started>(path.join(at, 'request.json'));
      if (!started || fs.existsSync(path.join(at, 'outcome.json'))) return;
      write(path.join(at, 'stopping.json'), { why: 'cancel' } satisfies Stopping);
      const running = active.get(key);
      if (running?.handle) {
        running.handle.stop();
        killExecution(running.handle.pid, running.handle.journalDir);
        await running.promise?.catch(() => undefined);
        return;
      }
      // Not followed by this runner (a previous runner's turn, or one not spawned yet): kill
      // whatever its journal names and settle it here.
      const journal = path.join(at, 'journal');
      const pid = readPid(journal);
      if (pid !== null) killExecution(pid, journal);
      if (!running)
        settle(key, {
          t: 'cancelled',
          usage: turnUsage([]),
          conversationId: started.conversationId,
        });
      else await running.promise?.catch(() => undefined);
    },
  };
}
