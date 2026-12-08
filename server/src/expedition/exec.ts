import { execFile, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const hash = (value: unknown): string =>
  createHash('sha256').update(JSON.stringify(value)).digest('hex');

export function writeJson(file: string, value: unknown): void {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(value), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

export function readJson<T>(file: string): T | undefined {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8')) as T;
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === 'ENOENT') return undefined;
    throw e;
  }
}

// --- Final-message JSON extraction (Run 3: last fenced block, else whole text, else last complete value) ---
const JSON_FENCE = /```json[^\S\n]*\n([\s\S]*?)\n?```/g;

export function answerValue(body: string): unknown {
  let last: string | undefined;
  for (const m of body.matchAll(JSON_FENCE)) last = m[1];
  if (last !== undefined) return JSON.parse(last.trim());
  try {
    return JSON.parse(body.trim());
  } catch {
    let found: { value: unknown } | undefined;
    for (let i = 0; i < body.length; i++) {
      const start = i;
      const ch = body[i];
      if (i > 0 && /[\w]/.test(body[i - 1]!)) continue;
      if (ch === '{' || ch === '[' || ch === '"') {
        const stack: string[] = ch === '"' ? [] : [ch === '{' ? '}' : ']'];
        let quoted = ch === '"';
        let escaped = false;
        for (i++; i < body.length; i++) {
          const c = body[i];
          if (quoted) {
            if (escaped) escaped = false;
            else if (c === '\\') escaped = true;
            else if (c === '"') {
              quoted = false;
              if (stack.length === 0) break;
            }
          } else if (c === '"') quoted = true;
          else if (c === '{' || c === '[') stack.push(c === '{' ? '}' : ']');
          else if (c === '}' || c === ']') {
            if (c !== stack.pop()) break;
            if (stack.length === 0) break;
          }
        }
      } else {
        const tok =
          /^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)(?![\w.])/.exec(
            body.slice(i)
          );
        if (!tok) continue;
        i += tok[0].length - 1;
      }
      try {
        found = { value: JSON.parse(body.slice(start, i + 1)) };
      } catch {}
    }
    if (found) return found.value;
    throw new Error('no complete JSON value');
  }
}

// --- Scrubbed Git + base resolution (hooks disabled so repo hooks never inherit provider keys) ---
const GIT_ENV =
  /^(PATH|HOME|USER|LOGNAME|LANG|LC_ALL|TZ|TMPDIR|GIT_(AUTHOR|COMMITTER)_(NAME|EMAIL))$/;

export function exec(bin: 'git' | 'git-cambium', cwd: string, args: string[], timeout = 900_000) {
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => GIT_ENV.test(k)));
  return new Promise<{ code: number; stdout: string; stderr: string }>((resolve) => {
    execFile(
      bin,
      args,
      {
        cwd,
        timeout,
        maxBuffer: 16 << 20,
        env: {
          ...env,
          GIT_CONFIG_COUNT: '2',
          GIT_CONFIG_KEY_0: 'core.hooksPath',
          GIT_CONFIG_VALUE_0: '/dev/null',
          GIT_CONFIG_KEY_1: 'core.fsmonitor',
          GIT_CONFIG_VALUE_1: 'false',
          GIT_TERMINAL_PROMPT: '0',
        },
      },
      (error, stdout, stderr) =>
        resolve({ code: error ? -1 : 0, stdout, stderr: stderr + (error?.message ?? '') })
    );
  });
}

export async function git(cwd: string, args: string[]): Promise<string> {
  const r = await exec('git', cwd, args);
  if (r.code) throw new Error(`git ${args.join(' ')}: ${r.stderr.slice(-600)}`);
  return r.stdout.trim();
}

export async function resolveBase(repo: string, override?: string) {
  const fetched = await exec('git', repo, ['fetch', 'origin'], 15_000);
  const recorded = () =>
    exec('git', repo, ['rev-parse', '--symbolic-full-name', 'refs/remotes/origin/HEAD']);
  let remote = await recorded();
  if (remote.code !== 0) {
    await exec('git', repo, ['remote', 'set-head', 'origin', '--auto'], 5_000);
    remote = await recorded();
  }
  const fallback = !override && remote.code !== 0;
  const ref = override ?? (fallback ? 'HEAD' : remote.stdout.trim());
  const commit = await git(repo, ['rev-parse', '--verify', '--end-of-options', `${ref}^{commit}`]);
  const branch = await exec('git', repo, ['symbolic-ref', '--quiet', '--short', 'HEAD']);
  const name = fallback
    ? `this folder's ${branch.code === 0 ? `current branch ${branch.stdout.trim()}` : 'detached HEAD'}`
    : ref.replace(/^refs\/remotes\//, '');
  return {
    commit,
    line: `starts from ${name} at ${commit.slice(0, 7)}${fallback ? ': the repository has no origin default branch' : ''}, fetch ${fetched.code === 0 ? 'succeeded' : 'failed'}`,
  };
}

// --- Shell-free host commands with scrubbed env and optional agent-build wrapping ---
export function argv(command: string): string[] {
  const words: string[] = [];
  let word = '',
    quote = '',
    started = false;
  for (let i = 0; i < command.length; i++) {
    const c = command[i]!;
    if (c === quote) {
      quote = '';
      continue;
    }
    if (quote) {
      if (quote === '"' && /[$`]/.test(c)) throw new Error('Shell expansion is not supported');
      word += c;
      continue;
    }
    if (/\s/.test(c)) {
      if (started) words.push(word);
      word = '';
      started = false;
    } else if (c === '"' || c === "'") {
      quote = c;
      started = true;
    } else if (c === '\\') {
      word += command[++i] ?? '';
      started = true;
    } else {
      if (/[|&;<>`$*?()[\]\n]/.test(c)) throw new Error('Commands run without shell syntax');
      word += c;
      started = true;
    }
  }
  if (quote) throw new Error('Unclosed command quote');
  if (started) words.push(word);
  if (!words.length) throw new Error('Empty command');
  return words;
}

const findBin = (name: string): string | undefined => {
  for (const dir of [
    ...(process.env.PATH ?? '').split(path.delimiter),
    path.join(os.homedir(), '.local/bin'),
  ]) {
    if (!dir) continue;
    const p = path.join(dir, name);
    try {
      fs.accessSync(p, fs.constants.X_OK);
      return p;
    } catch {}
  }
  return undefined;
};

export const agentBuild = (): string | undefined => findBin('agent-build');

export async function command(
  text: string,
  cwd: string,
  minutes: number,
  stop: AbortSignal,
  locks: readonly string[] = []
) {
  const [bin, ...args] = argv(text);
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-check-'));
  const baseEnv = Object.fromEntries(
    ['PATH', 'USER', 'LANG', 'LC_ALL', 'TZ'].flatMap((k) =>
      process.env[k] ? [[k, process.env[k]]] : []
    )
  );
  const hasBuild = locks.includes('build');
  const hasGpu = locks.includes('gpu');
  const ab = hasBuild || hasGpu ? agentBuild() : undefined;
  // agent-build needs real HOME; the inner command runs with scratch HOME/TMPDIR via `env`.
  const spawnBin = ab ?? bin!;
  const spawnArgs = ab
    ? [
        ...(hasGpu ? ['--gpu'] : []),
        ...(hasGpu && hasBuild ? ['--heavy'] : []),
        '--max-minutes',
        String(Math.max(1, Math.ceil(minutes))),
        'env',
        `HOME=${scratch}`,
        `TMPDIR=${scratch}`,
        bin!,
        ...args,
      ]
    : args;
  const spawnEnv = ab
    ? { ...baseEnv, ...(process.env.HOME ? { HOME: process.env.HOME } : {}), TMPDIR: scratch }
    : { ...baseEnv, HOME: scratch, TMPDIR: scratch };
  try {
    return await new Promise<{ code: number; stdout: string; tail: string; wrapped: boolean }>(
      (resolve, reject) => {
        const child = spawn(spawnBin, spawnArgs, {
          cwd,
          env: spawnEnv,
          detached: true,
          stdio: ['ignore', 'pipe', 'pipe'],
        });
        let stdout = '',
          tail = '';
        const kill = () => {
          try {
            process.kill(-child.pid!, 'SIGKILL');
          } catch {}
        };
        child.stdout.on('data', (b) => {
          stdout = (stdout + b).slice(-1_048_576);
          tail = (tail + b).slice(-4000);
        });
        child.stderr.on('data', (b) => {
          tail = (tail + b).slice(-4000);
        });
        const timer = setTimeout(kill, Math.min(minutes * 60_000, 2_147_483_647));
        stop.addEventListener('abort', kill, { once: true });
        if (stop.aborted) kill();
        child.on('error', reject);
        child.on('exit', kill);
        child.on('close', (code) => {
          clearTimeout(timer);
          stop.removeEventListener('abort', kill);
          resolve({ code: code ?? -1, stdout, tail, wrapped: Boolean(ab) });
        });
      }
    );
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}

// --- Abortable resource locks: in-memory pools or OS-level flock (perl bound helper) ---
export type Locks = {
  acquire(
    names: readonly string[],
    limits: Record<string, number>,
    signal: AbortSignal
  ): Promise<() => void>;
};
const abortErr = () => Object.assign(new Error('Lock wait aborted'), { name: 'AbortError' });
export const isAbortError = (e: unknown): boolean => e instanceof Error && e.name === 'AbortError';

export function memoryLocks(): Locks {
  const held = new Map<string, number>();
  const waiters = new Set<() => void>();
  return {
    acquire(names, limits, signal) {
      const unique = [...new Set(names)];
      if (!unique.length) return Promise.resolve(() => {});
      return new Promise((resolve, reject) => {
        const onAbort = () => {
          waiters.delete(tryLock);
          reject(abortErr());
        };
        function tryLock() {
          if (signal.aborted) return onAbort();
          if (unique.some((n) => (held.get(n) ?? 0) >= (limits[n] ?? 1))) return;
          waiters.delete(tryLock);
          signal.removeEventListener('abort', onAbort);
          for (const n of unique) held.set(n, (held.get(n) ?? 0) + 1);
          let done = false;
          resolve(() => {
            if (done) return;
            done = true;
            for (const n of unique) held.set(n, held.get(n)! - 1);
            for (const w of [...waiters]) w();
          });
        }
        if (signal.aborted) return reject(abortErr());
        waiters.add(tryLock);
        signal.addEventListener('abort', onAbort, { once: true });
        tryLock();
      });
    },
  };
}

const FLOCK_PERL = String.raw`
use strict; use Fcntl qw(:flock); use Time::HiRes qw(usleep);
$| = 1;
my $dir = shift @ARGV;
while (1) {
  my @held; my $ok = 1;
  for my $spec (@ARGV) {
    my ($name, $limit) = $spec =~ /^(.+):(\d+)$/ or die "bad spec $spec";
    my $got;
    for my $i (0 .. $limit - 1) {
      open(my $fh, '>>', "$dir/$name.$i") or die "open $dir/$name.$i: $!";
      if (flock($fh, LOCK_EX | LOCK_NB)) { $got = $fh; last }
      close($fh);
    }
    if ($got) { push @held, $got } else { $ok = 0; last }
  }
  if ($ok) { print "ok\n"; while (<STDIN>) {} exit 0 }
  close($_) for @held;
  usleep(150000 + int(rand(100000)));
}
`;

export function flockLocks(dir?: string): Locks {
  const root =
    dir ?? process.env.EXPEDITION_LOCK_DIR ?? path.join(os.homedir(), '.expedition', 'locks');
  if (!findBin('perl')) throw new Error('flockLocks requires perl on PATH');
  return {
    acquire(names, limits, signal) {
      const unique = [...new Set(names)];
      if (!unique.length) return Promise.resolve(() => {});
      if (signal.aborted) return Promise.reject(abortErr());
      fs.mkdirSync(root, { recursive: true });
      const specs = unique.map((n) => `${n.replace(/[^A-Za-z0-9._-]/g, '_')}:${limits[n] ?? 1}`);
      return new Promise((resolve, reject) => {
        const helper = spawn('perl', ['-e', FLOCK_PERL, root, ...specs], {
          stdio: ['pipe', 'pipe', 'pipe'],
        });
        let out = '',
          err = '',
          settled = false;
        const fail = (e: Error) => {
          if (settled) return;
          settled = true;
          signal.removeEventListener('abort', onAbort);
          helper.kill('SIGKILL');
          reject(e);
        };
        const onAbort = () => fail(abortErr());
        signal.addEventListener('abort', onAbort, { once: true });
        helper.on('error', fail);
        helper.stderr.on('data', (b) => {
          err = (err + b).slice(-1000);
        });
        helper.stdout.on('data', (b) => {
          out += b;
          if (settled || !out.includes('ok\n')) return;
          settled = true;
          signal.removeEventListener('abort', onAbort);
          resolve(() => helper.stdin.end());
        });
        helper.on('exit', (code, sig) =>
          fail(new Error(`flock helper exited (${code ?? sig}): ${err}`))
        );
      });
    },
  };
}
