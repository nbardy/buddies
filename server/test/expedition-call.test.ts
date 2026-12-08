import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { type Call, type Contract, normalizeContract } from '../src/expedition/author';
import { type CallDeps, execute, readAnswer, releaseRun } from '../src/expedition/call';
import { argv, command, resolveBase } from '../src/expedition/exec';
import { priceUsd } from '../src/providers/pricing';

function makeRepo() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-call-'));
  const repo = path.join(dir, 'repo');
  const folder = path.join(dir, 'run');
  fs.mkdirSync(repo);
  fs.mkdirSync(folder);
  const g = (...a: string[]) => execFileSync('git', a, { cwd: repo, encoding: 'utf8' }).trim();
  g('init', '-q', '-b', 'main');
  fs.writeFileSync(path.join(repo, 'a.txt'), 'base-content\n');
  g('-c', 'user.name=T', '-c', 'user.email=t@t', 'add', '.');
  g('-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'base');
  const base = g('rev-parse', 'HEAD');
  return { dir, repo, folder, base, g };
}

const contractOf = (repo: string): Contract =>
  normalizeContract({ goal: 'test', repo, run: async () => ({}) }, repo);

test('readAnswer parses last fenced JSON, bare JSON, progress + JSON, and rejects truncated nested fragments', () => {
  const schema = { type: 'object', properties: { ok: { type: 'boolean' } }, required: ['ok'] };
  for (const body of [
    '{ "ok": true }',
    'Progress\n{ "ok": true }',
    '```json\n{"ok":false}\n```\n```json\n{"ok":true}\n```',
  ])
    assert.deepEqual(readAnswer(body, schema), { ok: true });
  assert.throws(() => readAnswer('Progress {"nested":{"ok":true}', schema));
});

test('1-hour cache pricing retains exact canonical rate', () => {
  const price = priceUsd('claude', 'claude-sonnet-5-5', {
    input: 4,
    output: 941,
    cacheRead: 10613,
    cacheWrite: 5368,
    cacheWrite1H: 5368,
    reportedCostUsd: 0,
  });
  assert.ok(price.t === 'priced' && Math.abs(price.usd - 0.0319513) < 1e-9);
});

test('argv rejects shell syntax and command scrubs environment', async () => {
  assert.throws(() => argv('echo hi | cat'), /shell syntax/);
  assert.throws(() => argv('echo "$SECRET"'), /expansion/);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-cmd-'));
  try {
    process.env.EXPEDITION_TEST_SECRET = 'top-secret';
    const r = await command(
      'node -e "console.log(process.env.EXPEDITION_TEST_SECRET ?? \'clean\')"',
      dir,
      1,
      new AbortController().signal
    );
    assert.equal(r.code, 0);
    assert.equal(r.stdout.trim(), 'clean');
  } finally {
    delete process.env.EXPEDITION_TEST_SECRET;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('execute books $0 on unresolvable seat, preserves real cost on post-turn throw, and materializes reads commits', async () => {
  const { dir, repo, folder, base, g } = makeRepo();
  try {
    // Make a second commit on a side branch to pass in inputs.reads
    g('checkout', '-q', '-b', 'feat');
    fs.writeFileSync(path.join(repo, 'feature.txt'), 'from-commit\n');
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'add', '.');
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'feat');
    const featCommit = g('rev-parse', 'HEAD');
    g('checkout', '-q', 'main');
    // Dirty uncommitted file must NOT be readable via base-pinned static reads
    fs.writeFileSync(path.join(repo, 'uncommitted.txt'), 'dirty\n');

    const c = contractOf(repo);
    const failSeat: CallDeps = {
      resolve: async () => {
        throw new Error('no model');
      },
      runTurn: async () => {
        throw new Error('should not run');
      },
      cancelTurn: async () => {},
    };
    const agentCall: Extract<Call, { t: 'agent' }> = {
      t: 'agent',
      key: 'step1',
      by: 'claude:claude-haiku-5-5:low',
      brief: 'inspect',
      reads: ['a.txt'],
      web: false,
      checkout: false,
      usd: 5,
      minutes: 5,
      needs: [],
      inputs: {
        reads: [{ out: { summary: 'ok', files: [] }, ref: { id: 'p1', base, commit: featCommit } }],
      },
      output: {
        type: 'object',
        properties: {
          summary: { type: 'string' },
          files: { type: 'array', items: { type: 'string' } },
        },
        required: ['summary', 'files'],
      },
    };

    const r1 = await execute(failSeat, agentCall, {
      token: 't1',
      folder,
      repo,
      base,
      contract: c,
      signal: new AbortController().signal,
    });
    assert.equal(r1.cost, 0);
    assert.equal(r1.result.t, 'errored');

    // Uncommitted static read is rejected at cost 0
    const rDirty = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        runTurn: async () => {
          throw new Error('should not run');
        },
        cancelTurn: async () => {},
      },
      { ...agentCall, reads: ['uncommitted.txt'] },
      { token: 't2', folder, repo, base, contract: c, signal: new AbortController().signal }
    );
    assert.equal(rDirty.cost, 0);
    assert.equal(rDirty.result.t, 'errored');

    // Materialized reads commit + diff is present on disk and in prompt; post-turn file escape preserves real cost
    let seenPrompt = '';
    const r3 = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async (req) => {
          seenPrompt = req.prompt;
          assert.match(req.prompt, new RegExp(`READS: commit ${featCommit}`));
          const m = /READS: commit \S+ at ([^;]+); diff (\S+)/.exec(req.prompt);
          assert.ok(m);
          assert.equal(
            fs.readFileSync(path.join(m[1]!, 'feature.txt'), 'utf8').trim(),
            'from-commit'
          );
          assert.match(fs.readFileSync(m[2]!, 'utf8'), /from-commit/);
          return {
            t: 'complete',
            text: JSON.stringify({ summary: 'done', files: ['../escape.txt'] }),
            conversationId: 'c1',
            usage: {
              t: 'reported',
              tokens: { input: 1000, output: 1000, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        },
      },
      agentCall,
      { token: 't3', folder, repo, base, contract: c, signal: new AbortController().signal }
    );
    assert.ok(seenPrompt.includes('READS: commit'));
    assert.equal(r3.result.t, 'errored');
    assert.ok(r3.cost > 0 && r3.cost < 0.01, `expected real price, got ${r3.cost}`);

    await releaseRun(folder, repo);
    assert.equal(fs.existsSync(path.join(folder, 'base')), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('resolveBase detects hand-added remote default branch instead of dirty branch', async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-base-'));
  const origin = path.join(root, 'origin.git');
  const repo = path.join(root, 'repo');
  const g = (cwd: string, ...a: string[]) =>
    execFileSync('git', a, { cwd, encoding: 'utf8' }).trim();
  try {
    fs.mkdirSync(repo);
    g(repo, 'init', '-q', '-b', 'main');
    g(repo, '-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '--allow-empty', '-qm', 'base');
    const main = g(repo, 'rev-parse', 'HEAD');
    g(root, 'clone', '--bare', '-q', repo, origin);
    g(repo, 'remote', 'add', 'origin', origin);
    g(repo, 'fetch', '-q', 'origin');
    g(repo, 'checkout', '-q', '-b', 'other-session');
    g(repo, '-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '--allow-empty', '-qm', 'other');
    const res = await resolveBase(repo);
    assert.equal(res.commit, main);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
