import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { ExpeditionProposal, ExpeditionResult } from '@unleashd/shared';
import { z } from 'zod';
import { type Call, capSchema } from './author';
import { collectFilePaths, pinFile } from './briefs';
import { runPlan } from './child';

export { defaultCap } from './fold';

import { defaultCap } from './fold';

export const Contract = z
  .object({
    goal: z.string().min(1),
    // 'owner' (the default) has nobody to wake: the CLI runs without a Buddy leader.
    leader: z.union([z.string().regex(/^buddy:.+/), z.literal('owner')]).default('owner'),
    repo: z.string().min(1),
    base: z.string().min(1).optional(),
    budget: z.object({ usd: z.number().positive(), hours: z.number().positive() }).strict(),
    rules: z.array(z.string()),
    done: z.array(
      z.union([
        z.object({ check: z.string().min(1) }).strict(),
        z.object({ review: z.string(), by: z.string() }).strict(),
        z.object({ owner: z.string() }).strict(),
      ])
    ),
    pools: z.record(z.number().int().positive()).default({ claude: 1, codex: 1 }),
    autoApply: z.object({ usd: z.number().nonnegative() }).default({ usd: 0 }),
    call: capSchema.partial().default({ usd: 1, minutes: 20 }),
    leaderWake: capSchema.pick({ usd: true }).optional(),
    doneReview: capSchema.optional(),
    reflect: z
      .object({
        by: z.string(),
        every: z.number().positive().finite(),
        brief: z
          .union([z.string().min(1), z.object({ file: z.string().min(1) }).strict()])
          .optional(),
        usd: capSchema.shape.usd.optional(),
      })
      .strict()
      .optional(),
  })
  .strict();
export type Contract = z.infer<typeof Contract>;
export type ContractInput = z.input<typeof Contract>;
// Only the plan's own diagnostics (and file-less ones, such as a bad config) gate it. author.ts's
// types reach the whole server graph (types.ts -> turns/run-turn), whose errors under this config
// are the project typecheck's business: with them, one in-flight server edit failed every plan.
// Guard: expedition-author "a typed workflow passes tsc in strict gates".
function planDiagnostics(output: string, cwd: string, plan: string): string {
  const real = (p: string) => {
    try {
      return fs.realpathSync(p);
    } catch {
      return path.resolve(p);
    }
  };
  const target = real(plan);
  const kept: string[] = [];
  let keep = false;
  for (const line of output.split('\n')) {
    if (/^\S/.test(line)) {
      const at = /^(.+?)\(\d+,\d+\): error/.exec(line);
      keep = !at || real(path.resolve(cwd, at[1])) === target;
    }
    if (keep && line.trim()) kept.push(line);
  }
  return kept.join('\n');
}
// Types come from the source even in dist (the build copies author.ts beside child.mjs).
const AUTHOR_TYPES = path.join(__dirname, 'author.ts');
/**
 * Type-check (unless `strict: false`), dry-run the plan in its sandbox and collect its first wave.
 * `repo` fills a contract that names none (a workflow run from the CLI); `runFolder` pins every
 * file the first wave references and returns the pins (path → sha).
 */
export async function gates(
  inputFile: string,
  known: (c: Call) => ExpeditionResult | undefined = () => undefined,
  source?: string,
  options: { repo?: string; strict?: boolean; runFolder?: string } = {}
) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-types-'));
  // Base-only plans stay out of shared worktrees. Guard: expedition-small committed source gates.
  const file = source === undefined ? inputFile : path.join(dir, 'plan.expedition.ts');
  if (source !== undefined) fs.writeFileSync(file, source);
  const config = path.join(dir, 'tsconfig.json');
  fs.writeFileSync(
    config,
    JSON.stringify({
      compilerOptions: {
        strict: true,
        noEmit: true,
        target: 'ES2022',
        module: 'commonjs',
        moduleResolution: 'bundler',
        skipLibCheck: true,
        types: ['node'],
        typeRoots: [path.resolve(__dirname, '../../node_modules/@types')],
        paths: {
          expedition: [AUTHOR_TYPES],
          zod: [path.join(path.dirname(require.resolve('zod/package.json')), 'index.d.ts')],
        },
      },
      files: [file],
    })
  );
  try {
    if (options.strict !== false)
      await new Promise<void>((resolve, reject) =>
        execFile(
          path.resolve(__dirname, '../../node_modules/.bin/tsc'),
          ['-p', config, '--pretty', 'false'],
          { timeout: 120_000, cwd: dir },
          (e, out, err) => {
            const own = e ? planDiagnostics(out + err, dir, file) : '';
            return own ? reject(new Error(own)) : resolve();
          }
        )
      );
    let contract: Contract | undefined;
    const calls: Call[] = [],
      defaults: string[] = [];
    const unanswered = new Set<number>();
    await new Promise<void>((resolve, reject) => {
      const child = runPlan(file, (m, reply) => {
        try {
          switch (m.t) {
            case 'contract':
              contract = Contract.parse({ ...m.contract, repo: m.contract.repo ?? options.repo });
              defaults.push(...m.defaults);
              break;
            case 'call': {
              const result = known(m.call);
              if (result) reply(result);
              else {
                calls.push(m.call);
                unanswered.add(m.seq);
              }
              break;
            }
            case 'waiting':
              if (m.on.every((seq) => unanswered.has(seq))) {
                if (!m.on.length) {
                  void child.kill();
                  reject(new Error('Plan waits without a host call'));
                  break;
                }
                void child.kill().then(resolve);
              }
              break;
            case 'end':
              resolve();
              break;
            case 'error':
              reject(new Error(m.why));
              break;
          }
        } catch (e) {
          void child.kill();
          reject(e);
        }
      });
    });
    if (!contract) throw new Error('The plan supplied no contract');
    const reviewUsd = (contract.doneReview ?? defaultCap(contract)).usd;
    const preview: ExpeditionProposal['preview'] = {
      ...contract,
      // Include the judge reservation: the first real card showed $0.15 for a $0.25 wave.
      // Guard: expedition-small preview includes review caps.
      costUsd: calls.reduce(
        (sum, c) =>
          sum + c.usd + (c.t === 'agent' && c.judge && 'review' in c.judge ? reviewUsd : 0),
        0
      ),
      firstWave: calls.map((c) => ({ key: c.key, who: c.t === 'agent' ? c.by : c.t, usd: c.usd })),
      defaults: [
        ...defaults,
        `pools = ${JSON.stringify(contract.pools)}`,
        `autoApply = $${contract.autoApply.usd}`,
        `leaderWake = ${(contract.leaderWake ?? defaultCap(contract)).usd}`,
        `doneReview = ${JSON.stringify(contract.doneReview ?? defaultCap(contract))}`,
      ],
    };
    if (options.runFolder === undefined) return { contract, preview, calls };
    const pins: Record<string, string> = {};
    const reflectBrief = contract.reflect?.brief;
    for (const p of [
      ...calls.flatMap(collectFilePaths),
      ...(typeof reflectBrief === 'object' ? [reflectBrief.file] : []),
    ])
      pins[p] ??= pinFile(contract.repo, options.runFolder, p).sha;
    return { contract, preview, calls, pins };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}
