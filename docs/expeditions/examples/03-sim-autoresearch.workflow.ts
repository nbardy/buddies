// Case 03: search for a >=15% matched-error APIC speedup in wave_sim, keeping every rejection.
// Wide candidates across three serial generations; each idea runs implement → local M4 screen →
// Modal gate on its own, so Codex work overlaps GPU work. Gemini audits the assumed Claude lead;
// numerical checks judge Codex implementations. Read briefs/03-sim-autoresearch/NOTES.md before
// launch: the tools it names do not exist yet, and $30 Modal spend needs an external ledger.
import type { Held, Readable, Result } from 'expedition';
import { agent, cmd, confirm, file, workflow } from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/03-sim-autoresearch/${name}`;
const B = (name: string) => file(BPATH(name));
const BENCH = 'tools/speed_search_v1';
const abba = (flags: string) => `python3 ${BENCH}/abba.py ${flags} --json`;
const MODAL = '--all --device modal-l4 --require-matched';
const SCREEN = abba('--case dam_break --device local-m4 --require-matched');
const GATE = abba(`${MODAL} --blocks 2 --require-speedup 1.03 --max-usd 1.00`);
const AUDIT = abba(`${MODAL} --blocks 6 --complete-cost --require-speedup 1.15 --max-usd 4.00`);
const QUIET = abba('--aa --all --device modal-l4 --max-spread 0.03 --max-usd 2.00');
const MAX_SPREAD = 0.03;
const LORE = ['KEY_LEARNINGS.md', 'SHADER_AND_PERFORMANCE_TRICKS.md', 'auto_research/'];
const judge = 'gemini:gemini-4-neon:high';
const lead = { by: 'buddy:wave-simulation-lead', minutes: 45 };
// verify without the build lock: the tests need no GPU and implementers build side by side.
const coder = {
  by: 'codex:gpt-6.3-astra:high',
  minutes: 60,
  mode: 'verify',
  locks: [],
} as const;
const speedClaim = { review: B('rubric-speed-claim.md'), by: judge };
const Case = z.object({ id: z.string() });
const Speedup = z.object({ speedup: z.number() });
const Idea = z.object({
  id: z.string(),
  family: z.string(),
  idea: z.string(),
  prediction: z.string(),
});

// Preserve failed outputs as evidence too: filtering for passes alone would erase a search's refutations.
function evidence(result: Result<unknown>): Readable[] {
  switch (result.t) {
    case 'passed':
      return [result];
    case 'failed':
      return [result, `failed: ${result.why}`];
    case 'errored':
      return [`errored: ${result.why}`];
    case 'cancelled':
      return [result.partial, 'cancelled'];
    case 'refused':
      return [`refused: ${result.reason}`];
  }
}
// A measured no is evidence; errored, cancelled or refused means the pipeline itself is broken.
const broken = (r: Result<unknown>) => r.t !== 'passed' && r.t !== 'failed';

export default workflow({
  goal: 'A >=15% matched-error APIC speedup on a named L4, or a graveyard of refuted ideas (goal.md)',
  contextFiles: [BPATH('goal.md')],
  leader: 'buddy:wave-simulation-lead',
  repo: '~/git/wave_sim',
  budget: { hours: 36 },
  pools: { claude: 3, codex: 3, gemini: 1, 'local-gpu': 1, modal: 4, audit: 1 },
  done: [
    {
      check: "bash -c 'bun test prototypes/surf_engine_v1/src tools/sim_runner_v1/runner.test.ts'",
    },
    { check: `python3 ${BENCH}/verify_audit.py --max-error-ratio 1.0 --min-speedup 1.15` },
    speedClaim,
    { owner: 'Do you accept the audit, and may this case set record matchedErrorSpeedup=true?' },
  ],
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'Speed counts only at matched error on the frozen case set in benchmarks/speed_search_v1/protocol.json. Nobody edits that file, the reference fields or the scoring code during the run.',
    'Every speed number is an ABBA pair on one named device, with complete cost (setup, compile, evolution, readback, output, rejected work). A single timing is not a measurement.',
    'One change family per candidate. Before proposing or building, read the graveyard in KEY_LEARNINGS.md and the supplied call evidence. A refuted family is not re-tested without a stated representation change.',
    'Write a repo research row for every idea you touch, with the prediction made before the measurement. Do not write agent notes for timing checkpoints; notes are not progress.',
    'Results cite a commit, never a dirty tree. Raw output goes to output/ through artifact_store_v1; only small summaries are tracked.',
    'Use "candidate" for everything that has not passed the confirm audit. Do not set matchedErrorSpeedup yourself.',
    "One local GPU runner at a time. Modal runs are scale-to-zero, carry --max-usd, and are launched only by the host's benchmark steps, never from an agent turn.",
    'Modal total cap is $30 including all runs; use an external spend ledger and scale-to-zero launcher. The confirm audit runs at most twice, never automatically retried.',
  ],
  async run() {
    const listed = { minutes: 1, returns: z.array(Case) };
    const cases = await cmd('cases', `python3 ${BENCH}/cases.py --json`, listed);
    const [first, ...others] = cases.out;
    if (!first) return { status: 'stopped', reason: 'The frozen case set is empty.' };
    const aa = { minutes: 20, locks: ['modal'], returns: z.object({ spread: z.number() }) };
    const pair = (c: z.infer<typeof Case>) =>
      abba(`--aa --case ${c.id} --device modal-l4 --max-usd 0.50`);
    // One paid A/A first; only if it measures do the other cases run.
    const noise = [
      await cmd(`noise/${first.id}`, pair(first), aa),
      ...(await Promise.all(others.map((c) => cmd.try(`noise/${c.id}`, pair(c), aa)))),
    ];
    const trail: Readable[] = noise.flatMap(evidence);
    const measured = noise.filter((r) => r.t === 'passed');
    let base: Held | undefined;
    if (measured.length !== cases.out.length || measured.some((a) => a.out.spread > MAX_SPREAD)) {
      // Fix the measuring stick before tuning anything; the host re-runs A/A on the repair.
      const unittest = { check: `python3 -m unittest discover -s ${BENCH}` };
      base = await agent('instrument', {
        ...coder,
        reads: trail,
        brief: B('instrument.md'),
        judge: unittest,
      });
      trail.push(await cmd('quiet', QUIET, { on: base, minutes: 40, locks: ['modal'] }));
    }
    if (
      !(await confirm('Is every frozen case trustworthy? Removing a noisy case needs the owner.'))
    )
      return { status: 'stopped', reason: 'Frozen case set not accepted.', trail };

    // One idea, barrierless: a pass moves it to the next stage; anything else ends it as evidence.
    const trial = async (idea: z.infer<typeof Idea>, ideas: Held) => {
      const history: Readable[] = [];
      const log = <T>(r: Result<T>) => {
        history.push(...evidence(r));
        return r;
      };
      const brief = `Implement ${idea.id} (family ${idea.family}): ${idea.idea}\nPrediction: ${idea.prediction}`;
      const tests = { check: 'bun test prototypes/surf_engine_v1/src/' };
      const context = [BPATH('implement.md')];
      const built = log(
        await agent.try(`implement/${idea.id}`, {
          ...coder,
          on: base,
          reads: [ideas, ...trail],
          contextFiles: context,
          brief,
          judge: tests,
        })
      );
      if (built.t !== 'passed') return { history, broken: broken(built) };
      const local = log(
        await cmd.try(`screen/${idea.id}`, SCREEN, { on: built, minutes: 20, locks: ['local-gpu'] })
      );
      if (local.t !== 'passed') return { history, broken: broken(local) };
      const gate = log(
        await cmd.try(`gate/${idea.id}`, GATE, {
          on: built,
          minutes: 40,
          locks: ['modal'],
          returns: Speedup,
        })
      );
      const winner =
        gate.t === 'passed' ? { id: idea.id, code: built, speedup: gate.out.speedup } : undefined;
      return { history, broken: broken(gate), winner };
    };

    let keep: { id: string; code: Held; speedup: number }[] = [];
    for (const gen of [1, 2, 3]) {
      const brief = `Propose generation ${gen}: four to six ideas, ids prefixed g${gen}-.`;
      const reads = [...LORE, ...trail, ...keep.map((k) => k.code)];
      const ideas = await agent(`propose/g${gen}`, {
        ...lead,
        reads,
        contextFiles: [BPATH('propose.md')],
        brief,
        returns: z.array(Idea),
      });
      trail.push(ideas);
      // No pilot API: one full trial runs first. A refuted pilot teaches us something; only a
      // broken pipeline suppresses width.
      const [pilot, ...rest] = ideas.out;
      const trials = pilot ? [await trial(pilot, ideas)] : [];
      if (trials[0] && !trials[0].broken)
        trials.push(...(await Promise.all(rest.map((i) => trial(i, ideas)))));
      trail.push(...trials.flatMap((t) => t.history));
      const winners = trials.flatMap((t) => (t.winner ? [t.winner] : []));
      keep = [...keep, ...winners].sort((a, b) => b.speedup - a.speedup).slice(0, 3);
      const moved = `Generation ${gen}: did any family move matched-error speed? Continue? Stop if two generations moved nothing.`;
      if (!(await confirm(moved))) break;
    }

    let winner: Held | undefined;
    for (const k of keep.slice(0, 2)) {
      const audit = await cmd.try(`audit/${k.id}`, AUDIT, {
        on: k.code,
        minutes: 120,
        locks: ['modal', 'audit'],
      });
      trail.push(...evidence(audit));
      if (audit.t === 'passed') {
        winner = k.code;
        break;
      }
    }
    const outcome = winner
      ? 'A candidate passed its long audit.'
      : 'No candidate passed; preserve every graveyard row.';
    return agent('record', {
      ...lead,
      mode: 'code-only',
      on: winner ?? base,
      reads: [...LORE, outcome, ...trail],
      brief: B('record.md'),
      judge: speedClaim,
    });
  },
});
