import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import type { ExpeditionResult } from '@unleashd/shared';
import { type Call, type Message, agent, ask } from '../src/expedition/author';
import {
  MAX_FILE_BYTES,
  pinFile,
  readBlob,
  renderCallText,
  resolveCall,
} from '../src/expedition/briefs';
import { runPlan } from '../src/expedition/child';
import { gates } from '../src/expedition/gates';

const CODE_ONLY =
  'Write and commit code only. Do not compile, build or run tests; an integrator verifies later.';
const VERIFY = 'Build and run the relevant checks. Fix only what fails. Commit.';
const passed = (key: string, out: unknown = { summary: key, files: [] }): ExpeditionResult => ({
  t: 'passed',
  out,
  ref: { id: key },
});

const scratch = () => fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-author-')));
const writePlan = (dir: string, source: string) => {
  const file = path.join(dir, 'plan.expedition.ts');
  fs.writeFileSync(file, source);
  return file;
};

// Runs a plan in the real sandbox with a scripted host. `log` records the order calls arrive and
// replies leave, which is what the barrier and settle-everything tests are about.
function drive(
  source: string,
  answer: (c: Call, reply: (r: ExpeditionResult) => void, log: string[]) => void
): Promise<{ log: string[]; last: Extract<Message, { t: 'end' | 'error' }> }> {
  const dir = scratch();
  const file = writePlan(dir, source);
  const log: string[] = [];
  return new Promise((resolve) => {
    runPlan(file, (m, reply) => {
      if (m.t === 'call') {
        log.push(`call ${m.call.key}`);
        answer(
          m.call,
          (r) => {
            log.push(`reply ${m.call.key}`);
            reply(r);
          },
          log
        );
      } else if (m.t === 'end' || m.t === 'error') {
        fs.rmSync(dir, { recursive: true, force: true });
        resolve({ log, last: m });
      }
    });
  });
}

test('workflow compiles modes, locks, context and defaults; gates fills repo and pins keyed files', async () => {
  const repo = scratch();
  const run = path.join(scratch(), 'run');
  fs.mkdirSync(path.join(repo, 'briefs'));
  fs.writeFileSync(path.join(repo, 'briefs/a.md'), 'Split the parser.');
  fs.writeFileSync(path.join(repo, 'AGENTS.md'), 'house rules');
  fs.writeFileSync(path.join(repo, 'spec.md'), 'spec v1');
  fs.writeFileSync(path.join(repo, 'notes.md'), 'style v1');
  const plan = writePlan(
    scratch(),
    `import { agent, cmd, file, parallel, workflow } from 'expedition';
const by = 'codex:gpt-6.2-sol:low';
export default workflow({
  goal: 'g',
  contextFiles: ['AGENTS.md'],
  unkeyedContext: ['notes.md'],
  async run() {
    await parallel(
      agent('code', { by, mode: 'code-only', brief: file('briefs/a.md'), contextFiles: ['spec.md'] }),
      agent('verify', { by, mode: 'verify', brief: 'check it', retries: 2 }),
      agent('look', { by, brief: 'look', reads: ['src/'] }),
      cmd('test', 'true', { locks: ['build'] }),
    );
  },
});`
  );
  const g = await gates(plan, undefined, undefined, { strict: false, repo, runFolder: run });
  assert.equal(g.contract.leader, 'owner');
  assert.equal(g.contract.repo, repo);
  assert.deepEqual(g.contract.budget, { usd: 50, hours: 24 });
  assert.deepEqual(g.contract.pools, { claude: 2, codex: 4, gemini: 2, build: 1, gpu: 1 });
  const by = Object.fromEntries(g.calls.map((c) => [c.key, c]));
  const code = by.code as Extract<Call, { t: 'agent' }>;
  assert.equal(code.checkout, true);
  assert.deepEqual(code.needs, []);
  assert.deepEqual(code.brief, { file: 'briefs/a.md', suffix: CODE_ONLY });
  assert.deepEqual(code.context, ['AGENTS.md', 'spec.md']);
  assert.deepEqual(code.unkeyed, ['notes.md']);
  const verify = by.verify as Extract<Call, { t: 'agent' }>;
  assert.deepEqual([verify.checkout, verify.needs, verify.retries], [true, ['build'], 2]);
  assert.equal(verify.brief, `check it\n\n${VERIFY}`);
  const look = by.look as Extract<Call, { t: 'agent' }>;
  assert.deepEqual(
    [look.checkout, look.needs, look.brief, look.reads],
    [false, [], 'look', ['src/']]
  );
  assert.deepEqual(
    [by.test.t, by.test.needs, by.test.usd, by.test.output],
    ['command', ['build'], 0, null]
  );
  assert.deepEqual(Object.keys(g.pins ?? {}).sort(), ['AGENTS.md', 'briefs/a.md', 'spec.md']);
  assert.equal(readBlob(run, g.pins!['spec.md']), 'spec v1');

  // contextFiles are keyed by content, unkeyedContext by path only.
  const key = (c: Call) => JSON.stringify(resolveCall(c, (p) => pinFile(repo, run, p).sha));
  const before = key(code);
  fs.writeFileSync(path.join(repo, 'notes.md'), 'style v2');
  assert.equal(key(code), before, 'an unkeyed file edit keeps the step key');
  fs.writeFileSync(path.join(repo, 'spec.md'), 'spec v2');
  assert.notEqual(key(code), before, 'a keyed file edit changes the step key');

  // The prompt reads keyed files from the version's pins and unkeyed files live.
  const text = renderCallText(code, repo, run, (p) => g.pins?.[p]);
  assert.equal(text.brief, `Split the parser.\n\n${CODE_ONLY}`);
  assert.deepEqual(text.context, [
    { path: 'AGENTS.md', content: 'house rules' },
    { path: 'spec.md', content: 'spec v1' },
    { path: 'notes.md', content: 'style v2' },
  ]);
});

test('resolveCall is the identity on legacy calls; pinFile refuses escapes and oversize files', () => {
  const legacy: Call = {
    key: 'a',
    usd: 1,
    minutes: 20,
    needs: [],
    inputs: {},
    output: null,
    t: 'agent',
    by: 'claude:claude-haiku-5-5:low',
    brief: 'work',
    reads: [],
    web: false,
    checkout: false,
  };
  assert.equal(
    resolveCall(legacy, () => assert.fail('a legacy call pins nothing')),
    legacy
  );
  const repo = scratch();
  const run = scratch();
  const outside = scratch();
  fs.writeFileSync(path.join(outside, 'secret.md'), 'no');
  fs.symlinkSync(path.join(outside, 'secret.md'), path.join(repo, 'link.md'));
  assert.throws(() => pinFile(repo, run, path.join(outside, 'secret.md')), /outside/);
  assert.throws(() => pinFile(repo, run, '../secret.md'), /does not exist|outside/);
  assert.throws(() => pinFile(repo, run, 'link.md'), /outside/);
  fs.writeFileSync(path.join(repo, 'big.md'), 'x'.repeat(MAX_FILE_BYTES + 1));
  assert.throws(() => pinFile(repo, run, 'big.md'), /limit/);
  fs.writeFileSync(path.join(run, 'note.md'), 'in the run folder');
  const pin = pinFile(repo, run, path.join(run, 'note.md'));
  assert.equal(readBlob(run, pin.sha), 'in the run folder');
});

// Bug caught: Promise.all leaves the slow sibling pending, and a plan that recovers and returns
// then ends `threw` with unawaited steps (T20).
test('parallel waits for every branch before rethrowing', async () => {
  const plan = (all: string) => `import { StepError, cmd, parallel, workflow } from 'expedition';
export default workflow({ goal: 'g', async run() {
  return ${all}(cmd('fast-fail', 'false'), cmd('slow', 'true'))
    .catch((e) => (e instanceof StepError ? e.key : String(e)));
} });`;
  const answer = (c: Call, reply: (r: ExpeditionResult) => void) =>
    c.key === 'fast-fail'
      ? reply({ t: 'failed', out: { summary: '', files: [] }, ref: { id: c.key }, why: 'exit 1' })
      : setTimeout(() => reply(passed(c.key)), 200);
  const good = await drive(plan('parallel'), answer);
  assert.deepEqual(good.last, { t: 'end', result: { out: 'fast-fail', ref: { id: 'workflow' } } });
  assert.ok(good.log.includes('reply slow'));
  const bad = await drive(plan('((...p) => Promise.all(p))'), answer);
  assert.equal(bad.last.t, 'error');
  assert.match((bad.last as { why: string }).why, /unawaited/);
});

test('pipeline streams each item to its next stage without a barrier; a StepError drops only its item', async () => {
  const held: Array<() => void> = [];
  const { log, last } = await drive(
    `import { agent, cmd, pipeline, workflow } from 'expedition';
const by = 'claude:claude-haiku-5-5:low';
export default workflow({ goal: 'g', async run() {
  const out = await pipeline(['x', 'y', 'z'],
    (i) => agent('s1/' + i, { by, brief: i }),
    (prev, i) => cmd('s2/' + i, 'echo ' + i, { on: prev }));
  return out.map((h) => h?.ref.id ?? 'dropped');
} });`,
    (c, reply) => {
      if (c.key === 's1/y') held.push(() => reply(passed(c.key)));
      else if (c.key === 's1/z') reply({ t: 'errored', why: 'boom' });
      else reply(passed(c.key));
      // y's first stage is released only once x has reached its second stage.
      if (c.key === 's2/x') for (const release of held.splice(0)) release();
    }
  );
  assert.ok(log.indexOf('call s2/x') < log.indexOf('reply s1/y'), log.join(', '));
  assert.deepEqual(last, {
    t: 'end',
    result: { out: ['s2/x', 's2/y', 'dropped'], ref: { id: 'workflow' } },
  });
});

test('determinism guard refuses clock and randomness reads but keeps explicit dates', async () => {
  const dir = scratch();
  for (const [expr, name] of [
    ['Math.random()', 'Math.random'],
    ['Date.now()', 'Date.now'],
    ['new Date()', 'new Date()'],
    ['Date()', 'Date()'],
    ['crypto.randomUUID()', 'crypto.randomUUID'],
    ['crypto.getRandomValues(new Uint8Array(4))', 'crypto.getRandomValues'],
  ]) {
    const file = writePlan(
      dir,
      `import { workflow } from 'expedition';\nconst v = ${expr};\nexport default workflow({ goal: 'g', async run() { return v; } });`
    );
    await assert.rejects(
      gates(file, undefined, undefined, { strict: false, repo: dir }),
      new RegExp(`${name.replace(/[.()]/g, '\\$&')} is nondeterministic`)
    );
  }
  const { last } = await drive(
    `import { workflow } from 'expedition';
export default workflow({ goal: 'g', async run() {
  return [new Date(0).toISOString(), Date.UTC(2026, 0, 1), Date.parse('2026-01-01T00:00:00Z'),
    new Date('2026-01-01T00:00:00Z').getTime(), new Date(0) instanceof Date];
} });`,
    () => assert.fail('no calls')
  );
  assert.deepEqual(last, {
    t: 'end',
    result: {
      out: ['1970-01-01T00:00:00.000Z', 1767225600000, 1767225600000, 1767225600000, true],
      ref: { id: 'workflow' },
    },
  });
});

test('flat calls outside workflow run() fail clearly', async () => {
  await assert.rejects(agent('k', { by: 'claude:x', brief: 'b' }), /inside workflow/);
  await assert.rejects(ask('q'), /inside workflow/);
});

test('a typed workflow passes tsc in strict gates', async () => {
  const repo = scratch();
  fs.writeFileSync(path.join(repo, 'AGENTS.md'), 'rules');
  const file = writePlan(
    scratch(),
    `import { agent, cmd, file, parallel, pipeline, workflow } from 'expedition';
import { z } from 'zod';
const coder = 'codex:gpt-6.2-sol:low';
export default workflow({
  goal: 'split',
  leader: 'buddy:lead',
  budget: { usd: 40, hours: 6 },
  contextFiles: ['AGENTS.md'],
  reflect: { by: 'claude:claude-haiku-5-5:low', every: 10 },
  async run() {
    const seams = await agent('survey', {
      by: coder, reads: ['crates/core/'], brief: 'List seams.',
      returns: z.object({ seams: z.array(z.string()) }),
    });
    const landed = await pipeline(seams.out.seams,
      (s) => agent('code/' + s, { by: coder, mode: 'code-only', brief: file('briefs/' + s + '.md'), reads: [seams], retries: 2 }),
      (code, s) => agent('verify/' + s, { by: coder, mode: 'verify', on: code, brief: 'Fix.', judge: { check: 'cargo test' } }));
    const good = landed.filter((h) => h !== undefined);
    const ok = await parallel(cmd('test', 'cargo test', { locks: ['build'] }), cmd.try('lint', 'cargo clippy'));
    return { out: [good.length, ok[1].t], ref: ok[0].ref };
  },
});`
  );
  const g = await gates(file, undefined, undefined, { repo, runFolder: path.join(repo, '.run') });
  assert.equal(g.contract.leader, 'buddy:lead');
  assert.equal(g.contract.reflect?.every, 10);
  assert.deepEqual(
    g.calls.map((c) => c.key),
    ['survey']
  );
  assert.deepEqual(Object.keys(g.pins ?? {}), ['AGENTS.md']);
  fs.writeFileSync(file, fs.readFileSync(file, 'utf8').replace("mode: 'verify'", "mode: 'bogus'"));
  await assert.rejects(gates(file, undefined, undefined, { repo }), /plan\.expedition\.ts.*bogus/);
});
