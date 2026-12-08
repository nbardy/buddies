import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { resolveCall } from '../src/expedition/briefs';
import { hash } from '../src/expedition/engine';
import { gates } from '../src/expedition/gates';
import type { Call } from '../src/expedition/types';

const EXAMPLES = path.resolve(__dirname, '../../docs/expeditions/examples');
// A legacy call never names a file, so pinning is never consulted.
const noPin = (p: string): string => assert.fail(`resolveCall pinned ${p} for a legacy call`);

// Pattern: fix-guards (docs/patterns.md#fix-guards)
// T1: a step's key is hash(resolveCall(call)), and hash is JSON.stringify: field set AND order. A new
// always-present field, a default written as []/null, or a reordered spread in author.ts changes
// every legacy hash, and the next restart re-runs and re-bills every settled step of every live
// run. These digests were recorded from the pre-v2 authoring code (2026-12-08, ca784d8).
const LEGACY_PLAN = `import { expedition, step } from 'expedition';
import { z } from 'zod';
export default expedition({
  contract: { goal: 'golden', leader: 'buddy:b', repo: '/tmp', budget: { usd: 10, hours: 1 }, rules: [], done: [] },
  agents: { lead: { use: 'claude:claude-opus-5-5:high', usd: 2 }, coder: 'codex:gpt-6.2-sol:low' },
  steps: {
    plain: { by: 'coder', brief: 'Survey the repo.' },
    judged: {
      by: 'lead', brief: 'Fix it.', checkout: true, needs: ['build'], reads: ['src/'], web: true,
      judge: { review: 'Check it.', by: 'coder' },
    },
    checked: step({
      item: z.object({ id: z.string(), n: z.number() }), by: 'coder', brief: (i) => \`lane \${i.id}\`,
      judge: { check: (i) => \`true \${i.n}\` }, returns: z.object({ ok: z.boolean() }),
    }),
    shell: { run: 'git status --short', minutes: 2 },
  },
  plan: async (s, x) => {
    const [a] = await Promise.all([
      s.plain(),
      s.plain({ id: 'two', reads: ['README.md'] }),
      s.judged(),
      s.checked({ id: 'one', n: 1 }),
      s.shell(),
      x.ask('Which lane?'),
      x.confirm('Ship?'),
    ]);
    return a;
  },
});
`;
const LEGACY_HASHES: [string, string][] = [
  ['plain', '0278305ca3b122c65fb369b88f60d6e3fb4df41091124f9c7f5874ace0d52c57'],
  ['plain/two', '0e95d93d748de28f556bb61dd6ee6e1860d439f39ade37bf4275d45968a3fbcb'],
  ['judged', 'dfe800cd473dc14ebd3712d02a95e83646faa1ac6f17bfed3ff99414723ee078'],
  ['checked/one', '19af2ab09e7ba966d8e5d24ebd4780c9e9a735a73aee1b001bb6b7a8a9a6a7e2'],
  ['shell', 'e18803a8c950013d7035de5a2176294619d8ab8f7494887a670d985578672a56'],
  ['text/Which lane?', '67f5020ee8ae454c02bdb271e37a4654f019598e3b16b74471ebed6544ce5054'],
  ['confirm/Ship?', '31554f31f2a47d81bdad49ff7b4f3ec91027f10a08a17f860a1cf721682c8854'],
];
// Exact JSON field lists of a legacy call, in order.
const AGENT_FIELDS = ['key', 'usd', 'minutes', 'needs', 'inputs', 'output', 't', 'by', 'brief'];
const LEGACY_FIELDS: Record<Call['t'], string[]> = {
  agent: [...AGENT_FIELDS, 'reads', 'web', 'checkout'],
  command: ['key', 'usd', 'minutes', 'needs', 'inputs', 'output', 't', 'command'],
  question: ['t', 'key', 'question', 'kind', 'usd', 'minutes', 'needs', 'inputs', 'output'],
};
// hash(first-wave call hashes) per example, recorded from the pre-v2 code with the same digest.
const EXAMPLE_DIGESTS: Record<string, string> = {
  '01-gtm-rewrite.expedition.ts':
    '01066ddaaee9b0798dc63b8fd5c02a95f9095b81be00c065cffa818ae9aff1da',
  '01-gtm.expedition.ts': '01066ddaaee9b0798dc63b8fd5c02a95f9095b81be00c065cffa818ae9aff1da',
  '02-game-design.expedition.ts':
    '1241793fd3609a8b53a445cd1b2a7dc9cf932fe5d5f058a8b734e03874867a79',
  '03-sim-autoresearch.expedition.ts':
    '29b6239f07558c895b71430d0a83049b2cb1aa8060e67560e0b64e57dfe7a491',
  '04-frontier-math.expedition.ts':
    'a537baabdfda29085515104b987f525aac45d95e59fcd6d7fe90f773bd90ad0c',
  '05-sim-capabilities.expedition.ts':
    'fe63e3355778e232541e75f0a581a0c07634993102b6189a248d223054206c05',
  '06-deslop.expedition.ts': '74bc087af06ecb18349f5e70f422ee41542a10df310e016157355822cf58a62f',
  '07-crud-saas.expedition.ts': '98d81d4cf926d315c6bc9425189a4e5001aa70808e859d0f25ebbf92267c0579',
  '08-geometry-engine.expedition.ts':
    '9b59f721ae95fc3f6303db1df3a70f08f4c25d21fd679b66b4e4032c65468504',
  '09-document-model.expedition.ts':
    'de52e366e95867181ed40cf8d2d7b09200e0db061ec125e965a006f1773635a6',
};

/** Every call's step key is its legacy hash: resolveCall is the identity and adds no field. */
function assertLegacy(calls: Call[]) {
  for (const c of calls) {
    const resolved = resolveCall(c, noPin);
    assert.deepEqual(resolved, c, `resolveCall changed legacy call ${c.key}`);
    assert.equal(hash(resolved), hash(c), `resolveCall changed the step key of ${c.key}`);
  }
}

test('T1: legacy calls keep their exact JSON and hash; resolveCall is the identity on them', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-golden-'));
  try {
    const file = path.join(dir, 'legacy.expedition.ts');
    fs.writeFileSync(file, LEGACY_PLAN);
    const { calls } = await gates(file);
    for (const c of calls) {
      const fields = Object.keys(JSON.parse(JSON.stringify(c)));
      const judged = c.t === 'agent' && c.judge !== undefined;
      assert.deepEqual(
        fields,
        [...LEGACY_FIELDS[c.t], ...(judged ? ['judge'] : [])],
        `a field leaked into legacy ${c.t} call ${c.key}: ${JSON.stringify(c)}`
      );
    }
    assert.deepEqual(
      calls.map((c) => [c.key, hash(c)]),
      LEGACY_HASHES
    );
    assertLegacy(calls);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('T1: every example first wave hashes byte-identically to pre-v2', async () => {
  const files = fs.readdirSync(EXAMPLES).filter((f) => f.endsWith('.ts'));
  assert.deepEqual(
    files.sort(),
    Object.keys(EXAMPLE_DIGESTS).sort(),
    'record a digest per example'
  );
  // Four at a time: each dry run is one tsc plus one sandboxed child.
  const digests: Record<string, string> = {};
  for (let i = 0; i < files.length; i += 4)
    await Promise.all(
      files.slice(i, i + 4).map(async (f) => {
        const { calls } = await gates(path.join(EXAMPLES, f));
        assertLegacy(calls);
        digests[f] = hash(calls.map((c) => hash(c)));
      })
    );
  assert.deepEqual(digests, EXAMPLE_DIGESTS);
});

test('standalone workflows gate cleanly: typed, and dry-run with strict:false', async () => {
  // A throwaway repo holding every file the examples name, so pins resolve wherever gates pins.
  const repo = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-standalone-')));
  try {
    const lanes = ['builtins', 'motion_mood', 'context', 'splitter'];
    for (const f of [
      'AGENTS.md',
      'docs/spec/core.md',
      'notes/style.md',
      'crates/core/lib.rs',
      ...lanes.map((l) => `briefs/${l}.md`),
    ]) {
      fs.mkdirSync(path.dirname(path.join(repo, f)), { recursive: true });
      fs.writeFileSync(path.join(repo, f), `# ${f}\n`);
    }
    const g = ['-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@example.org'];
    execFileSync('git', ['init', '-q', repo]);
    execFileSync('git', [...g, 'add', '-A']);
    execFileSync('git', [...g, 'commit', '-qm', 'base']);
    const dir = path.join(EXAMPLES, 'standalone');
    const firstWave = {
      '01-split-first.workflow.ts': ['survey'],
      '02-research-review.workflow.ts': ['research/claude', 'research/codex'],
    };
    assert.deepEqual(fs.readdirSync(dir).sort(), Object.keys(firstWave));
    await Promise.all(
      Object.entries(firstWave).flatMap(([f, keys]) =>
        [false, true].map(async (strict) => {
          const r = await gates(path.join(dir, f), undefined, undefined, { repo, strict });
          assert.equal(r.contract.leader, 'owner', f);
          assert.equal(r.contract.repo, repo, f);
          assert.deepEqual(
            r.calls.map((c) => c.key),
            keys,
            `${f} (strict ${strict})`
          );
        })
      )
    );
  } finally {
    fs.rmSync(repo, { recursive: true, force: true });
  }
});

// Pattern: fix-guards (docs/patterns.md#fix-guards)
// The standalone CLI must load without the app: a core module that imports the Buddies, turns,
// conversations, transport or observability layer drags the server (and its native addons) into
// `expedition run`. Spec §2: core modules import at runtime only node:*, zod, zod-to-json-schema,
// ajv, @nbardy/agent-cli, ./* and ../providers/pricing (whose own imports are type-only).
test('the standalone core loads no Buddies, turns, conversations, transport or observability module', () => {
  const src = path.resolve(__dirname, '../src');
  const modules = [
    'engine',
    'fold',
    'author',
    'call',
    'locks',
    'telemetry',
    'standalone-runner',
    'cli',
  ].map((m) => path.join(src, 'expedition', `${m}.ts`));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-boundary-'));
  // cli.ts may run its own main on load and exit: report from the exit hook either way.
  const script = `
const fs = require('node:fs');
process.on('exit', () => fs.writeSync(1, '\\n@@LOADED ' + JSON.stringify(Object.keys(require.cache)) + '\\n'));
for (const m of JSON.parse(process.env.BOUNDARY_MODULES)) require(m);
process.exit(0);`;
  try {
    const run = spawnSync(process.execPath, ['--import', 'tsx', '-e', script], {
      cwd: path.resolve(__dirname, '..'),
      env: { ...process.env, BOUNDARY_MODULES: JSON.stringify(modules), EXPEDITION_HOME: home },
      encoding: 'utf8',
      timeout: 60_000,
    });
    const line = run.stdout.split('\n').find((l) => l.startsWith('@@LOADED '));
    assert.ok(line && run.status === 0, `boundary child failed (${run.status}): ${run.stderr}`);
    const loaded = (JSON.parse(line.slice('@@LOADED '.length)) as string[]).map((f) =>
      path.relative(src, f)
    );
    for (const m of modules) assert.ok(loaded.includes(path.relative(src, m)), `${m} not loaded`);
    const forbidden = loaded.filter((f) =>
      /^(buddies|turns|conversations|transport|observability)\//.test(f)
    );
    assert.deepEqual(forbidden, [], 'the standalone core reached into the app');
    const outside = loaded.filter(
      (f) =>
        !f.startsWith('..') &&
        !f.startsWith('expedition/') &&
        f !== path.join('providers', 'pricing.ts')
    );
    assert.deepEqual(outside, [], 'a core module imports a server module beyond the spec');
    assert.ok(
      !loaded.some((f) => f.includes('buddies-core') || f.includes('unleashd-ingest')),
      'the standalone core loaded a native addon'
    );
  } finally {
    fs.rmSync(home, { recursive: true, force: true });
  }
});
