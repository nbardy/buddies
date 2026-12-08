import { spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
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
import { type Beat, type CallDeps, modelOf } from './call';
import {
  type InboxCommand,
  type InboxReply,
  createExpeditions,
  graphOfState,
  readState,
  viewOfState,
} from './engine';
import { exec, flockLocks, hash, readJson, writeJson } from './exec';

// --- Standalone turn runner over @nbardy/agent-cli (journaled detach & adoption, zero Buddies server) ---
type Started = { request: RunTurnRequest; conversationId: string; startedAt: number };
type Stopping = { why: 'cancel' | 'timeout' };

async function followTurn(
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
    if (e.type === 'text.delta') {
      text += e.text;
      last = text.slice(-160).trim();
      pulse();
    } else if (e.type === 'tool.use') {
      if (e.phase !== 'completed') tools++;
      last = (e.displayText ?? e.name).slice(0, 160);
      pulse();
    } else if (e.type === 'usage') {
      usages.push(e.usage);
      pulse();
    } else if (e.type === 'error') error = e.message;
    else if (e.type === 'turn.complete' && e.text !== undefined) final = e.text;
  }
  const completion = await handle.completed;
  return { completion, text: final ?? text, error, usage: turnUsage(usages) };
}

export function createStandaloneDeps(runFolder: string): CallDeps {
  const root = path.join(runFolder, 'turns');
  const active = new Map<string, { promise?: Promise<RunTurnOutcome>; handle?: ExecutionHandle }>();
  const dir = (key: string) => path.join(root, createHash('sha256').update(key).digest('hex'));
  const settle = (key: string, outcome: RunTurnOutcome) => {
    const existing = readJson<RunTurnOutcome>(path.join(dir(key), 'outcome.json'));
    if (existing) return existing;
    writeJson(path.join(dir(key), 'outcome.json'), outcome);
    return outcome;
  };
  const fail = (s: Started, cause: string, detail: string) =>
    settle(s.request.key, {
      t: 'failed',
      cause,
      detail,
      usage: turnUsage([]),
      conversationId: s.conversationId,
    });

  async function drive(
    s: Started,
    entry: { handle?: ExecutionHandle },
    beat?: (b: Beat) => void
  ): Promise<RunTurnOutcome> {
    const r = s.request,
      at = dir(r.key),
      journal = path.join(at, 'journal');
    let handle: ExecutionHandle;
    if (readPid(journal) !== null) handle = attachExecution(journal);
    else if (fs.existsSync(path.join(at, 'spawning')))
      return fail(s, 'runner_lost', 'Runner stopped before journaled pid was written');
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
      } catch (e) {
        return fail(s, 'spawn_failed', String(e));
      }
    }
    entry.handle = handle;
    const timer = setTimeout(
      () => {
        writeJson(path.join(at, 'stopping.json'), { why: 'timeout' } satisfies Stopping);
        handle.stop();
        killExecution(handle.pid, journal);
      },
      Math.max(0, s.startedAt + r.maxRuntimeMs - Date.now())
    );
    try {
      const seen = await followTurn(handle, beat, r);
      const stopping = readJson<Stopping>(path.join(at, 'stopping.json'));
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
              : {
                  t: 'failed',
                  cause: reason === 'out_of_tokens' ? 'out_of_tokens' : 'process_exit',
                  detail: seen.error ?? reason,
                  ...base,
                }
      );
    } catch (e) {
      return fail(s, 'runner_lost', `Lost execution journal: ${e}`);
    } finally {
      clearTimeout(timer);
    }
  }

  return {
    async resolve(who) {
      if (who.startsWith('buddy:'))
        throw new Error(
          `${who}: standalone expedition has no Buddies; use claude:<model>, codex:<model>, or gemini:<model>.`
        );
      return modelOf(who);
    },
    async runTurn(request, beat) {
      const r = JSON.parse(JSON.stringify(request)) as RunTurnRequest;
      const at = dir(r.key);
      const started = readJson<Started>(path.join(at, 'request.json'));
      if (started && !isDeepStrictEqual(started.request, r))
        throw new Error(`Different request for turn key ${r.key}`);
      const live = active.get(r.key);
      if (live?.promise) return live.promise;
      const done = readJson<RunTurnOutcome>(path.join(at, 'outcome.json'));
      if (done) return done;
      const s = started ?? { request: r, conversationId: randomUUID(), startedAt: Date.now() };
      if (!started) writeJson(path.join(at, 'request.json'), s);
      const entry: { promise?: Promise<RunTurnOutcome>; handle?: ExecutionHandle } = {};
      active.set(r.key, entry);
      entry.promise = drive(s, entry, beat).finally(() => active.delete(r.key));
      return entry.promise;
    },
    async cancelTurn(key) {
      const at = dir(key);
      const started = readJson<Started>(path.join(at, 'request.json'));
      if (!started || fs.existsSync(path.join(at, 'outcome.json'))) return;
      writeJson(path.join(at, 'stopping.json'), { why: 'cancel' } satisfies Stopping);
      const live = active.get(key);
      if (live?.handle) {
        live.handle.stop();
        killExecution(live.handle.pid, live.handle.journalDir);
        await live.promise?.catch(() => undefined);
        return;
      }
      const journal = path.join(at, 'journal');
      const pid = readPid(journal);
      if (pid !== null) killExecution(pid, journal);
      settle(key, { t: 'cancelled', usage: turnUsage([]), conversationId: started.conversationId });
    },
  };
}

// --- Single-writer runner lock + inbox client ---
const TRY_LOCK = String.raw`
use strict; use Fcntl qw(:flock);
$| = 1;
open(my $fh, '>>', $ARGV[0]) or die "open: $!";
if (flock($fh, LOCK_EX | LOCK_NB)) { print "ok\n"; while (<STDIN>) {} exit 0 }
print "busy\n"; exit 0;
`;

function tryRunnerLock(
  lockFile: string
): Promise<{ held: true; release(): void } | { held: false }> {
  fs.mkdirSync(path.dirname(lockFile), { recursive: true, mode: 0o700 });
  return new Promise((resolve, reject) => {
    const p = spawn('perl', ['-e', TRY_LOCK, lockFile], { stdio: ['pipe', 'pipe', 'pipe'] });
    let out = '';
    p.on('error', reject);
    p.stdout.on('data', (b) => {
      out += b;
      if (out.includes('ok\n')) resolve({ held: true, release: () => p.stdin.end() });
      else if (out.includes('busy\n')) {
        p.stdin.end();
        resolve({ held: false });
      }
    });
  });
}

async function sendInbox(
  folder: string,
  cmd: InboxCommand,
  timeoutMs = 30_000
): Promise<InboxReply> {
  const inbox = path.join(folder, 'inbox'),
    outbox = path.join(folder, 'outbox');
  fs.mkdirSync(inbox, { recursive: true, mode: 0o700 });
  fs.mkdirSync(outbox, { recursive: true, mode: 0o700 });
  writeJson(path.join(inbox, `${Date.now()}-${cmd.id}.json`), cmd);
  const replyFile = path.join(outbox, `${cmd.id}.json`);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const r = readJson<InboxReply>(replyFile);
    if (r) {
      fs.rmSync(replyFile, { force: true });
      return r;
    }
    await new Promise((res) => setTimeout(res, 100));
  }
  throw new Error(`Timed out waiting for runner reply to ${cmd.do}`);
}

// --- 6-command standalone CLI: run | status | abort | rewrite | answer | stop ---
export const runHome = (env = process.env) =>
  env.EXPEDITION_HOME ?? path.join(os.homedir(), '.expedition', 'runs');

function parseFlags(args: string[]) {
  const pos: string[] = [];
  const flags: Record<string, string | boolean> = {};
  for (let i = 0; i < args.length; i++) {
    const a = args[i]!;
    if (a.startsWith('--')) {
      const k = a.slice(2);
      const next = args[i + 1];
      if (['json', 'detach', 'keep-worktrees'].includes(k) || !next || next.startsWith('--'))
        flags[k] = true;
      else {
        flags[k] = next;
        i++;
      }
    } else pos.push(a);
  }
  return { pos, flags };
}

async function stayRunning(
  host: ReturnType<typeof createExpeditions>,
  id: string,
  release: () => void,
  json: boolean
) {
  const stopWatch = host.watchInbox(id);
  let detached = false;
  const onSig = () => {
    detached = true;
    stopWatch();
    release();
    if (!json)
      console.error(
        `\nDetached from ${id}. Resume: expedition run --id ${id} | Stop: expedition stop ${id}`
      );
    process.exit(0);
  };
  process.on('SIGINT', onSig);
  process.on('SIGTERM', onSig);
  try {
    for (;;) {
      const v = host.view(id);
      if (['met', 'stopped'].includes(v.status)) return v;
      await new Promise((r) => setTimeout(r, 250));
      if (detached) return v;
    }
  } finally {
    process.off('SIGINT', onSig);
    process.off('SIGTERM', onSig);
    stopWatch();
    release();
  }
}

export async function main(argv: string[]): Promise<number> {
  const [sub, ...rest] = argv;
  const { pos, flags } = parseFlags(rest);
  const home = runHome();
  const json = Boolean(flags.json);
  const print = (v: unknown) =>
    console.log(
      json ? JSON.stringify(v, null, 2) : typeof v === 'string' ? v : JSON.stringify(v, null, 2)
    );

  if (!sub || sub === 'help' || sub === '--help') {
    console.log('Usage: expedition <run|status|abort|rewrite|answer|stop> [args] [--json]');
    return 0;
  }

  if (sub === 'status') {
    const id = pos[0];
    if (!id) {
      const ids = fs.existsSync(home)
        ? fs.readdirSync(home).filter((d) => fs.existsSync(path.join(home, d, 'state.json')))
        : [];
      const rows = ids.map((d) => viewOfState(readState(path.join(home, d))!));
      print(rows);
      return 0;
    }
    const state = readState(path.join(home, id));
    if (!state) throw new Error(`No expedition ${id}`);
    print({ id, view: viewOfState(state), graph: graphOfState(state) });
    return 0;
  }

  if (sub === 'run') {
    const planArg = pos[0];
    const id = typeof flags.id === 'string' ? flags.id : randomUUID().slice(0, 8);
    const folder = path.join(home, id);
    if (flags.detach) {
      const child = spawn(
        process.execPath,
        [process.argv[1]!, 'run', ...(planArg ? [planArg] : []), '--id', id],
        {
          detached: true,
          stdio: 'ignore',
          env: process.env,
        }
      );
      child.unref();
      print({ id, detached: true, pid: child.pid });
      return 0;
    }
    const lock = await tryRunnerLock(path.join(folder, 'runner.lock'));
    if (!lock.held) throw new Error(`Expedition ${id} already has an active runner`);
    const host = createExpeditions({
      root: home,
      gate: { t: 'enabled' },
      locks: flockLocks(),
      ...createStandaloneDeps(folder),
    });
    try {
      if (planArg) {
        const file = path.resolve(planArg);
        const source = fs.readFileSync(file, 'utf8');
        const top = await exec('git', process.cwd(), ['rev-parse', '--show-toplevel']);
        await host.launch({
          id,
          file,
          hash: hash(source),
          repo: top.code === 0 ? top.stdout.trim() : process.cwd(),
        });
      } else {
        await host.boot(id);
        if (host.view(id).status === 'held')
          await host.act(id, { t: 'owner' }, 'continue', 'resumed via CLI');
      }
    } catch (e) {
      lock.release();
      throw e;
    }
    const finalView = await stayRunning(host, id, lock.release, json);
    print(finalView);
    return finalView.status === 'met' ? 0 : 1;
  }

  const id = pos[0];
  if (!id) throw new Error(`expedition ${sub} requires <id>`);
  const folder = path.join(home, id);
  const cmdId = randomUUID().slice(0, 8);
  let cmd: InboxCommand;
  if (sub === 'abort') {
    const key = pos[1];
    if (!key) throw new Error('expedition abort <id> <stepKey> [--why text]');
    cmd = {
      id: cmdId,
      do: 'abort',
      key,
      why: typeof flags.why === 'string' ? flags.why : 'aborted via CLI',
    };
  } else if (sub === 'rewrite') {
    const planFile = pos[1];
    if (!planFile) throw new Error('expedition rewrite <id> <plan.ts> [--why text]');
    fs.copyFileSync(path.resolve(planFile), path.join(folder, 'plan.expedition.ts'));
    cmd = {
      id: cmdId,
      do: 'rewrite',
      why: typeof flags.why === 'string' ? flags.why : 'rewritten via CLI',
    };
  } else if (sub === 'answer') {
    const [, key, raw] = pos;
    if (!key || raw === undefined) throw new Error('expedition answer <id> <questionKey> <value>');
    const value = raw === 'true' ? true : raw === 'false' ? false : raw;
    cmd = { id: cmdId, do: 'answer', key, value };
  } else if (sub === 'stop') {
    cmd = {
      id: cmdId,
      do: 'stop',
      why: typeof flags.why === 'string' ? flags.why : 'stopped via CLI',
      ...(flags['keep-worktrees'] ? { keepWorktrees: true } : {}),
    };
  } else {
    throw new Error(`Unknown command: ${sub}`);
  }

  const lock = await tryRunnerLock(path.join(folder, 'runner.lock'));
  if (!lock.held) {
    const reply = await sendInbox(folder, cmd);
    if (!reply.ok) throw new Error(reply.error);
    print(reply.view ?? reply);
    return 0;
  }
  const host = createExpeditions({
    root: home,
    gate: { t: 'enabled' },
    locks: flockLocks(),
    ...createStandaloneDeps(folder),
  });
  await host.boot(id);
  const reply = await host.applyInbox(id, cmd);
  if (!reply.ok) {
    lock.release();
    throw new Error(reply.error);
  }
  if (sub === 'stop' || sub === 'abort') {
    lock.release();
    print(reply.view ?? reply);
    return 0;
  }
  const finalView = await stayRunning(host, id, lock.release, json);
  print(finalView);
  return finalView.status === 'met' ? 0 : 1;
}

if (process.argv[1] && path.resolve(process.argv[1]) === path.resolve(__filename)) {
  main(process.argv.slice(2))
    .then((code) => {
      process.exitCode = code;
    })
    .catch((e) => {
      console.error(String(e));
      process.exitCode = 1;
    });
}
