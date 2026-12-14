#!/usr/bin/env node
// Writes `<file>.br` and `<file>.gz` beside every text asset in a built client (default
// client/dist), which the Rust server serves as-is for a client that accepts them
// (crates/unleashd-server/src/http_core.rs). Brotli at quality 11 once at build time costs
// nothing per request; the server's CompressionLayer would gzip every asset on every request.
// Skips files under 1 KiB and any result that is not smaller than the original.
//
// Two callers: `pnpm --dir client build` (CLI, below) and the dev runtime's client build
// (tools/client-build.mjs), which is what the live install serves. Until the review of
// finish/perf only the CLI ran it, so the live runtime never shipped a `.br` file.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import zlib from 'node:zlib';

const brotli = promisify(zlib.brotliCompress);
const gzip = promisify(zlib.gzip);
const TEXT = /\.(js|mjs|css|html|svg|json|webmanifest|txt|map)$/;

function* walk(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) yield* walk(file);
    else if (TEXT.test(entry.name)) yield file;
  }
}

/** Compress every text asset under `root` (async zlib: the work runs off the event loop). */
export async function precompressDirectory(root) {
  let files = 0;
  let raw = 0;
  let brotliBytes = 0;
  for (const file of walk(root)) {
    const bytes = await fs.promises.readFile(file);
    if (bytes.length < 1024) continue;
    const [br, gz] = await Promise.all([
      brotli(bytes, {
        params: {
          [zlib.constants.BROTLI_PARAM_QUALITY]: 11,
          [zlib.constants.BROTLI_PARAM_SIZE_HINT]: bytes.length,
        },
      }),
      gzip(bytes, { level: 9 }),
    ]);
    for (const [ext, out] of [
      ['.br', br],
      ['.gz', gz],
    ]) {
      if (out.length < bytes.length) await fs.promises.writeFile(file + ext, out);
      else await fs.promises.rm(file + ext, { force: true });
    }
    files += 1;
    raw += bytes.length;
    brotliBytes += br.length;
  }
  return { files, raw, brotli: brotliBytes };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const root = path.resolve(
    process.argv[2] ?? path.join(path.dirname(fileURLToPath(import.meta.url)), '../client/dist')
  );
  const { files, raw, brotli: br } = await precompressDirectory(root);
  console.log(`precompressed ${files} files: ${raw} -> ${br} bytes brotli`);
}
