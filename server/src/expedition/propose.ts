import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ExpeditionProposal } from '@unleashd/shared';
import { type Call, loadWorkflow, normalizeContract, runInContext } from './author';
import { exec, hash, resolveBase } from './exec';

type Preview = ExpeditionProposal['preview'];

// `expedition check <plan> --repo <dir> [--at base] --out <dir>`: everything a proposal needs to be
// shown to the owner and nothing that spends. It snapshots the plan into <out>/plan.expedition.ts
// (the file that will run), loads it, resolves where it starts, and dry-runs `run()` with a
// dispatcher that records each call and never answers: the calls issued before the plan first
// waits on a result are its first wave. Loading a plan executes its module, as `launch` does.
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
  const snapshot = path.join(out, 'plan.expedition.ts');
  fs.writeFileSync(snapshot, source);
  const config = await loadWorkflow(snapshot);
  const contract = normalizeContract(config, repo);
  const target = contract.repo.replace(/^~(?=\/)/, os.homedir());
  const resolved =
    start && !contract.base && target === repo ? start : await resolveBase(target, contract.base);

  const wave: Call[] = [];
  const unanswered = new Promise<never>(() => {});
  void runInContext(
    {
      contract,
      dispatch: (call) => {
        wave.push(call);
        return unanswered;
      },
    },
    () => config.run()
  ).catch(() => {});
  await new Promise((r) => setTimeout(r, 100));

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
      costUsd: contract.call.usd,
      firstWave: wave.map((c) => ({
        key: c.key,
        who: c.t === 'agent' ? c.by : c.t === 'command' ? 'command' : 'owner',
        usd: c.usd,
      })),
      defaults: [
        `pools = ${JSON.stringify(contract.pools)}`,
        `call = ${JSON.stringify(contract.call)}`,
      ],
    },
  };
}
