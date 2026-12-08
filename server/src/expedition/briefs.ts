import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import type { Call, FileRef } from './types';

// Files a plan names (a `file()` brief, `contextFiles`, `unkeyedContext`) are read by the host, never by
// the sandboxed child. Keyed files are pinned per plan version: their bytes go to <run>/blobs/<sha256>
// and the step key names the sha, so an edited .md takes effect on the next rewrite, never on a restart.

export const MAX_FILE_BYTES = 256 * 1024;

// A mode directive on a `file()` brief rides inside the brief object (`{ file, suffix }`), so it is
// hashed with the brief and the Call type needs no field a legacy call would have to omit.
type Brief = FileRef & { readonly sha?: string; readonly suffix?: string };

function read(repo: string, runFolder: string, filePath: string): Buffer {
  const target = path.resolve(repo, filePath);
  let real: string;
  try {
    real = fs.realpathSync(target);
  } catch {
    throw new Error(`Plan file ${filePath} does not exist at ${target}`);
  }
  // realpath both sides: a symlink in the repo must not reach outside it (and /tmp is /private/tmp).
  const inside = [repo, runFolder].some((root) => {
    let r: string;
    try {
      r = fs.realpathSync(root);
    } catch {
      return false;
    }
    const rel = path.relative(r, real);
    return (
      rel === '' || (!rel.startsWith(`..${path.sep}`) && rel !== '..' && !path.isAbsolute(rel))
    );
  });
  if (!inside)
    throw new Error(`Plan file ${filePath} resolves outside the repo and the run folder`);
  if (!fs.statSync(real).isFile()) throw new Error(`Plan file ${filePath} is not a file`);
  const bytes = fs.readFileSync(real);
  if (bytes.length > MAX_FILE_BYTES)
    throw new Error(
      `Plan file ${filePath} is ${bytes.length} bytes; the limit is ${MAX_FILE_BYTES}`
    );
  return bytes;
}

export function pinFile(
  repo: string,
  runFolder: string,
  filePath: string
): { path: string; sha: string; content: string } {
  const bytes = read(repo, runFolder, filePath);
  const sha = crypto.createHash('sha256').update(bytes).digest('hex');
  const dir = path.join(runFolder, 'blobs');
  const blob = path.join(dir, sha);
  if (!fs.existsSync(blob)) {
    fs.mkdirSync(dir, { recursive: true });
    const tmp = `${blob}.${process.pid}.${crypto.randomBytes(4).toString('hex')}.tmp`;
    fs.writeFileSync(tmp, bytes);
    fs.renameSync(tmp, blob);
  }
  return { path: filePath, sha, content: bytes.toString('utf8') };
}

export function readBlob(runFolder: string, sha: string): string {
  if (!/^[0-9a-f]{64}$/.test(sha)) throw new Error(`Not a blob sha: ${sha}`);
  return fs.readFileSync(path.join(runFolder, 'blobs', sha), 'utf8');
}

/** Every keyed path on a call: what gates pre-pins and what `resolveCall` asks `pin` for. */
export function collectFilePaths(call: Call): string[] {
  if (call.t !== 'agent') return [];
  return [...(typeof call.brief === 'object' ? [call.brief.file] : []), ...(call.context ?? [])];
}

// The step key is hash(resolveCall(call, pin)). On a legacy call (string brief, no context) it
// returns the SAME object, so every settled step's hash survives the upgrade (T1).
// Guard: expedition-author "resolveCall is the identity on legacy calls".
export function resolveCall(call: Call, pin: (filePath: string) => string): Call {
  if (call.t !== 'agent' || (typeof call.brief === 'string' && !call.context?.length)) return call;
  const brief = call.brief as Brief | string;
  return {
    ...call,
    // Spread keeps each key in its original position; only the values change.
    ...(typeof brief === 'object'
      ? {
          brief: {
            file: brief.file,
            sha: pin(brief.file),
            ...(brief.suffix ? { suffix: brief.suffix } : {}),
          } as FileRef,
        }
      : {}),
    ...(call.context?.length ? { context: call.context.map((p) => `${p}@${pin(p)}`) } : {}),
  };
}

/**
 * The prompt text for an unresolved call: the brief, then the context files in order (keyed ones
 * from their pinned blobs, unkeyed ones live from the repo). A path with no pin yet is pinned now.
 */
export function renderCallText(
  call: Exclude<Call, { t: 'question' }>,
  repo: string,
  runFolder: string,
  lookupPin: (filePath: string) => string | undefined
): { brief: string; context: Array<{ path: string; content: string }> } {
  if (call.t === 'command') return { brief: call.command, context: [] };
  const pinned = (p: string, sha?: string) => {
    const known = sha ?? lookupPin(p);
    return known ? readBlob(runFolder, known) : pinFile(repo, runFolder, p).content;
  };
  const b = call.brief as Brief | string;
  const brief =
    typeof b === 'string' ? b : `${pinned(b.file, b.sha)}${b.suffix ? `\n\n${b.suffix}` : ''}`;
  return {
    brief,
    context: [
      ...(call.context ?? []).map((p) => ({ path: p, content: pinned(p) })),
      ...(call.unkeyed ?? []).map((p) => ({
        path: p,
        content: read(repo, runFolder, p).toString('utf8'),
      })),
    ],
  };
}
