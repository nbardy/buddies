import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { ensureAgentBuild } from './agent-build.mjs';

test('install on a fresh home and preserve local policy on reinstall', (t) => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'scheduler-install-'));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  const options = { home, searchPath: '' };
  const target = ensureAgentBuild(options);
  assert.equal(target, path.join(home, '.local/bin/agent-build'));
  fs.accessSync(target, fs.constants.X_OK);
  assert.deepEqual(
    fs.readFileSync(target),
    fs.readFileSync(new URL('../vendor/agent-build/agent-build', import.meta.url))
  );
  fs.writeFileSync(target, '# host policy');
  assert.equal(ensureAgentBuild(options), target);
  assert.equal(fs.readFileSync(target, 'utf8'), '# host policy');
  fs.chmodSync(target, 0o600);
  assert.throws(() => ensureAgentBuild(options), /EACCES/);
});
