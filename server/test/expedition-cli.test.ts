import assert from 'node:assert/strict';
import { type ChildProcess, execFile, execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { after, test } from 'node:test';
import { pathToFileURL } from 'node:url';
import type { ExpeditionView } from '@unleashd/shared';

// The standalone CLI end to end, with command steps only: no agent, no server, no spend.
// Bugs caught: a second process appending to a run's log (every command but the runner goes through
// the inbox); a detach that kills or forgets the run; a resume that re-runs a settled step; `status`
// that needs the runner; stop that leaves the run's base checkout behind.
const server = path.resolve(__dirname, '..');
const loader = pathToFileURL(path.join(server, 'node_modules/tsx/dist/loader.mjs')).href;
const CLI = path.join(server, 'src/expedition/cli.ts');
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'expedition-cli-'));
const repo = path.join(root, 'repo'),
  home = path.join(root, 'home'),
  fake = path.join(root, 'fake');
for (const dir of [repo, home, fake]) fs.mkdirSync(dir, { recursive: true });
const env = {
  ...process.env,
  EXPEDITION_HOME: home,
  EXPEDITION_LOCK_DIR: path.join(root, 'locks'),
  EXPEDITION_QOS: 'off',
  // The runner holds steps while the machine is under memory pressure; a test must not wait on it.
  EXPEDITION_POLITENESS: 'off',
};
const git = (...args: string[]) => execFileSync('git', args, { cwd: repo, encoding: 'utf8' });
git('init', '-q', '-b', 'main');
git('config', 'user.name', 'Test');
git('config', 'user.email', 'test@example.invalid');
// Each script records that it ran; `slow` waits for a go file.
const script = (name: string, wait = false) =>
  `const fs=require('node:fs');fs.appendFileSync(${JSON.stringify(path.join(fake, 'count'))},'${name}\\n');` +
  (wait
    ? `const t=setInterval(()=>{if(fs.existsSync(${JSON.stringify(path.join(fake, 'go'))})){clearInterval(t);console.log('${name}')}},20);`
    : `console.log('${name}');`);
for (const name of ['first', 'one', 'two'])
  fs.writeFileSync(path.join(repo, `${name}.cjs`), script(name));
fs.writeFileSync(path.join(repo, 'slow.cjs'), script('slow', true));
git('add', '.');
git('commit', '-qm', 'base');

const plan = (name: string, body: string) => {
  const file = path.join(root, `${name}.workflow.ts`);
  fs.writeFileSync(
    file,
    `import { ask, cmd, workflow } from 'expedition';
export default workflow({ goal: '${name}', budget: { usd: 1, hours: 1 }, async run() { ${body} } });
`
  );
  return file;
};
const count = (name: string) =>
  fs.existsSync(path.join(fake, 'count'))
    ? fs
        .readFileSync(path.join(fake, 'count'), 'utf8')
        .split('\n')
        .filter((l) => l === name).length
    : 0;

const cli = (...args: string[]) =>
  new Promise<{ code: number; out: string; err: string }>((resolve) =>
    execFile(
      process.execPath,
      ['--import', loader, CLI, ...args],
      { cwd: repo, env, timeout: 120000 },
      (error, out, err) => resolve({ code: error ? Number(error.code ?? 1) : 0, out, err })
    )
  );
const runners: ChildProcess[] = [];
function runner(...args: string[]) {
  const child = spawn(process.execPath, ['--import', loader, CLI, ...args], {
    cwd: repo,
    env,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  runners.push(child);
  let out = '';
  child.stdout!.on('data', (b) => (out += b));
  child.stderr!.on('data', (b) => (out += b));
  const exited = new Promise<number>((resolve) => child.on('exit', (code) => resolve(code ?? -1)));
  return { child, exited, out: () => out };
}
async function view(id: string): Promise<ExpeditionView> {
  const r = await cli('status', id, '--json');
  assert.equal(r.code, 0, r.err);
  return (JSON.parse(r.out) as { view: ExpeditionView }).view;
}
async function eventually(check: () => Promise<unknown>, why: string, logs = () => '') {
  const end = Date.now() + 90000;
  while (Date.now() < end) {
    if (await check().catch(() => false)) return;
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.fail(`${why}\n${logs()}`);
}
const worktrees = () => git('worktree', 'list').trim().split('\n').length;
after(() => {
  for (const c of runners) c.kill('SIGKILL');
  fs.rmSync(root, { recursive: true, force: true });
});

test('run, detach, resume, answer and abort through the inbox; status reads files', {
  timeout: 240000,
}, async () => {
  const file = plan(
    'detach',
    `const a = await cmd('first', 'node first.cjs');
     await ask('Name?');
     const s = await cmd.try('slow', 'node slow.cjs');
     if (s.t !== 'cancelled') throw new Error('slow was not cancelled: ' + s.t);
     return a;`
  );
  const a = runner('run', file, '--id', 't1');
  await eventually(async () => (await view('t1')).questions.length === 1, 'question asked', a.out);
  assert.equal(count('first'), 1);
  a.child.kill('SIGINT');
  assert.equal(await a.exited, 0, a.out());
  assert.match(a.out(), /Detached from t1[\s\S]*expedition run --id t1/);
  assert.equal((await view('t1')).status, 'running', 'status works with no runner');

  const b = runner('run', '--id', 't1');
  await eventually(
    async () => (await view('t1')).questions.length === 1,
    'question replayed',
    b.out
  );
  assert.equal(count('first'), 1, 'a settled step is not re-run on resume');
  const q = (await view('t1')).questions[0]!;
  const answered = await cli('answer', 't1', q.key, 'Nick');
  assert.equal(answered.code, 0, answered.err + answered.out);
  await eventually(async () => count('slow') === 1, 'slow started after the answer', b.out);
  const aborted = await cli('abort', 't1', 'slow', '--why', 'not needed');
  assert.equal(aborted.code, 0, aborted.err + aborted.out);
  assert.equal(await b.exited, 0, b.out());
  const v = await view('t1');
  assert.equal(v.status, 'met', b.out());
  assert.deepEqual(
    v.steps.map((s) => [s.key, s.state]),
    [
      ['first', 'passed'],
      ['slow', 'cancelled'],
    ]
  );
  const list = await cli('status');
  assert.match(list.out, /^t1\s+met/m);
});

test('a detached runner takes a rewrite from the inbox; stop releases the run', {
  timeout: 240000,
}, async () => {
  const v1 = plan('rewrite', `await cmd('one', 'node one.cjs'); await ask('Wait?'); return 1;`);
  const started = await cli('run', v1, '--id', 't2', '--detach');
  assert.equal(started.code, 0, started.err + started.out);
  assert.match(started.out, /t2 is running in the background/);
  await eventually(async () => (await view('t2')).questions.length === 1, 'v1 waits');
  const v2 = plan(
    'rewrite2',
    `await cmd('one', 'node one.cjs'); await cmd('two', 'node two.cjs'); return 2;`
  );
  const rewritten = await cli('rewrite', 't2', v2, '--why', 'skip the question');
  assert.equal(rewritten.code, 0, rewritten.err + rewritten.out);
  await eventually(async () => (await view('t2')).status === 'met', 'v2 finished');
  const done = await view('t2');
  assert.deepEqual(done.versions, [1, 2]);
  assert.equal(count('one'), 1, 'the kept step is not re-run by the rewrite');
  assert.equal(count('two'), 1);

  const v3 = plan('stop', `await ask('Forever?'); return 3;`);
  assert.equal((await cli('run', v3, '--id', 't3', '--detach')).code, 0);
  await eventually(async () => (await view('t3')).questions.length === 1, 't3 waits');
  const stopped = await cli('stop', 't3', '--why', 'enough');
  assert.equal(stopped.code, 0, stopped.err + stopped.out);
  const s = await view('t3');
  assert.equal(s.status, 'stopped');
  assert.deepEqual(s.questions, []);
  assert.equal(worktrees(), 1, 'no checkout of the run is left behind');
  const again = await cli('answer', 't3', 'x', 'y');
  assert.notEqual(again.code, 0, 'a stopped run takes no answers');
});

// A fake claude: stream-json on stdout, the prompt on stdin. `WAIT` turns block on a go file.
const FAKE_CLAUDE = String.raw`#!/usr/bin/env node
const fs=require('node:fs'),path=require('node:path');
const fake=${JSON.stringify(fake)};
const say=o=>process.stdout.write(JSON.stringify(o)+'\n');
let prompt='';process.stdin.on('data',b=>prompt+=b);process.stdin.on('end',async()=>{
 fs.appendFileSync(path.join(fake,'spawns'),prompt.slice(0,12)+'\n');
 say({type:'system',subtype:'init',session_id:'fake-'+process.pid});
 say({type:'stream_event',event:{type:'content_block_delta',delta:{type:'text_delta',text:'thinking '}}});
 if(prompt.includes('WAIT'))await new Promise(r=>{const t=setInterval(()=>{if(fs.existsSync(path.join(fake,'turn-go'))){clearInterval(t);r()}},20)});
 const text=JSON.stringify({ok:prompt.slice(0,12)});
 say({type:'stream_event',event:{type:'content_block_delta',delta:{type:'text_delta',text}}});
 say({type:'assistant',message:{content:[],usage:{input_tokens:1000,output_tokens:20,cache_read_input_tokens:0,cache_creation_input_tokens:0}}});
 say({type:'result',subtype:'success',result:text});
});
`;

test('standalone turns: a second runner adopts a journaled turn; settled turns replay; cancel kills', {
  timeout: 120000,
}, async () => {
  const { createStandaloneDeps } = await import('../src/expedition/standalone-runner');
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin, { recursive: true });
  fs.writeFileSync(path.join(bin, 'claude'), FAKE_CLAUDE, { mode: 0o755 });
  const PATH = process.env.PATH;
  process.env.PATH = `${bin}${path.delimiter}${PATH}`;
  const spawns = () =>
    fs.existsSync(path.join(fake, 'spawns'))
      ? fs.readFileSync(path.join(fake, 'spawns'), 'utf8').trim().split('\n')
      : [];
  try {
    const folder = path.join(root, 'standalone');
    const request = (key: string, prompt: string) => ({
      key,
      provider: 'claude',
      model: 'claude-haiku-5-5',
      effort: 'low',
      cwd: repo,
      prompt,
      maxRuntimeMs: 60000,
      title: key,
    });
    const first = createStandaloneDeps(folder);
    const beats: number[] = [];
    void first.runTurn(request('adopt', 'WAIT adopt'), (b) => b.pid && beats.push(b.pid));
    await eventually(async () => spawns().length === 1, 'turn spawned');
    // The first runner is gone (detached or killed): a new one re-enters the same key.
    const second = createStandaloneDeps(folder);
    const adopted = second.runTurn(request('adopt', 'WAIT adopt'));
    fs.writeFileSync(path.join(fake, 'turn-go'), '');
    const outcome = await adopted;
    assert.equal(outcome.t, 'complete');
    assert.equal(outcome.t === 'complete' ? JSON.parse(outcome.text).ok : '', 'WAIT adopt');
    assert.equal(outcome.usage.t, 'reported');
    assert.equal(spawns().length, 1, 'adoption never spawns the turn again');
    assert.ok(beats.length > 0, 'beats carry the execution pid');
    const replay = await createStandaloneDeps(folder).runTurn(request('adopt', 'WAIT adopt'));
    assert.deepEqual(replay, outcome, 'a settled key returns its recorded outcome');
    assert.equal(spawns().length, 1);
    await assert.rejects(
      second.runTurn(request('adopt', 'something else')),
      /Different request for turn key/
    );

    fs.rmSync(path.join(fake, 'turn-go'));
    const running = second.runTurn(request('cancel', 'WAIT cancel'));
    await eventually(async () => spawns().length === 2, 'second turn spawned');
    await second.cancelTurn('cancel');
    assert.equal((await running).t, 'cancelled');

    await assert.rejects(second.resolve('buddy:lead'), /no Buddies.*claude:/);
    assert.deepEqual(await second.resolve('claude:claude-haiku-5-5:low'), {
      provider: 'claude',
      model: 'claude-haiku-5-5',
      effort: 'low',
    });
  } finally {
    process.env.PATH = PATH;
  }
});
