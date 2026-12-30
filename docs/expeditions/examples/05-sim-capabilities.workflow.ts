// Case 05: one Engine E source must pass forces, moving bodies and wind together. Rows run at
// once; inside a row, diagnose → repair → free local replay → paid strike, at most two rounds.
// Unit tests judge Codex repairs; Gemini judges diagnoses and the assumed Claude lead's matrix.
// Prerequisites (none exist yet) and v1 limits: briefs/05-sim-capabilities/README.md.
import {
  type Held,
  type Result,
  agent,
  ask,
  cmd,
  confirm,
  file,
  parallel,
  workflow,
} from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/05-sim-capabilities/${name}`;
const B = (name: string) => file(BPATH(name));

const gemini = 'gemini:gemini-4-neon:high';
const deep = 'codex:gpt-6.3-astra:high'; // per-call minutes come from `call` below
const MATRIX = 'tools/capability_matrix_v1';
const ENGINE = 'prototypes/eulerian_mac_mg_v0/cuda_body_forces_v1/';
const tests = { check: `python3 -m unittest discover -s ${ENGINE} -p 'test_*.py'` };
const matrixHonest = { review: B('rubric-matrix-honest.md'), by: gemini };
const Cell = z.object({
  id: z.string(),
  row: z.enum(['R6', 'R7', 'R9']),
  engine: z.enum(['E', 'A']),
});
type Cell = z.infer<typeof Cell>;
const score = (c: Cell) =>
  `python3 ${MATRIX}/score.py --row ${c.row} --engine ${c.engine} --max-usd 0.50 --json`;

// Failed outputs are evidence too: filtering for passes alone would erase a search's refutations.
// A string in `reads` is a repo path, so each verdict's text goes in the brief and its ref in reads.
type Trail = [key: string, r: Result][];
const verdict = (r: Result) =>
  r.t === 'refused' ? `refused: ${r.reason}` : 'why' in r ? `${r.t}: ${r.why}` : r.t;
const refs = (t: Trail) =>
  t.flatMap(([, r]) => (r.t === 'cancelled' ? [r.partial] : 'ref' in r ? [r.ref] : []));
const log = (t: Trail) => t.map(([k, r]) => `- ${k}: ${verdict(r)}`).join('\n');

// One row, serial: two rounds of diagnose → repair → free local replay → one paid strike.
async function closeRow(c: Cell, trail: Trail) {
  let base: Held | undefined;
  for (const round of [1, 2]) {
    const id = `${c.id}-${round}`;
    const cell = `Cell ${c.id}: row ${c.row} on Engine ${c.engine}, round ${round} of 2.`;
    const cause = await agent.try(`diagnose/${id}`, {
      by: deep,
      mode: 'code-only',
      on: base,
      reads: refs(trail),
      contextFiles: [BPATH('diagnose.md')],
      brief: `${cell}\nHistory so far:\n${log(trail)}`,
      returns: z.object({ family: z.string(), idea: z.string() }),
      judge: { review: B('rubric-failure-class.md'), by: gemini },
    });
    trail.push([`diagnose/${id}`, cause]);
    if (cause.t !== 'passed') continue;
    const fix = await agent.try(`repair/${id}`, {
      by: deep,
      mode: 'verify',
      on: cause,
      reads: [cause],
      contextFiles: [BPATH('repair.md')],
      brief: cell,
      judge: tests,
    });
    trail.push([`repair/${id}`, fix]);
    if (fix.t !== 'passed') continue;
    base = fix;
    const local = await cmd.try(
      `replay/${id}`,
      `python3 ${MATRIX}/replay.py --row ${c.row} --require-fixed`,
      { on: fix, minutes: 20, locks: ['local-gpu'] }
    );
    trail.push([`replay/${id}`, local]);
    if (local.t !== 'passed') continue; // no paid run before every saved failure replays clean
    const paid = await cmd.try(`strike/${id}`, `${score(c)} --require-pass`, {
      on: fix,
      minutes: 40,
      locks: ['modal', 'strikes'],
    });
    trail.push([`strike/${id}`, paid]);
    if (paid.t === 'passed') return [fix];
  }
  return [];
}

export default workflow({
  goal: 'One Engine E source passes R6 forces, R7 moving bodies and R9 wind together (goal.md)',
  leader: 'buddy:wave-simulation-lead',
  repo: '~/git/wave_sim',
  budget: { hours: 72 },
  call: { minutes: 150 },
  pools: { claude: 1, codex: 3, gemini: 1, 'local-gpu': 1, modal: 3, strikes: 3, build: 3 },
  contextFiles: [BPATH('goal.md')],
  done: [
    {
      check: `bash -c 'bun test tools/sim_runner_v1/runner.test.ts tools/sim_runner_v1/tolerance.test.ts'`,
    },
    {
      check: `python3 -c 'import json,subprocess; r=json.loads(subprocess.check_output(["python3","${MATRIX}/matrix.py","--max-usd","6.00","--json"])); assert r["failing"] <= 0'`,
    },
    matrixHonest,
    {
      owner:
        'Do you accept Engine E as the engine that carries forces, moving bodies and wind together?',
    },
  ],
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'The gates in benchmarks/capability_matrix_v1/matrix.json are frozen. Same Scene, initial state, observation window, reference and scoring for every engine. A changed window or reference is a separate case, never a pass.',
    'Tolerances come from the typed constructors in tools/sim_runner_v1/tolerance.ts. f32 relative tolerances are at least 1e-4. No bare numbers.',
    'Two strikes per row. After a second failed paid run on a row, paid runs on it stop until the owner decides. A repair renamed as a "sidecar" or a "probe" is still a strike.',
    "No paid run before the local replay of every saved failure for that row passes. Agents never launch Modal or the local GPU; the host's benchmark steps do.",
    'A result cites a commit and its complete cost (setup, compile, evolution, output, readback, dollars). A run from a dirty tree is exploratory and cannot be cited.',
    'Say "passes row R on engine X at commit S". Do not write "working", "validated" or "qualified" for an engine that fails any row.',
    'Write a repo research row for each diagnosed mechanism and each repair, with the prediction made before the measurement.',
    'The total Modal cap is $40; require an external spend ledger, scale-to-zero launcher, machine GPU lock and two-strike counter per row before execution. Never retry a paid scoring call automatically.',
  ],
  async run() {
    const grid = await cmd('cells', `python3 ${MATRIX}/cells.py --json`, {
      minutes: 1,
      returns: z.array(Cell),
    });
    const target = grid.out.filter((c) => c.engine === 'E');
    if (target.length !== 3 || new Set(target.map((c) => c.row)).size !== 3)
      throw new Error('Expected exactly one Engine E cell for each of R6, R7 and R9.');
    if (new Set(grid.out.map((c) => c.id)).size !== grid.out.length)
      throw new Error('Matrix cell ids must be unique.');
    const measure = async (c: Cell) => ({
      c,
      r: await cmd.try(`measure/${c.id}`, score(c), {
        minutes: 40,
        locks: ['modal'],
        returns: z.object({ pass: z.boolean() }),
      }),
    });
    const [first, ...rest] = grid.out;
    if (!first) return { status: 'stopped', reason: 'No baseline cells.' };
    const pilot = await measure(first); // one paid cell proves the scorer before the wide baseline
    if (pilot.r.t !== 'passed')
      return { status: 'stopped', reason: `Baseline pilot ${verdict(pilot.r)}` };
    const before = [pilot, ...(await parallel(...rest.map((c) => () => measure(c))))];
    if (
      !(await confirm(
        'Do the baselines reproduce E: foil 15.75% low, draft 16.5%, setup 31% low? (No: a moved number needs investigation.)'
      ))
    )
      return {
        status: 'stopped',
        reason: 'Baselines moved from 2026-10-12; investigate before any repair.',
        before,
      };
    const open = before.filter(({ c, r }) => c.engine === 'E' && !(r.t === 'passed' && r.out.pass));
    const rows = open.map(({ c, r }) => ({ c, trail: [[`measure/${c.id}`, r]] as Trail }));
    const fixes = (
      await parallel(
        ...rows.map(
          ({ c, trail }) =>
            () =>
              closeRow(c, trail)
        )
      )
    ).flat();
    const trail: Trail = [
      ...before
        .filter((b) => !open.includes(b))
        .map(({ c, r }): Trail[number] => [`measure/${c.id}`, r]),
      ...rows.flatMap((row) => row.trail),
    ];
    const decisions = await ask(
      'Which rows closed? Rows at two strikes need an owner decision, never a third renamed run. State it per row.'
    );
    const combined = fixes.length
      ? await agent('integrate', {
          by: deep,
          mode: 'verify',
          reads: fixes,
          brief: B('integrate.md'),
          judge: tests,
        })
      : undefined;
    trail.push([
      'matrix',
      await cmd.try('matrix', `python3 ${MATRIX}/matrix.py --max-usd 6.00 --json`, {
        on: combined,
        minutes: 120,
        locks: ['modal'],
        returns: z.object({ failing: z.number() }),
      }),
    ]);
    const interference = await ask(
      'Did combining repairs cost a row that passed alone? Name any interference.'
    );
    return agent('record', {
      by: 'buddy:wave-simulation-lead',
      mode: 'code-only',
      on: combined,
      minutes: 60,
      reads: ['goals/', 'KEY_LEARNINGS.md', ...refs(trail), ...fixes],
      contextFiles: [BPATH('record.md')],
      brief: `Verdicts:\n${log(trail)}\nOwner decisions: ${decisions}\nOwner on interference: ${interference}`,
      judge: matrixHonest,
    });
  },
});
