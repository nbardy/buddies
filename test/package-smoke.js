/**
 * Packaging smoke: the BUILT release `unleashd-server` and the built client boot on a first-time
 * data dir and serve the catalog, the client and a Buddies write + read. Run after `pnpm build`
 * (`pnpm test:package` does both).
 *
 * Why: the Rust tests run a debug binary and never the release one `pnpm start` and the desktop
 * app ship, nor the built client it serves. Until 2026-12-14 this checked `server/dist` (the
 * deleted Node server), so it could only fail on a clean checkout.
 */
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '..');

async function main() {
  const { rustServerBinary } = await import(path.join(ROOT, 'tools', 'ensure-rust-server.mjs'));
  const { smokeServer } = await import(path.join(ROOT, 'tools', 'lib', 'server-smoke.mjs'));
  const binary = rustServerBinary(ROOT, { release: true });
  const clientDist = path.join(ROOT, 'client', 'dist');
  if (!fs.existsSync(binary)) throw new Error(`${binary} missing: pnpm build`);
  if (!fs.existsSync(path.join(clientDist, 'index.html'))) throw new Error('client/dist missing');
  await smokeServer({ binary, clientDist, cwd: ROOT });
}

main().then(
  () => process.exit(0),
  (error) => {
    console.error(`package smoke failed: ${error.message}`);
    process.exit(1);
  }
);
