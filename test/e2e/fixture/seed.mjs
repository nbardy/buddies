#!/usr/bin/env node
/**
 * seed.mjs — build a fixture root the Rust server boots on.
 *
 *   import { seed } from './fixture/seed.mjs';
 *   const manifest = await seed(root);        // writes <root>/manifest.json
 *   node test/e2e/fixture/seed.mjs <root>     // same, from a shell
 *
 * Layout (harness.mjs points the server here):
 *   <root>/buddies/buddies-v3.sqlite   Buddies store, written by crates/unleashd-fixtures through
 *                                      the crate's own API (never SQL)
 *   <root>/repos/<workspace>/          workspace folders
 *   <root>/home/.claude/projects/…     Claude transcripts  } general chats, found by the
 *   <root>/home/.codex/sessions/…      Codex transcripts   } server under HOME=<root>/home
 *   <root>/manifest.json               ids + `variants` (what each seeded case covers)
 *
 * Structure is fixed; Buddies ids and post timestamps come from the crate (UUIDv7, now).
 * Transcript ids and timestamps are fixed.
 */
import { spawnSync } from 'node:child_process';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { rustServerBinary } from '../../../tools/ensure-rust-server.mjs';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const CRATES = path.join(REPO, 'crates');
// Beside the server: under CARGO_TARGET_DIR, crates/target held no binary and every e2e failed.
const BINARY = path.join(path.dirname(rustServerBinary(REPO)), 'unleashd-fixtures');
const AGENT_BUILD = path.join(os.homedir(), '.local/bin/agent-build');
/** The binary is stale when any of these is newer. */
const INPUTS = [
  'Cargo.toml',
  'Cargo.lock',
  'unleashd-fixtures/Cargo.toml',
  'unleashd-fixtures/src',
  'unleashd-buddies/Cargo.toml',
  'unleashd-buddies/src',
];

function newestMtime(p) {
  const stat = fs.statSync(p);
  if (!stat.isDirectory()) return stat.mtimeMs;
  return fs
    .readdirSync(p)
    .reduce((max, name) => Math.max(max, newestMtime(path.join(p, name))), stat.mtimeMs);
}

/** Builds the seeder when its sources are newer than the binary. */
export function ensureSeeder() {
  const built = fs.existsSync(BINARY) ? fs.statSync(BINARY).mtimeMs : 0;
  const newest = Math.max(...INPUTS.map((p) => newestMtime(path.join(CRATES, p))));
  if (built >= newest) return BINARY;
  // On the owner's Mac every build goes through agent-build (it queues; 69 = gave up waiting).
  // CI has no agent-build and builds directly.
  const viaQueue = fs.existsSync(AGENT_BUILD);
  for (let attempt = 1; ; attempt++) {
    const [cmd, args] = viaQueue
      ? [AGENT_BUILD, ['--light', '--max-wait', '60', 'cargo', 'build', '-p', 'unleashd-fixtures']]
      : ['cargo', ['build', '-p', 'unleashd-fixtures']];
    const run = spawnSync(cmd, args, { cwd: CRATES, stdio: ['ignore', 'inherit', 'inherit'] });
    if (run.status === 0) return BINARY;
    if (!(viaQueue && run.status === 69 && attempt < 3)) {
      throw new Error(`building unleashd-fixtures failed (exit ${run.status})`);
    }
  }
}

/** A root is reseeded only when empty or when it holds a previous seed (its manifest). */
function prepareRoot(root) {
  if (fs.existsSync(root) && fs.readdirSync(root).length > 0) {
    if (!fs.existsSync(path.join(root, 'manifest.json'))) {
      throw new Error(`${root} is not empty and holds no manifest.json; refusing to overwrite it`);
    }
    fs.rmSync(root, { recursive: true, force: true });
  }
  for (const dir of ['buddies', 'repos', 'home', 'agent-viewer', 'checkout']) {
    fs.mkdirSync(path.join(root, dir), { recursive: true });
  }
}

const jsonl = (rows) => rows.map((r) => `${JSON.stringify(r)}\n`).join('');

function write(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text);
}

/** `2026-12-01T10:00:00.000Z` plus `s` seconds. */
const at = (base, s) => new Date(Date.parse(base) + s * 1000).toISOString();

const USAGE = {
  input_tokens: 12,
  output_tokens: 240,
  cache_read_input_tokens: 41000,
  cache_creation_input_tokens: 2800,
};

function claudeTranscript(sessionId, cwd, base, turns) {
  let parent = null;
  let n = 0;
  const line = (row) => {
    const uuid = `${sessionId.slice(0, 24)}${String(++n).padStart(12, '0')}`;
    const out = { parentUuid: parent, uuid, sessionId, cwd, version: '2.1.283', ...row };
    parent = uuid;
    return out;
  };
  const user = (content, t) =>
    line({ type: 'user', timestamp: at(base, t), message: { role: 'user', content } });
  const assistant = (id, content, t) =>
    line({
      type: 'assistant',
      timestamp: at(base, t),
      message: { id, model: 'claude-opus-5-5', role: 'assistant', usage: USAGE, content },
    });
  return turns({ user, assistant, line });
}

/** Claude: a short chat, a tool-heavy one with sub-agents, and a long one. */
function claudeChats(home, cwd) {
  const dir = path.join(home, '.claude/projects', cwd.replace(/[/.]/g, '-'));
  const chats = [];
  const add = (id, rows, covers) => {
    write(path.join(dir, `${id}.jsonl`), jsonl(rows));
    chats.push({ id, provider: 'claude', covers });
  };

  add(
    '0c1a0de0-0000-4000-8000-000000000001',
    claudeTranscript(
      '0c1a0de0-0000-4000-8000-000000000001',
      cwd,
      '2026-12-01T10:00:00.000Z',
      (t) => [
        t.user('What does skip_serializing_if do in serde?', 0),
        t.assistant('msg_short_1', [{ type: 'thinking', thinking: 'Explain briefly.' }], 2),
        t.assistant(
          'msg_short_1',
          [
            {
              type: 'text',
              text: 'It omits a field from the output when the predicate is true, e.g. `Option::is_none` leaves `None` out instead of writing `null`.',
            },
          ],
          3
        ),
        { type: 'ai-title', aiTitle: 'serde skip_serializing_if' },
      ]
    ),
    'short Claude chat with an ai-title'
  );

  const agentInput = {
    description: 'Audit Option fields',
    prompt: 'List every Option field without skip_serializing_if',
    subagent_type: 'general-purpose',
  };
  add(
    '0c1a0de0-0000-4000-8000-000000000002',
    claudeTranscript(
      '0c1a0de0-0000-4000-8000-000000000002',
      cwd,
      '2026-12-02T09:00:00.000Z',
      (t) => [
        t.user('Find the null crash in channels and fix it.', 0),
        t.assistant('msg_tools_1', [{ type: 'text', text: 'Reading the post type first.' }], 2),
        t.assistant(
          'msg_tools_1',
          [
            {
              type: 'tool_use',
              id: 'toolu_read_1',
              name: 'Read',
              input: { file_path: `${cwd}/crates/unleashd-buddies/src/types.rs` },
            },
          ],
          3
        ),
        t.user(
          [
            {
              type: 'tool_result',
              tool_use_id: 'toolu_read_1',
              content: 'pub struct Post {\n    pub purpose: Option<String>,\n}',
            },
          ],
          4
        ),
        t.assistant(
          'msg_tools_2',
          [
            {
              type: 'tool_use',
              id: 'toolu_bash_1',
              name: 'Bash',
              input: { command: 'cargo test -p unleashd-buddies', description: 'Run crate tests' },
            },
          ],
          6
        ),
        t.user(
          [
            {
              type: 'tool_result',
              tool_use_id: 'toolu_bash_1',
              content: 'test result: ok. 212 passed; 0 failed',
            },
          ],
          40
        ),
        t.assistant(
          'msg_tools_3',
          [{ type: 'tool_use', id: 'toolu_agent_1', name: 'Agent', input: agentInput }],
          41
        ),
        t.user(
          [
            {
              type: 'tool_result',
              tool_use_id: 'toolu_agent_1',
              content: 'Found 41 Option fields; 0 missing the attribute.',
            },
          ],
          90
        ),
        t.assistant(
          'msg_tools_4',
          [
            {
              type: 'tool_use',
              id: 'toolu_task_1',
              name: 'Task',
              input: {
                description: 'Check the client',
                prompt: 'grep for .replaceAll on optional fields',
              },
            },
          ],
          91
        ),
        t.user(
          [
            {
              type: 'tool_result',
              tool_use_id: 'toolu_task_1',
              content: 'One call site, now guarded.',
            },
          ],
          120
        ),
        t.assistant(
          'msg_tools_5',
          [
            {
              type: 'text',
              text: 'Fixed: every Option now carries `skip_serializing_if`. Tests pass.',
            },
          ],
          122
        ),
        { type: 'custom-title', customTitle: 'Fix the channel null crash' },
      ]
    ),
    'Claude chat with Read/Bash tool calls and two sub-agents (Agent, Task), custom title'
  );

  add(
    '0c1a0de0-0000-4000-8000-000000000003',
    claudeTranscript(
      '0c1a0de0-0000-4000-8000-000000000003',
      cwd,
      '2026-11-20T08:00:00.000Z',
      (t) => {
        const rows = [];
        for (let i = 0; i < 150; i++) {
          rows.push(t.user(`Step ${i + 1}: continue the refactor of module ${i % 9}.`, i * 60));
          rows.push(
            t.assistant(
              `msg_long_${i}`,
              [
                {
                  type: 'text',
                  text: `Done with step ${i + 1}.\n\n${'Detail line about the change. '.repeat(1 + (i % 7))}\n\n\`\`\`ts\nconst step = ${i + 1};\n\`\`\``,
                },
              ],
              i * 60 + 30
            )
          );
        }
        return rows;
      }
    ),
    'long Claude chat: 300 messages (pages the message endpoint)'
  );
  return chats;
}

/** Codex: one completed session with a tool call, one with an interrupted turn. */
function codexChats(home, cwd) {
  const chats = [];
  const row = (base, s, type, payload) => ({ timestamp: at(base, s), type, payload });
  const add = (id, stamp, rows, covers) => {
    const day = stamp.slice(0, 10).split('-');
    const file = `rollout-${stamp.replace(/:/g, '-').slice(0, 19)}-${id}.jsonl`;
    write(path.join(home, '.codex/sessions', ...day, file), jsonl(rows));
    chats.push({ id, provider: 'codex', covers });
  };

  const b1 = '2026-12-03T14:00:00.000Z';
  add(
    '0c0dec00-0000-4000-8000-000000000001',
    b1,
    [
      row(b1, 0, 'session_meta', {
        id: '0c0dec00-0000-4000-8000-000000000001',
        cwd,
        originator: 'codex_cli_rs',
        cli_version: '0.80.0',
      }),
      row(b1, 0, 'turn_context', { cwd, model: 'gpt-6-sol', approval_policy: 'never' }),
      row(b1, 1, 'event_msg', { type: 'task_started', turn_id: 'turn-1' }),
      row(b1, 1, 'response_item', {
        type: 'message',
        role: 'user',
        content: [{ type: 'input_text', text: 'Run the e2e suite and report failures.' }],
      }),
      row(b1, 1, 'event_msg', {
        type: 'user_message',
        message: 'Run the e2e suite and report failures.',
      }),
      row(b1, 3, 'response_item', {
        type: 'function_call',
        name: 'exec_command',
        call_id: 'call_1',
        arguments: JSON.stringify({ cmd: 'pnpm test:e2e' }),
      }),
      row(b1, 30, 'response_item', {
        type: 'function_call_output',
        call_id: 'call_1',
        output: '# pass 12\n# fail 0',
      }),
      row(b1, 31, 'event_msg', {
        type: 'token_count',
        info: {
          total_token_usage: { input_tokens: 5200, cached_input_tokens: 4100, output_tokens: 310 },
        },
      }),
      row(b1, 32, 'event_msg', {
        type: 'agent_message',
        message: 'All 12 e2e tests pass. No failures.',
      }),
      row(b1, 32, 'event_msg', { type: 'task_complete', turn_id: 'turn-1' }),
    ],
    'Codex session with a function call, token count and a completed turn'
  );

  const b2 = '2026-12-04T16:30:00.000Z';
  add(
    '0c0dec00-0000-4000-8000-000000000002',
    b2,
    [
      row(b2, 0, 'session_meta', { id: '0c0dec00-0000-4000-8000-000000000002', cwd }),
      row(b2, 0, 'turn_context', { cwd, model: 'gpt-6-luna' }),
      row(b2, 1, 'event_msg', { type: 'task_started', turn_id: 't1' }),
      row(b2, 1, 'event_msg', { type: 'user_message', message: 'Start a long migration.' }),
      row(b2, 4, 'event_msg', { type: 'agent_message', message: 'Starting the migration…' }),
      row(b2, 9, 'event_msg', { type: 'turn_aborted', turn_id: 't1', reason: 'interrupted' }),
      row(b2, 20, 'event_msg', { type: 'user_message', message: 'Never mind, stop there.' }),
    ],
    'Codex session with an interrupted (aborted) turn'
  );
  return chats;
}

/**
 * Expedition run folders in the host's default home (<home>/.expedition/runs): one waiting on the
 * owner's `x.ask`, one done, one running in a linked git worktree of the workspace's repo (a
 * standalone run, workspace 'local': the Activity panel finds its workspace through the worktree's
 * `.git` file), and one Buddy proposal waiting for approval (`.proposals/<id>/proposal.json`).
 * The server reads these files itself; nothing runs.
 */
function expeditions(home, workspace, buddyId, conversationId) {
  const runs = path.join(home, '.expedition/runs');
  const run = (id, goal, status, steps, questions, { workspaceId = workspace.id, repo } = {}) => {
    const state = {
      id,
      workspaceId,
      contract: { goal, leader: `buddy:${buddyId}`, budget: { usd: 5, hours: 2 } },
      repo: repo ?? workspace.rootPath,
      base: 'seed',
      baseLine: 'seed',
      at: Date.parse('2026-12-14T09:00:00.000Z'),
      versions: [1],
      status,
      spend: 1.25,
      steps,
      questions,
      answers: {},
    };
    write(path.join(runs, id, 'state.json'), JSON.stringify(state));
  };
  const step = (key, state, extra = {}) => ({
    [key]: { sid: key, key, hash: key, who: 'claude:opus', state, cost: 0.5, attempt: 1, ...extra },
  });
  run(
    'seed-waiting',
    'Port the importer and ask which schema to keep',
    'running',
    { ...step('survey', 'passed', { conversationId }), ...step('port', 'running') },
    { schema: { key: 'schema', question: 'Keep the v2 schema or migrate to v3?', kind: 'text' } }
  );
  run('seed-done', 'Audit the release notes', 'met', step('audit', 'passed'), {});
  const tree = path.join(path.dirname(home), 'worktrees', 'seed-tree');
  write(
    path.join(tree, '.git'),
    `gitdir: ${path.join(workspace.rootPath, '.git/worktrees/seed-tree')}\n`
  );
  run(
    'seed-worktree',
    'Trim the changelog from a worktree',
    'running',
    step('trim', 'running'),
    {},
    {
      workspaceId: 'local',
      repo: tree,
    }
  );
  const goal = 'Migrate the importer to the v3 schema';
  const proposal = path.join(runs, '.proposals/seed-proposed');
  write(path.join(proposal, 'plan.expedition.ts'), '// the owner approves this snapshot\n');
  write(
    path.join(proposal, 'proposal.json'),
    JSON.stringify({
      id: 'seed-proposed',
      file: path.join(workspace.rootPath, 'plan.expedition.ts'),
      hash: 'seed-hash',
      workspaceId: workspace.id,
      repo: workspace.rootPath,
      buddyId,
      at: Date.parse('2026-12-14T10:00:00.000Z'),
      preview: {
        goal,
        leader: `buddy:${buddyId}`,
        repo: workspace.rootPath,
        start: { commit: 'seed', line: 'starts from origin/main at seed0000, fetch succeeded' },
        budget: { usd: 8, hours: 3 },
        costUsd: 1,
        firstWave: [
          { key: 'survey', who: 'claude:opus', usd: 1 },
          { key: 'inventory', who: 'codex:gpt', usd: 1 },
        ],
        defaults: [],
      },
    })
  );
  return ['seed-waiting', 'seed-done', 'seed-worktree', 'seed-proposed'];
}

/** Seeds `root` and returns the manifest (also written to <root>/manifest.json). */
export async function seed(rootArg, { binary } = {}) {
  const root = path.resolve(rootArg);
  const seeder = binary ?? ensureSeeder();
  prepareRoot(root);
  const db = path.join(root, 'buddies', 'buddies-v3.sqlite');
  const run = spawnSync(seeder, [db, path.join(root, 'repos')], {
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  });
  if (run.status !== 0) {
    throw new Error(`unleashd-fixtures failed (exit ${run.status}):\n${run.stderr}`);
  }
  const buddies = JSON.parse(run.stdout);
  const home = path.join(root, 'home');
  // The chats' working directory is the first workspace's folder, so they group with it.
  const cwd = buddies.workspaces[0].rootPath;
  const chats = [...claudeChats(home, cwd), ...codexChats(home, cwd)];
  const variants = { ...buddies.variants };
  for (const chat of chats) {
    variants[`chat_${chat.provider}_${chat.id.slice(-1)}`] = {
      covers: chat.covers,
      ids: [chat.id],
    };
  }
  const expeditionIds = expeditions(home, buddies.workspaces[0], buddies.buddies[0], chats[0].id);
  const manifest = {
    root,
    expeditions: expeditionIds,
    workspaces: buddies.workspaces,
    buddies: buddies.buddies,
    conversations: chats.map((c) => c.id),
    variants,
  };
  fs.writeFileSync(path.join(root, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`);
  return manifest;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const root = process.argv[2];
  if (!root) {
    console.error('usage: node test/e2e/fixture/seed.mjs <root>');
    process.exit(2);
  }
  const manifest = await seed(root);
  console.log(
    `${path.join(manifest.root, 'manifest.json')}: ${Object.keys(manifest.variants).length} variants`
  );
}
