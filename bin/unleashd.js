#!/usr/bin/env node
// `pnpm start` / the `unleashd` and `buddies` commands: run the native Rust server on the built
// client. In a checkout the release binary is rebuilt when any crate source is newer than it
// (tools/ensure-rust-server.mjs); `pnpm start` ran whatever release binary existed, so after a
// Rust fix it served the old code until someone remembered to rebuild (2026-12-14). A package
// install has no crates/ and uses the binary it ships.
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');

async function main() {
  const { ensureRustServer } = await import(path.join(root, 'tools', 'ensure-rust-server.mjs'));
  const inCheckout = fs.existsSync(path.join(root, 'crates', 'Cargo.toml'));
  // A package ships the binary at the `files` path in package.json; never resolve it through
  // CARGO_TARGET_DIR there, or a user who exports it for their own Rust work gets "not found".
  const binary = inCheckout
    ? ensureRustServer(root, { release: true })
    : path.join(root, 'crates', 'target', 'release', 'unleashd-server');
  if (!fs.existsSync(binary)) {
    console.error(`unleashd-server binary not found at ${binary}. Run \`pnpm build\`.`);
    process.exit(1);
  }
  const clientDist = path.join(root, 'client', 'dist');
  const args = process.argv.slice(2);
  if (!args.includes('--client-dist') && fs.existsSync(clientDist)) {
    args.push('--client-dist', clientDist);
  }
  const child = spawn(binary, args, { stdio: 'inherit', env: process.env });
  child.on('exit', (code, signal) => {
    if (signal) process.kill(process.pid, signal);
    process.exit(code ?? 0);
  });
}

main().catch((error) => {
  console.error(error.message);
  process.exit(1);
});
