#!/usr/bin/env node
// The expedition runner is TypeScript and always runs from source: a leftover server/dist
// (no task builds it any more) silently shadowed source edits.
import { spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const srcCli = path.join(root, 'server/src/expedition/cli.ts');
const r = spawnSync(
  process.execPath,
  [
    '--import',
    pathToFileURL(createRequire(import.meta.url).resolve('tsx')).href,
    srcCli,
    ...process.argv.slice(2),
  ],
  { stdio: 'inherit' }
);
process.exit(r.status ?? 1);
