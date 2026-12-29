/**
 * contract.mjs — every route the client calls, against the real Rust server, checked
 * against the types the client compiles with.
 *
 * Why: Rust serde wrote `Option::None` as `null`; `Post.purpose?: string` reached the client as
 * `null`, `post.purpose.replaceAll(...)` threw, and every channel with a purpose-less post showed
 * the error boundary. Nothing compared real server JSON with the client's types. Core invariant:
 * a property typed `field?: T` is absent or a T, never null.
 *
 * Three parts:
 *   1. routes   — every client route is served with its method (no 405, no "API endpoint
 *                 unavailable" 404). The table is ROUTES below plus every `buddyMutations` entry.
 *   2. bodies   — every GET (and every mutation the setup performs) is validated: a Rust wire
 *                 type's generated schema (`ts`: shared/src/generated/wire.ts, the same schemas
 *                 the client parses with), otherwise a hand-written shared zod schema (`zod`).
 *                 Keys the type does not name are reported too.
 *   3. socket   — every WS frame (hello/rows/patch/...) goes through the client's
 *                 `classifyServerFrame`.
 *
 * Fixture: harness.mjs `fixture()`, the one server the crawl also uses (E2E_URL makes it
 * read-only: no writes, no non-GET probes). On a server the run owns it also writes a small set of
 * Buddy data through the client's own mutation contracts (a post with no purpose among them), so
 * the null bug has something to trip on even with no seed. Every request in a suite runs at once.
 */
import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import * as path from 'node:path';
import { after, before, describe, it } from 'node:test';
import * as S from '@unleashd/shared';
import { z } from 'zod';
import {
  fixture,
  buddyWrite as harnessBuddyWrite,
  parseWsFrame,
  request,
  teardown,
} from './harness.mjs';

// ── 1. The route table ─────────────────────────────────────────────────────
// One line per client route that is not a `buddyWrite` (those come from `buddyMutations`).
// `ts`: a generated wire type (`T`, `T[]`, `T|null`; `TSchema` in shared/src/generated/wire.ts);
// `zod`: a hand-written shared schema. A row with neither is only checked for routing and status.
// `:params` resolve from the id pool.
// The client reads a status or transcript part it has no name for as `unknown` (a tab older than the
// server). The server built from the same commit must send neither.
const KNOWN_EXPEDITION = S.ExpeditionRow.extend({ status: S.ExpeditionStatus });
const unknownParts = (parsed) =>
  [...new Set(JSON.stringify(parsed).match(/\{"t":"unknown","kind":"[^"]*"\}/g))].map(
    (part) => `transcript part the client has no variant for: ${part}`
  );

const ROUTES = [
  // core
  { m: 'GET', p: '/api/settings', use: 'stores/settingsStore.ts' },
  { m: 'POST', p: '/api/settings', use: 'stores/settingsStore.ts' },
  { m: 'GET', p: '/api/custom-palettes', use: 'stores/settingsStore.ts' },
  { m: 'DELETE', p: '/api/custom-palettes/:key', use: 'stores/settingsStore.ts' },
  { m: 'POST', p: '/api/generate-palette', use: 'components/ColorPalettePicker.tsx' },
  { m: 'GET', p: '/api/usage?days=7', use: 'components/UsagePanel.tsx' },
  { m: 'GET', p: '/api/paths?path=:dir', use: 'components/PathAutocomplete.tsx' },
  { m: 'GET', p: '/api/validate-path?path=:dir', use: 'components/PathAutocomplete.tsx' },
  { m: 'POST', p: '/api/mkdir', use: 'components/PathAutocomplete.tsx' },
  { m: 'GET', p: '/api/files?path=:file', use: 'components/FilePreview.tsx', raw: true },
  { m: 'GET', p: '/api/serve:file', use: 'components/FilePreview.tsx', raw: true },
  { m: 'POST', p: '/api/upload', use: 'hooks/usePendingAttachments.ts', form: true },
  { m: 'GET', p: '/api/search?q=contract', use: 'views/search/search-model.ts' },
  {
    m: 'GET',
    p: '/api/provider-catalog',
    use: 'hooks/useProviderCatalog.ts',
    zod: S.ProviderCatalogSchema,
  },
  {
    m: 'GET',
    p: '/api/dependencies',
    use: 'hooks/dependencies-status.ts',
    zod: S.DependenciesSchema,
  },
  { m: 'POST', p: '/api/dependencies/check', use: 'views/dependencies/DependenciesPrompt.tsx' },
  {
    m: 'GET',
    p: '/api/mobile-access',
    use: 'views/dependencies/ConnectMobile.tsx',
    zod: S.MobileAccessSchema,
  },
  { m: 'POST', p: '/api/mobile-access/pairing', use: 'views/dependencies/ConnectMobile.tsx' },
  { m: 'POST', p: '/api/diagnostics/errors/client', use: 'observability/client-error-reporter.ts' },
  {
    m: 'GET',
    p: '/api/upstream/status',
    use: 'buddies/UpstreamUpdatePrompt.tsx',
    ts: 'UpstreamStatus',
  },
  // expeditions
  {
    m: 'GET',
    p: '/api/expeditions',
    use: 'components/buddies/expedition-data.ts',
    zod: z.array(KNOWN_EXPEDITION),
  },
  {
    m: 'GET',
    p: '/api/expeditions/:expeditionId',
    use: 'components/buddies/expedition-data.ts',
    zod: KNOWN_EXPEDITION,
  },
  {
    m: 'POST',
    p: '/api/expeditions/:expeditionId/answer',
    use: 'components/buddies/expedition-data.ts',
  },
  {
    m: 'POST',
    p: '/api/expeditions/:expeditionId/approve',
    use: 'components/buddies/expedition-data.ts',
  },
  {
    m: 'POST',
    p: '/api/expeditions/:expeditionId/decline',
    use: 'components/buddies/expedition-data.ts',
  },
  {
    m: 'POST',
    p: '/api/expeditions/:expeditionId/pause',
    use: 'components/buddies/expedition-data.ts',
  },
  {
    m: 'POST',
    p: '/api/expeditions/:expeditionId/resume',
    use: 'components/buddies/expedition-data.ts',
  },
  {
    m: 'POST',
    p: '/api/expeditions/:expeditionId/chat',
    use: 'components/buddies/expedition-data.ts',
  },
  // conversations
  {
    m: 'GET',
    p: '/api/conversations?limit=20',
    use: 'atoms/actions.ts',
    zod: S.ConversationListPageSchema,
  },
  {
    m: 'GET',
    p: '/api/conversations/:conversationId',
    use: 'atoms/actions.ts',
    zod: S.ConversationDetailSchema,
  },
  {
    m: 'GET',
    p: '/api/conversations/:conversationId/messages?afterSeq=0&limit=200',
    use: 'atoms/actions.ts',
    zod: S.MessagePageSchema,
  },
  {
    m: 'GET',
    p: '/api/conversations/:conversationId/messages?tail=200',
    use: 'atoms/actions.ts',
    zod: S.MessagePageSchema,
  },
  {
    m: 'GET',
    p: '/api/conversations/:conversationId/messages?beforeSeq=100&limit=50',
    use: 'atoms/actions.ts',
    zod: S.MessagePageSchema,
  },
  {
    m: 'GET',
    p: '/api/conversations/:conversationId/context-breakdown',
    use: 'components/ContextBreakdownMeter.tsx',
  },
  // buddies (reads)
  { m: 'GET', p: '/api/buddies/overview', use: 'hooks/useBuddyData.ts', ts: 'WorkspaceRoster[]' },
  { m: 'GET', p: '/api/buddies/unread', use: 'buddies/channel-data.ts', ts: 'OwnerUnread[]' },
  { m: 'GET', p: '/api/buddies/:buddyId', use: 'hooks/useBuddyData.ts', ts: 'BuddyDetail' },
  {
    m: 'GET',
    p: '/api/buddies/:buddyId/direct/chain',
    use: 'buddies/ChannelDm.tsx',
    ts: 'DirectChain',
  },
  {
    m: 'GET',
    p: '/api/buddies/:buddyId/docs/soul?scope=buddy&name=',
    use: 'buddies/BuddyMemory.tsx',
    ts: 'Doc|null',
  },
  {
    m: 'GET',
    p: '/api/buddies/:buddyId/docs/working?scope=buddy&name=',
    use: 'buddies/BuddyAboutCard.tsx',
    ts: 'Doc|null',
  },
  {
    m: 'GET',
    p: '/api/buddies/:buddyId/docs/shared?all=1',
    use: 'buddies/BuddyMemory.tsx',
    ts: 'Doc[]',
  },
  {
    m: 'GET',
    p: '/api/buddies/docs/:docId/revisions',
    use: 'buddies/BuddyMemory.tsx',
    ts: 'DocRevision[]',
  },
  {
    m: 'GET',
    p: '/api/buddies/:buddyId/memory-reviews?limit=1',
    use: 'buddies/BuddyMemory.tsx',
    zod: S.MemoryReviewListSchema,
  },
  {
    m: 'GET',
    p: '/api/buddies/workspaces/:workspaceId/inbox',
    use: 'buddies/channel-data.ts',
    ts: 'Inbox',
  },
  {
    m: 'GET',
    p: '/api/buddies/workspaces/:workspaceId/tasks',
    use: 'buddies/channel-data.ts',
    ts: 'TaskSummary[]',
  },
  {
    m: 'GET',
    p: '/api/buddies/workspaces/:workspaceId/channels?archived=1',
    use: 'buddies/ChannelArchive.tsx',
    ts: 'Channel[]',
  },
  {
    m: 'GET',
    p: '/api/buddies/workspaces/:workspaceId/threads?limit=30',
    use: 'buddies/threads-view.ts',
    ts: 'FollowedThreads',
    // A Threads card's clipped post carries its full length (client `ClippedPost`,
    // buddies_mentions.rs `clip_post_value`); `Post` itself has no such field.
    extra: ['clippedFrom'],
  },
  {
    m: 'GET',
    p: '/api/buddies/workspaces/:workspaceId/search?q=contract&limit=20',
    use: 'buddies/ChannelSearch.tsx',
    ts: 'SearchResults',
  },
  {
    m: 'GET',
    p: '/api/buddies/channels/:channelId/posts?limit=50',
    use: 'buddies/channel-data.ts',
    ts: 'ChannelPage',
  },
  {
    m: 'GET',
    p: '/api/buddies/channels/:channelId/responding',
    use: 'buddies/channel-data.ts',
    ts: 'ChannelResponse[]',
  },
  { m: 'POST', p: '/api/buddies/channels/:channelId/media', use: 'buddies/api.ts', form: true },
  {
    m: 'GET',
    p: '/api/buddies/posts/:rootId/thread?limit=50',
    use: 'buddies/channel-data.ts',
    ts: 'ThreadPage',
  },
  {
    m: 'GET',
    p: '/api/buddies/threads/seats?roots=:rootId',
    use: 'buddies/channel-data.ts',
    zod: z.record(S.ThreadSeatsResultSchema),
  },
  {
    m: 'GET',
    p: '/api/buddies/tasks/:taskId',
    use: 'buddies/BuddyWork.tsx',
    ts: 'TaskDetailResponse',
  },
  {
    m: 'GET',
    p: '/api/buddies/tasks/:taskId/posts?limit=50',
    use: 'buddies/channel-data.ts',
    ts: 'PostPage',
  },
  {
    m: 'GET',
    p: '/api/buddies/runs?liveInWorkspace=:workspaceId',
    use: 'buddies/BuddyWorkspaceActivity.tsx',
    ts: 'Run[]',
  },
  {
    m: 'GET',
    p: '/api/buddies/runs/:runId/workers',
    use: 'buddies/WorkersStarted.tsx',
    ts: 'WorkerLaunch[]',
  },
  // buddies (writes): one row per shared contract, so a new mutation needs no line here.
  ...Object.entries(S.buddyMutations).map(([op, c]) => ({
    m: c.method,
    p: c.path,
    use: `buddyWrite('${op}')`,
  })),
];

// A route the server does not serve says so in this body (http_core.rs `static_client`); a
// matched path with the wrong method is axum's 405.
const UNROUTED = 'API endpoint unavailable on this server.';
const MISSING = 'e2e-contract-missing';

// ── The generated wire schemas ─────────────────────────────────────────────

const SHARED = new Map(Object.entries(S));

/** `T`, `T[]`, `T|null` over the generated `TSchema`s the client parses with. */
function tsSchema(spec) {
  const [base, nullable] = spec.split('|');
  const array = base.endsWith('[]');
  const name = array ? base.slice(0, -2) : base;
  const one = SHARED.get(`${name}Schema`);
  if (!one?.safeParse) throw new Error(`shared/src/generated/wire.ts exports no ${name}Schema`);
  const many = array ? z.array(one) : one;
  return nullable ? many.nullable() : many;
}

/** Keys in `raw` that the parsed value dropped: fields the wire type does not name. */
function extraKeys(raw, parsed, allowed, at = '$', out = []) {
  if (Array.isArray(raw) && Array.isArray(parsed))
    for (const [i, v] of raw.entries()) extraKeys(v, parsed[i], allowed, `${at}[${i}]`, out);
  else if (raw && parsed && typeof raw === 'object' && typeof parsed === 'object')
    for (const [key, v] of Object.entries(raw)) {
      if (!(key in parsed)) {
        if (!allowed.includes(key)) out.push(`${at}.${key}: not in the type`);
      } else extraKeys(v, parsed[key], allowed, `${at}.${key}`, out);
    }
  return out;
}

/** Every way `value` differs from the wire type `spec`. A null where the type allows only absent
 *  gets its own message: that null is the bug this file exists for. */
function wireErrors(spec, value, allowed = []) {
  const parsed = tsSchema(spec).safeParse(value);
  if (!parsed.success)
    return parsed.error.issues.map((i) => {
      const at = `$.${i.path.join('.')}`;
      return i.code === 'invalid_type' && i.received === 'null'
        ? `${at}: null (an absent field must be absent, never null)`
        : `${at}: ${i.message}`;
    });
  return extraKeys(value, parsed.data, allowed);
}

/** Same paths collapse (`posts[3]` → `posts[*]`), so one bad field reads as one line. */
const summarize = (errors) => [...new Set(errors.map((e) => e.replace(/\[\d+\]/g, '[*]')))];

// ── Fixture ────────────────────────────────────────────────────────────────

after(teardown);

let fx; // { url, token, owned, root, manifest, ids, writes, seedError }

const auth = () => (fx.token ? { Authorization: `Bearer ${fx.token}` } : {});
const call = (method, pathname, body) => request(fx, method, pathname, body);
const buddyWrite = (op, params, input) => harnessBuddyWrite(fx, op, params, input);

/**
 * Writes the data the reads need, through the client's mutation contracts, and checks each
 * result against `BuddyMutationResults`. The posts include one with no purpose (the incident).
 */
async function seedThroughApi(ids, check) {
  // realpath: the server canonicalizes the root (/var -> /private/var on macOS).
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(fx.root, 'workspace-')));
  // /api/files and /api/serve answer only under a conversation's directory: the DM opened below
  // runs in the workspace root.
  ids.dir = dir;
  ids.file = path.join(dir, 'contract-file.txt');
  fs.writeFileSync(ids.file, 'contract\n');
  const ws = check(
    'workspace.create',
    'Workspace',
    await buddyWrite('workspace.create', {}, { rootPath: dir, name: 'contract' })
  );
  const buddy = check(
    'buddy.create',
    'Buddy',
    await buddyWrite(
      'buddy.create',
      {},
      { workspaceId: ws.id, slug: 'contract', name: 'Contract', role: 'Checks the wire' }
    )
  );
  const channel = check(
    'channel.create',
    'Channel',
    await buddyWrite(
      'channel.create',
      { workspaceId: ws.id },
      { name: 'contract', purpose: 'Contract test channel' }
    )
  );
  const postResult = z.object({ post: z.unknown() });
  const plain = (
    await buddyWrite(
      'channel.post',
      { channelId: channel.id },
      { body: 'contract: a post with no purpose' }
    )
  ).post;
  check('channel.post', 'Post', plain);
  postResult.parse({ post: plain });
  const reply = (
    await buddyWrite(
      'channel.post',
      { channelId: channel.id },
      { body: 'contract: a reply', replyToId: plain.id }
    )
  ).post;
  check('channel.post (reply)', 'Post', reply);
  check(
    'channel.post (purpose)',
    'Post',
    (
      await buddyWrite(
        'channel.post',
        { channelId: channel.id },
        { body: 'contract: with purpose', purpose: 'Has one' }
      )
    ).post
  );
  check(
    'post.react',
    'Post',
    await buddyWrite('post.react', { postId: plain.id }, { emoji: '👍', active: true })
  );
  check(
    'post.edit',
    'Post',
    await buddyWrite(
      'post.edit',
      { postId: reply.id },
      { body: 'contract: edited', baseRevision: 1 }
    )
  );
  const task = check(
    'task.create',
    'Task',
    await buddyWrite(
      'task.create',
      {},
      { ownerId: buddy.id, title: 'Contract task', doneCriteria: 'The wire matches' }
    )
  );
  const doc = check(
    'doc.write',
    'Doc',
    await buddyWrite(
      'doc.write',
      { buddyId: buddy.id, kind: 'soul' },
      { content: 'contract soul', baseRevision: 0, reason: 'contract' }
    )
  );
  const schedule = check(
    'schedule.create',
    'Schedule',
    await buddyWrite(
      'schedule.create',
      { buddyId: buddy.id },
      { name: 'contract', cron: '0 9 * * *', timezone: 'UTC', prompt: 'contract', enabled: false }
    )
  );
  // Queued only: a non-default store path keeps Buddy execution off (config.rs).
  const run = check(
    'schedule.run',
    'Run',
    await buddyWrite('schedule.run', { buddyId: buddy.id, scheduleId: schedule.id })
  );
  const direct = await buddyWrite('direct.open', { buddyId: buddy.id });
  z.object({ conversationId: z.string(), channelId: z.string() }).parse(direct);
  Object.assign(ids, {
    workspaceId: ws.id,
    buddyId: buddy.id,
    channelId: channel.id,
    rootId: plain.id,
    taskId: task.id,
    docId: doc.id,
    runId: run.id,
    conversationId: direct.conversationId,
  });
}

/** Manifest ids first; whatever is still missing comes from the API. */
async function discoverIds(ids) {
  const m = fx.manifest;
  if (m) {
    const w = m.workspaces?.[0];
    ids.workspaceId ??= w?.id;
    ids.channelId ??= w?.channels?.[0];
    ids.rootId ??= w?.threadRoots?.[0];
    ids.taskId ??= w?.tasks?.[0];
    ids.buddyId ??= m.buddies?.[0];
    ids.conversationId ??= m.conversations?.[0];
    ids.expeditionId ??= m.expeditions?.[0];
  }
  const overview = (await call('GET', '/api/buddies/overview')).json;
  const roster = Array.isArray(overview)
    ? (overview.find((w) => w.buddies?.length) ?? overview[0])
    : null;
  ids.workspaceId ??= roster?.id;
  ids.buddyId ??= roster?.buddies?.[0]?.id;
  if (ids.workspaceId && !ids.channelId) {
    const inbox = (
      await call('GET', `/api/buddies/workspaces/${encodeURIComponent(ids.workspaceId)}/inbox`)
    ).json;
    ids.channelId = inbox?.channels?.[0]?.channel?.id;
  }
  if (ids.channelId && !ids.rootId) {
    const page = (
      await call('GET', `/api/buddies/channels/${encodeURIComponent(ids.channelId)}/posts?limit=50`)
    ).json;
    ids.rootId = page?.posts?.[0]?.id;
  }
  if (ids.workspaceId && !ids.taskId) {
    const tasks = (
      await call('GET', `/api/buddies/workspaces/${encodeURIComponent(ids.workspaceId)}/tasks`)
    ).json;
    ids.taskId = Array.isArray(tasks) ? tasks[0]?.id : undefined;
  }
  if (ids.buddyId && (!ids.runId || !ids.docId)) {
    const detail = (await call('GET', `/api/buddies/${encodeURIComponent(ids.buddyId)}`)).json;
    ids.runId ??= detail?.runs?.[0]?.id;
    const soul = (
      await call(
        'GET',
        `/api/buddies/${encodeURIComponent(ids.buddyId)}/docs/soul?scope=buddy&name=`
      )
    ).json;
    ids.docId ??= soul?.id;
  }
  ids.conversationId ??= (await collectFrames({ settleMs: 0 })).find(
    (f) => f.type === 'hello'
  )?.rows?.[0]?.id;
}

/** Fill `:params` from the pool; `null` when one has no real id (probe with MISSING instead). */
function resolve(route, ids, { dummy }) {
  let missing = false;
  const p = route.p.replace(/:([a-zA-Z]+)/g, (_, name) => {
    const value = ids[name];
    if (value === undefined || value === null) {
      missing = true;
      return name === 'file' || name === 'dir' ? `/${MISSING}` : MISSING;
    }
    return name === 'file' ? value : encodeURIComponent(value);
  });
  return missing && !dummy ? null : p;
}

// ── 3. The socket ──────────────────────────────────────────────────────────

/** Frames from connect until hello settles (`loading: false` or `ready`); then, after
 *  `during(socket)` runs (writes that should produce patch/change frames), until `expect` frames
 *  have arrived and none for 150 ms more, or `settleMs` passes. */
async function collectFrames({ settleMs = 1500, expect = 0, during = async () => {} } = {}) {
  const socket = new WebSocket(`${fx.url.replace(/^http/, 'ws')}${S.WS_PATH}`, { headers: auth() });
  socket.binaryType = 'arraybuffer';
  const frames = [];
  let lastFrameAt = 0;
  let closed = null;
  socket.addEventListener('close', (e) => {
    closed = { code: e.code, reason: e.reason };
  });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(
      () => reject(new Error(`no settled hello in 20s (${frames.length} frames)`)),
      20_000
    );
    socket.addEventListener('error', () =>
      reject(new Error(`ws failed ${JSON.stringify(closed)}`))
    );
    socket.addEventListener('message', (event) => {
      const frame = parseWsFrame(event.data);
      frames.push(frame);
      lastFrameAt = Date.now();
      if ((frame.type === 'hello' && !frame.loading) || frame.type === 'ready') {
        clearTimeout(timer);
        resolve();
      }
    });
  });
  if (settleMs > 0) {
    const settled = frames.length;
    await during(socket);
    const deadline = Date.now() + settleMs;
    const quiet = () => frames.length - settled >= expect && Date.now() - lastFrameAt >= 150;
    while (Date.now() < deadline && !quiet()) await new Promise((r) => setTimeout(r, 25));
  }
  socket.close();
  return frames;
}

// ── Tests ──────────────────────────────────────────────────────────────────

async function setup() {
  fx = { ...(await fixture()), ids: {}, writes: [] };
  if (fx.owned) {
    // Mutation results are checked here and asserted in their own test below.
    const check = (label, type, value) => {
      fx.writes.push({ label, type, errors: summarize(wireErrors(type, value)) });
      return value;
    };
    try {
      await seedThroughApi(fx.ids, check);
    } catch (error) {
      fx.seedError = error;
    }
  }
  await discoverIds(fx.ids);
}

// One outer suite: its setup runs when the suite starts, never at import, so a file that
// imports this one (e2e.test.mjs) has every suite registered before any test runs.
describe('contract', () => {
  before(setup);

  describe('routes: every client route is served with its method', { concurrency: true }, () => {
    for (const route of ROUTES) {
      it(`${route.m} ${route.p}  (${route.use})`, async (t) => {
        if (route.m !== 'GET' && !fx.owned) return t.skip('read-only against an external server');
        const p = resolve(route, fx.ids, { dummy: true });
        // A wrong-typed body (a JSON array) fails any write's parse with 400: routing is proven
        // without performing the write. Forms go empty.
        const body = route.m === 'GET' ? undefined : route.form ? new FormData() : [];
        const res = await call(route.m, p, body);
        assert.notEqual(
          res.status,
          405,
          `${route.m} ${p}: 405, the server has the path but not the method`
        );
        assert.ok(
          !(res.status === 404 && res.json?.error === UNROUTED),
          `${route.m} ${p}: 404 "${UNROUTED}" — the client calls a route the server does not serve`
        );
      });
    }
  });

  describe('bodies: every GET matches the client type', { concurrency: true }, () => {
    for (const route of ROUTES.filter((r) => r.m === 'GET')) {
      it(`GET ${route.p}`, async (t) => {
        const p = resolve(route, fx.ids, { dummy: false });
        if (p === null) return t.skip(`no id for ${route.p.match(/:([a-zA-Z]+)/g).join(', ')}`);
        const res = await call('GET', p);
        if (res.status === 404 && res.json?.error === UNROUTED)
          return t.skip('unrouted (reported by the routes suite)');
        assert.ok(res.status < 300, `GET ${p} -> ${res.status} ${res.text.slice(0, 300)}`);
        if (route.raw) return;
        assert.ok(
          res.json !== undefined,
          `GET ${p}: not JSON (${res.type}) ${res.text.slice(0, 120)}`
        );
        if (route.ts) {
          const errors = summarize(wireErrors(route.ts, res.json, route.extra));
          assert.deepEqual(
            errors,
            [],
            `GET ${p} does not match ${route.ts}:\n  ${errors.join('\n  ')}`
          );
        } else if (route.zod) {
          assert.ok(route.zod.safeParse, `${route.p}: zod is not a schema (renamed in shared?)`);
          const parsed = route.zod.safeParse(res.json);
          const issues = parsed.success
            ? unknownParts(parsed.data)
            : summarize(parsed.error.issues.map((i) => `$.${i.path.join('.')}: ${i.message}`));
          assert.deepEqual(
            issues,
            [],
            `GET ${p} does not match its shared schema:\n  ${issues.join('\n  ')}`
          );
        }
      });
    }
  });

  describe('messages: newest page first, older pages by beforeSeq', () => {
    // The long seeded chat (300 messages) is the one that pages: `tail` must return its newest
    // N and `beforeSeq` the N that end just before a seq, each naming `afterSeq` so the client
    // knows where the page sits. A live server has no manifest, so this needs the seed.
    const longId = () => fx.manifest?.variants?.chat_claude_3?.ids?.[0];
    const page = async (id, query) =>
      (await call('GET', `/api/conversations/${encodeURIComponent(id)}/messages?${query}`)).json;
    const text = (m) => (m.body.t === 'text' ? m.body.text : '');

    it('tail returns the newest N and the total', async (t) => {
      if (!longId()) return t.skip('no seeded long chat');
      const tail = await page(longId(), 'tail=40');
      assert.equal(tail.messages.length, 40);
      assert.equal(tail.afterSeq, tail.total - 41);
      const all = await page(longId(), `afterSeq=${tail.afterSeq}&limit=500`);
      assert.deepEqual(tail.messages.map(text), all.messages.map(text));
      assert.equal(tail.afterSeq + 1 + tail.messages.length, tail.total);
    });

    it('beforeSeq pages end exactly where the page after them begins', async (t) => {
      if (!longId()) return t.skip('no seeded long chat');
      const tail = await page(longId(), 'tail=40');
      const before = tail.afterSeq + 1;
      const older = await page(longId(), `beforeSeq=${before}&limit=25`);
      assert.equal(older.messages.length, 25);
      assert.equal(older.afterSeq + 1 + older.messages.length, before);
      // The very first page is short, never padded past seq 0.
      const first = await page(longId(), 'beforeSeq=10&limit=25');
      assert.equal(first.afterSeq, -1);
      assert.equal(first.messages.length, 10);
    });

    it('rejects a bad tail, a bad beforeSeq and both at once', async (t) => {
      if (!longId()) return t.skip('no seeded long chat');
      for (const query of ['tail=0', 'tail=x', 'beforeSeq=-1', 'tail=5&beforeSeq=5']) {
        const res = await call(
          'GET',
          `/api/conversations/${encodeURIComponent(longId())}/messages?${query}`
        );
        assert.equal(res.status, 400, query);
      }
    });
  });

  describe('writes: mutation results match BuddyMutationResults', () => {
    it('the setup writes succeeded', (t) => {
      if (!fx.owned) return t.skip('read-only against an external server');
      assert.equal(fx.seedError, undefined, String(fx.seedError?.stack ?? fx.seedError));
    });
    it('every write result matches its type', (t) => {
      if (!fx.owned) return t.skip('read-only against an external server');
      const bad = fx.writes.filter((w) => w.errors.length > 0);
      assert.deepEqual(
        bad.map((w) => `${w.label} -> ${w.type}:\n    ${w.errors.join('\n    ')}`),
        []
      );
    });
  });

  describe('socket: every frame passes classifyServerFrame', () => {
    it('hello, rows, patch and change frames are all valid', async (t) => {
      const frames = await collectFrames({
        // A Buddy write (buddies_changed, channel_changed) and a row change (patch).
        expect: fx.owned ? 3 : 0,
        during: async (socket) => {
          if (!fx.owned) return;
          if (fx.ids.channelId)
            await buddyWrite(
              'channel.post',
              { channelId: fx.ids.channelId },
              { body: 'contract: ws frame' }
            );
          if (fx.ids.conversationId)
            socket.send(
              JSON.stringify({
                type: 'set_conversation_done',
                conversationId: fx.ids.conversationId,
                done: true,
              })
            );
        },
      });
      assert.ok(
        frames.some((f) => f.type === 'hello'),
        `no hello frame; got ${frames.map((f) => f.type).join(',')}`
      );
      const counts = {};
      for (const f of frames) counts[f.type] = (counts[f.type] ?? 0) + 1;
      t.diagnostic(`frames: ${JSON.stringify(counts)}`);
      const invalid = frames
        .map((frame) => ({ frame, verdict: S.classifyServerFrame(frame) }))
        .filter(({ verdict }) => verdict.t !== 'message')
        .map(({ frame, verdict }) => `${frame.type}: ${verdict.t} ${verdict.issues ?? ''}`);
      assert.deepEqual(invalid, []);
      assert.deepEqual(unknownParts(frames.map((frame) => S.classifyServerFrame(frame))), []);
    });
  });
});
