import { spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { parseArgs } from 'node:util';
import {
  type ExecuteCommandRequest,
  type ExecutionHandle,
  type UnifiedAgentEvent,
  attachExecution,
  executeCommand,
  killExecution,
  readPid,
} from '@nbardy/agent-cli';
import type { ExpeditionProposal } from '@unleashd/shared';
import { priceUsd, turnUsage } from '../providers/pricing';
import {
  type Beat,
  type CallDeps,
  type ExpeditionBoardLease,
  type RunTurnOutcome,
  type RunTurnRequest,
  modelOf,
  withBoardCapabilities,
  withBoardPrompt,
} from './call';
import { type CtlCommand, createExpeditions, graphOfState, readState, viewOfState } from './engine';
import { exec, flockLocks, hash, readJson, writeJson } from './exec';
import { assertUnchanged, checkPlan } from './propose';

export type ExpeditionBoardClient = {
  openTurn(req: {
    stepKey: string;
    title: string;
    provider: string;
    model: string;
  }): Promise<ExpeditionBoardLease | undefined>;
  closeTurn(lease: ExpeditionBoardLease): Promise<void>;
  pauseBoard(): Promise<void>;
  closeBoard(): Promise<void>;
};

export function createBoardClient(
  env: NodeJS.ProcessEnv = process.env
): ExpeditionBoardClient | undefined {
  const baseUrl = env.EXPEDITION_BOARD_URL?.trim().replace(/\/+$/, '');
  const secret = env.EXPEDITION_BOARD_SECRET?.trim();
  if (!baseUrl || !secret) return undefined;
  const postJson = async (pathname: string, payload: unknown): Promise<Response | undefined> => {
    try {
      return await fetch(`${baseUrl}${pathname}`, {
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          authorization: `Bearer ${secret}`,
        },
        body: JSON.stringify(payload),
        signal: AbortSignal.timeout(5_000),
      });
    } catch {
      return undefined;
    }
  };
  return {
    async openTurn(req) {
      const res = await postJson('/expedition/turn/open', req);
      if (!res?.ok) return undefined;
      try {
        return (await res.json()) as ExpeditionBoardLease;
      } catch {
        return undefined;
      }
    },
    async closeTurn(lease) {
      await postJson('/expedition/turn/close', { bearer: lease.bearer, buddyId: lease.buddyId });
    },
    async pauseBoard() {
      await postJson('/expedition/board/pause', {});
    },
    async closeBoard() {
      await postJson('/expedition/board/close', {});
    },
  };
}

// Standalone turn runner over @nbardy/agent-cli: journalDir gives detach & adoption for free.
export function createStandaloneDeps(
  runFolder: string,
  board: ExpeditionBoardClient | undefined = createBoardClient()
): CallDeps {
  const root = path.join(runFolder, 'turns');
  const live = new Map<string, { handle?: ExecutionHandle; promise?: Promise<RunTurnOutcome> }>();
  const dir = (key: string) => path.join(root, createHash('sha256').update(key).digest('hex'));
  const settle = (key: string, o: RunTurnOutcome) => {
    const file = path.join(dir(key), 'outcome.json');
    const prev = readJson<RunTurnOutcome>(file);
    if (prev) return prev;
    writeJson(file, o);
    return o;
  };

  async function drive(
    r: RunTurnRequest,
    entry: { handle?: ExecutionHandle },
    beat?: (b: Beat) => void
  ): Promise<RunTurnOutcome> {
    const at = dir(r.key),
      journal = path.join(at, 'journal');
    const adopting = readPid(journal) !== null;
    const lease =
      !adopting && board
        ? await board.openTurn({
            stepKey: r.key,
            title: r.title,
            provider: r.provider,
            model: r.model,
          })
        : undefined;
    let handle: ExecutionHandle;
    try {
      const turnPrompt = lease ? withBoardPrompt(r.prompt, lease) : r.prompt;
      const access = lease
        ? withBoardCapabilities(r.capabilities, lease)
        : r.capabilities
          ? { capabilities: r.capabilities }
          : { yolo: false as const };
      handle = adopting
        ? attachExecution(journal)
        : executeCommand({
            harness: r.provider,
            mode: 'conversation',
            prompt: turnPrompt,
            cwd: r.cwd,
            model: r.model,
            ...(r.effort ? { reasoningEffort: r.effort } : {}),
            ...(r.resumeSessionId ? { resumeSessionId: r.resumeSessionId } : {}),
            ...access,
            journalDir: journal,
          } as ExecuteCommandRequest);
    } catch (e) {
      if (lease) await board?.closeTurn(lease);
      return settle(r.key, {
        t: 'failed',
        cause: 'spawn_failed',
        detail: String(e),
        usage: turnUsage([]),
      });
    }
    entry.handle = handle;
    let stopWhy: 'cancel' | 'timeout' | undefined;
    const timer = setTimeout(() => {
      stopWhy = 'timeout';
      handle.stop();
      killExecution(handle.pid, journal);
    }, r.maxRuntimeMs);
    // Fix-guard: the host used to mint a random UUID here, so no step's transcript link ever
    // opened (2026-12-16). The owner's list names a discovered transcript by its harness session
    // id, which `session.started` carries; a later one corrects an id agent-cli minted itself.
    let session: string | undefined;
    let text = '',
      final: string | undefined,
      err: string | undefined,
      tools = 0,
      last: string | undefined;
    const usages: Extract<UnifiedAgentEvent, { type: 'usage' }>['usage'][] = [];
    const pulse = () => {
      const u = turnUsage(usages);
      const p =
        u.t === 'reported'
          ? priceUsd(r.provider as Parameters<typeof priceUsd>[0], r.model, {
              ...u.tokens,
              reportedCostUsd: 0,
            })
          : undefined;
      beat?.({
        at: Date.now(),
        phase: 'running',
        pid: handle.pid,
        tools,
        ...(u.t === 'reported'
          ? {
              tokens: {
                in: u.tokens.input + u.tokens.cacheRead + u.tokens.cacheWrite,
                out: u.tokens.output,
              },
            }
          : {}),
        ...(p?.t === 'priced' ? { usd: p.usd } : {}),
        ...(last ? { last } : {}),
      });
    };
    try {
      pulse();
      for await (const e of handle.events) {
        if (e.type === 'session.started') session = e.sessionId;
        else if (e.type === 'text.delta') {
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
        } else if (e.type === 'error') err = e.message;
        else if (e.type === 'turn.complete' && e.text !== undefined) final = e.text;
      }
      const { reason } = await handle.completed;
      const base = { usage: turnUsage(usages), ...(session ? { conversationId: session } : {}) };
      if (fs.existsSync(path.join(at, 'cancelled'))) stopWhy = 'cancel';
      return settle(
        r.key,
        stopWhy === 'cancel'
          ? { t: 'cancelled', ...base }
          : stopWhy === 'timeout'
            ? {
                t: 'failed',
                cause: 'max_runtime_timeout',
                detail: `Stopped after ${r.maxRuntimeMs} ms`,
                ...base,
              }
            : reason === 'success'
              ? { t: 'complete', text: final ?? text, ...base }
              : {
                  t: 'failed',
                  cause: reason === 'out_of_tokens' ? 'out_of_tokens' : 'process_exit',
                  detail: err ?? reason,
                  ...base,
                }
      );
    } catch (e) {
      return settle(r.key, {
        t: 'failed',
        cause: 'runner_lost',
        detail: String(e),
        usage: turnUsage([]),
        ...(session ? { conversationId: session } : {}),
      });
    } finally {
      clearTimeout(timer);
      if (lease) await board?.closeTurn(lease);
    }
  }

  return {
    async resolve(who) {
      if (who.startsWith('buddy:'))
        throw new Error(
          `${who}: standalone mode needs a concrete seat (claude:*, codex:*, gemini:*).`
        );
      return modelOf(who);
    },
    async runTurn(r, beat) {
      const existing = live.get(r.key);
      if (existing?.promise) return existing.promise;
      const done = readJson<RunTurnOutcome>(path.join(dir(r.key), 'outcome.json'));
      if (done) return done;
      fs.mkdirSync(dir(r.key), { recursive: true, mode: 0o700 });
      const entry: { handle?: ExecutionHandle; promise?: Promise<RunTurnOutcome> } = {};
      live.set(r.key, entry);
      entry.promise = drive(r, entry, beat).finally(() => live.delete(r.key));
      return entry.promise;
    },
    async cancelTurn(key) {
      const at = dir(key),
        journal = path.join(at, 'journal');
      if (!fs.existsSync(at) || fs.existsSync(path.join(at, 'outcome.json'))) return;
      fs.writeFileSync(path.join(at, 'cancelled'), '');
      const e = live.get(key);
      if (e?.handle) {
        e.handle.stop();
        killExecution(e.handle.pid, journal);
        await e.promise?.catch(() => {});
        return;
      }
      const pid = readPid(journal);
      if (pid !== null) killExecution(pid, journal);
      settle(key, { t: 'cancelled', usage: turnUsage([]) });
    },
  };
}

// Single-writer Unix domain socket (<run>/ctl.sock): acts as both the runner lock and <1 ms RPC channel.
// macOS caps sockaddr_un.sun_path at 104 bytes; fall back to a deterministic short /tmp path when deep.
export function sockPath(folder: string): string {
  const direct = path.join(folder, 'ctl.sock');
  if (Buffer.byteLength(direct, 'utf8') < 100) return direct;
  const tag = createHash('sha256').update(path.resolve(folder)).digest('hex').slice(0, 12);
  return path.join('/tmp', `exp-${tag}.sock`);
}

// Fix-guard: ctlRequest used to call `s.end()` right after writing the request while `bindCtl`
// used default `allowHalfOpen: false`. Any async ctl handler (like `rewrite` calling
// `await load(nextFile)` or `pause` awaiting in-flight steps) yielded past the client FIN, so
// Node auto-ended the server socket with 0 bytes and `ctlRequest` returned `Invalid ctl reply`
// even though the command succeeded (2027-01-02). Keep the socket open until the newline-framed
// reply arrives, allow half-open sockets on the server for legacy clients, and buffer raw bytes
// so chunked / multi-byte UTF-8 replies never split mid-character.
export function ctlRequest(
  folder: string,
  cmd: CtlCommand
): Promise<{ ok: boolean; view?: unknown; error?: string } | null> {
  return new Promise((resolve) => {
    const s = net.createConnection(sockPath(folder));
    const chunks: Buffer[] = [];
    let connected = false;
    let settled = false;
    const finish = (res: { ok: boolean; view?: unknown; error?: string } | null) => {
      if (settled) return;
      settled = true;
      resolve(res);
    };
    const parseReply = (buf: Buffer): { ok: boolean; view?: unknown; error?: string } => {
      const text = buf.toString('utf8').trim();
      if (!text) return { ok: false, error: 'Invalid ctl reply' };
      try {
        const parsed = JSON.parse(text) as { ok?: unknown; view?: unknown; error?: string } | null;
        if (parsed && typeof parsed === 'object' && typeof parsed.ok === 'boolean') {
          return parsed as { ok: boolean; view?: unknown; error?: string };
        }
        return { ok: false, error: 'Invalid ctl reply' };
      } catch {
        return { ok: false, error: 'Invalid ctl reply' };
      }
    };
    s.on('error', () => finish(connected ? { ok: false, error: 'Invalid ctl reply' } : null));
    s.on('connect', () => {
      connected = true;
      s.write(`${JSON.stringify(cmd)}\n`);
    });
    s.on('data', (b: Buffer) => {
      chunks.push(b);
      if (!b.includes(0x0a)) return;
      const all = Buffer.concat(chunks);
      const nl = all.indexOf(0x0a);
      if (nl < 0) return;
      finish(parseReply(all.subarray(0, nl)));
      s.end();
    });
    s.on('end', () => {
      finish(parseReply(Buffer.concat(chunks)));
    });
    s.on('close', () => {
      finish(connected ? { ok: false, error: 'Invalid ctl reply' } : null);
    });
  });
}

export async function bindCtl(
  folder: string,
  onCmd: (cmd: CtlCommand) => Promise<unknown>
): Promise<() => void> {
  const sp = sockPath(folder);
  fs.mkdirSync(folder, { recursive: true, mode: 0o700 });
  if (fs.existsSync(sp)) {
    const alive = await new Promise<boolean>((r) => {
      const c = net.createConnection(sp);
      c.on('connect', () => {
        c.end();
        r(true);
      });
      c.on('error', () => r(false));
    });
    if (alive) throw new Error(`Expedition already has an active runner (${sp})`);
    fs.rmSync(sp, { force: true });
  }
  const srv = net.createServer({ allowHalfOpen: true }, (conn) => {
    conn.on('error', () => {});
    const chunks: Buffer[] = [];
    let handled = false;
    const reply = (payload: unknown) => {
      if (!conn.destroyed && !conn.writableEnded) conn.end(`${JSON.stringify(payload)}\n`);
    };
    const dispatch = (raw: string) => {
      if (handled) return;
      handled = true;
      void Promise.resolve()
        .then(() => onCmd(JSON.parse(raw) as CtlCommand))
        .then(reply)
        .catch((e) => reply({ ok: false, error: String(e) }));
    };
    conn.on('data', (b: Buffer) => {
      if (handled) return;
      chunks.push(b);
      if (!b.includes(0x0a)) return;
      const all = Buffer.concat(chunks);
      const nl = all.indexOf(0x0a);
      if (nl >= 0) dispatch(all.subarray(0, nl).toString('utf8'));
    });
    conn.on('end', () => {
      if (handled) return;
      const raw = Buffer.concat(chunks).toString('utf8').trim();
      if (!raw) {
        if (!conn.destroyed && !conn.writableEnded) conn.end();
        return;
      }
      dispatch(raw);
    });
  });
  await new Promise<void>((res, rej) => {
    srv.once('error', rej);
    srv.listen(sp, () => res());
  });
  fs.chmodSync(sp, 0o600);
  let closed = false;
  return () => {
    if (closed) return;
    closed = true;
    srv.close();
    fs.rmSync(sp, { force: true });
  };
}

// Fix-guard: bin/expedition.mjs launches cli.ts via `node --import <tsx> cli.ts`. Dropping
// `process.execArgv` on `--detach` made detached `run` and `resume` children execute raw `.ts`
// without the tsx loader and die silently under `stdio: 'ignore'` before creating `state.json`
// (2027-01-02). Always forward `execArgv` before the CLI entry path.
export function detachedSpawnArgs(
  cliArgs: readonly string[],
  execArgv: readonly string[] = process.execArgv,
  entry: string = __filename
): string[] {
  return [...execArgv, entry, ...cliArgs];
}

/**
 * The question's kind decides the type, never the words: a text answer that spells `true` is text
 * (it was sent as a boolean and refused, 2026-12-16). An unknown question passes through as text
 * for the engine to refuse by name.
 */
export function answerValue(kind: 'text' | 'confirm' | 'manager' | undefined, raw: string) {
  if (kind !== 'confirm') return raw;
  if (raw !== 'true' && raw !== 'false')
    throw new Error('This is a yes/no question: answer true or false');
  return raw === 'true';
}

export const runHome = (env = process.env) =>
  env.EXPEDITION_HOME ?? path.join(os.homedir(), '.expedition', 'runs');

async function stayRunning(
  host: ReturnType<typeof createExpeditions>,
  id: string,
  closeCtl: () => void,
  json: boolean
) {
  let detached = false;
  const onSig = () => {
    detached = true;
    closeCtl();
    if (!json)
      console.error(
        `\nDetached from ${id}. Resume: expedition resume ${id} | Pause: expedition pause ${id} | Stop: expedition stop ${id}`
      );
    process.exit(0);
  };
  process.on('SIGINT', onSig);
  process.on('SIGTERM', onSig);
  try {
    for (;;) {
      const v = host.view(id);
      if (detached) return v;
      if (['met', 'stopped'].includes(v.status)) return v;
      if (v.status === 'paused' && v.reserved === 0) return v;
      await new Promise((r) => setTimeout(r, 200));
    }
  } finally {
    process.off('SIGINT', onSig);
    process.off('SIGTERM', onSig);
    closeCtl();
  }
}

export async function main(argv: string[]): Promise<number> {
  const [sub, ...rest] = argv;
  if (!sub || sub === 'help' || sub === '--help') {
    console.log(
      'Usage: expedition <run|check|status|pause|resume|abort|rewrite|answer|stop> [args] [--json]'
    );
    return 0;
  }
  const { values: flags, positionals: pos } = parseArgs({
    args: rest,
    allowPositionals: true,
    options: {
      id: { type: 'string' },
      why: { type: 'string' },
      json: { type: 'boolean', default: false },
      detach: { type: 'boolean', default: false },
      'keep-worktrees': { type: 'boolean', default: false },
      'cleanup-worktrees': { type: 'boolean', default: false },
      repo: { type: 'string' },
      at: { type: 'string' },
      out: { type: 'string' },
      proposal: { type: 'string' },
    },
  });
  const home = runHome(),
    cleanupWorktrees = Boolean(
      flags['cleanup-worktrees'] || process.env.EXPEDITION_CLEANUP_WORKTREES === '1'
    ),
    print = (v: unknown) => console.log(JSON.stringify(v, null, 2));

  if (sub === 'status') {
    if (!pos[0]) {
      const ids = fs.existsSync(home)
        ? fs.readdirSync(home).filter((d) => fs.existsSync(path.join(home, d, 'state.json')))
        : [];
      print(ids.map((d) => viewOfState(readState(path.join(home, d))!)));
      return 0;
    }
    const state = readState(path.join(home, pos[0]));
    if (!state) throw new Error(`No expedition ${pos[0]}`);
    print({ id: pos[0], view: viewOfState(state), graph: graphOfState(state) });
    return 0;
  }

  if (sub === 'check') {
    if (!pos[0] || !flags.repo || !flags.out)
      throw new Error('expedition check <plan> --repo <dir> --out <dir> [--at base]');
    print(await checkPlan(pos[0], path.resolve(flags.repo), flags.at === 'base', flags.out));
    return 0;
  }

  if (sub === 'run') {
    const planArg = pos[0],
      id = flags.id ?? randomUUID().slice(0, 8),
      folder = path.join(home, id);
    if (flags.detach) {
      const child = spawn(
        process.execPath,
        detachedSpawnArgs([
          'run',
          ...(planArg ? [planArg] : []),
          '--id',
          id,
          ...(flags.proposal ? ['--proposal', flags.proposal] : []),
          ...(cleanupWorktrees ? ['--cleanup-worktrees'] : []),
          ...(flags.json ? ['--json'] : []),
        ]),
        { detached: true, stdio: 'ignore', env: process.env }
      );
      child.unref();
      print({ id, detached: true, pid: child.pid });
      return 0;
    }
    const board = createBoardClient();
    const host = createExpeditions({
      root: home,
      gate: { t: 'enabled' },
      locks: flockLocks(),
      cleanupWorktrees,
      ...createStandaloneDeps(folder, board),
    });
    const closeCtl = await bindCtl(folder, (cmd) => host.applyCtl(id, cmd));
    try {
      if (flags.proposal) {
        // The owner approved a proposal: run exactly the snapshot and base they were shown. The
        // hash is the proposal's own, so a snapshot or a plan file edited since refuses
        // ("Plan changed").
        const dir = path.resolve(flags.proposal);
        const p = readJson<{
          file: string;
          source?: string;
          hash: string;
          repo: string;
          workspaceId: string;
          preview: ExpeditionProposal['preview'];
        }>(path.join(dir, 'proposal.json'));
        if (!p) throw new Error(`No proposal in ${dir}`);
        assertUnchanged(p);
        await host.launch({
          id,
          file: path.join(dir, 'plan.expedition.ts'),
          hash: p.hash,
          workspaceId: p.workspaceId,
          repo: p.repo,
          preview: p.preview,
        });
      } else if (planArg) {
        const file = path.resolve(planArg),
          source = fs.readFileSync(file, 'utf8');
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
      closeCtl();
      throw e;
    }
    const v = await stayRunning(host, id, closeCtl, Boolean(flags.json));
    if (v.status === 'met' || v.status === 'stopped') await board?.closeBoard();
    else if (v.status === 'paused') await board?.pauseBoard();
    print(v);
    return v.status === 'met' || v.status === 'paused' ? 0 : 1;
  }

  const id = pos[0];
  if (!id) throw new Error(`expedition ${sub} requires <id>`);
  const folder = path.join(home, id);
  if (sub === 'resume' && flags.detach) {
    const child = spawn(
      process.execPath,
      detachedSpawnArgs([
        'resume',
        id,
        ...(flags.why ? ['--why', flags.why] : []),
        ...(cleanupWorktrees ? ['--cleanup-worktrees'] : []),
        ...(flags.json ? ['--json'] : []),
      ]),
      { detached: true, stdio: 'ignore', env: process.env }
    );
    child.unref();
    print({ id, detached: true, pid: child.pid });
    return 0;
  }
  const cmd: CtlCommand =
    sub === 'pause'
      ? {
          do: 'pause',
          why: flags.why ?? 'paused via CLI',
          ...(cleanupWorktrees ? { cleanupWorktrees: true } : {}),
        }
      : sub === 'resume'
        ? { do: 'resume', why: flags.why ?? 'resumed via CLI' }
        : sub === 'abort'
          ? (() => {
              if (!pos[1]) throw new Error('expedition abort <id> <stepKey>');
              return { do: 'abort', key: pos[1], why: flags.why ?? 'aborted via CLI' };
            })()
          : sub === 'rewrite'
            ? (() => {
                if (!pos[1]) throw new Error('expedition rewrite <id> <plan.ts>');
                const src = path.resolve(pos[1]);
                const dst = path.resolve(path.join(folder, 'plan.expedition.ts'));
                if (src !== dst) fs.copyFileSync(src, dst);
                return { do: 'rewrite', why: flags.why ?? 'rewritten via CLI' };
              })()
            : sub === 'answer'
              ? (() => {
                  if (!pos[1] || pos[2] === undefined)
                    throw new Error('expedition answer <id> <key> <value>');
                  return {
                    do: 'answer',
                    key: pos[1],
                    value: answerValue(readState(folder)?.questions[pos[1]]?.kind, pos[2]),
                  };
                })()
              : sub === 'stop'
                ? {
                    do: 'stop',
                    why: flags.why ?? 'stopped via CLI',
                    ...(flags['keep-worktrees'] ? { keepWorktrees: true } : {}),
                  }
                : (() => {
                    throw new Error(`Unknown command: ${sub}`);
                  })();

  const remote = await ctlRequest(folder, cmd);
  if (remote) {
    if (!remote.ok) throw new Error(remote.error);
    print(remote.view ?? remote);
    return 0;
  }
  const board = createBoardClient();
  const host = createExpeditions({
    root: home,
    gate: { t: 'enabled' },
    locks: flockLocks(),
    cleanupWorktrees,
    ...createStandaloneDeps(folder, board),
  });
  const closeCtl = await bindCtl(folder, (c) => host.applyCtl(id, c));
  await host.boot(id);
  const res = await host.applyCtl(id, cmd);
  if (!res.ok) {
    closeCtl();
    throw new Error(res.error);
  }
  if (sub === 'stop' || sub === 'abort' || sub === 'pause') {
    closeCtl();
    if (sub === 'stop') await board?.closeBoard();
    else if (sub === 'pause') await board?.pauseBoard();
    print(res.view);
    return 0;
  }
  const v = await stayRunning(host, id, closeCtl, Boolean(flags.json));
  if (v.status === 'met' || v.status === 'stopped') await board?.closeBoard();
  else if (v.status === 'paused') await board?.pauseBoard();
  print(v);
  return v.status === 'met' || v.status === 'paused' ? 0 : 1;
}

if (process.argv[1] && path.resolve(process.argv[1]) === path.resolve(__filename)) {
  main(process.argv.slice(2))
    .then((c) => {
      process.exitCode = c;
    })
    .catch((e) => {
      console.error(String(e));
      process.exitCode = 1;
    });
}
