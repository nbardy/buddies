import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { type Call, type Contract, normalizeContract } from '../src/expedition/author';
import {
  type CallDeps,
  MAX_DIFF_BYTES,
  capabilitiesOf,
  cleanupWorkDir,
  execute,
  prompt,
  readAnswer,
  releaseRun,
  withBoardCapabilities,
  withBoardPrompt,
} from '../src/expedition/call';
import { createBoardClient } from '../src/expedition/cli';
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

test('expedition board helpers wire prompt, capabilities, and loopback lease lifecycle', async () => {
  const lease = {
    mcpUrl: 'http://127.0.0.1:4321/mcp',
    bearer: 'gr_tok_1',
    buddyId: 'buddy_123',
    buddyName: 'buddy-a1b2c3d4',
    channelId: 'list_exp1',
    channelName: 'expedition-abcd1234',
  };
  const caps = capabilitiesOf({ t: 'read', reads: ['/tmp/r'], web: false });
  const basePrompt = prompt('do work', { x: 1 }, caps, { type: 'object' }, 'codex');
  const boardPrompt = withBoardPrompt(basePrompt, lease);
  assert.ok(!boardPrompt.includes('No helpers, scheduling, or MCP.'));
  assert.ok(boardPrompt.includes('buddy-a1b2c3d4 (buddy_123)'));
  assert.ok(boardPrompt.includes('#expedition-abcd1234 (channelId: list_exp1)'));
  assert.ok(boardPrompt.indexOf('SHARED BOARD') < boardPrompt.indexOf('ANSWER FORMAT'));

  const scoped = withBoardCapabilities(caps, lease);
  assert.ok(scoped.capabilities && scoped.capabilities.mcp !== 'none');
  assert.equal(scoped.capabilities.mcp.servers.unleashd_buddy?.kind, 'http');
  assert.equal(
    scoped.capabilities.mcp.servers.unleashd_buddy?.headers?.Authorization,
    'Bearer gr_tok_1'
  );
  assert.equal(scoped.mcpServers, undefined);

  // Mock loopback board server
  const calls: Array<{ url: string; auth: string | undefined; body: unknown }> = [];
  const server = http.createServer((req, res) => {
    let raw = '';
    req.on('data', (c) => {
      raw += c;
    });
    req.on('end', () => {
      calls.push({
        url: req.url ?? '',
        auth: req.headers.authorization,
        body: raw ? JSON.parse(raw) : null,
      });
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(req.url === '/expedition/turn/open' ? lease : { ok: true }));
    });
  });
  await new Promise<void>((r) => server.listen(0, '127.0.0.1', r));
  try {
    const addr = server.address();
    assert.ok(addr && typeof addr === 'object');
    assert.equal(createBoardClient({}), undefined);
    const client = createBoardClient({
      EXPEDITION_BOARD_URL: `http://127.0.0.1:${addr.port}`,
      EXPEDITION_BOARD_SECRET: 'eb_secret_1',
    });
    assert.ok(client);
    const opened = await client.openTurn({
      stepKey: 'lane-1',
      title: 'Lane 1',
      provider: 'codex',
      model: 'gpt-6.3-astra',
    });
    assert.deepEqual(opened, lease);
    await client.closeTurn(lease);
    await client.pauseBoard();
    await client.closeBoard();
    assert.deepEqual(
      calls.map((c) => [c.url, c.auth]),
      [
        ['/expedition/turn/open', 'Bearer eb_secret_1'],
        ['/expedition/turn/close', 'Bearer eb_secret_1'],
        ['/expedition/board/pause', 'Bearer eb_secret_1'],
        ['/expedition/board/close', 'Bearer eb_secret_1'],
      ]
    );
    assert.deepEqual(calls[1]!.body, { bearer: 'gr_tok_1', buddyId: 'buddy_123' });
  } finally {
    server.close();
  }
});

test('optional post-commit worktree cleanup reclaims work/<tk> bloat while preserving committed git objects', async () => {
  const { dir, repo, folder, base, g } = makeRepo();
  try {
    // Pre-create the branch so checkout uses plain `git worktree add` (the exact case where
    // `cambium remove -safe` cannot reclaim the directory and work/ bloats to GB).
    const token = 'cleanup-step';
    g('branch', `expedition/${token}`, base);
    fs.writeFileSync(path.join(repo, '.gitignore'), 'target/\n*.bin\n');
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'add', '.gitignore');
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'ignore build artifacts');
    const headBase = g('rev-parse', 'HEAD');
    g('branch', '-f', `expedition/${token}`, headBase);

    const c = normalizeContract(
      { goal: 'cleanup test', repo, cleanupWorktrees: true, run: async () => ({}) },
      repo
    );
    const writeCall: Extract<Call, { t: 'agent' }> = {
      t: 'agent',
      key: 'writer',
      by: 'claude:claude-haiku-5-5:low',
      brief: 'commit a file',
      reads: [],
      web: false,
      checkout: true,
      usd: 1,
      minutes: 5,
      needs: [],
      inputs: {},
      output: {
        type: 'object',
        properties: {
          summary: { type: 'string' },
          files: { type: 'array', items: { type: 'string' } },
        },
        required: ['summary', 'files'],
      },
    };

    const receipt = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async (req) => {
          fs.writeFileSync(path.join(req.cwd, 'result.txt'), 'committed-payload\n');
          execFileSync('git', ['-c', 'user.name=T', '-c', 'user.email=t@t', 'add', 'result.txt'], {
            cwd: req.cwd,
          });
          execFileSync(
            'git',
            ['-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'worker commit'],
            { cwd: req.cwd }
          );
          // Simulate untracked & ignored build bloat left behind after commit.
          fs.mkdirSync(path.join(req.cwd, 'target'), { recursive: true });
          fs.writeFileSync(path.join(req.cwd, 'target', 'heavy.bin'), Buffer.alloc(64 * 1024, 7));
          fs.writeFileSync(path.join(req.cwd, 'scratch.bin'), Buffer.alloc(16 * 1024, 3));
          return {
            t: 'complete',
            text: JSON.stringify({ summary: 'committed', files: ['result.txt'] }),
            conversationId: 'c-clean',
            usage: {
              t: 'reported',
              tokens: { input: 100, output: 100, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        },
      },
      writeCall,
      {
        token,
        folder,
        repo,
        base: headBase,
        contract: c,
        signal: new AbortController().signal,
      }
    );

    assert.equal(receipt.result.t, 'passed', JSON.stringify(receipt));
    assert.ok(receipt.commit && receipt.commit !== headBase);
    assert.equal(
      g('show', `${receipt.commit}:result.txt`),
      'committed-payload',
      'committed file must remain durable in git objects'
    );
    assert.equal(
      fs.existsSync(path.join(folder, 'work', token)),
      false,
      'work/<tk> directory and build artifacts must be reclaimed after commit'
    );
    const worktrees = g('worktree', 'list', '--porcelain');
    assert.ok(!worktrees.includes(path.join(folder, 'work', token)), worktrees);

    // Also verify cleanupWorkDir removes lingering work/ scratch trees cleanly.
    const stray = path.join(folder, 'work', 'stray');
    const strayTree = path.join(stray, 'stray');
    fs.mkdirSync(stray, { recursive: true });
    g('worktree', 'add', '--detach', strayTree, headBase);
    assert.equal(fs.existsSync(strayTree), true);
    await cleanupWorkDir(folder, repo);
    assert.equal(fs.existsSync(path.join(folder, 'work')), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('reads diff exceeding 512 KiB (>1 MiB) falls back cleanly to git diff --stat + truncated excerpt', async () => {
  const { dir, repo, folder, base, g } = makeRepo();
  try {
    g('checkout', '-qb', 'big-diff');
    // ~1.2 MiB diff: exceeds 512 KiB cap and previously risked blowing 1 MiB default maxBuffer.
    const line = 'metric_row_0123456789_abcdef_0123456789_abcdef_0123456789_abcdef\n';
    fs.writeFileSync(path.join(repo, 'big_output.txt'), line.repeat(20_000));
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'add', 'big_output.txt');
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'add large artifact');
    const bigCommit = g('rev-parse', 'HEAD');
    g('checkout', '-q', base);

    const c = normalizeContract({ goal: 'reads large diff', repo, run: async () => ({}) }, repo);
    const readCall: Extract<Call, { t: 'agent' }> = {
      t: 'agent',
      key: 'reader',
      by: 'claude:claude-haiku-5-5:low',
      brief: 'inspect prior commit',
      reads: [],
      web: false,
      checkout: false,
      usd: 1,
      minutes: 5,
      needs: [],
      inputs: { reads: [{ id: 'held-step', commit: bigCommit }] },
      output: {
        type: 'object',
        properties: { summary: { type: 'string' } },
        required: ['summary'],
      },
    };

    let diffContent = '';
    const receipt = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async (req) => {
          const match = req.prompt.match(/diff (\S+\.diff)/);
          assert.ok(match, `expected diff path in prompt: ${req.prompt}`);
          diffContent = fs.readFileSync(match[1]!, 'utf8');
          return {
            t: 'complete',
            text: JSON.stringify({ summary: 'read large diff cleanly' }),
            conversationId: 'c-big',
            usage: {
              t: 'reported',
              tokens: { input: 100, output: 50, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        },
      },
      readCall,
      {
        token: 'read-big',
        folder,
        repo,
        base,
        contract: c,
        signal: new AbortController().signal,
      }
    );

    assert.equal(receipt.result.t, 'passed', JSON.stringify(receipt));
    assert.match(diffContent, /\[diff truncated: .* exceeded 524288-byte limit/);
    assert.match(diffContent, /big_output\.txt/);
    assert.match(diffContent, /--- diff excerpt \(first \d+ bytes\) ---/);
    assert.match(diffContent, /metric_row_0123456789/);
    assert.ok(
      Buffer.byteLength(diffContent, 'utf8') < MAX_DIFF_BYTES,
      `truncated diff must stay below ${MAX_DIFF_BYTES} bytes`
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
