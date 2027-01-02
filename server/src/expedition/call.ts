import fs from 'node:fs';
import path from 'node:path';
import {
  type McpServerSpec,
  type TurnCapabilities,
  type TurnGit,
  parseModelString,
} from '@nbardy/agent-cli';
import type { ExpeditionRef, ExpeditionResult } from '@unleashd/shared';
import Ajv from 'ajv';
import { type Usage, priceUsd } from '../providers/pricing';
import type { Call, Contract } from './author';
import { answerValue, command, exec, git, hash } from './exec';

export type RunTurnRequest = {
  key: string;
  provider: string;
  model: string;
  effort: string;
  cwd: string;
  prompt: string;
  capabilities?: TurnCapabilities;
  maxRuntimeMs: number;
  title: string;
  resumeSessionId?: string;
};
export type RunTurnOutcome = (
  | { t: 'complete'; text: string }
  | { t: 'failed'; cause: string; detail: string }
  | { t: 'cancelled' }
) & {
  usage: Usage;
  /** The id the owner's client lists this turn's transcript under (the harness session id); absent when the turn never started a session. */
  conversationId?: string;
};

const ajv = new Ajv({ strictTypes: false, strictTuples: false, validateFormats: false });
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
  provider?: string;
  conversationId?: string;
  commit?: string;
  salvageCommit?: string;
  why?: string;
  review?: Receipt & { who: string };
  retry?: 'transport' | 'answer';
};
export type Turn =
  | { t: 'read'; reads: string[]; web: boolean; agents?: boolean }
  | {
      t: 'checkout';
      tree: string;
      temp: string;
      reads: string[];
      web: boolean;
      agents?: boolean;
      git: TurnGit;
    };

export const verdict = {
  type: 'object',
  properties: { verdict: { enum: ['yes', 'no'] }, why: { type: 'string', minLength: 1 } },
  required: ['verdict', 'why'],
  additionalProperties: false,
};
export const turnKey = (sid: string, attempt: number) =>
  attempt === 1 ? sid : hash([sid, attempt]);
export const defaultCap = (c: Contract): { usd?: number; minutes: number } => {
  const minutes = Math.min(c.budget.hours * 60, Math.min(20, Math.max(5, c.budget.hours * 6)));
  if (c.budget.usd === undefined) return { minutes };
  return {
    usd: Math.min(c.budget.usd, Math.min(1, Math.max(0.25, c.budget.usd * 0.1))),
    minutes,
  };
};

export function readAnswer(body: string, schema: object): unknown {
  const v = answerValue(body);
  if (!ajv.validate(schema, v)) throw new Error(`Malformed answer: ${ajv.errorsText()}`);
  return v;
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
export const capabilitiesOf = (turn: Turn): TurnCapabilities => ({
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
  agents: turn.agents ? 'on' : 'off',
  schedule: 'off',
  mcp: 'none',
});
export type ExpeditionBoardLease = {
  mcpUrl: string;
  bearer: string;
  buddyId: string;
  buddyName: string;
  channelId: string;
  channelName: string;
};

const BOARD_MCP_NAME = 'unleashd_buddy';

export function withBoardPrompt(basePrompt: string, board: ExpeditionBoardLease): string {
  const patched = basePrompt
    .replace(
      'No helpers, scheduling, or MCP.',
      'No helpers or scheduling. Shared expedition board MCP (unleashd_buddy) is attached.'
    )
    .replace(
      'Subagent helpers allowed. No scheduling or MCP.',
      'Subagent helpers allowed; no scheduling. Shared expedition board MCP (unleashd_buddy) is attached.'
    );
  const block =
    `SHARED BOARD (${BOARD_MCP_NAME} MCP)\n` +
    `Identity: ${board.buddyName} (${board.buddyId}) | Channel: #${board.channelName} (channelId: ${board.channelId})\n` +
    `Read sibling updates with channel_read({ read: { channelId: "${board.channelId}" } }).\n` +
    `Post concise updates with post({ channel: { id: "${board.channelId}" }, body: "...", key: "<unique-key>" }) at turn start (plan/hypothesis) and turn end (results/commit/blockers).`;
  const marker = '\n\nANSWER FORMAT\n';
  const idx = patched.indexOf(marker);
  if (idx >= 0) {
    return `${patched.slice(0, idx)}\n\n${block}${patched.slice(idx)}`;
  }
  return `${patched}\n\n${block}`;
}

export function withBoardCapabilities(
  caps: TurnCapabilities | undefined,
  board: ExpeditionBoardLease
): { capabilities?: TurnCapabilities; mcpServers?: Record<string, McpServerSpec> } {
  const server: McpServerSpec = {
    kind: 'http',
    url: board.mcpUrl,
    headers: { Authorization: `Bearer ${board.bearer}` },
    required: false,
  };
  if (caps) {
    return {
      capabilities: {
        ...caps,
        mcp: { t: 'only', servers: { [BOARD_MCP_NAME]: server } },
      },
    };
  }
  return { mcpServers: { [BOARD_MCP_NAME]: server } };
}

export function prompt(
  brief: string,
  inputs: unknown,
  caps: TurnCapabilities,
  schema: object,
  provider: string
): string {
  const loc =
    caps.files.t === 'write'
      ? `Write and commit only in ${caps.files.dir}; private temp ${caps.files.temp}. Git commit metadata is writable. Shell chains and heredocs are allowed. Use mktemp "$TMPDIR/x.XXXXXX". Report refusals; never escape the sandbox.`
      : `Read only: ${caps.files.roots.join(', ')}. Codex: use the shell tool (exec_command, directly or through the code execution tool) to open the files before answering; the shell can read files without writing them.`;
  const helperLine =
    caps.agents === 'on'
      ? 'Subagent helpers allowed. No scheduling or MCP.'
      : 'No helpers, scheduling, or MCP.';
  return `${brief}\n\nINPUTS\n${JSON.stringify(inputs)}\n\nLIMITS (${provider})\n${loc}\nWeb ${caps.web}. ${helperLine} ${caps.instructions === 'project' ? 'Load project instructions.' : 'No additional instructions requested.'}\nCodex read roots, helper exclusion, shell-off intent and global instructions are advisory. Claude checkout shell reads are advisory.\n\nANSWER FORMAT\nThe final message is your answer: LAST fenced json block, otherwise the whole message as JSON, otherwise its last complete top-level JSON value. End with JSON matching ${JSON.stringify(schema)}. Bare JSON or progress followed by JSON is allowed. Files are relative paths inside your own directory.`;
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
  const real = fs.realpathSync(
    path.isAbsolute(filePath) ? filePath : path.resolve(roots[0]!, filePath)
  );
  if (
    !roots.some(
      (r) =>
        fs.existsSync(r) &&
        !path.relative(fs.realpathSync(r), real).startsWith('..') &&
        !path.isAbsolute(path.relative(fs.realpathSync(r), real))
    )
  )
    throw new Error(`File ${filePath} is outside allowed roots`);
  const st = fs.statSync(real);
  if (!st.isFile() || st.size > 256 * 1024)
    throw new Error(`Invalid or >256 KiB file: ${filePath}`);
  const content = fs.readFileSync(real, 'utf8');
  return { content, sha: hash(content) };
}

const bases = new Map<string, Promise<string>>();
function baseTree(folder: string, repo: string, base: string): Promise<string> {
  const dir = path.join(folder, 'base');
  let p = bases.get(dir);
  if (!p) {
    p = (async () => {
      if (!fs.existsSync(path.join(dir, '.git'))) {
        fs.rmSync(dir, { recursive: true, force: true });
        await exec('git', repo, ['worktree', 'prune']);
        await git(repo, ['worktree', 'add', '--detach', dir, base]);
      }
      if ((await git(dir, ['rev-parse', 'HEAD'])) !== base)
        throw new Error(`Base checkout ${dir} is not at ${base}`);
      return dir;
    })();
    bases.set(dir, p);
    p.catch(() => bases.delete(dir));
  }
  return p;
}

export const MAX_DIFF_BYTES = 512 * 1024;
const DIFF_EXCERPT_BYTES = 64 * 1024;

export async function writeGitDiff(
  repo: string,
  from: string,
  to: string,
  dest: string,
  maxBytes = MAX_DIFF_BYTES
): Promise<void> {
  const r = await exec('git', repo, ['diff', from, to]);
  const overflow = r.code !== 0 && /maxBuffer/i.test(r.stderr);
  if (r.code !== 0 && !overflow) {
    throw new Error(`git diff ${from} ${to}: ${r.stderr.slice(-600)}`);
  }
  const totalBytes = Buffer.byteLength(r.stdout, 'utf8');
  if (!overflow && totalBytes <= maxBytes) {
    fs.writeFileSync(dest, r.stdout.trim());
    return;
  }
  const stat = await git(repo, ['diff', '--stat', from, to]);
  const excerptLimit = Math.min(DIFF_EXCERPT_BYTES, maxBytes);
  const excerptBuf = Buffer.from(r.stdout, 'utf8').subarray(0, excerptLimit);
  const excerpt = excerptBuf.toString('utf8').replace(/\uFFFD$/, '');
  const sizeLabel = overflow ? '>16 MiB (maxBuffer)' : `${totalBytes} bytes`;
  fs.writeFileSync(
    dest,
    [
      `[diff truncated: ${sizeLabel} exceeded ${maxBytes}-byte limit; showing git diff --stat + excerpt]`,
      '',
      stat,
      ...(excerpt ? ['', `--- diff excerpt (first ${excerptBuf.length} bytes) ---`, excerpt] : []),
    ].join('\n')
  );
}

export async function cleanupWorkDir(folder: string, repo: string): Promise<void> {
  const workDir = path.join(folder, 'work');
  if (!fs.existsSync(workDir)) return;
  for (const entry of fs.readdirSync(workDir, { withFileTypes: true })) {
    if (!entry.isDirectory()) continue;
    const own = path.join(workDir, entry.name);
    const candidates = [path.join(own, entry.name), path.join(own, 'judge')];
    const readDir = path.join(own, 'r');
    if (fs.existsSync(readDir)) {
      for (const r of fs.readdirSync(readDir, { withFileTypes: true })) {
        if (r.isDirectory()) candidates.push(path.join(readDir, r.name));
      }
    }
    for (const candidate of candidates) {
      if (fs.existsSync(path.join(candidate, '.git'))) {
        await exec('git', repo, ['worktree', 'remove', '--force', candidate]);
      }
    }
    fs.rmSync(own, { recursive: true, force: true });
  }
  fs.rmSync(workDir, { recursive: true, force: true });
  await exec('git', repo, ['worktree', 'prune']);
}

export async function releaseRun(folder: string, repo: string): Promise<void> {
  const baseDir = path.join(folder, 'base');
  bases.delete(baseDir);
  if (fs.existsSync(baseDir)) await exec('git', repo, ['worktree', 'remove', '--force', baseDir]);
  await cleanupWorkDir(folder, repo);
  await exec('git', repo, ['worktree', 'prune']);
}

async function salvageWorktree(
  tree: string,
  repo: string,
  refName: string,
  base?: string
): Promise<string | undefined> {
  if (!fs.existsSync(path.join(tree, '.git'))) return undefined;
  const status = await exec('git', tree, ['status', '--porcelain']);
  if (status.code !== 0) return undefined;
  const headRes = await exec('git', tree, ['rev-parse', '--verify', 'HEAD']);
  const head = headRes.code === 0 ? headRes.stdout.trim() : '';
  if (status.stdout.trim() !== '') {
    await git(tree, ['add', '-A']);
    const treeSha = await git(tree, ['write-tree']);
    const commitSha = await git(tree, [
      '-c',
      'user.name=Expedition Salvage',
      '-c',
      'user.email=salvage@expedition.local',
      'commit-tree',
      treeSha,
      ...(head ? ['-p', head] : []),
      '-m',
      `expedition salvage ${refName}`,
    ]);
    await git(repo, ['update-ref', refName, commitSha]);
    await exec('git', tree, ['reset', '-q']);
    return commitSha;
  }
  if (base && head && head !== base) {
    await git(repo, ['update-ref', refName, head]);
    return head;
  }
  return undefined;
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
    cleanupWorktrees?: boolean;
    resumeSession?: { sessionId: string; provider: string };
  }
): Promise<Receipt> {
  const tk = turnKey(at.token, at.attempt ?? 1);
  const isThread = c.t === 'agent' && Boolean(c.thread);
  const lane = isThread ? `thread-${hash(c.thread).slice(0, 16)}` : tk;
  const own = path.join(at.folder, 'work', lane);
  fs.mkdirSync(own, { recursive: true });
  const tree = path.join(own, lane),
    temp = path.join(own, 'tmp'),
    branch = `expedition/${lane}`;
  const cleanupWorktrees = Boolean(at.cleanupWorktrees || at.contract.cleanupWorktrees);
  let postCommitReady = false;
  let salvagedInBody = false;
  const base =
    (c.t === 'agent' && c.baseCommit ? c.baseCommit : undefined) ??
    c.inputs.on?.ref.commit ??
    at.base;
  const ref: ExpeditionRef = { id: at.token, base, commit: base };
  const readTrees: string[] = [],
    turns: string[] = [];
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
        await git(
          at.repo,
          exists.code === 0
            ? ['worktree', 'add', '-B', branch, tree, base]
            : ['cambium', 'add', '-json', '-b', branch, '-name', lane, '-ephemeral', tree, base]
        );
      } else await git(at.repo, ['worktree', 'add', '--detach', tree, base]);
    } else if (write) {
      await salvageWorktree(tree, at.repo, `refs/expedition-salvage/${tk}`);
      await git(tree, ['checkout', '-f', '-B', branch, base]);
      await git(tree, ['reset', '--hard', base]);
      await git(tree, ['clean', '-fd']);
    } else {
      await git(tree, ['checkout', '-f', '--detach', base]);
      await git(tree, ['reset', '--hard', base]);
      await git(tree, ['clean', '-fd']);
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
    usd: number | undefined,
    inputs: unknown,
    minutes = c.minutes,
    resumeSessionId?: string
  ): Promise<Receipt> => {
    if (at.signal.aborted)
      return { cost: 0, provider: model.provider, result: { t: 'cancelled', partial: ref } };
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
        ...(resumeSessionId ? { resumeSessionId } : {}),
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
    const cost = priced.t === 'priced' ? priced.usd : (usd ?? 0);
    if (o.t !== 'complete') {
      const retry = o.t === 'failed' ? RETRY.get(o.cause) : undefined;
      return {
        cost,
        provider: model.provider,
        conversationId: o.conversationId,
        result:
          o.t === 'cancelled'
            ? { t: 'cancelled', partial: ref }
            : {
                t: 'errored',
                why: o.detail,
                ...(o.conversationId ? { conversationId: o.conversationId } : {}),
              },
        ...(retry ? { retry } : {}),
      };
    }
    let out: unknown;
    try {
      out = readAnswer(o.text, schema);
    } catch (e) {
      return {
        cost,
        provider: model.provider,
        conversationId: o.conversationId,
        result: {
          t: 'errored',
          why: `${e}; ${o.text.slice(0, 160)}`,
          ...(o.conversationId ? { conversationId: o.conversationId } : {}),
        },
        retry: 'answer',
      };
    }
    const dec = schema === verdict ? (out as { verdict: string; why: string }) : undefined;
    return {
      cost,
      provider: model.provider,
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
    let pinned: string | false | undefined, caps: TurnCapabilities, renderedBrief: string;
    const readLines: string[] = [];
    try {
      writer = await d.resolve(c.by);
      if (at.resumeSession && at.resumeSession.provider !== writer.provider) {
        throw new Error(
          `Thread provider mismatch: cannot resume ${at.resumeSession.provider} session with ${writer.provider}`
        );
      }
      judge = !c.judge
        ? undefined
        : 'check' in c.judge
          ? { t: 'check', check: c.judge.check }
          : { t: 'review', ...c.judge, seat: await d.resolve(c.judge.by) };
      const allowed = [at.repo, at.folder];
      const ctx = [...(c.context ?? []), ...(c.unkeyed ?? [])]
        .map((p) => `--- ${p} ---\n${readContainedFile(allowed, p).content}\n\n`)
        .join('');
      renderedBrief = `${ctx}${typeof c.brief === 'string' ? c.brief : readContainedFile(allowed, c.brief.file).content}${c.modeSuffix ? `\n\n${c.modeSuffix}` : ''}`;
      if (c.checkout) await checkout(true);
      pinned = !c.checkout && (c.baseCommit || c.inputs.on?.ref.commit);
      if (pinned) {
        await checkout(false);
        await writeGitDiff(at.repo, at.base, base, path.join(own, 'changes.diff'));
      }
      const roots: string[] = [];
      for (const p of c.reads) {
        const rel = path.normalize(
          path.isAbsolute(p) ? path.relative(fs.realpathSync(at.repo), fs.realpathSync(p)) : p
        );
        if (rel === '..' || rel.startsWith(`..${path.sep}`) || path.isAbsolute(rel))
          throw new Error(`Read ${p} is outside repository`);
        const full = path.join(await baseTree(at.folder, at.repo, at.base), rel);
        if (!fs.existsSync(full))
          throw new Error(`Read ${p} is not in base commit ${at.base.slice(0, 12)}`);
        roots.push(full);
      }
      const commits = new Set(
        (c.inputs.reads ?? [])
          .map((r) => (typeof r === 'string' ? undefined : 'ref' in r ? r.ref.commit : r.commit))
          .filter((x): x is string => Boolean(x))
      );
      if (commits.size) {
        const rdir = path.join(own, 'r');
        fs.mkdirSync(rdir, { recursive: true });
        roots.push(rdir);
        for (const cm of commits) {
          const dir =
            cm === at.base
              ? await baseTree(at.folder, at.repo, at.base)
              : path.join(rdir, cm.slice(0, 12));
          if (cm !== at.base && !fs.existsSync(path.join(dir, '.git'))) {
            await git(at.repo, ['worktree', 'add', '--detach', dir, cm]);
            readTrees.push(dir);
          }
          const diff = path.join(rdir, `${cm.slice(0, 12)}.diff`);
          await writeGitDiff(at.repo, at.base, cm, diff);
          roots.push(dir);
          readLines.push(`READS: commit ${cm} at ${dir}; diff ${diff}`);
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
              agents: c.agents,
              git: await worktreeGit(tree, branch),
            }
          : { t: 'read', reads: roots, web: c.web, agents: c.agents }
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
      c.inputs,
      c.minutes,
      at.resumeSession?.sessionId
    );
    const attachSalvage = async (baseReceipt: Receipt): Promise<Receipt> => {
      if (!c.checkout || baseReceipt.result.t === 'passed') return baseReceipt;
      const salvageCommit = await salvageWorktree(
        tree,
        at.repo,
        `refs/expedition-salvage/${tk}`,
        base
      ).catch(() => undefined);
      if (!salvageCommit) return baseReceipt;
      salvagedInBody = true;
      return {
        ...baseReceipt,
        salvageCommit,
        result:
          baseReceipt.result.t === 'errored'
            ? { ...baseReceipt.result, salvageCommit }
            : baseReceipt.result,
      };
    };
    const postErr = (why: string): Promise<Receipt> =>
      attachSalvage({
        cost: r.cost,
        provider: writer.provider,
        conversationId: r.conversationId,
        commit: ref.commit,
        result: {
          t: 'errored',
          why,
          ...(r.conversationId ? { conversationId: r.conversationId } : {}),
        },
      });
    try {
      if (c.checkout) {
        ref.commit = await git(tree, ['rev-parse', 'HEAD']);
        postCommitReady = true;
      }
      if (r.result.t !== 'passed') {
        return await attachSalvage({ ...r, provider: writer.provider, commit: ref.commit });
      }
      // Only checkout/write turns own files in `cwd`: read-only turns (`c.checkout === false`)
      // run in an empty wrapper dir and often report directories or proposed paths in `out.files`.
      // Fix-guard: `out.files containment applies only to checkout turns` in expedition-call.test.ts.
      if (
        c.checkout &&
        typeof r.result.out === 'object' &&
        r.result.out &&
        'files' in r.result.out &&
        Array.isArray(r.result.out.files)
      ) {
        const realCwd = fs.realpathSync(cwd);
        for (const f of r.result.out.files) {
          if (typeof f !== 'string') continue;
          if (path.isAbsolute(f)) throw new Error(`Answer file outside turn: ${f}`);
          const resolved = path.resolve(cwd, f);
          let realFile: string;
          let stat: fs.Stats;
          try {
            realFile = fs.realpathSync(resolved);
            stat = fs.statSync(realFile);
          } catch {
            throw new Error(`Answer file outside turn: ${f}`);
          }
          const rel = path.relative(realCwd, realFile);
          if (
            rel === '..' ||
            rel.startsWith(`..${path.sep}`) ||
            path.isAbsolute(rel) ||
            !stat.isFile()
          )
            throw new Error(`Answer file outside turn: ${f}`);
        }
      }
    } catch (e) {
      return await postErr(String(e));
    }

    let why: string | undefined, reviewReceipt: Receipt['review'];
    if (judge) {
      const judged = path.join(own, 'judge');
      at.beat?.({ at: Date.now(), phase: 'judging' });
      try {
        if (!fs.existsSync(judged))
          await git(at.repo, ['worktree', 'add', '--detach', judged, ref.commit!]);
        if (judge.t === 'check') {
          const chk = await command(judge.check, judged, c.minutes, at.signal);
          if (chk.code !== 0) why = chk.tail;
        } else {
          const diff = path.join(own, 'changes.diff');
          await writeGitDiff(at.repo, base, ref.commit!, diff);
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
            capabilitiesOf({ t: 'read', reads: [judged, own], web: false, agents: false }),
            own,
            max.usd,
            r.result,
            max.minutes
          );
          if (rev.result.t !== 'passed') why = JSON.stringify(rev.result);
          reviewReceipt = { ...rev, who: judge.by };
        }
      } catch (e) {
        return await postErr(`Review could not finish: ${e}`);
      } finally {
        if (fs.existsSync(judged))
          await exec('git', at.repo, ['worktree', 'remove', '--force', judged]);
      }
    }
    return {
      ...r,
      provider: writer.provider,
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
    if (isThread) {
      // Retain lane-pinned worktree for subsequent steps on the same thread; releaseRun() cleans on stop.
    } else if (c.t === 'agent' && c.checkout) {
      if (salvagedInBody) {
        await exec('git', at.repo, ['cambium', 'remove', '-force', '-json', tk]);
        if (fs.existsSync(tree)) {
          await exec('git', at.repo, ['worktree', 'remove', '--force', tree]);
        }
        if (fs.existsSync(tree)) {
          fs.rmSync(tree, { recursive: true, force: true });
          await exec('git', at.repo, ['worktree', 'prune']);
        }
      } else {
        await exec('git', at.repo, [
          'cambium',
          'remove',
          '-safe',
          '-json',
          '-salvage-ref',
          `refs/expedition-salvage/${tk}`,
          tk,
        ]);
        if (cleanupWorktrees && fs.existsSync(tree)) {
          // Post-commit cleanup: once the step's commit is durably anchored in the repo's git
          // objects (or the tree has zero tracked modifications), force-reclaim the worktree even
          // if cambium refused on untracked/ignored build artifacts or git worktree add was used.
          const commitAnchored =
            postCommitReady &&
            Boolean(ref.commit) &&
            (await exec('git', at.repo, ['cat-file', '-e', `${ref.commit}^{commit}`])).code === 0;
          const cleanTracked =
            !commitAnchored &&
            (
              await exec('git', tree, ['status', '--porcelain', '--untracked-files=no'])
            ).stdout.trim() === '';
          if (commitAnchored || cleanTracked) {
            await exec('git', at.repo, ['cambium', 'remove', '-force', '-json', tk]);
            if (fs.existsSync(tree)) {
              await exec('git', at.repo, ['worktree', 'remove', '--force', tree]);
            }
            if (fs.existsSync(tree)) {
              fs.rmSync(tree, { recursive: true, force: true });
              await exec('git', at.repo, ['worktree', 'prune']);
            }
          }
        }
      }
    } else if (fs.existsSync(tree)) {
      await exec('git', at.repo, ['worktree', 'remove', '--force', tree]);
    }
    fs.rmSync(temp, { recursive: true, force: true });
    if (!isThread && cleanupWorktrees && !fs.existsSync(tree)) {
      fs.rmSync(own, { recursive: true, force: true });
    }
  }
}
