#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const srcCli = path.join(root, 'server/src/expedition/cli.ts');
const args = process.argv.slice(2);
// Always run the source: a leftover gitignored server/dist silently shadowed source edits (it was
// last built before the Rust cutover and ran an older engine).
const r = spawnSync(
  process.execPath,
  ['--import', pathToFileURL(createRequire(import.meta.url).resolve('tsx')).href, srcCli, ...args],
  { stdio: 'inherit' }
);
process.exit(r.status ?? 1);
