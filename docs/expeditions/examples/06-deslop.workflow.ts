// Case 06: replace and delete redundant paths toward an 80,000-source-line tree. Wide
// inventories and slices; serial type seams, then one integrated commit per wave. Commands judge
// code; Gemini audits the assumed Claude lead's retirement claims.
// Prerequisites (none exist yet) and v1 limits: briefs/06-deslop/README.md.
import {
  type Held,
  type Result,
  agent,
  ask,
  cmd,
  confirm,
  file,
  parallel,
  pipeline,
  workflow,
} from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/06-deslop/${name}`;
const B = (name: string) => file(BPATH(name));

const gemini = 'gemini:gemini-4-neon:high';
const lead = 'buddy:product-dev';
const typer = 'codex:gpt-6.3-astra:high';
const NOTES = 'agent_notes/2026-11-10_deslop';
const CODE = 'server/src/ server/test/ client/src/ client/test/ shared/src/ crates/'.split(' ');
const AREAS =
  `shared/src server/src/conversations server/src/turns server/src/http server/src/ingest
  server/src/buddies client/src/atoms client/src/components client/src/mobile
  crates/unleashd-buddies crates/unleashd-ingest`.split(/\s+/);
const CHECKS =
  'pnpm typecheck && pnpm test:server && pnpm test:client && bash tools/check-client-invariants.sh';
const retired = { review: B('rubric-retired.md'), by: gemini };
const Size = z.object({ sourceLines: z.number(), testLines: z.number() });
const Slice = z.object({
  id: z.string(),
  wave: z.number(),
  kind: z.enum(['seam', 'slice']),
  fence: z.array(z.string()),
  retires: z.string(),
  keeps: z.string(),
});
type Slice = z.infer<typeof Slice>;
const measure = (id: string, on?: Held) =>
  cmd(`measure/${id}`, 'node tools/deslop/measure.mjs --json', { on, minutes: 5, returns: Size });
// One seam or slice: typer for cross-cutting seams, coder for fenced slices; both hold a check slot.
const cut = (s: Slice, on: Held, plan: Held) =>
  agent.try(`${s.kind === 'seam' ? 'unify' : 'slice'}/${s.id}`, {
    ...(s.kind === 'seam'
      ? { by: typer, minutes: 90 }
      : { by: 'claude:claude-sonnet-5-5:high', minutes: 45 }),
    mode: 'verify',
    locks: ['checks'],
    on,
    reads: [plan],
    contextFiles: [BPATH(s.kind === 'seam' ? 'unify.md' : 'slice.md')],
    brief: `${s.kind} ${s.id}\n- Retire: ${s.retires}\n- Must still hold: ${s.keeps}\n- You may change only: ${s.fence.join(', ')}`,
    judge: {
      check: `bash -c '${CHECKS} && node tools/deslop/slice-gate.mjs ${NOTES}/TARGET.json ${s.id}'`,
    },
  });
// The closeout must list what did not integrate and why; verdict text rides in its brief.
const verdict = (key: string, r: Result) =>
  `- ${key}: ${r.t === 'refused' ? `refused: ${r.reason}` : 'why' in r ? `${r.t}: ${r.why}` : r.t}`;

export default workflow({
  goal: 'One owner per fact and every superseded path deleted, toward 80,000 source lines (goal.md)',
  leader: lead,
  repo: '~/git/buddies',
  budget: { hours: 16 },
  pools: { claude: 4, codex: 1, gemini: 1, checks: 2 },
  contextFiles: [BPATH('goal.md')],
  done: [
    { check: `bash -c '${CHECKS}'` },
    { check: 'node tools/deslop/shots.mjs --baseline output/deslop/base' },
    {
      check: `python3 -c 'import json,subprocess; r=json.loads(subprocess.check_output(["node","tools/deslop/measure.mjs","--json"])); assert r["sourceLines"] <= 80000'`,
    },
    retired,
    {
      owner:
        'Does everything you use still behave the same, and is the code that is left the code you want to own?',
    },
  ],
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'Every slice replaces AND deletes. A new interface with nothing retired is preparatory work, not a simplification.',
    'Change only files inside your fence. If the right fix is outside it, stop and report the seam; do not reach across.',
    'Verify the commit, not the working tree. Other sessions leave dirty files in shared checkouts; never stash, never reset.',
    'Never open ~/.buddies or ~/.agent-viewer, never run the Buddies CLI without BUDDIES_HOME at a tmpdir, never format vendor/.',
    'Do not weaken, skip or delete a test to get green. A test goes only when the path it tests goes, and the deletion is listed.',
    'Keep every fix-guard comment and its regression test (docs/patterns.md#fix-guards) unless the guarded code itself is retired.',
  ],
  async run() {
    const shots = 'node tools/deslop/shots.mjs --out output/deslop/base';
    const [before] = await parallel(
      measure('before'),
      cmd('shots', shots, { minutes: 30, locks: ['checks'] })
    );
    const scans = (
      await pipeline(AREAS, (area) =>
        agent(`inventory/${area.replaceAll('/', '-')}`, {
          by: 'claude:claude-sonnet-5-5:low',
          minutes: 15,
          reads: [...CODE, 'docs/patterns.md'],
          contextFiles: [BPATH('inventory.md')],
          brief: `Your area: \`${area}\`.`,
        })
      )
    ).filter((s) => s !== undefined); // an unfinished inventory drops out; the target works without it
    const plan = await agent('target', {
      by: lead,
      mode: 'code-only',
      minutes: 60,
      reads: [...CODE, 'docs/', 'agent_notes/', before, ...scans],
      brief: B('target.md'),
      returns: z.object({ slices: z.array(Slice) }),
      judge: { check: `node tools/deslop/target-lint.mjs ${NOTES}/TARGET.json` },
    });
    if (!(await confirm('Are the budgets achievable and each retirement worth its wave?')))
      return { status: 'stopped', reason: 'Target rejected; revise TARGET.md before cutting.' };
    let current: Held = plan;
    const trail: Held[] = [plan, ...scans];
    const notes: string[] = [];
    let cutCount = 0;
    for (const wave of [...new Set(plan.out.slices.map((s) => s.wave))].sort((a, b) => a - b)) {
      const todo = plan.out.slices.filter((s) => s.wave === wave);
      let waveBlocked = false;
      for (const seam of todo.filter((s) => s.kind === 'seam')) {
        const built = await cut(seam, current, plan); // seams are serial, each on the one before
        notes.push(verdict(`seam/${seam.id}`, built));
        if (built.t !== 'passed') {
          waveBlocked = true;
          break;
        }
        current = built;
        trail.push(built);
        cutCount += 1;
      }
      if (waveBlocked) continue;
      const [first, ...rest] = todo.filter((s) => s.kind === 'slice');
      if (!first) continue;
      const pilot = await cut(first, current, plan); // a pilot fails fast before the wide wave
      if (pilot.t !== 'passed') {
        notes.push(verdict(`slice/${first.id}`, pilot));
        continue;
      }
      const built = [pilot, ...(await parallel(...rest.map((s) => () => cut(s, current, plan))))];
      for (const [i, r] of built.entries())
        notes.push(verdict(`slice/${[first, ...rest][i]?.id}`, r));
      trail.push(...built.flatMap((r) => (r.t === 'passed' || r.t === 'failed' ? [r] : [])));
      const accepted = built.filter((r) => r.t === 'passed');
      current = await agent(`integrate/wave-${wave}`, {
        by: typer,
        mode: 'verify',
        locks: ['checks'],
        minutes: 90,
        on: current,
        reads: [plan, ...accepted],
        brief: B('integrate.md'),
        judge: { check: `bash -c '${CHECKS}'` },
      });
      cutCount += accepted.length;
      notes.push(
        `- owner on wave ${wave}: ${await ask(`Wave ${wave}: which cuts failed, and did each new interface retire its predecessor?`)}`
      );
    }
    const after = await measure('after', current);
    notes.push(
      `- integrated cuts: ${cutCount}, sourceLines: ${before.out.sourceLines} -> ${after.out.sourceLines}`
    );
    return agent('closeout', {
      by: lead,
      mode: 'code-only',
      minutes: 60,
      on: current,
      reads: [...CODE, 'docs/', 'agent_notes/', before, after, ...trail],
      contextFiles: [BPATH('closeout.md')],
      brief: `Slice verdicts and owner answers:\n${notes.join('\n')}`,
      judge: retired,
    });
  },
});
