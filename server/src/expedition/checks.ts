import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { labelled } from './ports';

// Host checks inherit no secrets and no shell. Quotes are argv grouping, never expansion.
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
// agent-build is the machine's queue for builds and the GPU (~/.local/bin, or anywhere on PATH).
export function agentBuild(): string | undefined {
  const dirs = [
    ...(process.env.PATH ?? '').split(path.delimiter),
    path.join(os.homedir(), '.local/bin'),
  ];
  for (const dir of dirs) {
    const bin = dir && path.join(dir, 'agent-build');
    try {
      if (bin) {
        fs.accessSync(bin, fs.constants.X_OK);
        return bin;
      }
    } catch {}
  }
  return undefined;
}
// A step's `build`/`gpu` locks queue its command on agent-build, which needs the real HOME; the
// command itself still runs with HOME and TMPDIR at the scratch dir and no inherited secrets (T17).
function queued(locks: readonly string[], scratch: string, minutes: number, words: string[]) {
  const build = locks.includes('build'),
    gpu = locks.includes('gpu');
  const bin = (build || gpu) && agentBuild();
  if (!bin) return undefined;
  const classes = gpu ? (build ? ['--gpu', '--heavy'] : ['--gpu']) : [];
  const limit = ['--max-minutes', String(Math.max(1, Math.ceil(minutes))), 'expedition step'];
  return [bin, ...classes, ...limit, 'env', `HOME=${scratch}`, `TMPDIR=${scratch}`, ...words];
}
/** `wrapped`: the command ran under agent-build, whose exit 69 means it never left the queue. */
export async function command(
  text: string,
  cwd: string,
  minutes: number,
  stop: AbortSignal,
  locks: readonly string[] = []
) {
  const words = argv(text);
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-check-'));
  const env = Object.fromEntries(
    ['PATH', 'USER', 'LANG', 'LC_ALL', 'TZ'].flatMap((k) =>
      process.env[k] ? [[k, process.env[k]]] : []
    )
  );
  const wrapped = queued(locks, scratch, minutes, words);
  const [bin, ...args] = wrapped ?? words;
  try {
    return await new Promise<{ code: number; stdout: string; tail: string; wrapped: boolean }>(
      (resolve, reject) => {
        const child = spawn(bin!, args, {
          cwd,
          env: wrapped
            ? { ...env, HOME: os.homedir(), TMPDIR: os.tmpdir() }
            : { ...env, HOME: scratch, TMPDIR: scratch },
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
          stdout = (stdout + b).slice(-1048576);
          tail = (tail + b).slice(-4000);
        });
        child.stderr.on('data', (b) => {
          tail = (tail + b).slice(-4000);
        });
        const timer = setTimeout(
          labelled('expedition-check', kill),
          Math.min(minutes * 60000, 2147483647)
        );
        stop.addEventListener('abort', kill, { once: true });
        if (stop.aborted) kill();
        child.on('error', reject);
        child.on('exit', kill);
        child.on('close', (code) => {
          clearTimeout(timer);
          stop.removeEventListener('abort', kill);
          resolve({ code: code ?? -1, stdout, tail, wrapped: wrapped !== undefined });
        });
      }
    );
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}
