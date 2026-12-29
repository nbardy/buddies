import assert from 'node:assert/strict';
import { register } from 'node:module';
import test from 'node:test';
import type { ExpeditionRow } from '@unleashd/shared';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { CODEX_INSTALLED, buddyFixture, rosterFixture } from './fixtures/buddy-roster';
import { inboxFixture, publicChannel } from './fixtures/channel-posts';

register(
  `data:text/javascript,${encodeURIComponent(`
    export async function load(url, context, nextLoad) {
      if (url.endsWith('.css')) return { format: 'module', source: '', shortCircuit: true };
      return nextLoad(url, context);
    }
  `)}`,
  import.meta.url
);

const { Provider } = await import('jotai');
const { jotaiStore } = await import('../src/atoms/store');
const { loadResource } = await import('../src/atoms/resources');
const { rowsAtom } = await import('../src/atoms/conversations');
const { syntheticConversation } = await import('./fixtures/synthetic-conversations');
const {
  expeditionInWorkspace,
  expeditionProjectLabel,
  resolveExpeditionWorkspace,
  sortExpeditions,
} = await import('../src/components/buddies/expedition-data');
const { channelsHref, channelsView } = await import('../src/components/buddies/channels-view');
const { ChannelBrowser } = await import('../src/components/buddies/ChannelBrowser');
const { workspaceDirectory } = await import('../src/components/buddies/channel-data');
const { AllExpeditionsPage } = await import('../src/components/buddies/ExpeditionsView');
const { WorkspaceHome } = await import('../src/components/buddies/WorkspaceHome');
const { ChannelsMobile } = await import('../src/mobile/channels/ChannelsMobile');
const { isImmersiveChannelRoute } = await import('../src/mobile/channels/channel-route');
const { ShellMobile } = await import('../src/mobile/components/ShellMobile');
const { mobilePrimarySectionForPath } = await import('../src/utils/conversation-route-state');

const makeRow = (overrides: Partial<ExpeditionRow> & { id: string }): ExpeditionRow => ({
  workspaceId: 'local',
  at: Date.parse('2026-12-29T01:00:00Z'),
  updatedAt: Date.parse('2026-12-29T02:00:00Z'),
  managerId: '',
  status: 'running',
  goal: `Goal for ${overrides.id}`,
  budget: { usd: 50, hours: 8 },
  spend: 12.5,
  reserved: 0,
  steps: [],
  questions: [],
  ...overrides,
});

const WORKSPACES = [
  { id: 'ws-parent', name: 'Git Portfolio', rootPath: '/Users/me/git' },
  { id: 'ws-bball', name: 'basketball_model', rootPath: '/Users/me/git/basketball_model' },
  { id: 'ws-buddies', name: 'Buddies', rootPath: '/Users/me/git/buddies' },
];

test('local expeditions resolve to the most specific matching workspace rootPath', () => {
  const nested = makeRow({
    id: 'local-bball',
    workspaceId: 'local',
    repo: '/Users/me/git/basketball_model',
  });
  const worktree = makeRow({
    id: 'wt-bball',
    workspaceId: 'local',
    repo: '/Users/me/git/_wt/bball-exp',
    mainRepo: '/Users/me/git/basketball_model',
  });
  const loft = makeRow({
    id: 'local-loft',
    workspaceId: 'local',
    repo: '/Users/me/git/loft',
  });

  assert.equal(resolveExpeditionWorkspace(nested, WORKSPACES)?.id, 'ws-bball');
  assert.equal(
    expeditionInWorkspace(nested, 'ws-bball', '/Users/me/git/basketball_model', WORKSPACES),
    true
  );
  assert.equal(expeditionInWorkspace(nested, 'ws-parent', '/Users/me/git', WORKSPACES), false);
  assert.equal(resolveExpeditionWorkspace(worktree, WORKSPACES)?.id, 'ws-bball');
  assert.equal(resolveExpeditionWorkspace(loft, WORKSPACES)?.id, 'ws-parent');
  assert.deepEqual(expeditionProjectLabel(loft, WORKSPACES), {
    name: 'loft',
    workspaceId: 'ws-parent',
  });
  assert.deepEqual(expeditionProjectLabel(nested, WORKSPACES), {
    name: 'basketball_model',
    workspaceId: 'ws-bball',
  });
  assert.deepEqual(expeditionProjectLabel(loft, []), { name: 'loft', workspaceId: null });
});

test('sortExpeditions orders attention first, then running, paused, and settled by recency', () => {
  const ordered = sortExpeditions([
    makeRow({ id: 'done', status: 'met', updatedAt: 900 }),
    makeRow({ id: 'run-old', status: 'running', updatedAt: 100 }),
    makeRow({ id: 'paused', status: 'paused', updatedAt: 500 }),
    makeRow({ id: 'run-new', status: 'running', updatedAt: 400 }),
    makeRow({ id: 'proposed', status: 'proposed', updatedAt: 200 }),
    makeRow({
      id: 'waiting',
      status: 'running',
      updatedAt: 50,
      questions: [{ key: 'q1', question: 'Continue?', kind: 'confirm' }],
    }),
  ]);
  assert.deepEqual(
    ordered.map((r) => r.id),
    ['waiting', 'proposed', 'run-new', 'run-old', 'paused', 'done']
  );
});

test('expeditions URL grammar and mobile shell routing keep tab bar and active section', () => {
  assert.deepEqual(channelsView('?view=expeditions'), { kind: 'expeditions' });
  assert.deepEqual(channelsView('?view=expeditions&expedition=exp_1'), {
    kind: 'expeditions',
    expeditionId: 'exp_1',
  });
  assert.equal(
    channelsHref('ws-bball', { kind: 'expeditions', expeditionId: 'exp_1' }),
    '/buddies/workspaces/ws-bball/channels?view=expeditions&expedition=exp_1'
  );
  assert.equal(
    isImmersiveChannelRoute('/buddies/workspaces/ws-bball/channels', '?view=expeditions'),
    false
  );
  assert.equal(mobilePrimarySectionForPath('/expeditions'), 'expeditions');

  const shellHtml = renderToStaticMarkup(
    <MemoryRouter initialEntries={['/expeditions']}>
      <Provider store={jotaiStore}>
        <Routes>
          <Route element={<ShellMobile />}>
            <Route path="*" element={null} />
          </Route>
        </Routes>
      </Provider>
    </MemoryRouter>
  );
  const current = shellHtml.match(/<a [^>]*aria-current="page"[^>]*>/g) ?? [];
  assert.equal(current.length, 1);
  assert.match(current[0], /aria-label="Expeditions"/);
});

test('workspace Expeditions view and global All Expeditions view render real telemetry and controls', async () => {
  const lead = buddyFixture({ id: 'lead', name: 'Lead', role: 'Lead', workspaceId: 'ws-bball' });
  const overview = [
    rosterFixture([lead], {
      id: 'ws-bball',
      name: 'basketball_model',
      rootPath: '/Users/me/git/basketball_model',
    }),
    rosterFixture([], {
      id: 'ws-buddies',
      name: 'Buddies',
      rootPath: '/Users/me/git/buddies',
    }),
  ];
  const rows: ExpeditionRow[] = [
    makeRow({
      id: 'exp_live_bball',
      workspaceId: 'ws-bball',
      workspaceName: 'basketball_model',
      repo: '/Users/me/git/basketball_model',
      status: 'running',
      goal: 'V5 12h Spot GPU training run',
      spend: 14.5,
      steps: [
        {
          key: 'w1/train',
          who: 'codex:gpt-6.3-astra',
          state: 'running',
          cost: 8,
          conversationId: 'conv-step-1',
        },
        {
          key: 'w1/check',
          who: 'command',
          state: 'failed',
          cost: 0,
          why: 'missing dataset checkpoint',
        },
      ],
    }),
    makeRow({
      id: 'exp_done_bball',
      workspaceId: 'local',
      repo: '/Users/me/git/basketball_model',
      status: 'met',
      goal: 'Completed V5 pretrain run',
      spend: 25,
    }),
    makeRow({
      id: 'exp_loft',
      workspaceId: 'local',
      repo: '/Users/me/git/loft',
      status: 'running',
      goal: '8-Hour Human Heads Expedition',
      spend: 58.72,
    }),
  ];

  await loadResource({ key: '/api/buddies/overview', load: async () => overview });
  await loadResource({ key: '/api/expeditions', load: async () => rows });
  await loadResource({ key: '/api/expeditions/exp_live_bball', load: async () => rows[0] });
  await loadResource({ key: '/api/expeditions/exp_loft', load: async () => rows[2] });
  await loadResource({
    key: '/api/buddies/workspaces/ws-bball/inbox',
    load: async () =>
      inboxFixture([{ channel: publicChannel('ch_gen', 'general', 'ws-bball'), unread: 0 }]),
  });
  await loadResource({ key: '/api/buddies/workspaces/ws-bball/tasks', load: async () => [] });

  jotaiStore.set(
    rowsAtom,
    new Map([['conv-step-1', syntheticConversation(1, { id: 'conv-step-1' })]])
  );

  try {
    // 1. Desktop workspace view shows workspace's live + history runs, rail badge, step why, transcript link, Pause button, and All running link.
    const directory = workspaceDirectory(overview, 'ws-bball', [], CODEX_INSTALLED);
    const desktopWorkspace = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/?view=expeditions']}>
        <Provider store={jotaiStore}>
          <ChannelBrowser
            workspaceId="ws-bball"
            directory={directory}
            availableConversationIds={new Set(['conv-step-1'])}
          />
        </Provider>
      </MemoryRouter>
    );
    assert.match(desktopWorkspace, /Expeditions/);
    assert.match(desktopWorkspace, /All running \(2\)/);
    assert.match(desktopWorkspace, /V5 12h Spot GPU training run/);
    assert.match(desktopWorkspace, /Completed V5 pretrain run/);
    assert.doesNotMatch(desktopWorkspace, /8-Hour Human Heads Expedition/);
    assert.match(desktopWorkspace, /missing dataset checkpoint/);
    assert.match(desktopWorkspace, /href="\/chat\/conv-step-1"/);
    assert.match(desktopWorkspace, />Pause</);

    // 2. Global "All expeditions running" page defaults to Running (both live runs across workspaces, excludes completed run).
    const globalRunning = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/expeditions']}>
        <Provider store={jotaiStore}>
          <AllExpeditionsPage frame="desktop" />
        </Provider>
      </MemoryRouter>
    );
    assert.match(globalRunning, /All expeditions/);
    assert.match(globalRunning, /2 running across workspaces/);
    assert.match(globalRunning, /V5 12h Spot GPU training run/);
    assert.match(globalRunning, /8-Hour Human Heads Expedition/);
    assert.doesNotMatch(globalRunning, /Completed V5 pretrain run/);

    // 3. Global view with ?filter=all includes completed runs in History.
    const globalAll = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/expeditions?filter=all']}>
        <Provider store={jotaiStore}>
          <AllExpeditionsPage frame="desktop" />
        </Provider>
      </MemoryRouter>
    );
    assert.match(globalAll, /Completed V5 pretrain run/);
    assert.match(globalAll, /History \(1\)/);

    // 4. Mobile workspace Channels Home shows Expeditions row and ?view=expeditions renders the workspace expeditions list.
    const mobileHome = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/buddies/workspaces/ws-bball/channels']}>
        <Provider store={jotaiStore}>
          <Routes>
            <Route path="/buddies/workspaces/:workspaceId/channels" element={<ChannelsMobile />} />
          </Routes>
        </Provider>
      </MemoryRouter>
    );
    assert.match(mobileHome, /mobile-channels-row__name[^"]*">Expeditions</);

    const mobileExpeditions = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/buddies/workspaces/ws-bball/channels?view=expeditions']}>
        <Provider store={jotaiStore}>
          <Routes>
            <Route path="/buddies/workspaces/:workspaceId/channels" element={<ChannelsMobile />} />
          </Routes>
        </Provider>
      </MemoryRouter>
    );
    assert.match(mobileExpeditions, /V5 12h Spot GPU training run/);
    assert.match(mobileExpeditions, /href="\/expeditions"/);

    // 5. WorkspaceHome (/) shows Expeditions nav link and live Running expeditions strip.
    const homeHtml = renderToStaticMarkup(
      <MemoryRouter initialEntries={['/']}>
        <Provider store={jotaiStore}>
          <WorkspaceHome />
        </Provider>
      </MemoryRouter>
    );
    assert.match(homeHtml, /href="\/expeditions"[^>]*>Expeditions</);
    assert.match(homeHtml, /Running expeditions/);
    assert.match(homeHtml, /8-Hour Human Heads Expedition/);
  } finally {
    jotaiStore.set(rowsAtom, new Map());
  }
});
