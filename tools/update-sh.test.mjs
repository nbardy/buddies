import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  utimesSync,
  writeFileSync,
} from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const updater = path.resolve(path.dirname(fileURLToPath(import.meta.url)), 'autostart/update.sh');

// 2026-12-15: a tracked generated file (crates/unleashd-buddies/index.d.ts) rewritten by a build
// blocked the fast-forward for hours and nobody saw it. Generated files are now refreshed by the
// updater (the edited copy is kept); anyone's real edit still blocks, loudly, and is never touched.
function fixture(t) {
  const root = mkdtempSync(path.join(os.tmpdir(), 'update-sh-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const env = {
    ...process.env,
    HOME: path.join(root, 'home'),
    GIT_AUTHOR_NAME: 't',
    GIT_AUTHOR_EMAIL: 't@t',
    GIT_COMMITTER_NAME: 't',
    GIT_COMMITTER_EMAIL: 't@t',
    BUDDIES_UPDATE_NO_NOTIFY: '1',
    PATH: `${path.join(root, 'bin')}:${process.env.PATH}`,
  };
  // Never the real ones: the updater would restart this machine's live service.
  const fake = (name, body) => {
    mkdirSync(path.join(root, 'bin'), { recursive: true });
    writeFileSync(path.join(root, 'bin', name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
  };
  fake('launchctl', 'exit 1');
  fake('pnpm', 'exit 1');
  const git = (cwd, ...args) => execFileSync('git', args, { cwd, env, encoding: 'utf8' });
  const origin = path.join(root, 'origin.git');
  const work = path.join(root, 'work');
  const live = path.join(root, 'live');
  git(root, 'init', '-q', '--bare', '-b', 'main', origin);
  git(root, 'clone', '-q', origin, work);
  const put = (dir, file, text) => {
    mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
    writeFileSync(path.join(dir, file), text);
  };
  put(work, 'shared/src/generated/wire.ts', 'v1\n');
  put(work, 'crates/Cargo.lock', 'v1\n');
  put(work, 'src/app.ts', 'v1\n');
  git(work, 'add', '.');
  git(work, 'commit', '-qm', 'one');
  git(work, 'push', '-q', 'origin', 'main');
  git(root, 'clone', '-q', origin, live);
  mkdirSync(path.join(live, 'tools/autostart'), { recursive: true });
  copyFileSync(updater, path.join(live, 'tools/autostart/update.sh'));
  const release = (file, text) => {
    put(work, file, text);
    git(work, 'add', file);
    git(work, 'commit', '-qm', `edit ${file}`);
    git(work, 'push', '-q', 'origin', 'main');
  };
  const run = () => {
    const r = spawnSync('bash', [path.join(live, 'tools/autostart/update.sh')], { cwd: live, env });
    assert.equal(r.status, 0);
    return readFileSync(path.join(env.HOME, 'Library/Logs/buddies/update.log'), 'utf8');
  };
  const blockedFile = path.join(env.HOME, 'Library/Logs/buddies/update-blocked.txt');
  return { fake, origin, live, put, release, run, git, blockedFile, home: env.HOME };
}

test('an edited generated file does not block the update; the edit is kept aside', (t) => {
  const f = fixture(t);
  f.put(f.live, 'shared/src/generated/wire.ts', 'rebuilt locally\n');
  f.release('shared/src/generated/wire.ts', 'v2\n');
  const log = f.run();
  assert.match(log, /updated /);
  assert.equal(readFileSync(path.join(f.live, 'shared/src/generated/wire.ts'), 'utf8'), 'v2\n');
  assert.equal(existsSync(f.blockedFile), false);
  const kept = execFileSync(
    'find',
    [path.join(f.home, 'Library/Logs/buddies/discarded'), '-name', 'wire.ts'],
    { encoding: 'utf8' }
  ).trim();
  assert.equal(readFileSync(kept, 'utf8'), 'rebuilt locally\n');
});

test("someone's real edit blocks loudly, stays untouched, and clears once resolved", (t) => {
  const f = fixture(t);
  f.put(f.live, 'src/app.ts', 'my work\n');
  f.release('src/app.ts', 'v2\n');
  const before = f.git(f.live, 'rev-parse', 'HEAD');
  assert.match(f.run(), /BLOCKED: .*src\/app\.ts/);
  assert.match(readFileSync(f.blockedFile, 'utf8'), /src\/app\.ts/);
  assert.equal(readFileSync(path.join(f.live, 'src/app.ts'), 'utf8'), 'my work\n');
  assert.equal(f.git(f.live, 'rev-parse', 'HEAD'), before);
  f.git(f.live, 'checkout', 'src/app.ts'); // the owner resolves it
  assert.match(f.run(), /updated /);
  assert.equal(existsSync(f.blockedFile), false);
});

test('a blocking edit keeps the generated files that go with it', (t) => {
  const f = fixture(t);
  f.put(f.live, 'src/app.ts', 'my work\n');
  f.put(f.live, 'shared/src/generated/wire.ts', 'generated from my work\n');
  f.release('src/app.ts', 'v2\n');
  f.release('shared/src/generated/wire.ts', 'v2\n');
  assert.match(f.run(), /BLOCKED: .*src\/app\.ts/);
  assert.equal(
    readFileSync(path.join(f.live, 'shared/src/generated/wire.ts'), 'utf8'),
    'generated from my work\n'
  );
});

test('an untracked file blocks by name; an untracked generated one does not block', (t) => {
  const f = fixture(t);
  f.put(f.live, 'shared/src/generated/new.ts', 'built here\n');
  f.release('shared/src/generated/new.ts', 'v1\n');
  assert.match(f.run(), /updated /);
  f.put(f.live, 'notes.md', 'mine\n');
  f.release('notes.md', 'theirs\n');
  f.run();
  assert.match(readFileSync(f.blockedFile, 'utf8'), /notes\.md/);
  assert.equal(readFileSync(path.join(f.live, 'notes.md'), 'utf8'), 'mine\n');
});

test('one cause is one report: new commits upstream neither re-notify nor reset "since"', (t) => {
  const f = fixture(t);
  f.put(f.live, 'src/app.ts', 'my work\n');
  f.release('src/app.ts', 'v2\n');
  f.run();
  writeFileSync(
    f.blockedFile,
    readFileSync(f.blockedFile, 'utf8').replace(/^.*/, '2026-01-01T00:00:00Z')
  );
  const first = readFileSync(f.blockedFile, 'utf8');
  f.release('src/app.ts', 'v3\n');
  f.run();
  assert.equal(readFileSync(f.blockedFile, 'utf8'), first);
});

test('a failed fetch is quiet for a day, then reports the updater as blocked', (t) => {
  const f = fixture(t);
  f.run();
  rmSync(f.origin, { recursive: true });
  f.run();
  assert.equal(existsSync(f.blockedFile), false);
  const longAgo = new Date(Date.now() - 25 * 3_600_000);
  utimesSync(path.join(f.home, 'Library/Logs/buddies/update-fetched'), longAgo, longAgo);
  f.run();
  assert.match(readFileSync(f.blockedFile, 'utf8'), /fetch origin main has failed/);
});

// Dependencies half applied: the code moved, the install failed, and the next run (nothing to merge)
// used to clear the report.
test('a failed install is reported and retried until it succeeds', (t) => {
  const f = fixture(t);
  f.release('package.json', '{}\n');
  assert.match(f.run(), /updated [\s\S]*BLOCKED: .*pnpm install failed/);
  f.run();
  assert.match(readFileSync(f.blockedFile, 'utf8'), /pnpm install failed/);
  f.fake('pnpm', 'exit 0');
  assert.match(f.run(), /dependencies installed/);
  assert.equal(existsSync(f.blockedFile), false);
});
