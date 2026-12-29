export interface Env {
  MODELS_BUCKET: R2Bucket;
  /** Optional R2 Custom Domain origin (e.g. "https://r2-models.nicholasbardy.com") for global edge caching. */
  CDN_ORIGIN?: string;
}

const UPSTREAM_ORIGIN = 'https://huggingface.co';
const MAX_STREAM_CACHE_BYTES = 50 * 1024 * 1024;
const COMMIT_SHA_RE = /^[0-9a-f]{40}$/i;
const SINGLE_RANGE_RE = /^bytes=(\d*)-(\d*)$/;

const ALLOWED_REPOS = new Set<string>([
  'FluidVoice-Labs/fluid-speech-pro-coreml',
  'FluidInference/kokoro-82m-coreml',
  'FluidInference/parakeet-ultra-coreml',
  'FluidInference/parakeet-tdt-0.6b-v3-coreml',
  'FluidInference/parakeet-redux-coreml',
  'FluidInference/parakeet-tdt-0.6b-v2-coreml',
  'FluidInference/pocket-tts-coreml',
]);

interface ChunkPart {
  name: string;
  start: number;
  end: number;
  size: number;
  etag?: string;
}

interface ChunkManifest {
  version: number;
  sourceEtag: string;
  contentType: string;
  totalSize: number;
  chunkSize: number;
  parts: ChunkPart[];
}

type ParsedByteRange =
  | { kind: 'none' }
  | { kind: 'invalid' }
  | { kind: 'range'; start?: number; end?: number; suffix?: number };

export function parseSingleByteRange(rangeHeader: string | null): ParsedByteRange {
  if (!rangeHeader) return { kind: 'none' };
  const trimmed = rangeHeader.trim();
  // RFC 9110: ignore unknown units and multi-range requests (serve 200 full body).
  if (!trimmed.startsWith('bytes=') || trimmed.includes(',')) {
    return { kind: 'none' };
  }
  const match = trimmed.match(SINGLE_RANGE_RE);
  if (!match) return { kind: 'invalid' };
  const [, startStr, endStr] = match;
  if (!startStr && !endStr) return { kind: 'invalid' };
  if (!startStr) {
    const suffix = Number(endStr);
    if (!Number.isSafeInteger(suffix) || suffix <= 0) return { kind: 'invalid' };
    return { kind: 'range', suffix };
  }
  const start = Number(startStr);
  if (!Number.isSafeInteger(start) || start < 0) return { kind: 'invalid' };
  if (!endStr) {
    return { kind: 'range', start };
  }
  const end = Number(endStr);
  if (!Number.isSafeInteger(end) || end < start) return { kind: 'invalid' };
  return { kind: 'range', start, end };
}

export function resolveByteRange(
  parsed: Extract<ParsedByteRange, { kind: 'range' }>,
  totalSize: number
): { start: number; end: number; length: number } | null {
  if (!Number.isSafeInteger(totalSize) || totalSize <= 0) return null;
  if (parsed.suffix !== undefined) {
    const length = Math.min(parsed.suffix, totalSize);
    if (length <= 0) return null;
    const start = totalSize - length;
    return { start, end: totalSize - 1, length };
  }
  const start = parsed.start ?? 0;
  if (start >= totalSize) return null;
  const end = parsed.end !== undefined ? Math.min(parsed.end, totalSize - 1) : totalSize - 1;
  if (end < start) return null;
  return { start, end, length: end - start + 1 };
}

function resolveR2RangeBounds(
  range: R2Range | undefined,
  totalSize: number
): { start: number; end: number; length: number } | null {
  if (!range || totalSize <= 0) return null;
  if ('suffix' in range && typeof range.suffix === 'number') {
    if (!Number.isFinite(range.suffix) || range.suffix <= 0) return null;
    const length = Math.min(range.suffix, totalSize);
    return { start: totalSize - length, end: totalSize - 1, length };
  }
  const offset = 'offset' in range && typeof range.offset === 'number' ? range.offset : 0;
  if (!Number.isFinite(offset) || offset < 0 || offset >= totalSize) return null;
  const maxAvailable = totalSize - offset;
  const length =
    'length' in range && typeof range.length === 'number'
      ? Math.min(range.length, maxAvailable)
      : maxAvailable;
  if (!Number.isFinite(length) || length <= 0) return null;
  return { start: offset, end: offset + length - 1, length };
}

function safeDecodeURIComponent(raw: string): string | null {
  try {
    return decodeURIComponent(raw);
  } catch {
    return null;
  }
}

function isSafePath(path: string): boolean {
  if (!path || path.startsWith('/') || path.includes('\\') || path.includes('\0')) {
    return false;
  }
  return path.split('/').every((seg) => seg.length > 0 && seg !== '.' && seg !== '..');
}

function isSafeRevision(rev: string): boolean {
  return /^[a-zA-Z0-9._-]+$/.test(rev) && rev !== '.' && rev !== '..';
}

function rewriteLinkHeader(link: string, workerOrigin: string): string {
  return link.replaceAll(UPSTREAM_ORIGIN, workerOrigin).replaceAll('https://hf.co', workerOrigin);
}

function encodeRFC3986(value: string): string {
  return encodeURIComponent(value).replace(
    /[!'()*]/g,
    (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`
  );
}

function normalizedQuerySuffix(searchParams: URLSearchParams): string {
  const entries = [...searchParams.entries()].sort(([ak, av], [bk, bv]) =>
    ak < bk ? -1 : ak > bk ? 1 : av < bv ? -1 : av > bv ? 1 : 0
  );
  if (entries.length === 0) return '';
  return `__q__${entries.map(([k, v]) => `${encodeRFC3986(k)}=${encodeRFC3986(v)}`).join('&')}`;
}

function etagMatches(ifNoneMatch: string | null, etag: string | undefined): boolean {
  if (!ifNoneMatch || !etag) return false;
  const trimmed = ifNoneMatch.trim();
  if (trimmed === '*') return true;
  const normalized = etag.replace(/^W\//, '').trim();
  return trimmed
    .split(',')
    .map((s) => s.trim().replace(/^W\//, ''))
    .includes(normalized);
}

function ifRangeMatches(
  ifRange: string | null,
  etag: string | undefined,
  lastModified: Date | undefined
): boolean {
  if (!ifRange) return true;
  const trimmed = ifRange.trim();
  // RFC 9110 §13.1.5: weak ETags never match If-Range.
  if (trimmed.startsWith('W/')) return false;
  if (trimmed.startsWith('"')) {
    return Boolean(etag && !etag.startsWith('W/') && trimmed === etag);
  }
  const dateMs = Date.parse(trimmed);
  if (!Number.isFinite(dateMs) || !lastModified) return false;
  return lastModified.getTime() <= dateMs;
}

function rangeNotSatisfiable(totalSize: number): Response {
  return new Response(null, {
    status: 416,
    headers: {
      'Accept-Ranges': 'bytes',
      'Content-Range': `bytes */${totalSize}`,
    },
  });
}

function encodeR2KeyPath(key: string): string {
  return key
    .split('/')
    .map((seg) => encodeURIComponent(seg))
    .join('/');
}

function cdnURLForKey(env: Env, key: string): string | null {
  const origin = env.CDN_ORIGIN?.trim().replace(/\/+$/, '');
  if (!origin) return null;
  return `${origin}/${encodeR2KeyPath(key)}`;
}

function isR2RangeError(err: unknown): boolean {
  const msg = String(err);
  return msg.includes('10039') || msg.toLowerCase().includes('range is not satisfiable');
}

function copyIfPresent(from: Headers, to: Headers, names: string[]): void {
  for (const name of names) {
    const value = from.get(name);
    if (value !== null) {
      to.set(name, value);
    }
  }
}

async function fetchChunkManifest(
  env: Env,
  manifestKey: string
): Promise<{ manifest: ChunkManifest; cacheStatus: string } | null> {
  const cdnUrl = cdnURLForKey(env, manifestKey);
  if (cdnUrl) {
    try {
      const resp = await fetch(cdnUrl, { method: 'GET' });
      if (resp.ok) {
        const manifest = (await resp.json()) as ChunkManifest;
        if (
          manifest &&
          Number.isSafeInteger(manifest.totalSize) &&
          manifest.totalSize > 0 &&
          Array.isArray(manifest.parts) &&
          manifest.parts.length > 0
        ) {
          return {
            manifest,
            cacheStatus: resp.headers.get('cf-cache-status') ?? 'CDN',
          };
        }
      }
      if (resp.status === 404) {
        return null;
      }
    } catch {
      // Fall through to direct R2 read below.
    }
  }

  const obj = await env.MODELS_BUCKET.get(manifestKey);
  if (!obj) return null;
  try {
    const manifest = (await obj.json()) as ChunkManifest;
    if (
      manifest &&
      Number.isSafeInteger(manifest.totalSize) &&
      manifest.totalSize > 0 &&
      Array.isArray(manifest.parts) &&
      manifest.parts.length > 0
    ) {
      return { manifest, cacheStatus: 'R2' };
    }
  } catch {
    return null;
  }
  return null;
}

async function serveChunkedObject(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  basePrefix: string,
  manifest: ChunkManifest,
  cacheControl: string,
  manifestCacheStatus: string
): Promise<Response> {
  const baseHeaders = new Headers({
    'Content-Type': manifest.contentType || 'application/octet-stream',
    'Accept-Ranges': 'bytes',
    ETag: manifest.sourceEtag,
    'Cache-Control': cacheControl,
    'X-Cache': 'CHUNK-HIT',
    'X-Chunk-Count': String(manifest.parts.length),
    'X-Chunk-Manifest-Cache': manifestCacheStatus,
  });

  if (etagMatches(request.headers.get('if-none-match'), manifest.sourceEtag)) {
    return new Response(null, { status: 304, headers: baseHeaders });
  }

  if (request.method === 'HEAD') {
    baseHeaders.set('Content-Length', String(manifest.totalSize));
    return new Response(null, { status: 200, headers: baseHeaders });
  }

  const parsedRange = parseSingleByteRange(request.headers.get('range'));
  if (parsedRange.kind === 'invalid') {
    return rangeNotSatisfiable(manifest.totalSize);
  }

  let sliceStart = 0;
  let sliceEnd = manifest.totalSize - 1;
  let status = 200;

  if (
    parsedRange.kind === 'range' &&
    ifRangeMatches(request.headers.get('if-range'), manifest.sourceEtag, undefined)
  ) {
    const bounds = resolveByteRange(parsedRange, manifest.totalSize);
    if (!bounds) {
      return rangeNotSatisfiable(manifest.totalSize);
    }
    sliceStart = bounds.start;
    sliceEnd = bounds.end;
    status = 206;
    baseHeaders.set('Content-Range', `bytes ${bounds.start}-${bounds.end}/${manifest.totalSize}`);
    baseHeaders.set('Content-Length', String(bounds.length));
  } else {
    baseHeaders.set('Content-Length', String(manifest.totalSize));
  }

  const expectedLength = sliceEnd - sliceStart + 1;
  const selectedParts = manifest.parts.filter(
    (part) => part.end >= sliceStart && part.start <= sliceEnd
  );
  const { readable, writable } =
    typeof FixedLengthStream === 'function'
      ? new FixedLengthStream(expectedLength)
      : new TransformStream<Uint8Array, Uint8Array>();

  const pump = (async () => {
    try {
      for (const part of selectedParts) {
        const relStart = Math.max(0, sliceStart - part.start);
        const relEnd = Math.min(part.size - 1, sliceEnd - part.start);
        const isFullPart = relStart === 0 && relEnd === part.size - 1;
        const partKey = `${basePrefix}/${part.name}`;
        const cdnUrl = cdnURLForKey(env, partKey);

        let partStream: ReadableStream<Uint8Array> | null = null;
        if (cdnUrl) {
          const reqHeaders = new Headers();
          if (!isFullPart) {
            reqHeaders.set('Range', `bytes=${relStart}-${relEnd}`);
          }
          const resp = await fetch(cdnUrl, { method: 'GET', headers: reqHeaders });
          if (resp.ok || resp.status === 206) {
            partStream = resp.body;
          } else {
            await resp.body?.cancel();
          }
        }

        if (!partStream) {
          const r2Obj = await env.MODELS_BUCKET.get(
            partKey,
            isFullPart ? undefined : { range: { offset: relStart, length: relEnd - relStart + 1 } }
          );
          if (!r2Obj) {
            throw new Error(`Missing chunk object: ${partKey}`);
          }
          partStream = r2Obj.body;
        }

        if (partStream) {
          await partStream.pipeTo(writable, { preventClose: true });
        }
      }
      await writable.close();
    } catch (err) {
      await writable.abort(err);
    }
  })();

  ctx.waitUntil(pump);
  return new Response(readable, { status, headers: baseHeaders });
}

async function handleTreeRequest(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  url: URL,
  org: string,
  repo: string,
  rev: string,
  rawSubpath: string
): Promise<Response> {
  const repoId = `${org}/${repo}`;
  if (!ALLOWED_REPOS.has(repoId) || !isSafeRevision(rev)) {
    return Response.json({ error: 'Repository or revision not allowed' }, { status: 403 });
  }
  const subpath = safeDecodeURIComponent(rawSubpath);
  if (subpath === null || (subpath && !isSafePath(subpath))) {
    return Response.json({ error: 'Invalid path' }, { status: 400 });
  }

  const querySuffix = normalizedQuerySuffix(url.searchParams);
  const key = `hf-tree/${repoId}/${rev}/${subpath || '__root__'}${querySuffix}.json`;
  const cacheControl = COMMIT_SHA_RE.test(rev)
    ? 'public, max-age=31536000, immutable'
    : 'public, max-age=3600';

  if (request.method === 'HEAD') {
    const head = await env.MODELS_BUCKET.head(key);
    if (head) {
      return new Response(null, {
        status: 200,
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'Content-Length': String(head.size),
          'Cache-Control': cacheControl,
          ETag: head.httpEtag,
          'Last-Modified': head.uploaded.toUTCString(),
          'X-Cache': 'HIT',
        },
      });
    }
    const upstream = await fetch(`${UPSTREAM_ORIGIN}${url.pathname}${url.search}`, {
      method: 'HEAD',
      redirect: 'follow',
      headers: { 'User-Agent': 'Buddies-ModelMirror/1.1' },
    });
    const headers = new Headers();
    copyIfPresent(upstream.headers, headers, [
      'content-type',
      'content-length',
      'etag',
      'last-modified',
      'link',
    ]);
    const link = headers.get('link');
    if (link) headers.set('link', rewriteLinkHeader(link, url.origin));
    headers.set('X-Cache', 'MISS');
    return new Response(null, { status: upstream.status, headers });
  }

  const cdnUrl = cdnURLForKey(env, key);
  if (cdnUrl) {
    try {
      const cdnResp = await fetch(cdnUrl, { method: 'GET' });
      if (cdnResp.ok) {
        const headers = new Headers({
          'Content-Type': 'application/json; charset=utf-8',
          'Cache-Control': cacheControl,
          'X-Cache': 'CDN-HIT',
        });
        copyIfPresent(cdnResp.headers, headers, ['etag', 'last-modified', 'cf-cache-status']);
        const cdnLink = cdnResp.headers.get('x-amz-meta-link') ?? cdnResp.headers.get('link');
        if (cdnLink) {
          headers.set('Link', rewriteLinkHeader(cdnLink, url.origin));
        }
        return new Response(cdnResp.body, { status: 200, headers });
      }
      await cdnResp.body?.cancel();
    } catch {
      // Fall back to direct R2 bucket read below.
    }
  }

  const cached = await env.MODELS_BUCKET.get(key);
  if (cached) {
    const headers = new Headers({
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': cacheControl,
      ETag: cached.httpEtag,
      'Last-Modified': cached.uploaded.toUTCString(),
      'X-Cache': 'HIT',
    });
    const storedLink = cached.customMetadata?.link;
    if (storedLink) {
      headers.set('Link', rewriteLinkHeader(storedLink, url.origin));
    }
    return new Response(cached.body, { status: 200, headers });
  }

  const upstream = await fetch(`${UPSTREAM_ORIGIN}${url.pathname}${url.search}`, {
    method: 'GET',
    headers: {
      Accept: 'application/json',
      'Accept-Encoding': 'identity',
      'User-Agent': 'Buddies-ModelMirror/1.1',
    },
    redirect: 'follow',
  });

  if (!upstream.ok) {
    const errHeaders = new Headers({
      'Content-Type': upstream.headers.get('content-type') ?? 'text/plain; charset=utf-8',
      'X-Cache': 'UPSTREAM-ERROR',
    });
    copyIfPresent(upstream.headers, errHeaders, ['retry-after']);
    return new Response(upstream.body, { status: upstream.status, headers: errHeaders });
  }

  const bodyText = await upstream.text();
  try {
    const parsed = JSON.parse(bodyText);
    if (!Array.isArray(parsed)) {
      return Response.json(
        { error: 'Upstream tree response was not a JSON array' },
        { status: 502 }
      );
    }
  } catch {
    return Response.json({ error: 'Upstream returned invalid JSON' }, { status: 502 });
  }

  const upstreamLink = upstream.headers.get('link');
  ctx.waitUntil(
    env.MODELS_BUCKET.put(key, bodyText, {
      httpMetadata: {
        contentType: 'application/json; charset=utf-8',
        cacheControl,
      },
      customMetadata: upstreamLink ? { link: upstreamLink } : undefined,
    }).catch((err) => {
      console.error(JSON.stringify({ event: 'r2_tree_put_failed', key, error: String(err) }));
    })
  );

  const headers = new Headers({
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': cacheControl,
    'X-Cache': 'MISS',
  });
  if (upstreamLink) {
    headers.set('Link', rewriteLinkHeader(upstreamLink, url.origin));
  }
  return new Response(bodyText, { status: 200, headers });
}

async function handleResolveRequest(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  url: URL,
  org: string,
  repo: string,
  rev: string,
  rawFilePath: string
): Promise<Response> {
  const repoId = `${org}/${repo}`;
  if (!ALLOWED_REPOS.has(repoId) || !isSafeRevision(rev)) {
    return Response.json({ error: 'Repository or revision not allowed' }, { status: 403 });
  }
  const decodedPath = safeDecodeURIComponent(rawFilePath);
  if (decodedPath === null || !isSafePath(decodedPath)) {
    return Response.json({ error: 'Invalid file path' }, { status: 400 });
  }

  const key = `hf-files/${repoId}/${rev}/${decodedPath}`;
  const chunkPrefix = `hf-chunks/${repoId}/${rev}/${decodedPath}`;
  const cacheControl = COMMIT_SHA_RE.test(rev)
    ? 'public, max-age=31536000, immutable'
    : 'public, max-age=86400';

  // 1. Check 64 MiB edge-cacheable chunk manifest for >512 MiB encoders first.
  const chunkInfo = await fetchChunkManifest(env, `${chunkPrefix}/manifest.json`);
  if (chunkInfo) {
    return serveChunkedObject(
      request,
      env,
      ctx,
      chunkPrefix,
      chunkInfo.manifest,
      cacheControl,
      chunkInfo.cacheStatus
    );
  }

  // 2. For <=512 MiB files, delegate to the R2 Custom Domain for global CDN + native Range/If-Range/304/416.
  const cdnUrl = cdnURLForKey(env, key);
  if (cdnUrl) {
    const cdnHeaders = new Headers();
    copyIfPresent(request.headers, cdnHeaders, [
      'range',
      'if-range',
      'if-none-match',
      'if-modified-since',
    ]);
    try {
      const cdnResp = await fetch(cdnUrl, { method: request.method, headers: cdnHeaders });
      if (cdnResp.status !== 404) {
        const outHeaders = new Headers();
        copyIfPresent(cdnResp.headers, outHeaders, [
          'content-type',
          'content-length',
          'content-range',
          'etag',
          'last-modified',
          'accept-ranges',
          'cf-cache-status',
        ]);
        outHeaders.set('Cache-Control', cacheControl);
        outHeaders.set(
          'X-Cache',
          cdnResp.headers.get('cf-cache-status') === 'HIT' ? 'CDN-HIT' : 'CDN'
        );
        if (!outHeaders.has('accept-ranges')) outHeaders.set('Accept-Ranges', 'bytes');
        return new Response(request.method === 'HEAD' ? null : cdnResp.body, {
          status: cdnResp.status,
          headers: outHeaders,
        });
      }
      await cdnResp.body?.cancel();
    } catch {
      // Fall back to direct R2 bucket read below.
    }
  }

  // 3. Direct R2 fallback (used in unit tests or when CDN_ORIGIN is unset/transiently unavailable).
  if (request.method === 'HEAD') {
    const head = await env.MODELS_BUCKET.head(key);
    if (head) {
      const headers = new Headers({
        'Content-Type': head.httpMetadata?.contentType ?? 'application/octet-stream',
        'Content-Length': String(head.size),
        'Accept-Ranges': 'bytes',
        ETag: head.httpEtag,
        'Last-Modified': head.uploaded.toUTCString(),
        'Cache-Control': cacheControl,
        'X-Cache': 'HIT',
      });
      if (etagMatches(request.headers.get('if-none-match'), head.httpEtag)) {
        return new Response(null, { status: 304, headers });
      }
      return new Response(null, { status: 200, headers });
    }
    const upstream = await fetch(`${UPSTREAM_ORIGIN}${url.pathname}`, {
      method: 'HEAD',
      redirect: 'follow',
      headers: {
        'Accept-Encoding': 'identity',
        'User-Agent': 'Buddies-ModelMirror/1.1',
      },
    });
    const headers = new Headers({
      'Accept-Ranges': 'bytes',
      'Cache-Control': cacheControl,
      'X-Cache': 'MISS',
    });
    copyIfPresent(upstream.headers, headers, [
      'content-type',
      'content-length',
      'etag',
      'last-modified',
      'retry-after',
    ]);
    return new Response(null, { status: upstream.status, headers });
  }

  const parsedRange = parseSingleByteRange(request.headers.get('range'));
  if (parsedRange.kind === 'invalid') {
    const head = await env.MODELS_BUCKET.head(key);
    if (head) {
      return rangeNotSatisfiable(head.size);
    }
  }

  const useRange = parsedRange.kind === 'range';
  let obj: R2ObjectBody | null = null;
  if (useRange) {
    try {
      obj = await env.MODELS_BUCKET.get(key, { range: request.headers });
    } catch (err) {
      if (isR2RangeError(err)) {
        const head = await env.MODELS_BUCKET.head(key);
        if (head) return rangeNotSatisfiable(head.size);
      }
      throw err;
    }
  } else {
    obj = await env.MODELS_BUCKET.get(key);
  }

  if (obj) {
    const headers = new Headers({
      'Content-Type': obj.httpMetadata?.contentType ?? 'application/octet-stream',
      'Accept-Ranges': 'bytes',
      ETag: obj.httpEtag,
      'Last-Modified': obj.uploaded.toUTCString(),
      'Cache-Control': cacheControl,
      'X-Cache': 'HIT',
    });

    if (etagMatches(request.headers.get('if-none-match'), obj.httpEtag)) {
      return new Response(null, { status: 304, headers });
    }

    if (useRange) {
      if (!ifRangeMatches(request.headers.get('if-range'), obj.httpEtag, obj.uploaded)) {
        // RFC 9110 §13.1.5: If-Range mismatch must return full 200 body.
        const fullObj = await env.MODELS_BUCKET.get(key);
        if (fullObj) {
          headers.set('Content-Length', String(fullObj.size));
          return new Response(fullObj.body, { status: 200, headers });
        }
      }
      const bounds = resolveR2RangeBounds(obj.range, obj.size);
      if (!bounds) {
        return rangeNotSatisfiable(obj.size);
      }
      headers.set('Content-Range', `bytes ${bounds.start}-${bounds.end}/${obj.size}`);
      headers.set('Content-Length', String(bounds.length));
      return new Response(obj.body, { status: 206, headers });
    }

    headers.set('Content-Length', String(obj.size));
    return new Response(obj.body, { status: 200, headers });
  }

  // 4. Pull-through cache miss from HuggingFace.
  const upstreamHeaders = new Headers({
    'Accept-Encoding': 'identity',
    'User-Agent': 'Buddies-ModelMirror/1.1',
  });
  copyIfPresent(request.headers, upstreamHeaders, ['range', 'if-range', 'if-none-match']);
  const upstream = await fetch(`${UPSTREAM_ORIGIN}${url.pathname}`, {
    method: 'GET',
    headers: upstreamHeaders,
    redirect: 'follow',
  });

  if (upstream.status === 304) {
    const headers = new Headers({ 'X-Cache': 'MISS' });
    copyIfPresent(upstream.headers, headers, ['etag', 'last-modified', 'cache-control']);
    return new Response(null, { status: 304, headers });
  }

  if (!upstream.ok && upstream.status !== 206) {
    const headers = new Headers({
      'Content-Type': upstream.headers.get('content-type') ?? 'text/plain; charset=utf-8',
      'X-Cache': 'UPSTREAM-ERROR',
    });
    copyIfPresent(upstream.headers, headers, ['content-range', 'retry-after']);
    return new Response(upstream.body, { status: upstream.status, headers });
  }

  const contentType = upstream.headers.get('content-type') ?? 'application/octet-stream';
  if (contentType.toLowerCase().includes('text/html')) {
    await upstream.body?.cancel();
    return Response.json({ error: 'Upstream returned HTML error page' }, { status: 502 });
  }

  const responseHeaders = new Headers({
    'Content-Type': contentType,
    'Accept-Ranges': 'bytes',
    'Cache-Control': cacheControl,
    'X-Cache': 'MISS',
  });
  copyIfPresent(upstream.headers, responseHeaders, [
    'content-length',
    'content-range',
    'etag',
    'last-modified',
    'content-encoding',
  ]);

  // Only stream-populate R2 on small full 200 uncompressed responses to avoid
  // exceeding the 128 MB isolate memory limit or 30s waitUntil wall-clock cap.
  const contentLengthStr = upstream.headers.get('content-length');
  const hasContentEncoding = Boolean(upstream.headers.get('content-encoding'));
  if (
    upstream.status === 200 &&
    parsedRange.kind === 'none' &&
    !hasContentEncoding &&
    contentLengthStr &&
    upstream.body
  ) {
    const contentLength = Number(contentLengthStr);
    if (Number.isSafeInteger(contentLength) && contentLength === 0) {
      ctx.waitUntil(
        env.MODELS_BUCKET.put(key, new Uint8Array(0), {
          httpMetadata: { contentType, cacheControl },
        }).catch((err) => {
          console.error(JSON.stringify({ event: 'r2_put_failed', key, error: String(err) }));
        })
      );
      return new Response(upstream.body, { status: 200, headers: responseHeaders });
    }
    if (
      Number.isSafeInteger(contentLength) &&
      contentLength > 0 &&
      contentLength <= MAX_STREAM_CACHE_BYTES
    ) {
      const [clientBody, r2Branch] = upstream.body.tee();
      const fixed = new FixedLengthStream(contentLength);
      ctx.waitUntil(
        Promise.all([
          r2Branch.pipeTo(fixed.writable),
          env.MODELS_BUCKET.put(key, fixed.readable, {
            httpMetadata: { contentType, cacheControl },
          }),
        ]).catch((err) => {
          console.error(JSON.stringify({ event: 'r2_put_failed', key, error: String(err) }));
        })
      );
      return new Response(clientBody, { status: 200, headers: responseHeaders });
    }
  }

  return new Response(upstream.body, { status: upstream.status, headers: responseHeaders });
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    if (request.method !== 'GET' && request.method !== 'HEAD') {
      return new Response('Method Not Allowed', { status: 405 });
    }

    const url = new URL(request.url);
    const pathname = url.pathname;

    if (pathname === '/health' || pathname === '/') {
      return Response.json({
        status: 'ok',
        service: 'buddies-voice-models',
        cdnOrigin: env.CDN_ORIGIN ?? null,
        repos: [...ALLOWED_REPOS],
      });
    }

    const treeMatch = pathname.match(/^\/api\/models\/([^/]+)\/([^/]+)\/tree\/([^/]+)(?:\/(.*))?$/);
    if (treeMatch) {
      const [, org, repo, rev, subpath = ''] = treeMatch;
      return handleTreeRequest(request, env, ctx, url, org, repo, rev, subpath);
    }

    const resolveMatch = pathname.match(/^\/([^/]+)\/([^/]+)\/resolve\/([^/]+)\/(.+)$/);
    if (resolveMatch) {
      const [, org, repo, rev, filePath] = resolveMatch;
      return handleResolveRequest(request, env, ctx, url, org, repo, rev, filePath);
    }

    return Response.json({ error: 'Not Found' }, { status: 404 });
  },
} satisfies ExportedHandler<Env>;
