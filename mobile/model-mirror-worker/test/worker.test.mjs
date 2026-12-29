import assert from 'node:assert/strict';
import test from 'node:test';
import worker from '../src/index.ts';

function makeEnv(objects = new Map(), opts = {}) {
  const puts = [];
  const uploaded = opts.uploaded ?? new Date('2026-12-29T00:00:00.000Z');
  const bucket = {
    async head(key) {
      const entry = objects.get(key);
      if (!entry) return null;
      return {
        size: entry.bytes.byteLength,
        httpEtag: entry.etag ?? '"etag-v1"',
        uploaded: entry.uploaded ?? uploaded,
        httpMetadata: { contentType: entry.contentType ?? 'application/octet-stream' },
        customMetadata: entry.customMetadata,
      };
    },
    async get(key, options) {
      const entry = objects.get(key);
      if (!entry) return null;
      let start = 0;
      let end = entry.bytes.byteLength - 1;
      let rangeInfo;
      if (options?.range) {
        const header = options.range instanceof Headers ? options.range.get('range') : null;
        if (header) {
          const m = header.trim().match(/^bytes=(\d*)-(\d*)$/);
          if (!m) throw new Error('10039: The requested range is not satisfiable');
          const [, s, e] = m;
          if (!s && e) {
            const suf = Number(e);
            if (suf <= 0) throw new Error('10039: The requested range is not satisfiable');
            start = Math.max(0, entry.bytes.byteLength - suf);
            end = entry.bytes.byteLength - 1;
          } else {
            start = Number(s);
            end = e ? Math.min(Number(e), entry.bytes.byteLength - 1) : entry.bytes.byteLength - 1;
            if (start >= entry.bytes.byteLength || end < start) {
              throw new Error('10039: The requested range is not satisfiable');
            }
          }
          rangeInfo = { offset: start, length: end - start + 1 };
        } else if (typeof options.range.offset === 'number') {
          start = options.range.offset;
          end = start + (options.range.length ?? entry.bytes.byteLength - start) - 1;
          rangeInfo = { offset: start, length: end - start + 1 };
        }
      }
      const slice = entry.bytes.subarray(start, end + 1);
      return {
        size: entry.bytes.byteLength,
        range: rangeInfo,
        httpEtag: entry.etag ?? '"etag-v1"',
        uploaded: entry.uploaded ?? uploaded,
        httpMetadata: { contentType: entry.contentType ?? 'application/octet-stream' },
        customMetadata: entry.customMetadata,
        body: new ReadableStream({
          start(c) {
            c.enqueue(slice);
            c.close();
          },
        }),
        async json() {
          return JSON.parse(new TextDecoder().decode(entry.bytes));
        },
      };
    },
    async put(key, body, meta) {
      puts.push({ key, body, meta });
    },
  };
  const waitUntilPromises = [];
  const ctx = {
    waitUntil(p) {
      waitUntilPromises.push(p);
    },
  };
  return { env: { MODELS_BUCKET: bucket, ...opts.env }, ctx, puts, waitUntilPromises };
}

test('rejects disallowed repo, invalid path, malformed encoding, and POST', async () => {
  const { env, ctx } = makeEnv();
  const postResp = await worker.fetch(
    new Request('https://models.test/health', { method: 'POST' }),
    env,
    ctx
  );
  assert.equal(postResp.status, 405);

  const forbidden = await worker.fetch(
    new Request('https://models.test/evil/repo/resolve/main/file.bin'),
    env,
    ctx
  );
  assert.equal(forbidden.status, 403);

  const traversal = await worker.fetch(
    new Request(
      'https://models.test/FluidVoice-Labs/fluid-speech-pro-coreml/resolve/main/foo%5Cbar'
    ),
    env,
    ctx
  );
  assert.equal(traversal.status, 400);

  const encodedDotDot = await worker.fetch(
    new Request(
      'https://models.test/FluidVoice-Labs/fluid-speech-pro-coreml/resolve/main/a%2F..%2Fb'
    ),
    env,
    ctx
  );
  assert.equal(encodedDotDot.status, 400);

  const badPct = await worker.fetch(
    new Request(
      'https://models.test/FluidVoice-Labs/fluid-speech-pro-coreml/resolve/main/%E0%A4%A'
    ),
    env,
    ctx
  );
  assert.equal(badPct.status, 400);
});

test('handles R2 byte ranges, 416 on unsatisfiable/zero-suffix, and If-Range mismatch', async () => {
  const bytes = new TextEncoder().encode('0123456789ABCDEF');
  const objects = new Map([
    ['hf-files/FluidVoice-Labs/fluid-speech-pro-coreml/main/test.bin', { bytes, etag: '"abc-1"' }],
  ]);
  const { env, ctx } = makeEnv(objects);
  const url = 'https://models.test/FluidVoice-Labs/fluid-speech-pro-coreml/resolve/main/test.bin';

  const partial = await worker.fetch(
    new Request(url, { headers: { Range: 'bytes=2-5' } }),
    env,
    ctx
  );
  assert.equal(partial.status, 206);
  assert.equal(partial.headers.get('content-range'), 'bytes 2-5/16');
  assert.equal(await partial.text(), '2345');

  const suffix = await worker.fetch(new Request(url, { headers: { Range: 'bytes=-4' } }), env, ctx);
  assert.equal(suffix.status, 206);
  assert.equal(suffix.headers.get('content-range'), 'bytes 12-15/16');
  assert.equal(await suffix.text(), 'CDEF');

  const zeroSuffix = await worker.fetch(
    new Request(url, { headers: { Range: 'bytes=-0' } }),
    env,
    ctx
  );
  assert.equal(zeroSuffix.status, 416);
  assert.equal(zeroSuffix.headers.get('content-range'), 'bytes */16');

  const oob = await worker.fetch(new Request(url, { headers: { Range: 'bytes=999-' } }), env, ctx);
  assert.equal(oob.status, 416);
  assert.equal(oob.headers.get('content-range'), 'bytes */16');

  const mismatch = await worker.fetch(
    new Request(url, { headers: { Range: 'bytes=0-3', 'If-Range': '"stale-etag"' } }),
    env,
    ctx
  );
  assert.equal(mismatch.status, 200);
  assert.equal(await mismatch.text(), '0123456789ABCDEF');

  const weakMismatch = await worker.fetch(
    new Request(url, { headers: { Range: 'bytes=0-3', 'If-Range': 'W/"abc-1"' } }),
    env,
    ctx
  );
  assert.equal(weakMismatch.status, 200);

  const notMod = await worker.fetch(
    new Request(url, { headers: { 'If-None-Match': '"abc-1"' } }),
    env,
    ctx
  );
  assert.equal(notMod.status, 304);
});

test('stitches chunked >512 MiB objects cleanly for full GET, HEAD, cross-boundary Range, and 416', async () => {
  const part0 = new TextEncoder().encode('AAAAABBBBB');
  const part1 = new TextEncoder().encode('CCCCCDDDDD');
  const prefix =
    'hf-chunks/FluidVoice-Labs/fluid-speech-pro-coreml/main/Encoder.mlmodelc/weights/weight.bin';
  const manifest = {
    version: 1,
    sourceEtag: '"src-etag-1"',
    contentType: 'application/octet-stream',
    totalSize: 20,
    chunkSize: 10,
    parts: [
      { name: 'part-00', start: 0, end: 9, size: 10 },
      { name: 'part-01', start: 10, end: 19, size: 10 },
    ],
  };
  const objects = new Map([
    [`${prefix}/manifest.json`, { bytes: new TextEncoder().encode(JSON.stringify(manifest)) }],
    [`${prefix}/part-00`, { bytes: part0 }],
    [`${prefix}/part-01`, { bytes: part1 }],
  ]);
  const { env, ctx } = makeEnv(objects);
  const url =
    'https://models.test/FluidVoice-Labs/fluid-speech-pro-coreml/resolve/main/Encoder.mlmodelc/weights/weight.bin';

  const head = await worker.fetch(new Request(url, { method: 'HEAD' }), env, ctx);
  assert.equal(head.status, 200);
  assert.equal(head.headers.get('content-length'), '20');
  assert.equal(head.headers.get('etag'), '"src-etag-1"');
  assert.equal(head.headers.get('x-cache'), 'CHUNK-HIT');

  const full = await worker.fetch(new Request(url), env, ctx);
  assert.equal(full.status, 200);
  assert.equal(full.headers.get('content-length'), '20');
  assert.equal(await full.text(), 'AAAAABBBBBCCCCCDDDDD');

  const cross = await worker.fetch(
    new Request(url, { headers: { Range: 'bytes=7-13' } }),
    env,
    ctx
  );
  assert.equal(cross.status, 206);
  assert.equal(cross.headers.get('content-range'), 'bytes 7-13/20');
  assert.equal(cross.headers.get('content-length'), '7');
  assert.equal(await cross.text(), 'BBBCCCC');

  const badRange = await worker.fetch(
    new Request(url, { headers: { Range: 'bytes=25-30' } }),
    env,
    ctx
  );
  assert.equal(badRange.status, 416);
  assert.equal(badRange.headers.get('content-range'), 'bytes */20');
});

test('HEAD on tree listing uses R2 head without reading JSON body, and rewrites hf.co Link header', async () => {
  const tree = JSON.stringify([{ type: 'file', path: 'config.json', size: 10 }]);
  const objects = new Map([
    [
      'hf-tree/FluidVoice-Labs/fluid-speech-pro-coreml/main/__root____q__limit=1000&recursive=true.json',
      {
        bytes: new TextEncoder().encode(tree),
        contentType: 'application/json; charset=utf-8',
        customMetadata: { link: '<https://hf.co/api/models/x?cursor=2>; rel="next"' },
      },
    ],
  ]);
  const { env, ctx } = makeEnv(objects);
  const url =
    'https://models.test/api/models/FluidVoice-Labs/fluid-speech-pro-coreml/tree/main?recursive=true&limit=1000';

  const head = await worker.fetch(new Request(url, { method: 'HEAD' }), env, ctx);
  assert.equal(head.status, 200);
  assert.equal(head.headers.get('x-cache'), 'HIT');
  assert.equal(head.headers.get('content-length'), String(tree.length));

  const get = await worker.fetch(new Request(url), env, ctx);
  assert.equal(get.status, 200);
  assert.equal(get.headers.get('link'), '<https://models.test/api/models/x?cursor=2>; rel="next"');
  assert.equal(await get.text(), tree);
});
