import fs from 'node:fs';
import path from 'node:path';
import { type TurnCapabilities, type TurnGit, parseModelString } from '@nbardy/agent-cli';
import type { ExpeditionRef, ExpeditionResult } from '@unleashd/shared';
import Ajv from 'ajv';
import { priceUsd } from '../providers/pricing';
import type { RunTurnOutcome, RunTurnRequest } from '../turns/run-turn';
import type { Call, Contract } from './author';
import { answerValue, command, exec, git, hash } from './exec';

const ajv = new Ajv({ strictTypes: false, strictTuples: false, validateFormats: false });
const MAX_FILE_BYTES = 256 * 1024;
const RETRY = new Map<string, 'transport' | 'answer'>([
  ['spawn_failed', 'transport'],
  ['server_restart', 'transport'],
  ['runner_lost', 'transport'],
  ['process_exit', 'answer'],
]);

export type Seat = { provider: string; model: string; effort: string };
export type Beat = {
  at: number;
  phase: 'queued' | 'running' | 'judging';
  pid?: number;
  tokens?: { in: number; out: number };
  usd?: number;
  tools?: number;
  last?: string;
};
export type CallDeps = {
  runTurn(r: RunTurnRequest, beat?: (b: Beat) => void): Promise<RunTurnOutcome>;
  cancelTurn(key: string): Promise<void>;
  resolve(who: string): Promise<Seat>;
};
export type Receipt = {
  result: ExpeditionResult;
  cost: number;
  conversationId?: string;
  commit?: string;
  why?: string;
  review?: Receipt & { who: string };
  retry?: 'transport' | 'answer';
};

export const verdict = {
  type: 'object',
  properties: { verdict: { enum: ['yes', 'no'] }, why: { type: 'string', minLength: 1 } },
  required: ['verdict', 'why'],
  additionalProperties: false,
};

export const turnKey = (sid: string, attempt: number) =>
  attempt === 1 ? sid : hash([sid, attempt]);

export const defaultCap = (c: Contract) => ({
  usd: Math.min(c.budget.usd, Math.min(1, Math.max(0.25, c.budget.usd * 0.1))),
  minutes: Math.min(c.budget.hours * 60, Math.min(20, Math.max(5, c.budget.hours * 6))),
});

export function readAnswer(body: string, schema: object): unknown {
  const value = answerValue(body);
  if (!ajv.validate(schema, value)) throw new Error(`Malformed answer: ${ajv.errorsText()}`);
  return value;
}

export const modelOf = (who: string): Seat => {
  const m = parseModelString(who);
  if (m.t === 'invalid') throw new Error(m.why);
  return {
    provider: m.provider,
    model: m.model,
    effort: m.effort.t === 'none' ? '' : m.effort.value,
  };
};

export type Turn =
  | { t: 'read'; reads: string[]; web: boolean }
  | { t: 'checkout'; tree: string; temp: string; reads: string[]; web: boolean; git: TurnGit };

export function capabilitiesOf(turn: Turn): TurnCapabilities {
  return {
    files:
      turn.t === 'read'
        ? { t: 'read', roots: turn.reads }
        : {
            t: 'write',
            dir: turn.tree,
            temp: turn.temp,
            reads: turn.reads,
            shell: 'on',
            git: turn.git,
          },
    web: turn.web ? 'on' : 'off',
    instructions: turn.t === 'read' ? 'none' : 'project',
    agents: 'off',
    schedule: 'off',
    mcp: 'none',
  };
}

export function prompt(
  brief: string,
  inputs: unknown,
  caps: TurnCapabilities,
  schema: object,
  provider: string
): string {
  const location =
    caps.files.t === 'write'
      ? `Write and commit only in ${caps.files.dir}; private temp ${caps.files.temp}. Git commit metadata is writable. Shell chains and heredocs are allowed. Use mktemp "$TMPDIR/x.XXXXXX". Report refusals; never escape the sandbox.`
      : `Read only: ${caps.files.roots.join(', ')}. Codex: use the shell tool (exec_command, directly or through the code execution tool) to open the files before answering; the shell can read files without writing them.`;
  return `${brief}\n\nINPUTS\n${JSON.stringify(inputs)}\n\nLIMITS (${provider})\n${location}\nWeb ${caps.web}. No helpers, scheduling, or MCP. ${caps.instructions === 'project' ? 'Load project instructions.' : 'No additional instructions requested.'}\nCodex read roots, helper exclusion, shell-off intent and global instructions are advisory. Claude checkout shell reads are advisory.\n\nANSWER FORMAT\nThe final message is your answer: LAST fenced json block, otherwise the whole message as JSON, otherwise its last complete top-level JSON value. End with JSON matching ${JSON.stringify(schema)}. Bare JSON or progress followed by JSON is allowed. Files are relative paths inside your own directory.`;
}

export async function worktreeGit(tree: string, branch: string): Promise<TurnGit> {
  const [admin, common] = (
    await git(tree, ['rev-parse', '--path-format=absolute', '--git-dir', '--git-common-dir'])
  ).split('\n');
  const dirs = [
    admin!,
    path.join(common!, 'objects'),
    path.join(common!, 'refs/heads', path.dirname(branch)),
    path.join(common!, 'logs/refs/heads', path.dirname(branch)),
  ];
  for (const d of dirs) fs.mkdirSync(d, { recursive: true });
  return { t: 'worktree', dirs: dirs.map((d) => fs.realpathSync(d)) };
}

export function readContainedFile(
  roots: string[],
  filePath: string
): { content: string; sha: string } {
  const abs = path.isAbsolute(filePath) ? filePath : path.resolve(roots[0]!, filePath);
  const real = fs.realpathSync(abs);
  const inside = roots.some((r) => {
    if (!fs.existsSync(r)) return false;
    const rel = path.relative(fs.realpathSync(r), real);
    return rel !== '..' && !rel.startsWith(`..${path.sep}`) && !path.isAbsolute(rel);
  });
  if (!inside) throw new Error(`File ${filePath} is outside allowed roots`);
  const stat = fs.statSync(real);
  if (!stat.isFile()) throw new Error(`Not a regular file: ${filePath}`);
  if (stat.size > MAX_FILE_BYTES) throw new Error(`File ${filePath} exceeds 256 KiB limit`);
  const content = fs.readFileSync(real, 'utf8');
  return { content, sha: hash(content) };
}

const bases = new Map<string, Promise<string>>();
function baseTree(folder: string, repo: string, base: string): Promise<string> {
  const dir = path.join(folder, 'base');
  let ready = bases.get(dir);
  if (!ready) {
    ready = (async () => {
      if (!fs.existsSync(path.join(dir, '.git'))) {
        fs.rmSync(dir, { recursive: true, force: true });
        await exec('git', repo, ['worktree', 'prune']);
        await git(repo, ['worktree', 'add', '--detach', dir, base]);
      }
      if ((await git(dir, ['rev-parse', 'HEAD'])) !== base)
        throw new Error(`Base checkout ${dir} is not at ${base}`);
      return dir;
    })();
    bases.set(dir, ready);
    ready.catch(() => bases.delete(dir));
  }
  return ready;
}

export async function releaseRun(folder: string, repo: string): Promise<void> {
  const baseDir = path.join(folder, 'base');
  bases.delete(baseDir);
  if (fs.existsSync(baseDir)) await exec('git', repo, ['worktree', 'remove', '--force', baseDir]);
  const work = path.join(folder, 'work');
  if (fs.existsSync(work)) {
    for (const entry of fs.readdirSync(work)) {
      const sub = path.join(work, entry);
      if (fs.existsSync(path.join(sub, 'r'))) {
        for (const r of fs.readdirSync(path.join(sub, 'r'))) {
          const p = path.join(sub, 'r', r);
          if (fs.existsSync(path.join(p, '.git')))
            await exec('git', repo, ['worktree', 'remove', '--force', p]);
        }
      }
    }
  }
  await exec('git', repo, ['worktree', 'prune']);
}

export async function execute(
  d: CallDeps,
  c: Exclude<Call, { t: 'question' }>,
  at: {
    token: string;
    attempt?: number;
    folder: string;
    repo: string;
    base: string;
    contract: Contract;
    signal: AbortSignal;
    beat?: (b: Beat) => void;
  }
): Promise<Receipt> {
  const tk = turnKey(at.token, at.attempt ?? 1);
  const own = path.join(at.folder, 'work', tk);
  fs.mkdirSync(own, { recursive: true });
  const tree = path.join(own, tk),
    temp = path.join(own, 'tmp'),
    branch = `expedition/${tk}`;
  const candidate = c.inputs.on;
  const base = candidate?.ref.commit ?? at.base;
  const ref: ExpeditionRef = { id: at.token, base, commit: base };
  const readTrees: string[] = [];
  const turns: string[] = [];
  const errored = (why: string, retry?: 'transport' | 'answer'): Receipt => ({
    cost: 0,
    result: { t: 'errored', why },
    ...(retry ? { retry } : {}),
  });

  const checkout = async (write: boolean) => {
    if (!fs.existsSync(path.join(tree, '.git'))) {
      if (write) {
        const exists = await exec('git', at.repo, [
          'rev-parse',
          '--verify',
          `refs/heads/${branch}`,
        ]);
        if (exists.code === 0) await git(at.repo, ['worktree', 'add', tree, branch]);
        else
          await git(at.repo, [
            'cambium',
            'add',
            '-json',
            '-b',
            branch,
            '-name',
            tk,
            '-ephemeral',
            tree,
            base,
          ]);
      } else await git(at.repo, ['worktree', 'add', '--detach', tree, base]);
    }
    fs.mkdirSync(temp, { recursive: true, mode: 0o700 });
  };

  const run = async (
    key: string,
    model: Seat,
    brief: string,
    schema: object,
    caps: TurnCapabilities,
    cwd: string,
    usd: number,
    inputs: unknown,
    minutes = c.minutes
  ): Promise<Receipt> => {
    if (at.signal.aborted) return { cost: 0, result: { t: 'cancelled', partial: ref } };
    turns.push(key);
    const o = await d.runTurn(
      {
        key,
        ...model,
        cwd,
        capabilities: caps,
        prompt: prompt(brief, inputs, caps, schema, model.provider),
        maxRuntimeMs: Math.ceil(minutes * 60_000),
        title: `Expedition ${c.key}`,
      },
      at.beat
    );
    const priced =
      o.usage.t === 'reported'
        ? priceUsd(model.provider as Parameters<typeof priceUsd>[0], model.model, {
            ...o.usage.tokens,
            reportedCostUsd: 0,
          })
        : { t: 'unpriced' as const };
    const cost = priced.t === 'priced' ? priced.usd : usd;
    if (o.t !== 'complete') {
      const retry = o.t === 'failed' ? RETRY.get(o.cause) : undefined;
      return {
        cost,
        conversationId: o.conversationId,
        result:
          o.t === 'cancelled' ? { t: 'cancelled', partial: ref } : { t: 'errored', why: o.detail },
        ...(retry ? { retry } : {}),
      };
    }
    let out: unknown;
    try {
      out = readAnswer(o.text, schema);
    } catch (e) {
      return {
        cost,
        conversationId: o.conversationId,
        result: { t: 'errored', why: `${e}; ${o.text.slice(0, 160)}` },
        retry: 'answer',
      };
    }
    const dec = schema === verdict ? (out as { verdict: string; why: string }) : undefined;
    return {
      cost,
      conversationId: o.conversationId,
      why: dec?.why,
      result: { t: dec?.verdict === 'no' ? 'failed' : 'passed', why: dec?.why, out, ref },
    };
  };

  const cancel = () => {
    for (const k of turns) void d.cancelTurn(k);
  };
  at.signal.addEventListener('abort', cancel);
  try {
    if (c.t === 'command') {
      try {
        await checkout(false);
        const r = await command(c.command, tree, c.minutes, at.signal, c.needs);
        if (at.signal.aborted) return { cost: 0, result: { t: 'cancelled', partial: ref } };
        if (r.wrapped && r.code === 69)
          return {
            ...errored(`agent-build queue timeout: ${r.tail.slice(-300)}`, 'transport'),
            commit: base,
          };
        let out: unknown;
        try {
          out = c.output ? readAnswer(r.stdout, c.output) : { summary: r.tail, files: [] };
        } catch (e) {
          return { ...errored(`${e}; ${r.tail.slice(-160)}`, 'answer'), commit: base };
        }
        return {
          cost: 0,
          commit: base,
          result: { t: r.code === 0 ? 'passed' : 'failed', out, ref, why: r.tail },
        };
      } catch (e) {
        return { ...errored(String(e)), commit: base };
      }
    }

    let writer: Seat,
      judge:
        | { t: 'check'; check: string }
        | { t: 'review'; review: string | { readonly file: string }; by: string; seat: Seat }
        | undefined;
    try {
      writer = await d.resolve(c.by);
      judge = !c.judge
        ? undefined
        : 'check' in c.judge
          ? { t: 'check', check: c.judge.check }
          : { t: 'review', ...c.judge, seat: await d.resolve(c.judge.by) };
    } catch (e) {
      return errored(String(e));
    }

    let pinned: string | false | undefined;
    let caps: TurnCapabilities;
    const readLines: string[] = [];
    let renderedBrief: string;
    try {
      const allowedRoots = [at.repo, at.folder];
      const ctxBlocks = [...(c.context ?? []), ...(c.unkeyed ?? [])].map((p) => {
        const { content } = readContainedFile(allowedRoots, p);
        return `--- ${p} ---\n${content}\n\n`;
      });
      const briefBody =
        typeof c.brief === 'string'
          ? c.brief
          : readContainedFile(allowedRoots, c.brief.file).content;
      renderedBrief = `${ctxBlocks.join('')}${briefBody}${c.modeSuffix ? `\n\n${c.modeSuffix}` : ''}`;

      if (c.checkout) await checkout(true);
      pinned = !c.checkout && candidate?.ref.commit;
      if (pinned) {
        await checkout(false);
        fs.writeFileSync(
          path.join(own, 'changes.diff'),
          await git(at.repo, ['diff', at.base, base])
        );
      }
      const roots: string[] = [];
      for (const p of c.reads) {
        const rel = path.normalize(
          path.isAbsolute(p) ? path.relative(fs.realpathSync(at.repo), fs.realpathSync(p)) : p
        );
        if (rel === '..' || rel.startsWith(`..${path.sep}`) || path.isAbsolute(rel))
          throw new Error(`Read ${p} is outside repository ${at.repo}`);
        const full = path.join(await baseTree(at.folder, at.repo, at.base), rel);
        if (!fs.existsSync(full))
          throw new Error(`Read ${p} is not in base commit ${at.base.slice(0, 12)}`);
        roots.push(full);
      }
      const commits = new Set<string>();
      for (const r of c.inputs.reads ?? []) {
        const commit = typeof r === 'string' ? undefined : 'ref' in r ? r.ref.commit : r.commit;
        if (commit) commits.add(commit);
      }
      if (commits.size) {
        const rdir = path.join(own, 'r');
        fs.mkdirSync(rdir, { recursive: true });
        roots.push(rdir);
        for (const commit of commits) {
          const dir =
            commit === at.base
              ? await baseTree(at.folder, at.repo, at.base)
              : path.join(rdir, commit.slice(0, 12));
          if (commit !== at.base && !fs.existsSync(path.join(dir, '.git'))) {
            await git(at.repo, ['worktree', 'add', '--detach', dir, commit]);
            readTrees.push(dir);
          }
          const diff = path.join(rdir, `${commit.slice(0, 12)}.diff`);
          fs.writeFileSync(diff, await git(at.repo, ['diff', at.base, commit]));
          roots.push(dir);
          readLines.push(`READS: commit ${commit} at ${dir}; diff ${diff}`);
        }
      }
      if (pinned) roots.push(tree, own);
      caps = capabilitiesOf(
        c.checkout
          ? {
              t: 'checkout',
              tree,
              temp,
              reads: roots,
              web: c.web,
              git: await worktreeGit(tree, branch),
            }
          : { t: 'read', reads: roots, web: c.web }
      );
    } catch (e) {
      return errored(String(e));
    }

    const cwd = c.checkout ? tree : own;
    const r = await run(
      tk,
      writer,
      `${at.contract.rules.join('\n')}\n${renderedBrief}\n${c.checkout ? `Starting commit ${base}. Commit your changes.` : ''}${pinned ? `\nTHE CODE: exact commit ${base} at ${tree}; diff ${path.join(own, 'changes.diff')}. Open both.` : ''}${readLines.map((l) => `\n${l}`).join('')}`,
      c.output!,
      caps,
      cwd,
      c.usd,
      c.inputs
    );

    const postError = (why: string): Receipt => ({
      cost: r.cost,
      conversationId: r.conversationId,
      commit: ref.commit,
      result: { t: 'errored', why },
    });
    try {
      if (c.checkout) ref.commit = await git(tree, ['rev-parse', 'HEAD']);
      if (r.result.t !== 'passed') return { ...r, commit: ref.commit };
      if (typeof r.result.out === 'object' && r.result.out && 'files' in r.result.out) {
        for (const f of (r.result.out as { files: string[] }).files) {
          const rel = path.relative(fs.realpathSync(cwd), fs.realpathSync(path.resolve(cwd, f)));
          if (
            path.isAbsolute(f) ||
            rel === '..' ||
            rel.startsWith(`..${path.sep}`) ||
            !fs.statSync(path.join(cwd, f)).isFile()
          )
            throw new Error(`Answer file outside turn: ${f}`);
        }
      }
    } catch (e) {
      return postError(String(e));
    }

    let why: string | undefined;
    let reviewReceipt: Receipt['review'];
    if (judge) {
      const judged = path.join(own, 'judge');
      at.beat?.({ at: Date.now(), phase: 'judging' });
      try {
        if (!fs.existsSync(judged))
          await git(at.repo, ['worktree', 'add', '--detach', judged, ref.commit!]);
        if (judge.t === 'check') {
          const check = await command(judge.check, judged, c.minutes, at.signal);
          if (check.code !== 0) why = check.tail;
        } else {
          const diff = path.join(own, 'changes.diff');
          fs.writeFileSync(diff, await git(at.repo, ['diff', base, ref.commit!]));
          const max = at.contract.doneReview ?? defaultCap(at.contract);
          const rubric =
            typeof judge.review === 'string'
              ? judge.review
              : readContainedFile([at.repo, at.folder], judge.review.file).content;
          const rev = await run(
            `${tk}/review`,
            judge.seat,
            `THE CODE: exact commit ${ref.commit} at ${judged}; diff ${diff}. Open both and quote code.\n${rubric}`,
            verdict,
            capabilitiesOf({ t: 'read', reads: [judged, own], web: false }),
            own,
            max.usd,
            r.result,
            max.minutes
          );
          if (rev.result.t !== 'passed') why = JSON.stringify(rev.result);
          reviewReceipt = { ...rev, who: judge.by };
        }
      } catch (e) {
        return postError(`Review could not finish: ${e}`);
      } finally {
        if (fs.existsSync(judged))
          await exec('git', at.repo, ['worktree', 'remove', '--force', judged]);
      }
    }

    return {
      ...r,
      cost: r.cost + (reviewReceipt?.cost ?? 0),
      review: reviewReceipt,
      commit: ref.commit,
      result:
        reviewReceipt?.result.t === 'cancelled'
          ? reviewReceipt.result
          : { ...r.result, ref, t: why ? 'failed' : 'passed', why },
    };
  } finally {
    at.signal.removeEventListener('abort', cancel);
    for (const d of readTrees)
      if (fs.existsSync(d)) await exec('git', at.repo, ['worktree', 'remove', '--force', d]);
    if (c.t === 'agent' && c.checkout) {
      await exec('git', at.repo, [
        'cambium',
        'remove',
        '-safe',
        '-json',
        '-salvage-ref',
        `refs/expedition-salvage/${tk}`,
        tk,
      ]);
    } else if (fs.existsSync(tree))
      await exec('git', at.repo, ['worktree', 'remove', '--force', tree]);
    fs.rmSync(temp, { recursive: true, force: true });
  }
}
