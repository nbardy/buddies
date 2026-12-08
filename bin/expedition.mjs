#!/usr/bin/env node
// The standalone expedition CLI: the built runner when the package was built (its dist carries
// child.mjs, which tsc does not emit; T21), else the TypeScript source through tsx.
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const server = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'server');
const args = process.argv.slice(2);
if (existsSync(path.join(server, 'dist/expedition/child.mjs'))) {
  const { cli } = await import(pathToFileURL(path.join(server, 'dist/expedition/cli.js')).href);
  await cli(args);
} else {
  const tsx = createRequire(path.join(server, 'package.json')).resolve('tsx/cli');
  const child = spawn(
    process.execPath,
    [tsx, path.join(server, 'src/expedition/cli.ts'), ...args],
    { stdio: 'inherit' }
  );
  // Ctrl-C reaches the child through the terminal; a SIGTERM sent to this pid is passed on.
  process.on('SIGINT', () => {});
  process.on('SIGTERM', () => child.kill('SIGTERM'));
  child.on('exit', (code, signal) => process.exit(code ?? (signal ? 1 : 0)));
}
