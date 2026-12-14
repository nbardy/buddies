import assert from 'node:assert/strict';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { serverEnv } from '../src/main/server-env';

// Regression (2026-10-05): the copied-store gate (crates/unleashd-server/src/config.rs) disables
// Buddy execution whenever a store path is not the home default, and the app's stores live in
// Application Support. Verify the desktop env sets UNLEASHD_BUDDY_EXECUTION=1 explicitly.
test('the desktop server env runs Buddies on the app-owned stores', () => {
  const home = path.join(
    os.tmpdir(),
    'desktop-env-home',
    'Library',
    'Application Support',
    'Buddies'
  );
  const env = serverEnv({
    inherited: { HOME: os.homedir() },
    nodeBin: '/Applications/Buddies.app/Contents/Resources/app/payload/node/bin',
    loginPath: '/usr/bin:/bin',
    port: 4567,
    dataDir: path.join(home, 'agent-viewer'),
    buddiesHome: path.join(home, 'buddies'),
  });
  assert.equal(env.UNLEASHD_BUDDY_EXECUTION, '1');
  // The Rust server reads HOST (main.rs); UNLEASHD_HOST was the Node server's and is ignored.
  assert.equal(env.HOST, '127.0.0.1');
  assert.equal(env.UNLEASHD_DATA_DIR, path.join(home, 'agent-viewer'));
  assert.equal(env.BUDDIES_HOME, path.join(home, 'buddies'));
});

test('managed desktop environment points upstream at source and keeps the stores separate', () => {
  const env = serverEnv({
    inherited: {},
    nodeBin: '/app/node/bin',
    loginPath: '/usr/bin:/bin',
    port: 1234,
    dataDir: '/app-home/agent-viewer',
    buddiesHome: '/app-home/buddies',
    managed: { home: '/app-home', bundle: '/app', source: '/app-home/source' },
  });
  assert.equal(env.UNLEASHD_CHECKOUT_ROOT, '/app-home/source');
  assert.equal(env.BUDDIES_DESKTOP_PUBLISH, '/app/tools/desktop-source.mjs');
  assert.equal(env.BUDDIES_MANAGED_HOME, '/app-home');
  assert.equal(env.PATH, '/app/node/bin:/app-home/toolchain/node_modules/.bin:/usr/bin:/bin');
  assert.equal(env.UNLEASHD_BUDDIES_DB, '/app-home/buddies/buddies-v3.sqlite');
});
