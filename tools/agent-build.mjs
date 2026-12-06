import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// Vendored from nbardy/agent-build at 11eb91315c44aaf34add309943b4f176e266f4b8.
const bundled = fileURLToPath(new URL('../vendor/agent-build/agent-build', import.meta.url));

export function ensureAgentBuild({
  home = os.homedir(),
  searchPath = process.env.PATH ?? '',
} = {}) {
  const bin = path.join(home, '.local', 'bin');
  const target = path.join(bin, 'agent-build');
  for (const dir of [bin, ...searchPath.split(path.delimiter).filter(path.isAbsolute)]) {
    const candidate = path.join(dir, 'agent-build');
    if (!fs.lstatSync(candidate, { throwIfNoEntry: false })) continue;
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (!fs.statSync(candidate).isFile()) throw new Error('expected an executable file');
      return candidate;
    } catch (error) {
      if (candidate === target)
        throw new Error(`Repair host scheduler at ${target}: ${error.message}`);
      if (!['ENOENT', 'EACCES', 'ENOTDIR'].includes(error.code) && error.code) throw error;
    }
  }
  fs.mkdirSync(bin, { recursive: true });
  const temporary = fs.mkdtempSync(path.join(bin, '.agent-build-'));
  try {
    const staged = path.join(temporary, 'agent-build');
    fs.copyFileSync(bundled, staged);
    fs.chmodSync(staged, 0o755);
    // Publish complete bytes once. Another installer or host policy wrapper wins the race.
    try {
      fs.linkSync(staged, target);
    } catch (error) {
      if (error.code !== 'EEXIST') throw error;
      fs.accessSync(target, fs.constants.X_OK);
      if (!fs.statSync(target).isFile()) throw new Error(`Expected executable file at ${target}`);
    }
  } finally {
    fs.rmSync(temporary, { recursive: true, force: true });
  }
  return target;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  ensureAgentBuild();
}
