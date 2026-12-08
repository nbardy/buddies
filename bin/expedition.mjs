#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const distCli = path.join(root, 'server/dist/expedition/cli.js');
const srcCli = path.join(root, 'server/src/expedition/cli.ts');
const args = process.argv.slice(2);
const r = fs.existsSync(distCli)
  ? spawnSync(process.execPath, [distCli, ...args], { stdio: 'inherit' })
  : spawnSync(
      process.execPath,
      [
        '--import',
        pathToFileURL(createRequire(import.meta.url).resolve('tsx')).href,
        srcCli,
        ...args,
      ],
      { stdio: 'inherit' }
    );
process.exit(r.status ?? 1);
