import { execFile, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { Locks } from './types';

// Zero Buddies imports: the standalone CLI loads this module.

const abortError = () => Object.assign(new Error('Lock wait aborted'), { name: 'AbortError' });
export const isAbortError = (e: unknown) => e instanceof Error && e.name === 'AbortError';

export class LockUnavailableError extends Error {
  override name = 'LockUnavailableError';
}

// In-process pools (the pre-v2 `admitted`): a name admits `limits[name] ?? 1` holders at once.
// A waiter takes every name or none, and an aborted waiter rejects with AbortError instead of
// acquiring, so a dropped step never takes a slot (T4).
export function memoryLocks(): Locks {
  const held = new Map<string, number>();
  const waiters = new Set<() => void>();
  const wake = () => {
    for (const w of [...waiters]) w();
  };
  return {
    acquire(names, limits, signal) {
      const unique = [...new Set(names)];
      return new Promise((resolve, reject) => {
        const onAbort = () => {
          waiters.delete(attempt);
          reject(abortError());
        };
        function attempt() {
          if (signal.aborted) return onAbort();
          if (unique.some((n) => (held.get(n) ?? 0) >= (limits[n] ?? 1))) return;
          waiters.delete(attempt);
          signal.removeEventListener('abort', onAbort);
          for (const n of unique) held.set(n, (held.get(n) ?? 0) + 1);
          let released = false;
          resolve(() => {
            if (released) return;
            released = true;
            for (const n of unique) held.set(n, held.get(n)! - 1);
            wake();
          });
        }
        if (signal.aborted) return reject(abortError());
        waiters.add(attempt);
        signal.addEventListener('abort', onAbort, { once: true });
        attempt();
      });
    },
  };
}

// One bound helper per acquisition. It holds `<dir>/<name>.<i>` with flock for some i < limit, for
// every name, all or nothing; prints `ok`; then blocks on stdin. Closing stdin releases, killing it
// aborts, and a SIGKILLed runner closes the pipe so the kernel frees the locks. No pid files.
const FLOCK = String.raw`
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
  usleep(200000 + int(rand(100000)));
}
`;

const onPath = (bin: string) =>
  (process.env.PATH ?? '').split(path.delimiter).some((dir) => {
    try {
      fs.accessSync(path.join(dir, bin), fs.constants.X_OK);
      return true;
    } catch {
      return false;
    }
  });

// Machine-wide pools shared by every runner on this host. Never falls back to memory: a host
// without perl gets a typed LockUnavailableError at construction.
export function flockLocks(dir?: string): Locks {
  const root =
    dir ?? process.env.EXPEDITION_LOCK_DIR ?? path.join(os.homedir(), '.expedition', 'locks');
  if (!onPath('perl')) throw new LockUnavailableError('flock locks need perl on PATH');
  return {
    acquire(names, limits, signal) {
      const unique = [...new Set(names)];
      if (!unique.length) return Promise.resolve(() => {});
      if (signal.aborted) return Promise.reject(abortError());
      fs.mkdirSync(root, { recursive: true });
      const specs = unique.map((n) => `${n.replace(/[^A-Za-z0-9._-]/g, '_')}:${limits[n] ?? 1}`);
      return new Promise((resolve, reject) => {
        const helper = spawn('perl', ['-e', FLOCK, root, ...specs], {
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
        const onAbort = () => fail(abortError());
        signal.addEventListener('abort', onAbort, { once: true });
        helper.on('error', (e) =>
          fail(
            (e as NodeJS.ErrnoException).code === 'ENOENT'
              ? new LockUnavailableError('flock locks need perl on PATH')
              : e
          )
        );
        helper.stderr.on('data', (b) => {
          err = (err + b).slice(-2000);
        });
        helper.stdout.on('data', (b) => {
          out += b;
          if (settled || !out.includes('ok\n')) return;
          settled = true;
          signal.removeEventListener('abort', onAbort);
          resolve(() => helper.stdin.end());
        });
        helper.on('exit', (code, sig) =>
          fail(new Error(`flock helper exited (${code ?? sig}) before locking: ${err}`))
        );
      });
    },
  };
}

// Politeness: admit new work only while the machine is unloaded. Checked before locking, never
// while holding. darwin: memory pressure normal (1) and no FreezeSampler STALL marker.
let unsupportedLogged = false;
const unsupported = (why: string) => {
  if (!unsupportedLogged) console.warn(`[expedition] politeness unsupported: ${why}; admitting`);
  unsupportedLogged = true;
  return true;
};
export function checkPoliteness(): Promise<boolean> {
  if (process.env.EXPEDITION_POLITENESS === 'off') return Promise.resolve(true);
  if (process.platform !== 'darwin') return Promise.resolve(unsupported(process.platform));
  return new Promise((resolve) =>
    execFile('sysctl', ['-n', 'kern.memorystatus_vm_pressure_level'], (error, stdout) => {
      if (error) return resolve(unsupported(`sysctl failed: ${error.message}`));
      const stall = path.join(os.homedir(), 'Library/Logs/FreezeSampler/STALL');
      resolve(stdout.trim() === '1' && !fs.existsSync(stall));
    })
  );
}
