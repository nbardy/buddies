import fs from 'node:fs';
import path from 'node:path';
import { type TurnCapabilities, type TurnGit, parseModelString } from '@nbardy/agent-cli';
import type { ExpeditionRef } from '@unleashd/shared';
import Ajv from 'ajv';
import { priceUsd } from '../providers/pricing';
import type { RunTurnOutcome, RunTurnRequest } from '../turns/run-turn';
import { answerValue } from './answer';
import { exec, git, worktrees } from './cambium';
import { command } from './checks';
import { defaultCap, turnKey } from './fold';
import type { Call, CallDeps, ExecuteAt, Receipt, RetryClass, Seat } from './types';

export type { CallDeps, Receipt, Seat } from './types';

const ajv = new Ajv({ strictTypes: false, strictTuples: false, validateFormats: false });
export const verdict = {
  type: 'object',
  properties: { verdict: { enum: ['yes', 'no'] }, why: { type: 'string', minLength: 1 } },
  required: ['verdict', 'why'],
  additionalProperties: false,
};
export function readAnswer(body: string, schema: object): unknown {
  const value = answerValue(body);
  if (!ajv.validate(schema, value)) throw new Error(`Malformed answer: ${ajv.errorsText()}`);
  return value;
}
export type Turn =
  | { t: 'read'; reads: string[]; web: boolean }
  | { t: 'checkout'; tree: string; temp: string; reads: string[]; web: boolean; git: TurnGit };
// Pattern: sum-types (docs/patterns.md#sum-types)
export function capabilitiesOf(turn: Turn): TurnCapabilities {
  const files: TurnCapabilities['files'] =
    turn.t === 'read'
      ? { t: 'read', roots: turn.reads }
      : {
          t: 'write',
          dir: turn.tree,
          temp: turn.temp,
          reads: turn.reads,
          shell: 'on',
          git: turn.git,
        };
  return {
    files,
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
  for (const dir of dirs) fs.mkdirSync(dir, { recursive: true });
  return { t: 'worktree', dirs: dirs.map((d) => fs.realpathSync(d)) };
}
// A step's judge with its reviewer already selected, so no review can fail to start after the writer ran.
type Judge =
  | { t: 'check'; check: string }
  | { t: 'review'; review: string; by: string; seat: Seat };
export const modelOf = (who: string) => {
  const model = parseModelString(who);
  if (model.t === 'invalid') throw new Error(model.why);
  return {
    provider: model.provider,
    model: model.model,
    effort: model.effort.t === 'none' ? '' : model.effort.value,
  };
};
// Pattern: sum-types (docs/patterns.md#sum-types)
// The one table of retryable failures; a cause missing here is terminal. `transport`: the turn never
// produced an answer for reasons outside it. `answer`: it ran and its answer was unusable.
const RETRY = new Map<string, RetryClass>([
  ['spawn_failed', 'transport'],
  ['server_restart', 'transport'],
  ['runner_lost', 'transport'],
  ['process_exit', 'answer'],
]);
/** agent-build's exit when a command never left its queue. */
const QUEUE_TIMEOUT = 69;
const errored = (why: string, retry?: RetryClass): Receipt => ({
  cost: 0,
  result: { t: 'errored', why },
  ...(retry ? { retry } : {}),
});
// Cleanup must never replace a settled receipt: a throw here used to reach the engine's catch,
// which books the whole reservation for a turn already priced (T15).
async function quietly(what: string, work: () => Promise<unknown>) {
  try {
    await work();
  } catch (error) {
    console.error(`[expedition] ${what} failed: ${error}`);
  }
}
// One detached checkout of the run's base, shared by every step's path reads (T12). Reads used to
// resolve against the live checkout, which may be another session's branch.
const bases = new Map<string, Promise<string>>();
function baseTree(at: ExecuteAt): Promise<string> {
  const dir = path.join(at.folder, 'base');
  let ready = bases.get(dir);
  if (!ready) {
    ready = (async () => {
      if (!fs.existsSync(path.join(dir, '.git'))) {
        fs.rmSync(dir, { recursive: true, force: true }); // half-made by a crashed runner
        await git(at.repo, ['worktree', 'prune']);
        await git(at.repo, ['worktree', 'add', '--detach', dir, at.base]);
      }
      const head = await git(dir, ['rev-parse', 'HEAD']);
      if (head !== at.base)
        throw new Error(`Run base checkout ${dir} is at ${head}, not ${at.base}`);
      return dir;
    })();
    bases.set(dir, ready);
    ready.catch(() => bases.delete(dir));
  }
  return ready;
}
/** A repository path as it is at the run's base (or inside the run's own folder, e.g. reflect reading work/). */
async function atBase(at: ExecuteAt, p: string): Promise<string> {
  const real = (q: string) => (fs.existsSync(q) ? fs.realpathSync(q) : path.resolve(q));
  if (path.isAbsolute(p)) {
    const folderReal = real(at.folder);
    const targetReal = real(p);
    const relFolder = path.relative(folderReal, targetReal);
    if (
      relFolder !== '..' &&
      !relFolder.startsWith(`..${path.sep}`) &&
      !path.isAbsolute(relFolder)
    ) {
      fs.mkdirSync(targetReal, { recursive: true });
      return targetReal;
    }
  }
  const rel = path.normalize(path.isAbsolute(p) ? path.relative(real(at.repo), real(p)) : p);
  if (rel === '..' || rel.startsWith(`..${path.sep}`) || path.isAbsolute(rel))
    throw new Error(`Read ${p} is outside the repository ${at.repo}`);
  const full = path.join(await baseTree(at), rel);
  if (!fs.existsSync(full))
    throw new Error(
      `Read ${p} is not in the run's base commit ${at.base.slice(0, 12)}: commit it, or pass the step that wrote it`
    );
  return full;
}
export async function execute(
  d: CallDeps,
  c: Exclude<Call, { t: 'question' }>,
  at: ExecuteAt
): Promise<Receipt> {
  // A retry starts from base in a fresh tree and branch; `ref.id` stays the step's token (T16).
  const tk = turnKey(at.token, at.attempt ?? 1);
  const own = path.join(at.folder, 'work', tk);
  fs.mkdirSync(own, { recursive: true });
  const tree = path.join(own, tk),
    temp = path.join(own, 'tmp'),
    branch = `expedition/${tk}`;
  const candidate = c.inputs.on ?? c.inputs.continues;
  const base = candidate?.ref.commit ?? at.base;
  const ref: ExpeditionRef = { id: at.token, base, commit: base };
  const checkout = async (write: boolean) => {
    if (!fs.existsSync(path.join(tree, '.git'))) {
      if (write) {
        const existing = await exec('git', at.repo, [
          'rev-parse',
          '--verify',
          `refs/heads/${branch}`,
        ]);
        if (existing.code === 0) await git(at.repo, ['worktree', 'add', tree, branch]);
        else {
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
        }
      } else await git(at.repo, ['worktree', 'add', '--detach', tree, base]);
    }
    fs.mkdirSync(temp, { recursive: true, mode: 0o700 });
  };
  const readTrees: string[] = [];
  // Every path read resolves at base; every step it reads gets its exact commit and diff (T12).
  const materialize = async (reads: readonly string[]) => {
    const paths = [
      ...reads,
      ...(c.inputs.reads ?? []).filter((r): r is string => typeof r === 'string'),
    ];
    const roots = await Promise.all(paths.map((p) => atBase(at, p)));
    const commits = new Set<string>();
    for (const r of c.inputs.reads ?? []) {
      const commit = typeof r === 'string' ? undefined : 'ref' in r ? r.ref.commit : r.commit;
      if (commit) commits.add(commit);
    }
    const lines: string[] = [];
    if (commits.size) {
      const dir = path.join(own, 'r');
      fs.mkdirSync(dir, { recursive: true });
      roots.push(dir);
    }
    for (const commit of commits) {
      let dir = path.join(own, 'r', commit.slice(0, 12));
      if (commit === at.base) dir = await baseTree(at);
      else {
        if (!fs.existsSync(path.join(dir, '.git')))
          await git(at.repo, ['worktree', 'add', '--detach', dir, commit]);
        readTrees.push(dir);
      }
      const diff = path.join(own, 'r', `${commit.slice(0, 12)}.diff`);
      fs.writeFileSync(diff, await git(at.repo, ['diff', at.base, commit]));
      roots.push(dir);
      lines.push(`READS: commit ${commit} at ${dir}; diff ${diff}`);
    }
    return { roots, lines };
  };
  const turns: string[] = [];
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
    const request: RunTurnRequest = {
      key,
      ...model,
      cwd,
      // Forward the grants too: a prompt alone left the first real run on chat permissions.
      // Guard: expedition-backend rejects bypass argv for every expedition turn.
      capabilities: caps,
      prompt: prompt(brief, inputs, caps, schema, model.provider),
      maxRuntimeMs: Math.ceil(minutes * 60000),
      title: `Expedition ${c.key}`,
    };
    const o: RunTurnOutcome = await d.runTurn(request, at.beat);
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
    } catch (error) {
      return {
        cost,
        conversationId: o.conversationId,
        result: { t: 'errored', why: `${error}; ${o.text.slice(0, 160)}` },
        retry: 'answer',
      };
    }
    const decision = schema === verdict ? (out as { verdict: string; why: string }) : undefined;
    return {
      cost,
      conversationId: o.conversationId,
      why: decision?.why,
      result: { t: decision?.verdict === 'no' ? 'failed' : 'passed', why: decision?.why, out, ref },
    };
  };
  const cancel = () => {
    for (const key of turns) void d.cancelTurn(key);
  };
  at.signal.addEventListener('abort', cancel);
  try {
    switch (c.t) {
      case 'command': {
        try {
          await checkout(false);
          const r = await command(c.command, tree, c.minutes, at.signal, c.needs);
          if (at.signal.aborted) return { cost: 0, result: { t: 'cancelled', partial: ref } };
          if (r.wrapped && r.code === QUEUE_TIMEOUT)
            return {
              ...errored(`agent-build queue timeout (exit 69): ${r.tail.slice(-300)}`, 'transport'),
              commit: base,
            };
          let out: unknown;
          try {
            out = c.output ? readAnswer(r.stdout, c.output) : { summary: r.tail, files: [] };
          } catch (error) {
            return { ...errored(`${error}; ${r.tail.slice(-160)}`, 'answer'), commit: base };
          }
          return {
            cost: 0,
            commit: base,
            result: { t: r.code === 0 ? 'passed' : 'failed', out, ref, why: r.tail },
          };
        } catch (error) {
          return { ...errored(String(error)), commit: base };
        }
      }
      case 'agent': {
        // Select the writer and its reviewer before either runs. On 2026-11-18 a review by a Buddy with
        // no selected model threw here after the writer had finished: the engine booked the step's whole
        // reservation ($7.50) for an unreviewed answer. A seat that cannot be selected now costs nothing.
        // Guard: expedition-call books nothing when a seat cannot be selected.
        let writer: Seat, judge: Judge | undefined;
        try {
          writer = await d.resolve(c.by);
          judge = !c.judge
            ? undefined
            : 'check' in c.judge
              ? { t: 'check', check: c.judge.check }
              : { t: 'review', ...c.judge, seat: await d.resolve(c.judge.by) };
        } catch (error) {
          return errored(String(error));
        }
        // Everything before the turn: a failure here started nothing and costs nothing.
        let pinned: string | false | undefined, reads: Awaited<ReturnType<typeof materialize>>;
        let caps: TurnCapabilities;
        try {
          if (c.checkout) await checkout(true);
          // Done reviews read the candidate's exact tree too, rather than only its answer.
          // Guard: expedition-backend reads the source and diff for a done review.
          pinned = !c.checkout && candidate?.ref.commit;
          if (pinned) {
            await checkout(false);
            fs.writeFileSync(
              path.join(own, 'changes.diff'),
              await git(at.repo, ['diff', at.base, base])
            );
          }
          reads = await materialize(c.reads);
          const reflectWork = c.key.startsWith('reflect/') ? path.join(at.folder, 'work') : null;
          if (reflectWork) fs.mkdirSync(reflectWork, { recursive: true });
          const roots = [
            ...reads.roots,
            ...(pinned ? [tree, own] : []),
            ...(reflectWork ? [reflectWork] : []),
          ];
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
        } catch (error) {
          return errored(String(error));
        }
        const cwd = c.checkout ? tree : own;
        // Context files come first, then the brief (each pinned by the engine for this plan version).
        const brief = at.text
          ? `${at.text.context.map((f) => `--- ${f.path} ---\n${f.content}\n\n`).join('')}${at.text.brief}`
          : typeof c.brief === 'string'
            ? c.brief
            : c.brief.file;
        const r = await run(
          tk,
          writer,
          // T13: the THE CODE line is parsed by the backend test's fake harness: keep it byte-identical.
          `${at.contract.rules.join('\n')}\n${brief}\n${c.checkout ? `Starting commit ${base}. Commit your changes.` : ''}${pinned ? `\nTHE CODE: exact commit ${base} at ${tree}; diff ${path.join(own, 'changes.diff')}. Open both.` : ''}${reads.lines.map((l) => `\n${l}`).join('')}`,
          c.output!,
          caps,
          cwd,
          c.usd,
          c.inputs
        );
        // After the turn, every failure keeps its real price (T15).
        const unfinished = (why: string): Receipt => ({
          cost: r.cost,
          conversationId: r.conversationId,
          commit: ref.commit,
          result: { t: 'errored', why },
        });
        try {
          if (c.checkout) ref.commit = await git(tree, ['rev-parse', 'HEAD']);
          if (r.result.t !== 'passed') return { ...r, commit: ref.commit };
          if (typeof r.result.out === 'object' && r.result.out && 'files' in r.result.out) {
            for (const file of (r.result.out as { files: string[] }).files) {
              const rel = path.relative(
                fs.realpathSync(cwd),
                fs.realpathSync(path.resolve(cwd, file))
              );
              if (
                path.isAbsolute(file) ||
                rel === '..' ||
                rel.startsWith(`..${path.sep}`) ||
                !fs.statSync(path.join(cwd, file)).isFile()
              )
                throw new Error(`Answer file outside turn: ${file}`);
            }
          }
        } catch (error) {
          return unfinished(String(error));
        }
        let why: string | undefined;
        let reviewReceipt: Receipt['review'];
        if (judge) {
          const j = judge;
          const judged = path.join(own, 'judge');
          at.beat?.({ at: Date.now(), phase: 'judging' });
          try {
            if (!fs.existsSync(judged))
              await git(at.repo, ['worktree', 'add', '--detach', judged, ref.commit!]);
            if ((await git(judged, ['rev-parse', 'HEAD'])) !== ref.commit)
              throw new Error('Judge checkout is at the wrong commit');
            if (j.t === 'check') {
              const check = await command(j.check, judged, c.minutes, at.signal, c.needs);
              if (check.wrapped && check.code === QUEUE_TIMEOUT)
                return {
                  ...unfinished(`Check never left the agent-build queue (exit 69)`),
                  retry: 'transport',
                };
              if (check.code !== 0) why = check.tail;
            } else {
              const diff = path.join(own, 'changes.diff');
              fs.writeFileSync(diff, await git(at.repo, ['diff', base, ref.commit!]));
              const max = at.contract.doneReview ?? defaultCap(at.contract);
              const review = await run(
                `${tk}/review`,
                j.seat,
                `THE CODE: exact commit ${ref.commit} at ${judged}; diff ${diff}. Open both and quote code.\n${j.review}`,
                verdict,
                capabilitiesOf({ t: 'read', reads: [judged, own], web: false }),
                own,
                max.usd,
                r.result,
                max.minutes
              );
              if (review.result.t !== 'passed') why = JSON.stringify(review.result);
              reviewReceipt = { ...review, who: j.by };
            }
          } catch (error) {
            // The writer's turn is already paid for at its real price: report that, not the reservation.
            // Guard: expedition-call keeps the writer's cost when its review cannot finish.
            return unfinished(`Review could not finish: ${error}`);
          } finally {
            if (fs.existsSync(judged))
              await quietly(`removing ${judged}`, () =>
                git(at.repo, ['worktree', 'remove', '--force', judged])
              );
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
      }
    }
    c satisfies never;
    throw new Error('Unreachable expedition call');
  } finally {
    at.signal.removeEventListener('abort', cancel);
    if (c.t === 'agent' && c.checkout) {
      await quietly(`removing ${tree}`, () =>
        git(at.repo, [
          'cambium',
          'remove',
          '-safe',
          '-json',
          '-salvage-ref',
          `refs/expedition-salvage/${tk}`,
          tk,
        ])
      );
    } else if (fs.existsSync(tree))
      await quietly(`removing ${tree}`, () =>
        git(at.repo, ['worktree', 'remove', '--force', tree])
      );
    for (const dir of readTrees)
      await quietly(`removing ${dir}`, () => git(at.repo, ['worktree', 'remove', '--force', dir]));
    fs.rmSync(temp, { recursive: true, force: true });
  }
}
/** End of a run: remove its base checkout and every detached checkout left under its work dir.
 * Branch checkouts stay: a branch holds a step's commits, and `git cambium` owns its trees. */
export async function releaseRun(folder: string, repo: string): Promise<void> {
  const real = (p: string) => (fs.existsSync(p) ? fs.realpathSync(p) : path.resolve(p));
  const baseDir = real(path.join(folder, 'base'));
  const work = real(path.join(folder, 'work'));
  bases.delete(path.join(folder, 'base'));
  for (const w of await worktrees(repo)) {
    const at = real(w.path);
    const ours = at === baseDir || at.startsWith(`${work}${path.sep}`);
    if (ours && w.detached)
      await quietly(`removing ${w.path}`, () =>
        git(repo, ['worktree', 'remove', '--force', w.path])
      );
  }
  fs.rmSync(path.join(folder, 'base'), { recursive: true, force: true });
  await quietly('pruning worktrees', () => git(repo, ['worktree', 'prune']));
}
