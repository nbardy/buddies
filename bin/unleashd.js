#!/usr/bin/env node
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const releaseBin = path.join(root, 'crates', 'target', 'release', 'unleashd-server');
const debugBin = path.join(root, 'crates', 'target', 'debug', 'unleashd-server');
const binary = fs.existsSync(releaseBin) ? releaseBin : debugBin;
if (!fs.existsSync(binary)) {
  console.error('unleashd-server binary not found. Run `node tools/ensure-rust-server.mjs` first.');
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
