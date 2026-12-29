export interface Env {
  MODELS_BUCKET: R2Bucket;
}

const UPSTREAM_ORIGIN = 'https://huggingface.co';

const ALLOWED_REPOS = new Set<string>([
  'FluidVoice-Labs/fluid-speech-pro-coreml',
  'FluidInference/kokoro-82m-coreml',
  'FluidInference/parakeet-ultra-coreml',
  'FluidInference/parakeet-tdt-0.6b-v3-coreml',
  'FluidInference/parakeet-redux-coreml',
  'FluidInference/parakeet-tdt-0.6b-v2-coreml',
  'FluidInference/pocket-tts-coreml',
]);

const COMMIT_SHA_RE = /^[0-9a-f]{40}$/i;
const MAX_R2_STREAM_PUT_BYTES = 2_000_000_000;

function isSafePath(path: string): boolean {
  if (!path || path.startsWith('/') || path.includes('\\') || path.includes('\0')) {
    return false;
  }
  const parts = path.split('/');
  return parts.every((seg) => seg.length > 0 && seg !== '.' && seg !== '..');
}

function isSafeRevision(rev: string): boolean {
  return /^[a-zA-Z0-9._-]+$/.test(rev) && rev !== '.' && rev !== '..';
}

function rewriteLinkHeader(link: string, workerOrigin: string): string {
  return link.replaceAll(UPSTREAM_ORIGIN, workerOrigin);
}

function normalizedQuerySuffix(searchParams: URLSearchParams): string {
  const entries = [...searchParams.entries()].sort(([a], [b]) => a.localeCompare(b));
  if (entries.length === 0) return '';
  const encoded = entries
    .map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`)
    .join('&');
  return `__q__${encoded}`;
}

function resolveRangeBounds(
  range: R2Range | undefined,
  totalSize: number
): { start: number; end: number; length: number } | null {
  if (!range || totalSize <= 0) return null;
  if ('suffix' in range && typeof range.suffix === 'number') {
    const length = Math.min(range.suffix, totalSize);
    const start = Math.max(0, totalSize - length);
    return { start, end: totalSize - 1, length };
  }
  const offset = 'offset' in range && typeof range.offset === 'number' ? range.offset : 0;
  const maxAvailable = Math.max(0, totalSize - offset);
  const length =
    'length' in range && typeof range.length === 'number'
      ? Math.min(range.length, maxAvailable)
      : maxAvailable;
  if (length <= 0) return null;
  return { start: offset, end: offset + length - 1, length };
}

async function handleTreeRequest(
  env: Env,
  ctx: ExecutionContext,
  url: URL,
  org: string,
  repo: string,
  rev: string,
  subpath: string
): Promise<Response> {
  const repoId = `${org}/${repo}`;
  if (!ALLOWED_REPOS.has(repoId) || !isSafeRevision(rev)) {
    return Response.json({ error: 'Repository or revision not allowed' }, { status: 403 });
  }
  if (subpath && !isSafePath(subpath)) {
    return Response.json({ error: 'Invalid path' }, { status: 400 });
  }

  const querySuffix = normalizedQuerySuffix(url.searchParams);
  const key = `hf-tree/${repoId}/${rev}/${subpath || '__root__'}${querySuffix}.json`;
  const cacheControl = COMMIT_SHA_RE.test(rev)
    ? 'public, max-age=31536000, immutable'
    : 'public, max-age=3600';

  const cached = await env.MODELS_BUCKET.get(key);
  if (cached) {
    const headers = new Headers({
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': cacheControl,
      'X-Cache': 'HIT',
    });
    const storedLink = cached.customMetadata?.link;
    if (storedLink) {
      headers.set('Link', rewriteLinkHeader(storedLink, url.origin));
    }
    return new Response(cached.body, { status: 200, headers });
  }

  const upstreamURL = `${UPSTREAM_ORIGIN}${url.pathname}${url.search}`;
  const upstream = await fetch(upstreamURL, {
    method: 'GET',
    headers: {
      Accept: 'application/json',
      'User-Agent': 'Buddies-ModelMirror/1.0',
    },
    redirect: 'follow',
  });

  if (!upstream.ok) {
    return new Response(upstream.body, {
      status: upstream.status,
      headers: {
        'Content-Type': upstream.headers.get('content-type') ?? 'text/plain; charset=utf-8',
        'X-Cache': 'UPSTREAM-ERROR',
      },
    });
  }

  const bodyText = await upstream.text();
  const trimmed = bodyText.trimStart();
  if (trimmed.startsWith('<')) {
    return Response.json({ error: 'Upstream returned HTML instead of JSON' }, { status: 502 });
  }

  const upstreamLink = upstream.headers.get('link');
  ctx.waitUntil(
    env.MODELS_BUCKET.put(key, bodyText, {
      httpMetadata: {
        contentType: 'application/json; charset=utf-8',
        cacheControl,
      },
      customMetadata: upstreamLink ? { link: upstreamLink } : undefined,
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
  filePath: string
): Promise<Response> {
  const repoId = `${org}/${repo}`;
  if (!ALLOWED_REPOS.has(repoId) || !isSafeRevision(rev)) {
    return Response.json({ error: 'Repository or revision not allowed' }, { status: 403 });
  }
  const decodedPath = decodeURIComponent(filePath);
  if (!isSafePath(decodedPath)) {
    return Response.json({ error: 'Invalid file path' }, { status: 400 });
  }

  const key = `hf-files/${repoId}/${rev}/${decodedPath}`;
  const cacheControl = COMMIT_SHA_RE.test(rev)
    ? 'public, max-age=31536000, immutable'
    : 'public, max-age=86400';

  if (request.method === 'HEAD') {
    const head = await env.MODELS_BUCKET.head(key);
    if (head) {
      return new Response(null, {
        status: 200,
        headers: {
          'Content-Type': head.httpMetadata?.contentType ?? 'application/octet-stream',
          'Content-Length': String(head.size),
          'Accept-Ranges': 'bytes',
          ETag: head.httpEtag,
          'Cache-Control': cacheControl,
          'X-Cache': 'HIT',
        },
      });
    }
    const upstream = await fetch(`${UPSTREAM_ORIGIN}${url.pathname}`, {
      method: 'HEAD',
      redirect: 'follow',
      headers: { 'User-Agent': 'Buddies-ModelMirror/1.0' },
    });
    return new Response(null, {
      status: upstream.status,
      headers: upstream.headers,
    });
  }

  const rangeHeader = request.headers.get('range');
  const obj = await env.MODELS_BUCKET.get(
    key,
    rangeHeader ? { range: request.headers } : undefined
  );

  if (obj) {
    const headers = new Headers({
      'Content-Type': obj.httpMetadata?.contentType ?? 'application/octet-stream',
      'Accept-Ranges': 'bytes',
      ETag: obj.httpEtag,
      'Cache-Control': cacheControl,
      'X-Cache': 'HIT',
    });

    if (rangeHeader) {
      const bounds = resolveRangeBounds(obj.range, obj.size);
      if (bounds) {
        headers.set('Content-Range', `bytes ${bounds.start}-${bounds.end}/${obj.size}`);
        headers.set('Content-Length', String(bounds.length));
        return new Response(obj.body, { status: 206, headers });
      }
    }

    headers.set('Content-Length', String(obj.size));
    return new Response(obj.body, { status: 200, headers });
  }

  // Pull-through cache miss from HuggingFace.
  const upstreamHeaders = new Headers({ 'User-Agent': 'Buddies-ModelMirror/1.0' });
  if (rangeHeader) {
    upstreamHeaders.set('Range', rangeHeader);
  }
  const upstream = await fetch(`${UPSTREAM_ORIGIN}${url.pathname}`, {
    method: 'GET',
    headers: upstreamHeaders,
    redirect: 'follow',
  });

  if (!upstream.ok && upstream.status !== 206) {
    return new Response(upstream.body, {
      status: upstream.status,
      headers: {
        'Content-Type': upstream.headers.get('content-type') ?? 'text/plain; charset=utf-8',
        'X-Cache': 'UPSTREAM-ERROR',
      },
    });
  }

  const contentType = upstream.headers.get('content-type') ?? 'application/octet-stream';
  if (contentType.toLowerCase().includes('text/html')) {
    return Response.json({ error: 'Upstream returned HTML error page' }, { status: 502 });
  }

  const responseHeaders = new Headers({
    'Content-Type': contentType,
    'Accept-Ranges': 'bytes',
    'Cache-Control': cacheControl,
    'X-Cache': 'MISS',
  });
  const contentLengthStr = upstream.headers.get('content-length');
  if (contentLengthStr) responseHeaders.set('Content-Length', contentLengthStr);
  const contentRange = upstream.headers.get('content-range');
  if (contentRange) responseHeaders.set('Content-Range', contentRange);
  const etag = upstream.headers.get('etag');
  if (etag) responseHeaders.set('ETag', etag);

  // Only stream-populate R2 on full 200 responses with a known Content-Length
  // so partial Range responses never corrupt the cached object and Worker RAM stays bounded.
  if (upstream.status === 200 && !rangeHeader && contentLengthStr && upstream.body) {
    const contentLength = Number(contentLengthStr);
    if (Number.isSafeInteger(contentLength) && contentLength === 0) {
      ctx.waitUntil(
        env.MODELS_BUCKET.put(key, new Uint8Array(0), {
          httpMetadata: { contentType, cacheControl },
        })
      );
      return new Response(upstream.body, { status: 200, headers: responseHeaders });
    }
    if (
      Number.isSafeInteger(contentLength) &&
      contentLength > 0 &&
      contentLength <= MAX_R2_STREAM_PUT_BYTES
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
        repos: [...ALLOWED_REPOS],
      });
    }

    // Match HuggingFace tree listing: /api/models/:org/:repo/tree/:rev[/subpath]
    const treeMatch = pathname.match(/^\/api\/models\/([^/]+)\/([^/]+)\/tree\/([^/]+)(?:\/(.*))?$/);
    if (treeMatch) {
      const [, org, repo, rev, subpath = ''] = treeMatch;
      return handleTreeRequest(env, ctx, url, org, repo, rev, subpath);
    }

    // Match HuggingFace file download: /:org/:repo/resolve/:rev/:filepath
    const resolveMatch = pathname.match(/^\/([^/]+)\/([^/]+)\/resolve\/([^/]+)\/(.+)$/);
    if (resolveMatch) {
      const [, org, repo, rev, filePath] = resolveMatch;
      return handleResolveRequest(request, env, ctx, url, org, repo, rev, filePath);
    }

    return Response.json({ error: 'Not Found' }, { status: 404 });
  },
} satisfies ExportedHandler<Env>;
