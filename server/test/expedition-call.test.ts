import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { after, test } from 'node:test';
import type { Call } from '../src/expedition/author';
import { type CallDeps, execute, modelOf, releaseRun } from '../src/expedition/call';
import { Contract } from '../src/expedition/gates';
import type { Beat } from '../src/expedition/types';
import { priceUsd } from '../src/providers/pricing';
import type { RunTurnRequest } from '../src/turns/run-turn';

// Bugs caught: a reviewer that cannot be selected is discovered only after the writer is paid, and the
// step is booked at its whole reservation (2026-11-18: $7.50 for a report nobody reviewed); a review
// that cannot finish replaces the writer's real price with that reservation. No provider is called.
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-call-'));
const repo = path.join(root, 'repo');
const git = (...args: string[]) =>
  execFileSync('git', args, { cwd: repo, encoding: 'utf8' }).trim();
fs.mkdirSync(repo);
git('init', '-q');
fs.writeFileSync(path.join(repo, 'a.txt'), 'a\n');
git('add', 'a.txt');
git('-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-q', '-m', 'base');
const base = git('rev-parse', 'HEAD');
after(() => fs.rmSync(root, { recursive: true, force: true }));

// The step of the incident: an Opus writer capped at $6, reviewed by a Buddy, review capped at $1.50.
const WRITER = 'claude:claude-opus-5-5:high';
const contract = Contract.parse({
  goal: 'g',
  leader: 'buddy:lead',
  repo,
  budget: { usd: 90, hours: 36 },
  rules: [],
  done: [],
  doneReview: { usd: 1.5, minutes: 20 },
});
const report = {
  type: 'object',
  properties: { summary: { type: 'string' }, files: { type: 'array', items: { type: 'string' } } },
  required: ['summary', 'files'],
  additionalProperties: false,
};
const step = (by: string, reviewer: string): Exclude<Call, { t: 'question' }> => ({
  t: 'agent',
  key: 'packet',
  usd: 6,
  minutes: 45,
  needs: [],
  inputs: {},
  output: report,
  by,
  brief: 'Write the report.',
  reads: [],
  web: false,
  checkout: false,
  judge: { review: 'Does it say what the evidence says?', by: reviewer },
});
const tokens = { input: 100_000, output: 10_000, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 };
const priced = priceUsd('claude', 'claude-opus-5-5', { ...tokens, reportedCostUsd: 0 });
assert.equal(priced.t, 'priced');
const writerUsd = priced.t === 'priced' ? priced.usd : Number.NaN;

type Review = 'passes' | 'throws';
function fixture(review: Review) {
  const turns: RunTurnRequest[] = [];
  const deps: CallDeps = {
    // The server's resolver: a model string parses; a Buddy without a selected model throws.
    resolve: async (who) => {
      if (who.startsWith('buddy:')) throw new Error('Expedition Buddy must select a model');
      return modelOf(who);
    },
    cancelTurn: async () => {},
    runTurn: async (r) => {
      turns.push(r);
      const reviewing = r.key.endsWith('/review');
      if (reviewing && review === 'throws') throw new Error('review harness unavailable');
      return {
        t: 'complete',
        text: JSON.stringify(
          reviewing ? { verdict: 'yes', why: 'traced' } : { summary: 'done', files: [] }
        ),
        usage: { t: 'reported', tokens },
        conversationId: reviewing ? 'review-conversation' : 'writer-conversation',
      };
    },
  };
  return { deps, turns };
}
let run = 0;
const place = () => ({
  token: `step${++run}`,
  folder: path.join(root, 'run'),
  repo,
  base,
  contract,
  signal: new AbortController().signal,
});
const worktrees = () =>
  git('worktree', 'list', '--porcelain')
    .split('\n')
    .filter((l) => l.startsWith('worktree ')).length;

test('books nothing when the reviewer seat cannot be selected, and starts no turn', async () => {
  const { deps, turns } = fixture('passes');
  const receipt = await execute(deps, step(WRITER, 'buddy:lead'), place());
  assert.equal(receipt.cost, 0, 'the incident booked the $7.50 reservation here');
  assert.equal(receipt.result.t, 'errored');
  assert.match(receipt.result.t === 'errored' ? receipt.result.why : '', /must select a model/);
  assert.equal(
    turns.length,
    0,
    'the writer must not be paid before its reviewer is known to exist'
  );
});

test('books nothing when the writer seat cannot be selected', async () => {
  const { deps, turns } = fixture('passes');
  const receipt = await execute(deps, step('buddy:writer', WRITER), place());
  assert.equal(receipt.cost, 0);
  assert.equal(receipt.result.t, 'errored');
  assert.equal(turns.length, 0);
});

test("keeps the writer's own price when its review cannot finish", async () => {
  const { deps, turns } = fixture('throws');
  const receipt = await execute(deps, step(WRITER, WRITER), place());
  assert.deepEqual(
    turns.map((t) => t.key.endsWith('/review')),
    [false, true]
  );
  assert.equal(receipt.cost, writerUsd, 'the reservation is $6; the writer reported less');
  assert.ok(receipt.cost > 0 && receipt.cost < 6);
  assert.equal(receipt.result.t, 'errored');
  assert.match(receipt.result.t === 'errored' ? receipt.result.why : '', /Review could not finish/);
  assert.equal(receipt.conversationId, 'writer-conversation');
  assert.equal(worktrees(), 1, 'the judged checkout is removed');
});

test('a selected reviewer still reviews: both prices are booked and the step passes', async () => {
  const { deps, turns } = fixture('passes');
  const receipt = await execute(deps, step(WRITER, WRITER), place());
  assert.equal(turns.length, 2);
  assert.equal(receipt.result.t, 'passed');
  assert.equal(receipt.cost, writerUsd * 2);
  assert.equal(receipt.review?.who, WRITER);
  assert.equal(worktrees(), 1);
});

// ---- v2 execution ----
// Bugs caught: `inputs.reads` reached the agent as prompt text only (no tree, no diff, no read root);
// path reads resolved against the live checkout; a throw after a paid turn lost its price; a retry
// reattached the previous attempt's branch; retryable and terminal failures were indistinguishable.

const answering = (
  text: (r: RunTurnRequest) => string,
  outcome?: (r: RunTurnRequest) => Awaited<ReturnType<CallDeps['runTurn']>> | undefined
) => {
  const turns: RunTurnRequest[] = [];
  const deps: CallDeps = {
    resolve: async (who) => modelOf(who),
    cancelTurn: async () => {},
    runTurn: async (r) => {
      turns.push(r);
      return (
        outcome?.(r) ?? {
          t: 'complete',
          text: text(r),
          usage: { t: 'reported', tokens },
          conversationId: 'c',
        }
      );
    },
  };
  return { deps, turns };
};
const reader = (over: Partial<Exclude<Call, { t: 'question' }>> = {}) =>
  ({ ...step(WRITER, WRITER), judge: undefined, ...over }) as Exclude<Call, { t: 'question' }>;
const ok = () => JSON.stringify({ summary: 'done', files: [] });

test('a read of a Held step gets its exact commit, a diff against base, and a READS line', async () => {
  // A commit off base, as an earlier checkout step would leave it.
  git('checkout', '-q', '-b', 'held');
  fs.writeFileSync(path.join(repo, 'b.txt'), 'held\n');
  git('add', 'b.txt');
  git('-c', 'user.name=t', '-c', 'user.email=t@example.invalid', 'commit', '-q', '-m', 'held');
  const commit = git('rev-parse', 'HEAD');
  git('checkout', '-q', '-');
  const at = place();
  const own = path.join(at.folder, 'work', at.token);
  const tree = path.join(own, 'r', commit.slice(0, 12));
  let seen: { body: string; reads: readonly string[]; file: string; diff: string } | undefined;
  const { deps } = answering((r) => {
    const caps = r.capabilities!;
    seen = {
      body: r.prompt,
      reads: caps.files.t === 'read' ? caps.files.roots : [],
      file: fs.readFileSync(path.join(tree, 'b.txt'), 'utf8'),
      diff: fs.readFileSync(`${tree}.diff`, 'utf8'),
    };
    return ok();
  });
  const held = { out: {}, ref: { id: 'earlier', base, commit } };
  const receipt = await execute(
    deps,
    reader({ reads: ['a.txt'], inputs: { reads: [held, 'a.txt'] } }),
    at
  );
  assert.equal(receipt.result.t, 'passed');
  assert.ok(seen);
  assert.equal(seen.file, 'held\n');
  assert.match(seen.diff, /\+held/);
  assert.ok(seen.body.includes(`READS: commit ${commit} at ${tree}; diff ${tree}.diff`), seen.body);
  assert.ok(seen.reads.includes(tree) && seen.reads.includes(path.join(own, 'r')));
  assert.ok(
    seen.reads.includes(path.join(at.folder, 'base', 'a.txt')),
    'path reads resolve at base'
  );
  assert.equal(fs.existsSync(tree), false, 'the read checkout is removed after the turn');
  await releaseRun(at.folder, repo);
  assert.equal(worktrees(), 1, 'releaseRun removes the shared base checkout');
  assert.equal(fs.existsSync(path.join(at.folder, 'base')), false);
});

test('a path absent at base is a terminal error that starts no turn', async () => {
  fs.writeFileSync(path.join(repo, 'uncommitted.txt'), 'live only\n');
  const { deps, turns } = answering(ok);
  const at = place();
  const receipt = await execute(deps, reader({ reads: ['uncommitted.txt'] }), at);
  assert.equal(receipt.cost, 0);
  assert.equal(receipt.result.t, 'errored');
  assert.match(receipt.result.t === 'errored' ? receipt.result.why : '', /not in the run's base/);
  assert.equal(receipt.retry, undefined);
  assert.equal(turns.length, 0);
  fs.rmSync(path.join(repo, 'uncommitted.txt'));
  await releaseRun(at.folder, repo);
});

test('a throw after the turn keeps its real price (an answer file outside the turn)', async () => {
  const { deps } = answering(() => JSON.stringify({ summary: 'x', files: ['../../escape.txt'] }));
  const at = place();
  fs.mkdirSync(at.folder, { recursive: true });
  fs.writeFileSync(path.join(at.folder, 'escape.txt'), '');
  const receipt = await execute(deps, reader(), at);
  assert.equal(receipt.result.t, 'errored');
  assert.match(receipt.result.t === 'errored' ? receipt.result.why : '', /outside turn/);
  assert.equal(receipt.cost, writerUsd, 'the engine would otherwise book the $6 reservation');
  assert.equal(receipt.retry, undefined);
});

test('retry classes: transport and answer retry; timeouts and seats are terminal', async () => {
  const failing = (cause: string) =>
    answering(ok, () => ({
      t: 'failed',
      cause,
      detail: cause,
      usage: { t: 'unreported', why: 'none', requests: [] },
      conversationId: 'c',
    })).deps;
  const cases: Array<[string, string | undefined]> = [
    ['spawn_failed', 'transport'],
    ['server_restart', 'transport'],
    ['runner_lost', 'transport'],
    ['process_exit', 'answer'],
    ['max_runtime_timeout', undefined],
    ['out_of_tokens', undefined],
    ['constructor', undefined],
  ];
  for (const [cause, retry] of cases) {
    const receipt = await execute(failing(cause), reader(), place());
    assert.equal(receipt.result.t, 'errored', cause);
    assert.equal(receipt.retry, retry, cause);
  }
  const malformed = await execute(answering(() => 'not json').deps, reader(), place());
  assert.equal(malformed.retry, 'answer');
  const seat = await execute(answering(ok).deps, reader({ by: 'nonsense' }), place());
  assert.equal(seat.result.t, 'errored');
  assert.equal(seat.retry, undefined);
  const judged = await execute(
    answering((r) =>
      r.key.endsWith('/review') ? JSON.stringify({ verdict: 'no', why: 'wrong' }) : ok()
    ).deps,
    step(WRITER, WRITER),
    place()
  );
  assert.equal(judged.result.t, 'failed');
  assert.equal(judged.retry, undefined);
});

test('attempt 2 runs under its own turn key and work dir; ref.id stays the step token', async () => {
  const { deps, turns } = answering(ok);
  const at = { ...place(), attempt: 2 };
  const receipt = await execute(deps, reader(), at);
  assert.notEqual(turns[0]!.key, at.token);
  assert.equal(turns[0]!.cwd, path.join(at.folder, 'work', turns[0]!.key));
  assert.equal(receipt.result.t === 'passed' ? receipt.result.ref.id : '', at.token);
});

test('context files precede the brief; beats are forwarded and the judge phase is reported', async () => {
  const beats: string[] = [];
  const seen: Array<(b: Beat) => void> = [];
  const { deps, turns } = answering((r) =>
    r.key.endsWith('/review') ? JSON.stringify({ verdict: 'yes', why: 'fine' }) : ok()
  );
  const runTurn = deps.runTurn;
  deps.runTurn = (r, beat) => {
    if (beat) seen.push(beat);
    return runTurn(r, beat);
  };
  await execute(deps, step(WRITER, WRITER), {
    ...place(),
    text: { brief: 'THE BRIEF', context: [{ path: 'AGENTS.md', content: 'be kind' }] },
    beat: (b) => beats.push(b.phase),
  });
  assert.ok(turns[0]!.prompt.startsWith('\n--- AGENTS.md ---\nbe kind\n\nTHE BRIEF\n'));
  assert.equal(seen.length, 2, 'writer and reviewer both receive the beat callback');
  assert.deepEqual(beats, ['judging']);
});

test('a build-locked command queues on agent-build with the real HOME, the command without it', async () => {
  const bin = path.join(root, 'fake-bin');
  fs.mkdirSync(bin, { recursive: true });
  const record = path.join(root, 'agent-build.json');
  // The fake queue records what it was given, then runs the command (or times out in the queue).
  fs.writeFileSync(
    path.join(bin, 'agent-build'),
    `#!/usr/bin/env node
const { execFileSync } = require('node:child_process');
const args = process.argv.slice(2);
require('node:fs').writeFileSync(${JSON.stringify(record)}, JSON.stringify({ args, home: process.env.HOME }));
if (require('node:fs').existsSync(${JSON.stringify(`${record}.timeout`)})) process.exit(69);
const at = args.indexOf('env');
process.stdout.write(execFileSync(args[at], args.slice(at + 1), { encoding: 'utf8' }));
`,
    { mode: 0o755 }
  );
  const PATH = process.env.PATH;
  process.env.PATH = `${bin}${path.delimiter}${PATH}`;
  try {
    const cmd = (needs: string[]): Exclude<Call, { t: 'question' }> => ({
      t: 'command',
      key: 'home',
      usd: 0,
      minutes: 1,
      needs,
      inputs: {},
      output: null,
      command: 'node -e "process.stdout.write(process.env.HOME)"',
    });
    const queued = await execute(answering(ok).deps, cmd(['build', 'gpu']), place());
    const seen = JSON.parse(fs.readFileSync(record, 'utf8')) as { args: string[]; home: string };
    assert.equal(seen.home, os.homedir(), 'agent-build keeps the real HOME');
    assert.deepEqual(seen.args.slice(0, 2), ['--gpu', '--heavy']);
    assert.equal(queued.result.t, 'passed');
    const out = queued.result.t === 'passed' ? (queued.result.out as { summary: string }) : null;
    assert.notEqual(out?.summary, os.homedir(), 'the command itself never sees the real HOME');
    assert.match(out?.summary ?? '', /expedition-check-/);
    fs.writeFileSync(`${record}.timeout`, '');
    const timedOut = await execute(answering(ok).deps, cmd(['build']), place());
    assert.equal(timedOut.result.t, 'errored');
    assert.equal(timedOut.retry, 'transport');
    const plain = await execute(answering(ok).deps, cmd([]), place());
    assert.equal(plain.result.t, 'passed', 'no lock: agent-build is not involved');
  } finally {
    process.env.PATH = PATH;
  }
});
