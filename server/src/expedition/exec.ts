import { execFile, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const hash = (v: unknown) => createHash('sha256').update(JSON.stringify(v)).digest('hex');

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

// Final-message JSON extraction (Run 3): last fenced json block, else whole text, else last complete value.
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
      const start = i,
        ch = body[i];
      if (i > 0 && /[\w]/.test(body[i - 1]!)) continue;
      if (ch === '{' || ch === '[' || ch === '"') {
        const stack = ch === '"' ? [] : [ch === '{' ? '}' : ']'];
        let q = ch === '"',
          esc = false;
        for (i++; i < body.length; i++) {
          const c = body[i];
          if (q) {
            if (esc) esc = false;
            else if (c === '\\') esc = true;
            else if (c === '"') {
              q = false;
              if (!stack.length) break;
            }
          } else if (c === '"') q = true;
          else if (c === '{' || c === '[') stack.push(c === '{' ? '}' : ']');
          else if (c === '}' || c === ']') {
            if (c !== stack.pop() || !stack.length) break;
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

// Scrubbed git (hooks disabled so repo hooks never inherit provider keys) + base resolution.
const KEEP_ENV =
  /^(PATH|HOME|USER|LOGNAME|LANG|LC_ALL|TZ|TMPDIR|GIT_(AUTHOR|COMMITTER)_(NAME|EMAIL))$/;
export function exec(bin: 'git' | 'git-cambium', cwd: string, args: string[], timeout = 900_000) {
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => KEEP_ENV.test(k)));
  return new Promise<{ code: number; stdout: string; stderr: string }>((resolve) =>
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
      (err, stdout, stderr) =>
        resolve({ code: err ? -1 : 0, stdout, stderr: stderr + (err?.message ?? '') })
    )
  );
}
export async function git(cwd: string, args: string[]) {
  const r = await exec('git', cwd, args);
  if (r.code) throw new Error(`git ${args.join(' ')}: ${r.stderr.slice(-600)}`);
  return r.stdout.trim();
}
export async function resolveBase(repo: string, override?: string) {
  const fetched = await exec('git', repo, ['fetch', 'origin'], 15_000);
  const head = () =>
    exec('git', repo, ['rev-parse', '--symbolic-full-name', 'refs/remotes/origin/HEAD']);
  let remote = await head();
  if (remote.code !== 0) {
    await exec('git', repo, ['remote', 'set-head', 'origin', '--auto'], 5_000);
    remote = await head();
  }
  const fallback = !override && remote.code !== 0;
  const ref = override ?? (fallback ? 'HEAD' : remote.stdout.trim());
  const commit = await git(repo, ['rev-parse', '--verify', '--end-of-options', `${ref}^{commit}`]);
  const br = await exec('git', repo, ['symbolic-ref', '--quiet', '--short', 'HEAD']);
  const name = fallback
    ? `this folder's ${br.code === 0 ? `current branch ${br.stdout.trim()}` : 'detached HEAD'}`
    : ref.replace(/^refs\/remotes\//, '');
  return {
    commit,
    line: `starts from ${name} at ${commit.slice(0, 7)}${fallback ? ': no origin default branch' : ''}, fetch ${fetched.code === 0 ? 'succeeded' : 'failed'}`,
  };
}

// Shell-free host commands with scrubbed env and optional agent-build wrapping.
export function argv(cmd: string): string[] {
  const words: string[] = [];
  let w = '',
    q = '',
    on = false;
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i]!;
    if (c === q) {
      q = '';
      continue;
    }
    if (q) {
      if (q === '"' && /[$`]/.test(c)) throw new Error('Shell expansion is not supported');
      w += c;
      continue;
    }
    if (/\s/.test(c)) {
      if (on) words.push(w);
      w = '';
      on = false;
    } else if (c === '"' || c === "'") {
      q = c;
      on = true;
    } else if (c === '\\') {
      w += cmd[++i] ?? '';
      on = true;
    } else if (/[|&;<>`$*?()[\]\n]/.test(c)) throw new Error('Commands run without shell syntax');
    else {
      w += c;
      on = true;
    }
  }
  if (q) throw new Error('Unclosed command quote');
  if (on) words.push(w);
  if (!words.length) throw new Error('Empty command');
  return words;
}

const findBin = (name: string) =>
  [...(process.env.PATH ?? '').split(path.delimiter), path.join(os.homedir(), '.local/bin')].find(
    (d) => {
      try {
        fs.accessSync(path.join(d, name), fs.constants.X_OK);
        return true;
      } catch {
        return false;
      }
    }
  );

function agentBuildPolicyMaxMinutes(homeDir: string): number | undefined {
  try {
    const raw = JSON.parse(
      fs.readFileSync(path.join(homeDir, '.config', 'agent-build', 'policy.json'), 'utf8')
    ) as { max_minutes?: unknown };
    return typeof raw.max_minutes === 'number' &&
      Number.isFinite(raw.max_minutes) &&
      raw.max_minutes > 0
      ? raw.max_minutes
      : undefined;
  } catch {
    return undefined;
  }
}

export async function command(
  text: string,
  cwd: string,
  minutes: number,
  stop: AbortSignal,
  locks: readonly string[] = []
) {
  const [bin, ...args] = argv(text);
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-check-'));
  // Fix-guard: keep TMPDIR persistent across commands so background daemons (e.g. sccache)
  // spawned during one step do not inherit a deleted per-command dir and fail with ENOENT.
  const tmpDir = path.join(os.tmpdir(), 'expedition-tmp');
  fs.mkdirSync(tmpDir, { recursive: true, mode: 0o700 });
  const baseEnv = Object.fromEntries(
    ['PATH', 'USER', 'LANG', 'LC_ALL', 'TZ'].flatMap((k) =>
      process.env[k] ? [[k, process.env[k]]] : []
    )
  );
  // Only explicit local Mac resource locks wrap in agent-build; 'gpu', 'cloud-gpu', and 'rtx' stay pure flock locks.
  const hasBuild = locks.includes('build') || locks.includes('local-build'),
    hasLocalGpu = locks.includes('local-gpu'),
    hasLocalGpuShare = !hasLocalGpu && locks.includes('local-gpu-share'),
    hasAnyGpu = hasLocalGpu || hasLocalGpuShare;
  const abDir = hasBuild || hasAnyGpu ? findBin('agent-build') : undefined;
  const ab = abDir ? path.join(abDir, 'agent-build') : undefined;
  // Fix-guard: clamp --max-minutes to host agent-build policy.json max_minutes and include its
  // mandatory reason argument so 15-30m steps are not rejected on capped hosts and `env` is not eaten.
  const requestedMinutes = Math.max(1, Math.ceil(minutes));
  const policyMax = ab ? agentBuildPolicyMaxMinutes(process.env.HOME || os.homedir()) : undefined;
  const abMinutes =
    policyMax !== undefined ? Math.min(requestedMinutes, policyMax) : requestedMinutes;
  const gpuFlag = hasLocalGpu ? ['--gpu'] : hasLocalGpuShare ? ['--gpu-share'] : [];
  const spawnArgs = ab
    ? [
        ...gpuFlag,
        ...(hasAnyGpu && hasBuild ? ['--heavy'] : []),
        '--max-minutes',
        String(abMinutes),
        'expedition command',
        'env',
        `HOME=${scratch}`,
        `TMPDIR=${tmpDir}`,
        bin!,
        ...args,
      ]
    : args;
  const spawnEnv = ab
    ? { ...baseEnv, ...(process.env.HOME ? { HOME: process.env.HOME } : {}), TMPDIR: tmpDir }
    : { ...baseEnv, HOME: scratch, TMPDIR: tmpDir };
  try {
    return await new Promise<{ code: number; stdout: string; tail: string; wrapped: boolean }>(
      (resolve, reject) => {
        const child = spawn(ab ?? bin!, spawnArgs, {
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

// Abortable resource locks: in-memory pools or OS-level flock (perl bound helper).
export type Locks = {
  acquire(
    names: readonly string[],
    limits: Record<string, number>,
    signal: AbortSignal
  ): Promise<() => void>;
};
const abortErr = () => Object.assign(new Error('Lock wait aborted'), { name: 'AbortError' });
export const isAbortError = (e: unknown) => e instanceof Error && e.name === 'AbortError';

export function memoryLocks(): Locks {
  const held = new Map<string, number>(),
    waiters = new Set<() => void>();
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

const FLOCK = String.raw`use strict; use Fcntl qw(:flock); use Time::HiRes qw(usleep); $|=1; my $d=shift @ARGV;
while(1){my @h;my $ok=1;for my $s(@ARGV){my($n,$l)=$s=~/^(.+):(\d+)$/ or die;my $g;
for my $i(0..$l-1){open(my $f,'>>',"$d/$n.$i") or die $!;if(flock($f,LOCK_EX|LOCK_NB)){$g=$f;last}close($f)}
if($g){push @h,$g}else{$ok=0;last}}if($ok){print "ok\n";while(<STDIN>){}exit 0}close($_) for @h;usleep(150000+int(rand(100000)))}`;

export function defaultLockDir(dir?: string, env: NodeJS.ProcessEnv = process.env): string {
  return (
    dir ??
    env.EXPEDITION_LOCK_DIR ??
    (env.EXPEDITION_HOME
      ? path.join(env.EXPEDITION_HOME, '.locks')
      : path.join(os.homedir(), '.expedition', 'locks'))
  );
}

export function flockLocks(dir?: string): Locks {
  const root = defaultLockDir(dir);
  if (!findBin('perl')) throw new Error('flockLocks requires perl on PATH');
  return {
    acquire(names, limits, signal) {
      const unique = [...new Set(names)];
      if (!unique.length) return Promise.resolve(() => {});
      if (signal.aborted) return Promise.reject(abortErr());
      fs.mkdirSync(root, { recursive: true });
      const specs = unique.map((n) => `${n.replace(/[^A-Za-z0-9._-]/g, '_')}:${limits[n] ?? 1}`);
      return new Promise((resolve, reject) => {
        const p = spawn('perl', ['-e', FLOCK, root, ...specs], { stdio: ['pipe', 'pipe', 'pipe'] });
        let out = '',
          err = '',
          done = false;
        const fail = (e: Error) => {
          if (done) return;
          done = true;
          signal.removeEventListener('abort', onAbort);
          p.kill('SIGKILL');
          reject(e);
        };
        const onAbort = () => fail(abortErr());
        signal.addEventListener('abort', onAbort, { once: true });
        p.on('error', fail);
        p.stderr.on('data', (b) => {
          err = (err + b).slice(-500);
        });
        p.stdout.on('data', (b) => {
          out += b;
          if (!done && out.includes('ok\n')) {
            done = true;
            signal.removeEventListener('abort', onAbort);
            resolve(() => p.stdin.end());
          }
        });
        p.on('exit', (c, s) => fail(new Error(`flock exited (${c ?? s}): ${err}`)));
      });
    },
  };
}
