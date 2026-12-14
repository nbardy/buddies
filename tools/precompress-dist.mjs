#!/usr/bin/env node
// Writes `<file>.br` and `<file>.gz` beside every text asset in a built client (default
// client/dist), which the Rust server serves as-is for a client that accepts them
// (crates/unleashd-server/src/http_core.rs). Brotli at quality 11 once at build time costs
// nothing per request; the server's CompressionLayer would gzip every asset on every request.
// Skips files under 1 KiB and any result that is not smaller than the original.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';

const root = path.resolve(
  process.argv[2] ?? path.join(path.dirname(fileURLToPath(import.meta.url)), '../client/dist')
);
const TEXT = /\.(js|mjs|css|html|svg|json|webmanifest|txt|map)$/;

function* walk(dir) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) yield* walk(file);
    else if (TEXT.test(entry.name)) yield file;
  }
}

let files = 0;
let raw = 0;
let brotli = 0;
for (const file of walk(root)) {
  const bytes = fs.readFileSync(file);
  if (bytes.length < 1024) continue;
  const br = zlib.brotliCompressSync(bytes, {
    params: {
      [zlib.constants.BROTLI_PARAM_QUALITY]: 11,
      [zlib.constants.BROTLI_PARAM_SIZE_HINT]: bytes.length,
    },
  });
  const gz = zlib.gzipSync(bytes, { level: 9 });
  for (const [ext, out] of [
    ['.br', br],
    ['.gz', gz],
  ]) {
    if (out.length < bytes.length) fs.writeFileSync(file + ext, out);
    else fs.rmSync(file + ext, { force: true });
  }
  files += 1;
  raw += bytes.length;
  brotli += br.length;
}
console.log(`precompressed ${files} files: ${raw} -> ${brotli} bytes brotli`);
