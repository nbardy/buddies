/**
 * crawl.mjs — drive the real SPA against the real Rust server and fail any page that errors.
 * One test per (route, size), so a failure names its page.
 *
 * Why: Rust wrote Option::None as null, the client called .replaceAll on it, and every channel
 * with a purpose-less post hit the error boundary. No test rendered the SPA against real server
 * JSON.
 *
 * What a page fails on: console.error, an uncaught exception, the error boundary, any 4xx/5xx or
 * failed request, a WebSocket error or abnormal close, and an empty #root where the fixture says
 * there is data. Each page also clicks its nav links (client-side transitions) and opens one
 * popover; the composer pages then send a message, alone, after the crawl.
 *
 * Coverage (E2E_CRAWL):
 *   smoke  one page per shell area (home, a tool-heavy chat, a Buddy, the no-purpose channel,
 *          a long thread, a nested task): the pre-push tier.
 *   kinds  (default) one page per route shape × data variant from the manifest: every static
 *          page, every seeded chat, every tab of one full-profile and one default-profile Buddy,
 *          every channel variant (no-purpose, paged, empty, renamed, archived), every thread
 *          root, one DM, two task variants, the sparse workspace. A nav link is clicked once
 *          per size across the crawl, not once per page (the destinations are crawled anyway).
 *   full   every id the fixture has, every Buddy × every tab, nav clicked from every page
 *          (nightly CI).
 * Every tier runs at every size in E2E_SIZES (default desktop,phone: the two shells).
 *
 * Env: E2E_CRAWL, E2E_SIZES=desktop,phone,ipad, E2E_CONCURRENCY=12 (tabs open at once).
 */
import assert from 'node:assert/strict';
import * as fs from 'node:fs';
import * as path from 'node:path';
import { after, describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';
import { WS_PATH } from '@unleashd/shared';
import { launchBrowser, sleep } from './browser.mjs';
import { buddyWrite, fixture, parseWsFrame, teardown } from './harness.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const STAMP = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
const SHOTS = path.join(REPO, 'output/e2e', STAMP);

const TIER = process.env.E2E_CRAWL || 'kinds';
assert.ok(['smoke', 'kinds', 'full'].includes(TIER), `E2E_CRAWL=${TIER}: smoke | kinds | full`);

// The app picks its tree by width alone: matchMedia('(max-width: 768px)') is mobile.
const SIZES = {
  desktop: { width: 1440, height: 900, mobile: false },
  phone: { width: 390, height: 844, mobile: true },
  ipad: { width: 768, height: 1024, mobile: true },
};
const sizeNames = (process.env.E2E_SIZES ?? 'desktop,phone').split(',').map((s) => s.trim());
for (const sizeName of sizeNames) assert.ok(SIZES[sizeName], `unknown size ${sizeName}`);

// Tabs of /buddies/:id/:tab, from the one list the client routes on.
const TABS = [
  ...fs
    .readFileSync(path.join(REPO, 'client/src/components/buddies/buddy-tabs.ts'), 'utf8')
    .match(/EMPLOYEE_TABS = \[([^\]]*)\]/)[1]
    .matchAll(/'([^']+)'/g),
].map((m) => m[1]);

after(teardown);

let fx; // the shared fixture, set when the crawl suite starts
let authHeaders;

async function apiGet(pathname) {
  const res = await fetch(`${fx.url}${pathname}`, { headers: authHeaders });
  if (!res.ok) throw new Error(`GET ${pathname} -> HTTP ${res.status}`);
  return res.json();
}

// ── What to crawl ──────────────────────────────────────────────────────────

/**
 * Conversation ids come over the WebSocket (`hello` carries a bounded recent-first slice, with
 * older pages via `GET /api/conversations`). Buddy rows are the DMs: `?dm=` takes a conversation
 * id, and a Buddies `dm_…` id is not one.
 */
async function wsConversations() {
  const socket = new WebSocket(`${fx.url.replace(/^http/, 'ws')}${WS_PATH}`, {
    headers: authHeaders,
  });
  socket.binaryType = 'arraybuffer';
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('no hello in 20s')), 20_000);
    const ids = new Set();
    const dms = new Map(); // conversation id -> workspace id
    socket.addEventListener('error', () => reject(new Error('ws failed')));
    socket.addEventListener('message', (event) => {
      const message = parseWsFrame(event.data);
      if (message.type === 'hello' || message.type === 'rows')
        for (const row of message.rows) {
          ids.add(row.id);
          if (row.kind?.t === 'buddy' && !row.kind.bg)
            dms.set(row.id, message.buddies?.[row.kind.b]?.[1] ?? null);
        }
      if ((message.type === 'hello' && !message.loading) || message.type === 'ready') {
        clearTimeout(timer);
        socket.close();
        resolve({ ids: [...ids], dms });
      }
    });
  });
}

/**
 * Every crawlable id: { conversations, buddies, workspaces: [{ id, channels, threads, dms,
 * tasks }] }. Manifest first; whatever it lacks comes from the API (the only path against
 * E2E_URL). Requests run in parallel.
 */
async function discover() {
  const m = fx.manifest;
  const found = {
    workspaces: [],
    buddies: m?.buddies ?? [],
    conversations: m?.conversations ?? [],
  };
  found.workspaces = (m?.workspaces ?? []).map((w) => ({
    id: w.id,
    channels: w.channels ?? [],
    threads: (w.threadRoots ?? []).map((rootId) => ({ rootId, channelId: null })),
    dms: [],
    tasks: w.tasks ?? [],
  }));
  const live = wsConversations().catch(() => ({ ids: [], dms: new Map() }));
  if (found.workspaces.length === 0) {
    const overview = await apiGet('/api/buddies/overview').catch(() => []);
    found.workspaces = await Promise.all(
      overview.map(async (ws) => {
        const wid = encodeURIComponent(ws.id);
        const [inbox, tasks] = await Promise.all([
          apiGet(`/api/buddies/workspaces/${wid}/inbox`).catch(() => ({ channels: [] })),
          apiGet(`/api/buddies/tasks?workspaceId=${wid}`).catch(() => []),
        ]);
        const channels = inbox.channels.map((c) => c.channel.id);
        const pages = await Promise.all(
          channels.map((id) =>
            apiGet(`/api/buddies/channels/${encodeURIComponent(id)}/posts?limit=50`).catch(
              () => null
            )
          )
        );
        const threads = pages.flatMap((page, i) =>
          (page?.threads ?? [])
            .slice(0, 2)
            .map((t) => ({ rootId: t.rootId, channelId: channels[i] }))
        );
        found.buddies.push(
          ...(ws.buddies ?? []).filter((b) => b.status === 'active').map((b) => b.id)
        );
        return { id: ws.id, channels, threads, dms: [], tasks: tasks.slice(0, 3).map((t) => t.id) };
      })
    );
  }
  const { ids, dms } = await live;
  if (found.conversations.length === 0) found.conversations = ids.filter((id) => !dms.has(id));
  // DMs come from the rows, never the manifest's Buddies `dm_…` ids (they are not routable).
  for (const [id, workspaceId] of dms)
    found.workspaces.find((w) => w.id === workspaceId)?.dms.push(id);
  // The seed holds no DM conversation, so on a server the run owns the crawl opens one (the
  // client's own `direct.open`) with the first Buddy: the owner <-> Buddy DM page.
  const first = found.workspaces[0];
  if (fx.owned && TIER !== 'smoke' && first && first.dms.length === 0 && found.buddies[0]) {
    const opened = await buddyWrite(fx, 'direct.open', { buddyId: found.buddies[0] }).catch(
      () => null
    );
    if (opened) first.dms.push(opened.conversationId);
  }
  // A manifest names thread roots only; the thread's own channel comes from the API.
  await Promise.all(
    found.workspaces.flatMap((ws) =>
      ws.threads
        .filter((t) => !t.channelId)
        .map(async (t) => {
          const thread = await apiGet(
            `/api/buddies/posts/${encodeURIComponent(t.rootId)}/thread`
          ).catch(() => null);
          t.channelId =
            thread?.root?.channelId ?? thread?.posts?.[0]?.channelId ?? ws.channels[0] ?? null;
        })
    )
  );
  return found;
}

const enc = encodeURIComponent;

/**
 * The pages of a tier, as { name, path, data?, compose? }. `data`: the fixture says this page has
 * content. `want` filters ids to the tier's representatives; full keeps everything.
 */
function buildRoutes(found) {
  const v = (name, i = 0) => fx.manifest?.variants?.[name]?.ids?.[i];
  /** The tier's representatives among `ids`: the named variants when the manifest has them,
   *  else the first `fallback` ids (a live server has no variants). */
  const pick = (ids, variants, fallback) => {
    if (TIER === 'full') return ids;
    const named = variants.map((name) => v(name));
    const chosen = ids.filter((id) => named.includes(id));
    return chosen.length ? chosen : ids.slice(0, fallback);
  };
  const smoke = TIER === 'smoke';

  const routes = smoke
    ? [{ name: 'home', path: '/' }]
    : [
        { name: 'home', path: '/' },
        { name: 'chats', path: '/chats' },
        { name: 'done', path: '/done' },
        { name: 'search', path: '/search' },
        { name: 'channels-index', path: '/channels' },
        { name: 'buddies', path: '/buddies' },
      ];

  // Chats: every seeded transcript variant is its own page (5); smoke takes the tool-heavy one.
  const chats = smoke
    ? pick(found.conversations, ['chat_claude_2'], 1)
    : TIER === 'full'
      ? found.conversations
      : found.conversations.slice(0, fx.manifest ? Infinity : 2);
  for (const [i, id] of chats.entries())
    routes.push({
      name: `chat-${id}`,
      path: `/chat/${enc(id)}`,
      data: true,
      compose: i === 0 && !smoke ? 'chat' : undefined,
    });

  // Buddies: every tab of a full-profile and a default-profile Buddy; the soul-only Buddy's
  // memory tab; the archived author's landing page.
  const tabsOf = new Map();
  if (TIER === 'full') for (const id of found.buddies) tabsOf.set(id, TABS);
  else if (smoke)
    for (const id of pick(found.buddies, ['buddy_full_profile'], 1)) tabsOf.set(id, []);
  else {
    for (const id of pick(found.buddies, ['buddy_full_profile', 'buddy_default_profile'], 1))
      tabsOf.set(id, TABS);
    const soulOnly = v('memory_soul_only');
    if (soulOnly && !tabsOf.has(soulOnly)) tabsOf.set(soulOnly, ['memory']);
    const archived = v('post_by_archived_buddy', 1);
    if (archived && !tabsOf.has(archived)) tabsOf.set(archived, []);
  }
  for (const [id, tabs] of tabsOf) {
    routes.push({ name: `buddy-${id}`, path: `/buddies/${enc(id)}`, data: true });
    for (const tab of tabs)
      routes.push({ name: `buddy-${id}-${tab}`, path: `/buddies/${enc(id)}/${tab}`, data: true });
  }

  // #general (channels[0]) holds the purpose-less post (post_no_purpose) and most post variants.
  const channelPick = (ws) =>
    TIER === 'full'
      ? ws.channels
      : [
          ...new Set([
            ws.channels[0],
            ...(smoke
              ? []
              : pick(
                  ws.channels,
                  ['channel_paged', 'channel_empty', 'channel_renamed', 'channel_archived'],
                  2
                )),
          ]),
        ].filter(Boolean);
  const threadPick = (ws) =>
    smoke
      ? ws.threads.filter((t) => t.rootId === (v('thread_long') ?? ws.threads[0]?.rootId))
      : ws.threads; // the manifest names 3 roots: all are variants
  // `task_channel` names a `tc_` channel, not a task: the nested initiative stands in for it.
  const taskPick = (ws) =>
    pick(ws.tasks, smoke ? ['task_nested'] : ['task_nested', 'task_paused'], 1);

  let composeChannel = !smoke;
  for (const [index, ws] of found.workspaces.entries()) {
    const base = `/buddies/workspaces/${enc(ws.id)}`;
    const first = index === 0;
    // Past the first, a workspace (the sparse one) adds only its empty-workspace pages.
    if (!smoke) {
      routes.push({ name: `ws-${ws.id}-activity`, path: base });
      routes.push({ name: `ws-${ws.id}-channels`, path: `${base}/channels` });
      if (first || TIER === 'full') {
        routes.push({ name: `ws-${ws.id}-landing`, path: `${base}/channels?view=home` });
        routes.push({ name: `ws-${ws.id}-threads`, path: `${base}/channels?view=threads` });
      }
    }
    if (!first && TIER !== 'full') continue;
    for (const c of channelPick(ws)) {
      routes.push({
        name: `ws-${ws.id}-channel-${c}`,
        path: `${base}/channels?channel=${enc(c)}`,
        data: true,
        compose: composeChannel ? 'channel' : undefined,
      });
      composeChannel = false;
    }
    for (const t of threadPick(ws))
      if (t.channelId)
        routes.push({
          name: `ws-${ws.id}-thread-${t.rootId}`,
          path: `${base}/channels?channel=${enc(t.channelId)}&thread=${enc(t.rootId)}`,
          data: true,
        });
    for (const dm of TIER === 'full' ? ws.dms : smoke ? [] : ws.dms.slice(0, 1))
      routes.push({
        name: `ws-${ws.id}-dm-${dm}`,
        path: `${base}/channels?dm=${enc(dm)}`,
        data: true,
      });
    for (const task of taskPick(ws))
      routes.push({
        name: `ws-${ws.id}-task-${task}`,
        path: `${base}/channels?task=${enc(task)}`,
        data: true,
      });
    if (!smoke)
      for (const b of found.buddies.slice(0, 1))
        routes.push({
          name: `ws-${ws.id}-workers-${b}`,
          path: `${base}/channels?workers=${enc(b)}`,
        });
  }
  return routes;
}

// ── Page checks ────────────────────────────────────────────────────────────

const rootText = `(() => {
  const el = document.querySelector('#root');
  return el ? el.innerText.trim().length : 0;
})()`;

const boundaryText = `(() => {
  const el = document.querySelector('.client-error-fallback');
  return el ? el.innerText.slice(0, 400) : null;
})()`;

/** Wait for the page to be ready, then (where data is expected) for #root to hold text. */
async function settle(page, { expectContent }) {
  await page.ready({ timeoutMs: 10_000 });
  const deadline = Date.now() + (expectContent ? 5000 : 0);
  let length = await page.evaluate(rootText);
  while (length < 40 && Date.now() < deadline) {
    await sleep(100);
    length = await page.evaluate(rootText);
  }
  return length;
}

async function checkNow(page, label, issues) {
  const boundary = await page.evaluate(boundaryText);
  if (boundary) issues.add(`${label}: error boundary shown: ${boundary.replace(/\s+/g, ' ')}`);
  for (const ws of await page.wsFailures()) issues.add(`${label}: websocket ${ws}`);
}

const NAV_LINKS = `(() => {
  const here = location.pathname + location.search;
  const seen = new Set();
  const out = [];
  for (const a of document.querySelectorAll('nav a[href^="/"], [role=tablist] a[href^="/"], aside a[href^="/"], header a[href^="/"]')) {
    const href = a.getAttribute('href');
    if (seen.has(href) || href === here || /logout|sign-?out|\\/api\\//i.test(href)) continue;
    const r = a.getBoundingClientRect();
    if (r.width < 2 || r.height < 2) continue;
    seen.add(href);
    out.push(href);
    if (out.length >= 10) break;
  }
  return out;
})()`;

const centerOf = (selectorExpr) => `(() => {
  const el = ${selectorExpr};
  if (!el) return null;
  el.scrollIntoView({ block: 'center' });
  const r = el.getBoundingClientRect();
  return r.width < 2 || r.height < 2 ? null : { x: r.x + r.width / 2, y: r.y + r.height / 2 };
})()`;

/** size -> hrefs already clicked somewhere in this crawl (unused in full: every page clicks). */
const clicked = new Map(sizeNames.map((s) => [s, new Set()]));

async function clickNav(page, issues, label, sizeName) {
  const hrefs = await page.evaluate(NAV_LINKS);
  const done = clicked.get(sizeName);
  for (const href of hrefs) {
    if (TIER !== 'full' && done.has(href)) continue;
    const at = await page.evaluate(
      centerOf(`document.querySelector('a[href=' + JSON.stringify(${JSON.stringify(href)}) + ']')`)
    );
    if (!at) continue;
    done.add(href);
    await page.clickAt(at.x, at.y);
    await page.ready({ timeoutMs: 5000 });
    await checkNow(page, `${label} after click ${href}`, issues);
  }
}

async function openPopover(page, issues, label) {
  const at = await page.evaluate(
    centerOf(
      `[...document.querySelectorAll('button[aria-haspopup], button[aria-expanded="false"]')].find((b) => { const r = b.getBoundingClientRect(); return r.width > 2 && r.height > 2 && !b.disabled; })`
    )
  );
  if (!at) return;
  await page.clickAt(at.x, at.y);
  await page.ready({ timeoutMs: 3000 });
  await checkNow(page, `${label} popover`, issues);
  await page.key('Escape');
}

/** Type into the page's composer and send. The sandbox has no agent CLIs: refusal is fine, a crash is not. */
async function compose(page, issues, label, kind) {
  const findComposer = centerOf(
    `[...document.querySelectorAll('textarea, [contenteditable="true"], [role=textbox]')].find((e) => { const r = e.getBoundingClientRect(); return r.width > 2 && r.height > 2 && !e.disabled && !e.readOnly; })`
  );
  // The composer can mount after the page is ready (behind the transcript): give it 5 s.
  let at = await page.evaluate(findComposer);
  for (const deadline = Date.now() + 5000; !at && Date.now() < deadline; ) {
    await sleep(100);
    at = await page.evaluate(findComposer);
  }
  if (!at) {
    issues.add(`${label}: no composer found to type into`);
    return;
  }
  // The sandbox has no agent CLIs, so the send may be refused: a logged error or a 4xx/5xx is
  // tolerated, an uncaught exception is not. (A pause flag here once dropped exceptions too.)
  const mark = page.problems.length;
  const frames = page.frameMark();
  await page.clickAt(at.x, at.y);
  await page.type(`e2e crawl ping ${Date.now()}`);
  await page.key('Enter');
  await page.ready({ timeoutMs: 3000 });
  // A button's name is its aria-label, else its title, else its text: the channel composer's
  // Send is a plain text button, and `getAttribute('aria-label') ?? b.title` stopped at the
  // empty title, so on a phone (Return is a newline there) nothing was ever sent.
  const send = await page.evaluate(
    centerOf(
      `[...document.querySelectorAll('button')].find((b) => /^send/i.test((b.getAttribute('aria-label') || b.title || b.textContent || '').trim()) && !b.disabled)`
    )
  );
  if (send) await page.clickAt(send.x, send.y);
  // The server answers a send over the socket after the request settles: a chat's spawn failure
  // as its own conversation's attempt patch, a channel post as `channel_changed`. Wait for it
  // (or 3 s), then for the page to render it. A channel post needs no agent CLI, so it must land.
  const answered = await page.waitForFrame(
    (frame) => frame.includes('"t":"attempt"') || frame.includes('"type":"channel_changed"'),
    frames,
    3000
  );
  if (kind === 'channel' && !answered) issues.add(`${label}: the post was never sent`);
  await page.ready({ timeoutMs: 6000 });
  const during = page.problems.splice(mark);
  for (const e of during.filter((p) => p.kind === 'exception'))
    issues.add(`${label}: exception while sending: ${e.text}`);
  await checkNow(page, `${label} after send`, issues);
}

/** Load a route, then check the page; a failure leaves a screenshot and names every issue. */
async function visit(route, sizeName, steps) {
  const name = `${route.name} @${sizeName}`;
  const page = await browser.openPage(SIZES[sizeName]);
  const issues = new Set();
  try {
    await page.goto(new URL(route.path, fx.url).href);
    const painted = await settle(page, { expectContent: !!route.data });
    if (route.data && painted < 40)
      issues.add(`empty main region (${painted} chars) where data exists`);
    await checkNow(page, 'load', issues);
    await steps(page, issues);
    for (const p of page.problems) issues.add(`${p.kind}: ${p.text}`);
    if (issues.size) {
      const shot = path.join(SHOTS, `${name.replace(/[^\w@.-]+/g, '_')}.webp`);
      await page.screenshot(shot).catch(() => {});
      assert.fail(`${route.path}\n  - ${[...issues].join('\n  - ')}\n  screenshot: ${shot}`);
    }
  } finally {
    await page.close();
  }
}

// ── Test registration ──────────────────────────────────────────────────────

let browser;

/**
 * Discovery, Chrome and the login run when the suite starts, never at import: e2e.test.mjs
 * imports the contract first, and its writes (a DM among them) must land before discovery. The
 * suite's tests are registered from what discovery found.
 */
describe('crawl', async () => {
  fx = await fixture();
  authHeaders = fx.token ? { Authorization: `Bearer ${fx.token}` } : {};
  const launched = launchBrowser();
  const [found] = await Promise.all([discover(), launched, fx.spa]);
  browser = await launched;
  after(browser.close);
  const routes = buildRoutes(found);

  // One login covers every tab: ?token= sets the gate's cookie on the shared profile.
  {
    const login = await browser.openPage(SIZES.desktop);
    const u = new URL('/', fx.url);
    if (fx.token) u.searchParams.set('token', fx.token);
    await login.goto(u.href);
    await login.ready({ timeoutMs: 5000 });
    await login.close();
  }

  describe(`crawl (${TIER})`, { concurrency: Number(process.env.E2E_CONCURRENCY ?? 12) }, () => {
    it('discovered something to crawl', () => {
      assert.ok(routes.length >= 6, `only ${routes.length} routes; fixture has no data?`);
    });
    for (const sizeName of sizeNames)
      for (const route of routes)
        it(`${route.name} @${sizeName}`, { timeout: 60_000 }, () =>
          visit(route, sizeName, async (page, issues) => {
            await clickNav(page, issues, 'nav', sizeName);
            await openPopover(page, issues, 'menu');
          })
        );
  });

  // Sending starts a turn, and with no agent CLI on PATH the spawn fails. The Node-era port
  // broadcast that as an unscoped `error` frame to EVERY socket, which failed whichever pages were
  // open; it is scoped to its conversation now, but sends still run alone, after the crawl, on the
  // page as loaded (the nav clicks used to move a phone off the page before it typed).
  describe('compose', { concurrency: 1 }, () => {
    for (const sizeName of sizeNames)
      for (const route of routes.filter((r) => r.compose))
        it(`${route.name} @${sizeName}`, { timeout: 60_000 }, () =>
          visit(route, sizeName, (page, issues) =>
            compose(page, issues, `compose(${route.compose})`, route.compose)
          )
        );
  });
});
