import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ExpeditionProposal } from '@unleashd/shared';
import type { Contract } from './author';
import { exec, hash, resolveBase } from './exec';

type Preview = ExpeditionProposal['preview'];

const INSTALL = path.resolve(__dirname, '../../..');
const DRY_RUN_MS = 20_000;

/**
 * Load the snapshot and collect its first wave in a process that may only read (dry-run.mjs).
 * Fix-guard (2026-12-16): the first version loaded the plan and called `run()` in this process, so
 * a plan's own code (a file write, a child process) ran before the owner approved anything; guard
 * `check runs nothing the plan does itself` in server/test/expedition.test.ts.
 */
function dryRun(
  snapshot: string,
  repo: string
): Promise<{ contract: Contract; wave: Preview['firstWave'] }> {
  const { PATH, HOME } = process.env;
  const args = [
    '--permission',
    `--allow-fs-read=${INSTALL}`,
    `--allow-fs-read=${path.dirname(snapshot)}`,
    '--experimental-transform-types',
    '--no-warnings',
    path.join(__dirname, 'dry-run.mjs'),
    path.join(__dirname, 'author.ts'),
    snapshot,
    repo,
  ];
  return new Promise((resolve, reject) =>
    execFile(
      process.execPath,
      args,
      // SIGKILL: a plan that spins never sees a polite signal.
      { env: { PATH, HOME }, timeout: DRY_RUN_MS, killSignal: 'SIGKILL', maxBuffer: 16 << 20 },
      (err, stdout, stderr) => {
        if (err?.killed) return reject(new Error(`The plan did not load in ${DRY_RUN_MS} ms`));
        try {
          const said = JSON.parse(stdout.trimEnd().split('\n').at(-1) ?? '');
          if (said.error) reject(new Error(`The plan failed its check: ${said.error}`));
          else resolve(said);
        } catch {
          reject(new Error(`The plan failed its check: ${(stderr || String(err)).slice(-600)}`));
        }
      }
    )
  );
}

// `expedition check <plan> --repo <dir> [--at base] --out <dir>`: everything a proposal needs to be
// shown to the owner and nothing that spends. It snapshots the plan into <out>/plan.expedition.ts
// (the file that will run), loads it, resolves where it starts, and dry-runs `run()` with a
// dispatcher that records each call and never answers: the calls issued before the plan first
// waits on a result are its first wave.
export async function checkPlan(
  file: string,
  repo: string,
  at: boolean,
  out: string
): Promise<{ file: string; source?: 'base'; hash: string; preview: Preview }> {
  if (path.isAbsolute(file) === at)
    throw new Error('Use an absolute workspace file, or a repo-relative file with --at base');
  let source: string,
    start: { commit: string; line: string } | undefined,
    real = file;
  if (at) {
    start = await resolveBase(repo);
    const shown = await exec('git', repo, ['show', `${start.commit}:${file}`]);
    if (shown.code) throw new Error(shown.stderr.trim());
    source = shown.stdout;
    real = path.resolve(repo, file);
  } else {
    real = fs.realpathSync(file);
    source = fs.readFileSync(real, 'utf8');
  }
  fs.mkdirSync(out, { recursive: true, mode: 0o700 });
  // The real path: the dry run may read only this folder, and /tmp is a link on macOS.
  const snapshot = path.join(fs.realpathSync(out), 'plan.expedition.ts');
  fs.writeFileSync(snapshot, source);
  const { contract, wave } = await dryRun(snapshot, repo);
  const target = contract.repo.replace(/^~(?=\/)/, os.homedir());
  const resolved =
    start && !contract.base && target === repo ? start : await resolveBase(target, contract.base);

  return {
    file: real,
    ...(at ? { source: 'base' as const } : {}),
    hash: hash(source),
    preview: {
      goal: contract.goal,
      leader: contract.leader,
      repo: contract.repo,
      start: resolved,
      budget: contract.budget,
      ...(contract.call.usd !== undefined ? { costUsd: contract.call.usd } : {}),
      firstWave: wave,
      defaults: [
        `pools = ${JSON.stringify(contract.pools)}`,
        `call = ${JSON.stringify(contract.call)}`,
      ],
    },
  };
}

/** The plan a Buddy proposed is still what its file says (a committed plan cannot change). */
export function assertUnchanged(p: { file: string; source?: string; hash: string }) {
  if (p.source === 'base' || !fs.existsSync(p.file)) return;
  if (hash(fs.readFileSync(p.file, 'utf8')) !== p.hash)
    throw new Error(`Plan changed after it was proposed (${p.file}); propose again`);
}
