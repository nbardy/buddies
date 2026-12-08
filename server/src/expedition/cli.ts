import { type ChildProcess, execFile, spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import type net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import type { ExpeditionView } from '@unleashd/shared';
import { releaseRun } from './call';
import { createExpeditions } from './engine';
import { foldEntries, graphOf, hash, viewOf } from './fold';
import { flockLocks } from './locks';
import { labelled } from './ports';
import { createStandaloneDeps, qosPrefix } from './standalone-runner';
import { readAllBeats } from './telemetry';
import type { Entry, InboxCommand, InboxReply } from './types';

// `expedition`: the standalone front end. One process per run holds `<run>/runner.lock` and is the
// only writer of its log; every other command is a file in the run's inbox, answered in its outbox
// (spec §3.5). `status` reads files only: no lock, no process table.
//
// <home>/<id>/runner.lock      flock held by the runner (a perl helper; the kernel frees it)
// <home>/<id>/runner.log       a --detach runner's output
// <home>/<id>/turns/           journaled agent turns (standalone-runner.ts)
// <home>/<id>/runs/<run>/      the engine's run folder: log.jsonl, inbox/, outbox/, work/, base/
// The engine boots every run under its root, so each id gets a root of its own: one runner can
// never drive a run whose lock another runner holds.

const USAGE = `usage:
  expedition run <plan.ts> [--id X] [--detach] [--strict] [--json]
  expedition run --id X                       resume: adopt running turns, continue if held
  expedition status [id] [--json]
  expedition abort <id> <stepKey> [--why text]
  expedition rewrite <id> <plan.ts> [--why text]
  expedition answer <id> <questionKey> <value>
  expedition stop <id> [--why text] [--keep-worktrees]

environment: EXPEDITION_HOME (runs), EXPEDITION_LOCK_DIR (pools), EXPEDITION_QOS=utility|background|off,
EXPEDITION_POLITENESS=off (do not wait out memory pressure)`;

class Usage extends Error {}
// An inbox command before it gets its id (Omit does not distribute over a union).
type Cmd = {
  [K in InboxCommand['do']]: Omit<Extract<InboxCommand, { do: K }>, 'id'>;
}[InboxCommand['do']];
const home = () => process.env.EXPEDITION_HOME ?? path.join(os.homedir(), '.expedition', 'runs');
const runDir = (id: string) => {
  if (!/^[\w.-]+$/.test(id) || id.startsWith('.')) throw new Usage(`Bad run id ${id}`);
  return path.join(home(), id);
};
/** The engine's folder for a run id, once launched. */
function folderOf(id: string): { root: string; folder?: string } {
  const root = path.join(runDir(id), 'runs');
  const runs = fs.existsSync(root) ? fs.readdirSync(root) : [];
  return { root, folder: runs[0] && path.join(root, runs[0]) };
}
function readLog(folder: string): Entry[] {
  const lines = fs.readFileSync(path.join(folder, 'log.jsonl'), 'utf8').split('\n');
  const entries: Entry[] = [];
  for (const [i, line] of lines.entries()) {
    if (!line.trim()) continue;
    try {
      entries.push(JSON.parse(line) as Entry);
    } catch (error) {
      if (i < lines.length - 1) throw error; // only a line still being appended may be torn
    }
  }
  return entries;
}
function fileView(id: string) {
  const { folder } = folderOf(id);
  if (!folder || !fs.existsSync(path.join(folder, 'log.jsonl'))) throw new Usage(`No run ${id}`);
  const state = foldEntries(path.basename(folder), folder, readLog(folder));
  return { folder, state, view: viewOf(state), graph: graphOf(state, readAllBeats(folder)) };
}

// ---- the runner lock ----

// Node has no flock. The helper takes LOCK_EX|LOCK_NB, says `ok`, then holds it until its stdin
// closes, which happens however this process ends; the kernel releases the lock with the helper.
const FLOCK = `use Fcntl qw(:flock);
open(my $f, '>>', $ARGV[0]) or die "cannot open $ARGV[0]: $!\\n";
if (!flock($f, LOCK_EX | LOCK_NB)) { print "busy\\n"; exit 3 }
$| = 1; print "ok\\n"; while (<STDIN>) {} exit 0;`;
async function tryLock(file: string): Promise<(() => void) | undefined> {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const helper: ChildProcess = spawn('perl', ['-e', FLOCK, file], {
    stdio: ['pipe', 'pipe', 'inherit'],
  });
  const answer = await new Promise<string>((resolve, reject) => {
    let out = '';
    helper.on('error', (e) => reject(new Error(`The runner lock needs perl: ${e.message}`)));
    helper.stdout!.on('data', (b) => {
      out += b;
      if (out.includes('\n')) resolve(out.trim());
    });
    helper.on('exit', () => resolve(out.trim()));
  });
  if (answer !== 'ok') return undefined;
  helper.stdout!.destroy();
  (helper.stdin as net.Socket).unref();
  helper.unref();
  return () => helper.stdin!.end();
}

// ---- the inbox ----

const sleep = (ms: number) =>
  new Promise<void>((r) => setTimeout(labelled('expedition-cli-wait', r), ms));
/** Drop a command in the run's inbox and wait for its reply. `takeover` runs while waiting if the
 * runner went away: whoever then holds the lock drains the inbox, this command included. */
async function submit(
  folder: string,
  command: Cmd,
  takeover: () => Promise<boolean>
): Promise<InboxReply> {
  const id = randomUUID();
  const inbox = path.join(folder, 'inbox'),
    reply = path.join(folder, 'outbox', `${id}.json`);
  fs.mkdirSync(inbox, { recursive: true, mode: 0o700 });
  const file = path.join(inbox, `${Date.now()}-${id}.json`);
  fs.writeFileSync(`${file}.tmp`, JSON.stringify({ ...command, id }), { mode: 0o600 });
  fs.renameSync(`${file}.tmp`, file);
  for (let tick = 0; ; tick++) {
    if (fs.existsSync(reply)) {
      const value = JSON.parse(fs.readFileSync(reply, 'utf8')) as InboxReply;
      fs.rmSync(reply, { force: true });
      return value;
    }
    if (tick % 20 === 19 && fs.existsSync(file)) await takeover();
    await sleep(100);
  }
}

// ---- the runner ----

type Engine = ReturnType<typeof createExpeditions>;
type Runner = { engine: Engine; release: () => void; stopInbox?: () => void };
async function boot(id: string, release: () => void): Promise<Runner> {
  const dir = runDir(id);
  const engine = createExpeditions({
    ...createStandaloneDeps(dir),
    root: path.join(dir, 'runs'),
    gate: { t: 'enabled' },
    locks: flockLocks(),
    // Steps wait while the machine is under memory pressure; `off` admits them anyway (tests, or
    // an owner who accepts the risk).
    ...(process.env.EXPEDITION_POLITENESS === 'off' ? { politeness: async () => true } : {}),
  });
  await engine.boot();
  return { engine, release };
}
const done = (v: ExpeditionView) => v.status === 'met' || v.status === 'stopped';

/** Stay in the foreground as the runner until the run ends, or detach on SIGINT/SIGTERM. */
async function serve(id: string, runner: Runner, json: boolean): Promise<number> {
  const { folder } = folderOf(id);
  const run = path.basename(folder!);
  runner.stopInbox ??= runner.engine.watchInbox(run);
  let detach = false;
  const onSignal = () => {
    detach = true;
  };
  process.on('SIGINT', onSignal);
  process.on('SIGTERM', onSignal);
  const seen = new Map<string, string>();
  let asked = new Set<string>();
  let last = '';
  try {
    for (;;) {
      const v = runner.engine.view(run);
      if (!json) {
        for (const s of v.steps) {
          const line = `${s.state}${s.attempt && s.attempt > 1 ? ` (attempt ${s.attempt})` : ''}`;
          if (seen.get(s.key) !== line)
            console.log(`  ${s.key.padEnd(28)} ${line.padEnd(22)} $${s.cost.toFixed(2)}`);
          seen.set(s.key, line);
        }
        const open = new Set(v.questions.map((q) => q.key));
        for (const q of v.questions)
          if (!asked.has(q.key))
            console.log(
              `? ${q.question}\n  answer: expedition answer ${id} ${q.key} <${q.kind === 'confirm' ? 'true|false' : 'text'}>`
            );
        asked = open;
        const head = `${v.status}${v.reason ? `: ${v.reason}` : ''}`;
        if (head !== last) console.log(`[${id}] ${head} · $${v.spend.toFixed(2)} spent`);
        last = head;
      }
      if (done(v)) {
        if (json) console.log(JSON.stringify({ id, view: v }));
        return 0;
      }
      if (detach) {
        console.log(
          `Detached from ${id}; its agent turns keep running.\n  resume: expedition run --id ${id}\n  stop:   expedition stop ${id}`
        );
        return 0;
      }
      await sleep(250);
    }
  } finally {
    process.off('SIGINT', onSignal);
    process.off('SIGTERM', onSignal);
    runner.stopInbox?.();
    await runner.engine.close();
    runner.release();
  }
}

async function gitTop(cwd: string): Promise<string | undefined> {
  return new Promise((resolve) =>
    execFile('git', ['rev-parse', '--show-toplevel'], { cwd }, (error, out) =>
      resolve(error ? undefined : out.trim())
    )
  );
}

/** A --detach run: the same command in the background, logging beside its lock. */
async function detached(id: string, args: string[]): Promise<number> {
  const dir = runDir(id);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const log = fs.openSync(path.join(dir, 'runner.log'), 'a');
  const child = spawn(process.execPath, [...process.execArgv, process.argv[1]!, ...args], {
    detached: true,
    stdio: ['ignore', log, log],
    env: process.env,
  });
  fs.closeSync(log);
  let exited: number | null | undefined;
  child.on('exit', (code) => {
    exited = code;
  });
  // Wait until the run exists (gates passed) or the runner gave up.
  for (let i = 0; i < 600 && exited === undefined; i++) {
    const { folder } = folderOf(id);
    if (folder && fs.existsSync(path.join(folder, 'log.jsonl'))) break;
    await sleep(100);
  }
  if (exited !== undefined) {
    process.stderr.write(fs.readFileSync(path.join(dir, 'runner.log'), 'utf8').slice(-4000));
    return exited ?? 1;
  }
  child.unref();
  console.log(
    `${id} is running in the background (log ${path.join(dir, 'runner.log')}).\n  status: expedition status ${id}\n  stop:   expedition stop ${id}`
  );
  return 0;
}

// ---- commands ----

type Flags = { positional: string[]; flags: Map<string, string | true> };
function parse(argv: string[]): Flags {
  const valued = new Set(['--id', '--why']);
  const known = new Set([...valued, '--detach', '--strict', '--json', '--keep-worktrees']);
  const positional: string[] = [],
    flags = new Map<string, string | true>();
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]!;
    if (!a.startsWith('--')) positional.push(a);
    else if (!known.has(a)) throw new Usage(`Unknown option ${a}`);
    else if (valued.has(a)) {
      const v = argv[++i];
      if (v === undefined) throw new Usage(`${a} needs a value`);
      flags.set(a, v);
    } else flags.set(a, true);
  }
  return { positional, flags };
}

async function run({ positional, flags }: Flags, argv: string[]): Promise<number> {
  const [plan] = positional;
  const json = flags.has('--json');
  if (!plan) {
    const id = flags.get('--id');
    if (typeof id !== 'string') throw new Usage(USAGE);
    if (!folderOf(id).folder) throw new Usage(`No run ${id}`);
    if (flags.has('--detach'))
      return detached(id, ['run', ...argv.filter((a) => a !== '--detach')]);
    const release = await tryLock(path.join(runDir(id), 'runner.lock'));
    if (!release) {
      console.log(`${id} already has a runner. Follow it with: expedition status ${id}`);
      return 0;
    }
    const runner = await boot(id, release);
    const { folder } = folderOf(id);
    const v = runner.engine.view(path.basename(folder!));
    if (!done(v)) runner.stopInbox = runner.engine.watchInbox(path.basename(folder!));
    if (v.status === 'held')
      console.log(
        reply(await submit(folder!, { do: 'continue', why: 'Resumed from the CLI' }, nothing))
      );
    return serve(id, runner, json);
  }
  const file = path.resolve(plan);
  if (!fs.existsSync(file)) throw new Usage(`No plan file ${plan}`);
  const given = flags.get('--id');
  const id =
    typeof given === 'string'
      ? given
      : `${path.basename(file).replace(/(\.(workflow|expedition))?\.ts$/, '')}-${randomUUID().slice(0, 6)}`;
  if (folderOf(id).folder)
    throw new Usage(`Run ${id} exists; resume it with expedition run --id ${id}`);
  if (flags.has('--detach'))
    return detached(id, [
      'run',
      ...argv.filter((a) => a !== '--detach'),
      ...(given ? [] : ['--id', id]),
    ]);
  const release = await tryLock(path.join(runDir(id), 'runner.lock'));
  if (!release) throw new Usage(`${id} already has a runner`);
  let runner: Runner | undefined;
  try {
    runner = await boot(id, release);
    const source = fs.readFileSync(file, 'utf8');
    await runner.engine.launch({
      file,
      hash: hash(source),
      workspaceId: 'local',
      strict: flags.has('--strict'),
      repo: await gitTop(process.cwd()),
    });
  } catch (error) {
    await runner?.engine.close();
    release();
    // A plan that never launched leaves nothing worth resuming.
    if (!folderOf(id).folder) fs.rmSync(runDir(id), { recursive: true, force: true });
    throw error;
  }
  if (!json) console.log(`Launched ${id}. Detach with Ctrl-C; the run keeps its turns.`);
  return serve(id, runner, json);
}

const nothing = async () => false;
function reply(r: InboxReply): string {
  if (!r.ok) throw new Error(r.error);
  const issues = (r.view as { issues?: string[] } | undefined)?.issues;
  if (issues?.length) throw new Error(issues.join('\n'));
  return 'ok';
}

/** abort | rewrite | answer | stop: through the inbox, booting a runner when there is none. */
async function command(id: string, cmd: Cmd, stays: boolean, json: boolean): Promise<number> {
  const { folder } = folderOf(id);
  if (!folder) throw new Usage(`No run ${id}`);
  const lock = path.join(runDir(id), 'runner.lock');
  let runner: Runner | undefined;
  const takeover = async () => {
    const release = await tryLock(lock);
    if (!release) return false;
    runner = await boot(id, release);
    runner.stopInbox = runner.engine.watchInbox(path.basename(folder));
    return true;
  };
  await takeover();
  try {
    const r = await submit(folder, cmd, async () => !runner && takeover());
    const message = reply(r);
    if (cmd.do === 'stop' && !cmd.keepWorktrees) {
      const repo = fileView(id).state.launch.repo;
      await releaseRun(folder, repo);
    }
    if (json) console.log(JSON.stringify({ id, reply: r }));
    else console.log(`${cmd.do}: ${message}`);
  } catch (error) {
    if (runner) {
      runner.stopInbox?.();
      await runner.engine.close();
      runner.release();
    }
    throw error;
  }
  if (!runner) return 0;
  if (stays && !done(runner.engine.view(path.basename(folder)))) return serve(id, runner, json);
  runner.stopInbox?.();
  await runner.engine.close();
  runner.release();
  return 0;
}

function status({ positional, flags }: Flags): number {
  const json = flags.has('--json');
  const [id] = positional;
  if (!id) {
    const ids = fs.existsSync(home())
      ? fs.readdirSync(home()).filter((d) => !d.startsWith('.') && folderOf(d).folder)
      : [];
    const rows = ids.flatMap((i) => {
      try {
        return [{ id: i, view: fileView(i).view }];
      } catch {
        return [];
      }
    });
    if (json)
      console.log(JSON.stringify(rows.map((r) => ({ ...r.view, run: r.view.id, id: r.id }))));
    else if (!rows.length) console.log(`No runs in ${home()}`);
    else
      for (const { id: i, view: v } of rows)
        console.log(
          `${i.padEnd(32)} ${v.status.padEnd(8)} $${v.spend.toFixed(2)}/$${v.budget.usd}  ${v.goal.split('\n')[0]}`
        );
    return 0;
  }
  const { folder, view: v, graph } = fileView(id);
  if (json) {
    console.log(JSON.stringify({ id, folder, view: v, graph }));
    return 0;
  }
  console.log(
    `${id} · ${v.status}${v.reason ? ` (${v.reason})` : ''} · $${v.spend.toFixed(2)} spent, $${v.reserved.toFixed(2)} reserved of $${v.budget.usd}`
  );
  console.log(v.goal);
  const now = Date.now();
  for (const n of graph.nodes) {
    const b = n.beat;
    const live =
      b && !['passed', 'failed', 'errored', 'cancelled', 'refused'].includes(n.state)
        ? `  [${b.phase}${b.tools ? ` · ${b.tools} tools` : ''}${b.usd ? ` · ~$${b.usd.toFixed(2)}` : ''} · ${Math.round((now - b.at) / 1000)}s ago${b.last ? ` · ${b.last.replace(/\s+/g, ' ').slice(0, 60)}` : ''}]`
        : '';
    console.log(
      `  ${n.key.padEnd(28)} ${n.state.padEnd(10)} ${n.attempt > 1 ? `#${n.attempt} ` : ''}$${n.cost.toFixed(2)}  ${n.who}${live}`
    );
  }
  for (const q of v.questions) console.log(`? ${q.key} (${q.kind}): ${q.question.split('\n')[0]}`);
  return 0;
}

export async function main(argv: string[]): Promise<number> {
  const [verb, ...rest] = argv;
  const args = parse(rest);
  const why = (fallback: string) => {
    const w = args.flags.get('--why');
    return typeof w === 'string' ? w : fallback;
  };
  const [id, a, b] = args.positional;
  const json = args.flags.has('--json');
  switch (verb) {
    case 'run':
      return run(args, rest);
    case 'status':
      return status(args);
    case 'abort':
      if (!id || !a) throw new Usage(USAGE);
      return command(id, { do: 'abort', key: a, why: why('Aborted from the CLI') }, false, json);
    case 'rewrite': {
      if (!id || !a) throw new Usage(USAGE);
      const { folder } = folderOf(id);
      if (!folder) throw new Usage(`No run ${id}`);
      fs.copyFileSync(path.resolve(a), path.join(folder, 'plan.expedition.ts'));
      return command(id, { do: 'rewrite', why: why('Rewritten from the CLI') }, true, json);
    }
    case 'answer': {
      if (!id || !a || b === undefined) throw new Usage(USAGE);
      const q = fileView(id).view.questions.find((q) => q.key === a);
      if (!q) throw new Usage(`${id} has no open question ${a}`);
      let value: string | boolean = b;
      if (q.kind === 'confirm') {
        if (b !== 'true' && b !== 'false')
          throw new Usage(`${a} is a confirm: answer true or false`);
        value = b === 'true';
      }
      return command(id, { do: 'answer', key: a, value }, true, json);
    }
    case 'stop':
      if (!id) throw new Usage(USAGE);
      return command(
        id,
        {
          do: 'stop',
          why: why('Stopped from the CLI'),
          ...(args.flags.has('--keep-worktrees') ? { keepWorktrees: true } : {}),
        },
        false,
        json
      );
    default:
      throw new Usage(USAGE);
  }
}

/** The QoS wrapper: every command but `status` re-runs itself once under `qosPrefix()`. */
function underQos(argv: string[]): Promise<number> | undefined {
  if (argv[0] === 'status' || process.env.EXPEDITION_QOS_APPLIED) return undefined;
  const prefix = qosPrefix();
  if (!prefix.length) return undefined;
  const child = spawn(
    prefix[0]!,
    [...prefix.slice(1), process.execPath, ...process.execArgv, process.argv[1]!, ...argv],
    { stdio: 'inherit', env: { ...process.env, EXPEDITION_QOS_APPLIED: '1' } }
  );
  // Ctrl-C reaches the child through the terminal; a SIGTERM sent to this pid is passed on.
  process.on('SIGINT', () => {});
  process.on('SIGTERM', () => child.kill('SIGTERM'));
  return new Promise((resolve) => child.on('exit', (code) => resolve(code ?? 1)));
}

export async function cli(argv: string[]): Promise<void> {
  try {
    process.exitCode = await (underQos(argv) ?? main(argv));
  } catch (error) {
    console.error(
      error instanceof Usage ? error.message : `expedition: ${(error as Error).message}`
    );
    process.exitCode = error instanceof Usage ? 2 : 1;
  }
  // Pending agent turns are journaled and detached; nothing in this process must outlive the verb.
  process.exit();
}

if (require.main === module) void cli(process.argv.slice(2));
