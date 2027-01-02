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

test('current codex and gemini models are priced while spark stays unpriced', () => {
  const tokens = {
    input: 1_000_000,
    output: 1_000_000,
    cacheRead: 1_000_000,
    cacheWrite: 0,
    cacheWrite1H: 0,
    reportedCostUsd: 0,
  };
  for (const [provider, model, expected] of [
    ['codex', 'gpt-6.3-astra', 8 + 40 + 0.4],
    ['codex', 'gpt-6.2-astra', 8 + 40 + 0.4],
    ['codex', 'gpt-6.2-sol', 2 + 10 + 0.1],
    ['gemini', 'gemini-4-carbon', 4 + 20 + 0.2],
    ['gemini', 'gemini-4-neon', 3 + 15 + 0.15],
    ['gemini', 'gemini-helium', 1.5 + 7.5 + 0.075],
    ['gemini', 'gemini-4-hydrogen', 1.5 + 7.5 + 0.075],
  ] as const) {
    const p = priceUsd(provider, model, tokens);
    assert.ok(p.t === 'priced', `expected ${provider}:${model} to be priced`);
    assert.ok(Math.abs(p.usd - expected) < 1e-9, `${provider}:${model} got ${p.usd}`);
  }
  const spark = priceUsd('codex', 'gpt-5.3-codex-spark', tokens);
  assert.equal(spark.t, 'unpriced');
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

test('command wraps only local build/local-gpu locks in agent-build, leaving gpu/cloud-gpu/rtx unwrapped', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'exp-ab-locks-'));
  const binDir = path.join(dir, 'bin');
  const prevPath = process.env.PATH;
  fs.mkdirSync(binDir);
  const stub = path.join(binDir, 'agent-build');
  fs.writeFileSync(
    stub,
    `#!/usr/bin/env node\nconsole.log(JSON.stringify(process.argv.slice(2)));\n`,
    { mode: 0o755 }
  );
  process.env.PATH = `${binDir}${path.delimiter}${prevPath ?? ''}`;
  try {
    const run = (locks: string[]) =>
      command('node -e "console.log(42)"', dir, 3, new AbortController().signal, locks);

    for (const nonLocal of [[], ['gpu'], ['cloud-gpu'], ['rtx']]) {
      const r = await run(nonLocal);
      assert.equal(r.code, 0, JSON.stringify(nonLocal));
      assert.equal(r.wrapped, false, `expected ${JSON.stringify(nonLocal)} not to wrap`);
      assert.equal(r.stdout.trim(), '42');
    }

    for (const buildLock of [['build'], ['local-build']]) {
      const r = await run(buildLock);
      assert.equal(r.code, 0);
      assert.equal(r.wrapped, true, `expected ${JSON.stringify(buildLock)} to wrap`);
      const passed = JSON.parse(r.stdout.trim()) as string[];
      assert.ok(!passed.includes('--gpu'), JSON.stringify(passed));
      assert.ok(!passed.includes('--heavy'), JSON.stringify(passed));
      assert.deepEqual(passed.slice(0, 2), ['--max-minutes', '3']);
    }

    const gpuOnly = await run(['local-gpu']);
    assert.equal(gpuOnly.code, 0);
    assert.equal(gpuOnly.wrapped, true);
    const gpuArgs = JSON.parse(gpuOnly.stdout.trim()) as string[];
    assert.equal(gpuArgs[0], '--gpu');
    assert.ok(!gpuArgs.includes('--heavy'), JSON.stringify(gpuArgs));

    const both = await run(['build', 'local-gpu']);
    assert.equal(both.code, 0);
    assert.equal(both.wrapped, true);
    const bothArgs = JSON.parse(both.stdout.trim()) as string[];
    assert.deepEqual(bothArgs.slice(0, 4), ['--gpu', '--heavy', '--max-minutes', '3']);
  } finally {
    process.env.PATH = prevPath;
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
      agents: false,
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

    // Materialized reads commit + diff is present on disk and in prompt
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
            text: JSON.stringify({ summary: 'done', files: ['feature.txt'] }),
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
    assert.equal(r3.result.t, 'passed', JSON.stringify(r3));

    // Post-turn file escape on a checkout turn errors and preserves real cost
    const r4 = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async () => ({
          t: 'complete',
          text: JSON.stringify({ summary: 'done', files: ['../escape.txt'] }),
          conversationId: 'c2',
          usage: {
            t: 'reported',
            tokens: { input: 1000, output: 1000, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
          },
        }),
      },
      { ...agentCall, checkout: true },
      { token: 't4', folder, repo, base, contract: c, signal: new AbortController().signal }
    );
    assert.equal(r4.result.t, 'errored');
    assert.match(r4.result.why, /Answer file outside turn: \.\.\/escape\.txt/);
    assert.ok(r4.cost > 0 && r4.cost < 0.01, `expected real price, got ${r4.cost}`);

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
      agents: false,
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
      agents: false,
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

test('agents capability toggles capabilitiesOf, prompt, and withBoardPrompt cleanly', () => {
  const lease = {
    mcpUrl: 'http://127.0.0.1:4321/mcp',
    bearer: 'gr_tok_2',
    buddyId: 'buddy_456',
    buddyName: 'buddy-feedface',
    channelId: 'list_exp2',
    channelName: 'expedition-feedface',
  };

  const offCaps = capabilitiesOf({ t: 'read', reads: ['/tmp/r'], web: false });
  assert.equal(offCaps.agents, 'off');
  const offPrompt = prompt('do work', { x: 1 }, offCaps, { type: 'object' }, 'claude');
  assert.ok(offPrompt.includes('No helpers, scheduling, or MCP.'));
  const offBoard = withBoardPrompt(offPrompt, lease);
  assert.ok(
    offBoard.includes(
      'No helpers or scheduling. Shared expedition board MCP (unleashd_buddy) is attached.'
    )
  );

  const onCaps = capabilitiesOf({ t: 'read', reads: ['/tmp/r'], web: false, agents: true });
  assert.equal(onCaps.agents, 'on');
  const onPrompt = prompt('do work', { x: 1 }, onCaps, { type: 'object' }, 'claude');
  assert.ok(onPrompt.includes('Subagent helpers allowed. No scheduling or MCP.'));
  assert.ok(!onPrompt.includes('No helpers, scheduling, or MCP.'));
  const onBoard = withBoardPrompt(onPrompt, lease);
  assert.ok(
    onBoard.includes(
      'Subagent helpers allowed; no scheduling. Shared expedition board MCP (unleashd_buddy) is attached.'
    )
  );
  assert.ok(!onBoard.includes('Subagent helpers allowed. No scheduling or MCP.'));
});

test('threaded checkout reuses work/thread-<h> with cleanupWorktrees, preserves gitignored caches, excludes judge from resumeSessionId, and cleans up on releaseRun', async () => {
  const { dir, repo, folder, g } = makeRepo();
  try {
    fs.writeFileSync(path.join(repo, '.gitignore'), 'cache/\n');
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'add', '.gitignore');
    g('-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'add gitignore');
    const headBase = g('rev-parse', 'HEAD');

    const c = normalizeContract(
      { goal: 'thread reuse', repo, cleanupWorktrees: true, run: async () => ({}) },
      repo
    );
    const outSchema = {
      type: 'object',
      properties: {
        summary: { type: 'string' },
        files: { type: 'array', items: { type: 'string' } },
      },
      required: ['summary', 'files'],
    };
    const mkCall = (
      key: string,
      overrides: Partial<Extract<Call, { t: 'agent' }>> = {}
    ): Extract<Call, { t: 'agent' }> => ({
      t: 'agent',
      key,
      by: 'claude:claude-haiku-5-5:low',
      brief: `step ${key}`,
      reads: [],
      web: false,
      agents: true,
      checkout: true,
      thread: 'lane-alpha',
      usd: 1,
      minutes: 5,
      needs: [],
      inputs: {},
      output: outSchema,
      ...overrides,
    });

    let cwd1 = '';
    const r1 = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async (req) => {
          cwd1 = req.cwd;
          assert.equal(req.resumeSessionId, undefined);
          assert.equal(req.capabilities?.agents, 'on');
          fs.writeFileSync(path.join(req.cwd, 'step1.txt'), 'v1\n');
          execFileSync('git', ['-c', 'user.name=T', '-c', 'user.email=t@t', 'add', 'step1.txt'], {
            cwd: req.cwd,
          });
          execFileSync(
            'git',
            ['-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'step 1'],
            { cwd: req.cwd }
          );
          // Leave both a gitignored cache file and an untracked file to verify re-entry hygiene.
          fs.mkdirSync(path.join(req.cwd, 'cache'), { recursive: true });
          fs.writeFileSync(path.join(req.cwd, 'cache', 'warm.bin'), 'warm-cache');
          fs.writeFileSync(path.join(req.cwd, 'stray.txt'), 'dirty-stray\n');
          return {
            t: 'complete',
            text: JSON.stringify({ summary: 's1', files: ['step1.txt'] }),
            conversationId: 'sess-1',
            usage: {
              t: 'reported',
              tokens: { input: 50, output: 50, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        },
      },
      mkCall('s1'),
      {
        token: 'tok-1',
        folder,
        repo,
        base: headBase,
        contract: c,
        signal: new AbortController().signal,
      }
    );

    assert.equal(r1.result.t, 'passed', JSON.stringify(r1));
    assert.equal(r1.provider, 'claude');
    assert.match(cwd1, /work\/thread-[0-9a-f]{16}\/thread-[0-9a-f]{16}$/);
    assert.equal(
      fs.existsSync(cwd1),
      true,
      'threaded worktree must survive cleanupWorktrees: true'
    );
    assert.equal(fs.existsSync(path.join(path.dirname(cwd1), 'tmp')), false, 'tmp must be cleaned');

    // Step 2 re-enters the same thread with a review judge:
    // - reuses exact cwd1
    // - salvages dirty stray.txt into refs/expedition-salvage/tok-2 and removes stray.txt
    // - preserves gitignored cache/warm.bin
    // - forwards resumeSessionId ONLY to primary worker, NEVER to judge
    const seenTurns: Array<{
      key: string;
      cwd: string;
      resumeSessionId?: string;
      agents?: string;
    }> = [];
    const r2 = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async (req) => {
          seenTurns.push({
            key: req.key,
            cwd: req.cwd,
            resumeSessionId: req.resumeSessionId,
            agents: req.capabilities?.agents,
          });
          if (req.key.endsWith('/review')) {
            return {
              t: 'complete',
              text: JSON.stringify({ verdict: 'yes', why: 'looks good' }),
              conversationId: 'sess-judge',
              usage: {
                t: 'reported',
                tokens: { input: 20, output: 20, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
              },
            };
          }
          assert.equal(req.cwd, cwd1);
          assert.equal(fs.existsSync(path.join(req.cwd, 'stray.txt')), false);
          assert.equal(
            fs.readFileSync(path.join(req.cwd, 'cache', 'warm.bin'), 'utf8'),
            'warm-cache'
          );
          assert.equal(fs.readFileSync(path.join(req.cwd, 'step1.txt'), 'utf8').trim(), 'v1');
          fs.writeFileSync(path.join(req.cwd, 'step2.txt'), 'v2\n');
          execFileSync('git', ['-c', 'user.name=T', '-c', 'user.email=t@t', 'add', 'step2.txt'], {
            cwd: req.cwd,
          });
          execFileSync(
            'git',
            ['-c', 'user.name=T', '-c', 'user.email=t@t', 'commit', '-qm', 'step 2'],
            { cwd: req.cwd }
          );
          return {
            t: 'complete',
            text: JSON.stringify({ summary: 's2', files: ['step2.txt'] }),
            conversationId: 'sess-2',
            usage: {
              t: 'reported',
              tokens: { input: 50, output: 50, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        },
      },
      mkCall('s2', {
        inputs: { on: { out: { summary: 's1' }, ref: { id: 'tok-1', commit: r1.commit } } },
        judge: { review: 'verify', by: 'claude:claude-haiku-5-5:low' },
      }),
      {
        token: 'tok-2',
        folder,
        repo,
        base: headBase,
        contract: c,
        signal: new AbortController().signal,
        resumeSession: { sessionId: 'sess-1', provider: 'claude' },
      }
    );

    assert.equal(r2.result.t, 'passed', JSON.stringify(r2));
    assert.equal(seenTurns.length, 2);
    assert.equal(seenTurns[0]!.resumeSessionId, 'sess-1');
    assert.equal(seenTurns[0]!.agents, 'on');
    assert.equal(seenTurns[1]!.key, 'tok-2/review');
    assert.equal(
      seenTurns[1]!.resumeSessionId,
      undefined,
      'judge must never receive resumeSessionId'
    );
    assert.equal(seenTurns[1]!.agents, 'off', 'judge must never inherit worker agents: on');
    assert.equal(
      g('show', 'refs/expedition-salvage/tok-2:stray.txt'),
      'dirty-stray',
      'dirty re-entry work must be salvaged to refs/expedition-salvage/<tk>'
    );

    // Terminal releaseRun cleans up work/thread-* worktrees.
    await releaseRun(folder, repo);
    assert.equal(fs.existsSync(path.join(folder, 'work')), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('execute returns salvageCommit on timeout/error and fails fast at $0 on thread provider mismatch', async () => {
  const { dir, repo, folder, base, g } = makeRepo();
  try {
    const c = contractOf(repo);
    const outSchema = {
      type: 'object',
      properties: {
        summary: { type: 'string' },
        files: { type: 'array', items: { type: 'string' } },
      },
      required: ['summary', 'files'],
    };
    const writeCall: Extract<Call, { t: 'agent' }> = {
      t: 'agent',
      key: 'timed-out',
      by: 'claude:claude-haiku-5-5:low',
      brief: 'edit file',
      reads: [],
      web: false,
      agents: false,
      checkout: true,
      thread: 'salvage-lane',
      usd: 1,
      minutes: 5,
      needs: [],
      inputs: {},
      output: outSchema,
    };

    const timedOut = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async (req) => {
          fs.writeFileSync(path.join(req.cwd, 'wip.txt'), 'unsaved-progress\n');
          return {
            t: 'failed',
            cause: 'max_runtime_timeout',
            detail: 'Stopped after 300000 ms',
            conversationId: 'sess-timeout',
            usage: {
              t: 'reported',
              tokens: { input: 100, output: 20, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        },
      },
      writeCall,
      { token: 'tok-to', folder, repo, base, contract: c, signal: new AbortController().signal }
    );

    assert.equal(timedOut.result.t, 'errored');
    assert.ok(timedOut.salvageCommit && /^[0-9a-f]{40}$/.test(timedOut.salvageCommit));
    assert.equal(timedOut.result.salvageCommit, timedOut.salvageCommit);
    assert.equal(timedOut.result.conversationId, 'sess-timeout');
    assert.equal(g('rev-parse', 'refs/expedition-salvage/tok-to'), timedOut.salvageCommit);
    assert.equal(g('show', `${timedOut.salvageCommit}:wip.txt`), 'unsaved-progress');

    // Resume directly from salvageCommit via baseCommit on the next call.
    const resumed = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async (req) => {
          assert.equal(
            fs.readFileSync(path.join(req.cwd, 'wip.txt'), 'utf8').trim(),
            'unsaved-progress'
          );
          return {
            t: 'complete',
            text: JSON.stringify({ summary: 'recovered', files: ['wip.txt'] }),
            conversationId: 'sess-recovered',
            usage: {
              t: 'reported',
              tokens: { input: 20, output: 20, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
            },
          };
        },
      },
      { ...writeCall, key: 'recover', baseCommit: timedOut.salvageCommit },
      { token: 'tok-rec', folder, repo, base, contract: c, signal: new AbortController().signal }
    );
    assert.equal(resumed.result.t, 'passed', JSON.stringify(resumed));

    // Provider mismatch guard fails fast at $0 before spawning.
    let spawnCount = 0;
    const mismatch = await execute(
      {
        resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
        cancelTurn: async () => {},
        runTurn: async () => {
          spawnCount++;
          throw new Error('must not spawn');
        },
      },
      writeCall,
      {
        token: 'tok-mm',
        folder,
        repo,
        base,
        contract: c,
        signal: new AbortController().signal,
        resumeSession: { sessionId: 'sess-codex', provider: 'codex' },
      }
    );
    assert.equal(spawnCount, 0);
    assert.equal(mismatch.cost, 0);
    assert.equal(mismatch.result.t, 'errored');
    assert.match(mismatch.result.why, /provider mismatch/i);

    await releaseRun(folder, repo);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('out.files containment applies only to checkout turns and guards non-array/non-string files', async () => {
  const { dir, repo, folder, base } = makeRepo();
  try {
    const c = contractOf(repo);
    const filesSchema = {
      type: 'object',
      properties: {
        summary: { type: 'string' },
        files: { type: 'array', items: { type: 'string' } },
      },
      required: ['summary', 'files'],
    };
    const mkCall = (
      checkout: boolean,
      output: object = filesSchema
    ): Extract<Call, { t: 'agent' }> => ({
      t: 'agent',
      key: checkout ? 'write-step' : 'read-step',
      by: 'claude:claude-haiku-5-5:low',
      brief: 'report files',
      reads: [],
      web: false,
      agents: false,
      checkout,
      usd: 1,
      minutes: 5,
      needs: [],
      inputs: {},
      output,
    });
    const runWith = (
      token: string,
      call: Extract<Call, { t: 'agent' }>,
      out: unknown,
      setup?: (cwd: string) => void
    ) =>
      execute(
        {
          resolve: async () => ({ provider: 'claude', model: 'claude-haiku-5-5', effort: 'low' }),
          cancelTurn: async () => {},
          runTurn: async (req) => {
            setup?.(req.cwd);
            return {
              t: 'complete',
              text: JSON.stringify(out),
              conversationId: `sess-${token}`,
              usage: {
                t: 'reported',
                tokens: { input: 50, output: 50, cacheRead: 0, cacheWrite: 0, cacheWrite1H: 0 },
              },
            };
          },
        },
        call,
        { token, folder, repo, base, contract: c, signal: new AbortController().signal }
      );

    // 1. mode: 'read' (checkout: false) allows directory paths and proposed nonexistent files.
    const readRes = await runWith('read-ok', mkCall(false), {
      summary: 'research findings',
      files: ['some/dir/', 'nonexistent/proposed.ts'],
    });
    assert.equal(readRes.result.t, 'passed', JSON.stringify(readRes));
    assert.deepEqual(readRes.result.out, {
      summary: 'research findings',
      files: ['some/dir/', 'nonexistent/proposed.ts'],
    });

    // 2. Write/checkout turn rejects paths outside its worktree, symlinks escaping it, absolute paths,
    // directories (non-files), and nonexistent files with `Answer file outside turn`.
    const outsideFile = path.join(dir, 'outside-secret.txt');
    fs.writeFileSync(outsideFile, 'secret\n');

    const escapeExisting = await runWith(
      'write-escape-existing',
      mkCall(true),
      { summary: 'escape', files: ['../outside.txt'] },
      (cwd) => {
        fs.writeFileSync(path.join(path.dirname(cwd), 'outside.txt'), 'parent\n');
      }
    );
    assert.equal(escapeExisting.result.t, 'errored');
    assert.match(escapeExisting.result.why, /Answer file outside turn: \.\.\/outside\.txt/);

    const escapeSymlink = await runWith(
      'write-escape-symlink',
      mkCall(true),
      { summary: 'symlink escape', files: ['leak.txt'] },
      (cwd) => {
        fs.symlinkSync(outsideFile, path.join(cwd, 'leak.txt'));
      }
    );
    assert.equal(escapeSymlink.result.t, 'errored');
    assert.match(escapeSymlink.result.why, /Answer file outside turn: leak\.txt/);

    const absPath = await runWith('write-abs', mkCall(true), {
      summary: 'abs',
      files: [outsideFile],
    });
    assert.equal(absPath.result.t, 'errored');
    assert.match(absPath.result.why, /Answer file outside turn:/);

    const dirPath = await runWith(
      'write-dir',
      mkCall(true),
      { summary: 'dir', files: ['subdir/'] },
      (cwd) => {
        fs.mkdirSync(path.join(cwd, 'subdir'), { recursive: true });
      }
    );
    assert.equal(dirPath.result.t, 'errored');
    assert.match(dirPath.result.why, /Answer file outside turn: subdir\//);

    const missingPath = await runWith('write-missing', mkCall(true), {
      summary: 'missing',
      files: ['nonexistent/proposed.ts'],
    });
    assert.equal(missingPath.result.t, 'errored');
    assert.match(missingPath.result.why, /Answer file outside turn: nonexistent\/proposed\.ts/);

    // 3. Valid relative file in worktree passes, and custom non-array / non-string `files` fields don't crash.
    const validWrite = await runWith('write-valid', mkCall(true), {
      summary: 'valid',
      files: ['a.txt'],
    });
    assert.equal(validWrite.result.t, 'passed', JSON.stringify(validWrite));

    const nonArraySchema = {
      type: 'object',
      properties: { summary: { type: 'string' }, files: { type: 'number' } },
      required: ['summary', 'files'],
    };
    const nonArrayWrite = await runWith('write-non-array', mkCall(true, nonArraySchema), {
      summary: 'count',
      files: 3,
    });
    assert.equal(nonArrayWrite.result.t, 'passed', JSON.stringify(nonArrayWrite));

    const objArraySchema = {
      type: 'object',
      properties: {
        summary: { type: 'string' },
        files: {
          type: 'array',
          items: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] },
        },
      },
      required: ['summary', 'files'],
    };
    const objArrayWrite = await runWith('write-obj-array', mkCall(true, objArraySchema), {
      summary: 'structured',
      files: [{ path: 'a.txt' }],
    });
    assert.equal(objArrayWrite.result.t, 'passed', JSON.stringify(objArrayWrite));

    await releaseRun(folder, repo);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
