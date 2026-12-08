import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { labelled } from './ports';
import type { Message } from './types';

// dist has author.js (emitted) and a copied author.ts; Node refuses to strip types under
// node_modules, so a packaged child must load the JS (T21). src has only author.ts, run through tsx.
export const AUTHOR = fs.existsSync(path.join(__dirname, 'author.js'))
  ? path.join(__dirname, 'author.js')
  : path.join(__dirname, 'author.ts');
// Pattern: capability-grants (docs/patterns.md#capability-grants)
// Copy only the plan source; its neighboring files are outside the child's read permission.
export function runPlan(
  file: string,
  receive: (m: Message, reply: (result: unknown) => void) => void
) {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-plan-')));
  const source = path.join(dir, 'plan.expedition.ts');
  fs.copyFileSync(file, source);
  const loader = require.resolve('zod');
  const store = `${fs.realpathSync(loader).split(`${path.sep}.pnpm${path.sep}`)[0]}/.pnpm`;
  const ancestors = (p: string): string[] =>
    path.dirname(p) === p
      ? []
      : [path.join(path.dirname(p), 'package.json'), ...ancestors(path.dirname(p))];
  const roots = [
    dir,
    __dirname,
    store,
    path.resolve(__dirname, '../../node_modules'),
    ...ancestors(dir),
    ...ancestors(__dirname),
  ];
  const child = spawn(
    process.execPath,
    [
      '--permission',
      ...roots.map((p) => `--allow-fs-read=${p}`),
      '--disable-warning=SecurityWarning',
      path.join(__dirname, 'child.mjs'),
      source,
      AUTHOR,
    ],
    {
      cwd: dir,
      env: {},
      detached: true,
      stdio: ['ignore', 'ignore', 'pipe', 'ipc'],
    }
  );
  let stderr = '',
    ended = false;
  child.stderr!.on('data', (b) => {
    stderr = (stderr + b).slice(-4000);
  });
  child.on('message', (m: Message) => {
    if (ended) return;
    if (m.t === 'waiting') clearTimeout(timer);
    receive(m, (result) => {
      // A rewrite can retire the plan while a question or step is returning; IPC disconnect is asynchronous.
      if (!ended && child.connected) {
        clearTimeout(timer);
        timer = setTimeout(labelled('expedition-plan-limit', expired), 30_000);
        child.send({ seq: 'seq' in m ? m.seq : 0, result }, (error) => {
          if (error && !ended) {
            kill();
            receive({ t: 'error', why: `Plan reply failed: ${error.message}` }, () => {});
          }
        });
      }
    });
    if (m.t === 'end' || m.t === 'error') kill();
  });
  const kill = () => {
    ended = true;
    try {
      process.kill(-child.pid!, 'SIGKILL');
    } catch {}
  };
  const closed = new Promise<void>((resolve) =>
    child.on('close', () => {
      if (!ended) receive({ t: 'error', why: `Plan exited: ${stderr}` }, () => {});
      kill();
      fs.rmSync(dir, { recursive: true, force: true });
      resolve();
    })
  );
  const expired = () => {
    receive({ t: 'error', why: 'Plan exceeded execution time without waiting' }, () => {});
    kill();
  };
  let timer = setTimeout(labelled('expedition-plan-limit', expired), 30_000);
  child.on('message', () => timer.unref());
  void closed.then(() => clearTimeout(timer));
  return {
    kill: async () => {
      kill();
      await closed;
    },
    closed,
  };
}
