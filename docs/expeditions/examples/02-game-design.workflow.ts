// Case 02: make Tidewar fun to finish; an honest no-change round is useful.
// Spread check and exploit hunt first, then single-lever builds each measured as soon as it lands,
// then serial stack confirmation. Gemini judges Claude builders, Codex hunters and the assumed
// Claude lead. Before launch read briefs/02-game-design/PREREQUISITES.md: the Buddy id and four
// of the scripts below (spread.py, ab.sh, targets.py, predictions.py) do not exist yet.
import {
  type Held,
  type Readable,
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

const BPATH = (name: string) => `docs/expeditions/examples/briefs/02-game-design/${name}`;
const B = (name: string) => file(BPATH(name));
const RUNS = 'reports/tidewar-balance';
const Exp = z.object({ id: z.string(), family: z.string(), idea: z.string() });
type Exp = z.infer<typeof Exp>;
const Score = z.object({ inTarget: z.number() });

const judge = 'gemini:gemini-4-neon:high';
const lead = { by: 'buddy:game-design', minutes: 45 };
const coder = { by: 'claude:claude-sonnet-5-5:high', minutes: 60 };
const hunter = { by: 'codex:gpt-6.3-astra:high', minutes: 45 };
const SUITE = { check: 'keel/scripts/dev.sh test game_bships --test it' };
const exploitEvidence = { review: B('rubric-exploit-evidence.md'), by: judge };
const theoryReads = ['notes/design/', RUNS, 'keel/GAMES.md'];

export default workflow({
  goal: `Tidewar is not fun to finish yet. On the shipped map, AI against AI, most matches are still going
at 45 minutes, there are almost no fights, and captains spend a third of their time doing nothing.

I want matches that land in 12 to 20 minutes, a Kraken about every 4.5 minutes, no advantage for
either team, and the fun numbers in range: lead changes, comebacks, fights, contested Krakens, low
idle time. Balance means fun. A balanced game that is dull has failed.

Round 1 spent 38 agents on 7 experiments and shipped nothing, and most of what went wrong was the
process: one deterministic AI made 48 seeds into one sample, exploits confounded every experiment,
two confirmed levers stacked into a biased game, and code fixes had no owner. Read
\`notes/design/2026-11-01_balance_swarm_meta_prompt.md\` and do not repeat it. Check the measuring
stick first. Hunt exploits before experimenting. Test one lever at a time, and never a lever that
the log already shows refuted unless something about it has changed.

AI against AI measures structure, not feel, so I will play the result myself before it merges.
If no lever earns its place, say so. A round that ships nothing but leaves an honest log, a
corrected theory and better lessons in the meta prompt is a result I accept.`,
  leader: 'buddy:game-design',
  repo: '~/git/room-runners-arena-lib',
  budget: { hours: 12 },
  pools: { claude: 4, codex: 1, gemini: 2, compile: 1, cpu: 2, 'fresh-seeds': 1 },
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'Owner rulings are fixed. The flagship stays shielded until all three Inner towers are sunk. A lever that bends a ruling is proposed in the log, never applied.',
    'Predict before you measure. The prediction row is written before the run. No bar is lowered after a result is seen.',
    'A/B runs use the same seeds, 1..48. Seeds 1001..1048 are reserved; do not run them. A team-bias claim needs the mirrored run. An unfinished match is censored, never averaged at the cap.',
    'Refuted results stay. Never delete a log row, a variant map or a run folder.',
    "Compile only through keel/scripts/dev.sh (it takes the machine's compile lock). Run matches outside the lock at nice 15. Report no tick timing: the host is not idle.",
    'Never deploy. Do not touch the production server or keel/deploy/.',
    'Seeds 1001..1048 are for the single host confirm call only; the done checker reads its stored receipt and must not run matches. No retry without owner authorization. Before live launch implement verify_confirmation.py and targets.py --require-median-at-most 20.',
  ],
  done: [
    {
      check: `python3 -I ${RUNS}/verify_confirmation.py --seed-start 1001 --seeds 48 --mirror --median-at-most 20`,
    },
    { check: `python3 -I ${RUNS}/predictions.py --closed` },
    exploitEvidence,
    { owner: "Do you accept the change set, the round's log and the owner decisions it asks for?" },
  ],
  async run() {
    // Keep failed outputs as evidence too: filtering for passes alone would erase a search's
    // refutations. String reads are repo paths in this API, so text-only outcomes go to `notes`.
    const reads: Readable[] = [];
    const notes: string[] = [];
    const evidence = (key: string, r: Result): void => {
      if (r.t === 'passed' || r.t === 'failed') reads.push(r);
      if (r.t === 'cancelled') reads.push(r.partial);
      if (r.t !== 'passed')
        notes.push(
          `${key} ${r.t}: ${'why' in r ? r.why : 'reason' in r ? r.reason : 'partial output kept'}`
        );
    };
    const log = () => (notes.length ? `\nCall log:\n${notes.join('\n')}` : '');
    const spread = (key: string, on?: Held) =>
      cmd.try(key, `python3 -I ${RUNS}/spread.py --seeds 16`, { on, minutes: 20, locks: ['cpu'] });
    const unblock = (key: string, on: Held | undefined, why: Readable[]) =>
      agent(key, {
        ...coder,
        mode: 'verify',
        locks: ['compile'],
        on,
        reads: why,
        contextFiles: [BPATH('unblock.md')],
        brief: `Fix what blocks the round from measuring.${log()}`,
        judge: SUITE,
      });
    const hunt = (key: string, on?: Held) =>
      agent.try(key, {
        ...hunter,
        mode: 'write',
        locks: ['cpu'],
        on,
        brief: B('hunt.md'),
        returns: z.object({ blocking: z.number() }),
        judge: exploitEvidence,
      });
    const ab = (id: string, on: Held) =>
      cmd.try(`ab/${id}`, `${RUNS}/ab.sh --variant ${id}`, {
        on,
        minutes: 40,
        locks: ['cpu'],
        returns: Score,
      });

    // The measuring stick, then the exploits; only the coder may fix either.
    let base: Held | undefined;
    const sampled = await spread('spread');
    evidence('spread', sampled);
    if (sampled.t !== 'passed') {
      base = await unblock('unblock/stick', base, [...reads]);
      const repaired = await spread('spread/repaired', base);
      evidence('spread/repaired', repaired);
      if (repaired.t !== 'passed')
        return { status: 'stopped', reason: 'The seeds still play one early game.', notes };
    }
    let hunted = await hunt('hunt/base', base);
    evidence('hunt/base', hunted);
    if (hunted.t !== 'passed')
      return { status: 'stopped', reason: 'The baseline exploit hunt did not pass review.', notes };
    if (hunted.out.blocking > 0) {
      base = await unblock('unblock/exploits', base, [hunted]);
      hunted = await hunt('hunt/repaired', base);
      evidence('hunt/repaired', hunted);
      if (hunted.t !== 'passed' || hunted.out.blocking > 0)
        return {
          status: 'stopped',
          reason: 'A blocking exploit still confounds the baseline.',
          notes,
        };
    }
    if (
      !(await confirm('Is the baseline a fair measuring stick, with no confound or map bias left?'))
    )
      return { status: 'stopped', reason: 'Baseline marked unfit to measure against.', notes };

    const exps = await agent('theorize', {
      ...lead,
      mode: 'code-only',
      on: base,
      reads: [...theoryReads, ...reads],
      contextFiles: [BPATH('theorize.md')],
      brief: `Choose this round's experiments and write their predictions.${log()}`,
      returns: z.array(Exp),
      judge: { check: `python3 -I ${RUNS}/predictions.py` },
    });

    // Each lever is measured as soon as its own build lands. The pilot builds alone first, so a
    // broken recipe fails once; a measured rejection never suppresses the other trials.
    const change = (item: Exp) =>
      agent.try(`change/${item.id}`, {
        ...coder,
        mode: 'code-only',
        on: exps,
        reads: [exps],
        contextFiles: [BPATH('change.md')],
        brief: `Lever ${item.id}, family ${item.family}: ${item.idea}`,
        judge: { review: B('rubric-one-lever.md'), by: judge },
      });
    const trial = async (item: Exp, code: Result) => ({
      item,
      code,
      score: code.t === 'passed' ? await ab(item.id, code) : undefined,
    });
    const [first, ...rest] = exps.out;
    const pilot = first && (await change(first));
    if (first && pilot?.t !== 'passed')
      return { status: 'stopped', reason: `The pilot lever ${first.id} did not build.`, notes };
    const trials =
      first && pilot
        ? await parallel(trial(first, pilot), ...rest.map(async (i) => trial(i, await change(i))))
        : [];
    for (const t of trials) {
      evidence(`change/${t.item.id}`, t.code);
      if (t.score) evidence(`ab/${t.item.id}`, t.score);
    }
    const levers = await ask(
      'Which levers moved the game as predicted? No change worth shipping is a valid result.'
    );

    const top = trials
      .flatMap((t) =>
        t.code.t === 'passed' && t.score?.t === 'passed' ? [{ code: t.code, score: t.score }] : []
      )
      .sort((a, b) => b.score.out.inTarget - a.score.out.inTarget)
      .slice(0, 3);
    let candidate: Held = exps;
    const stackOutcome = async (): Promise<string> => {
      if (!top.length) return 'No lever was confirmed alone, so nothing was stacked.';
      const stacked = await agent.try('stack', {
        ...coder,
        mode: 'verify',
        locks: ['compile'],
        on: exps,
        reads: top.flatMap((t) => [t.code, t.score]),
        brief: B('stack.md'),
        judge: SUITE,
      });
      evidence('stack', stacked);
      if (stacked.t !== 'passed') return 'The stack did not pass the game tests.';
      const [again, clean] = await parallel(ab('stack', stacked), hunt('hunt/stack', stacked));
      evidence('ab/stack', again);
      evidence('hunt/stack', clean);
      if (again.t !== 'passed') return 'The stack was dropped at its re-measurement.';
      if (clean.t !== 'passed' || clean.out.blocking > 0)
        return 'The stack was dropped at the exploit hunt.';
      const fresh = await cmd.try(
        'confirm',
        `python3 -I ${RUNS}/targets.py --seed-start 1001 --seeds 48 --mirror --require-median-at-most 20`,
        { on: stacked, minutes: 60, locks: ['cpu', 'fresh-seeds'] }
      );
      evidence('confirm', fresh);
      if (fresh.t !== 'passed')
        return 'The stack was dropped on the reserved seeds, which are now spent.';
      if (!(await confirm('Play two matches with theory section 14. Does the candidate pass?')))
        return 'The owner playtest refused the measured stack.';
      candidate = stacked;
      return 'The stack passed every gate, including the owner playtest; it awaits owner integration.';
    };
    const outcome = await stackOutcome();

    return await agent('record', {
      ...lead,
      mode: 'code-only',
      on: candidate,
      reads: [...theoryReads, exps, ...reads],
      contextFiles: [BPATH('record.md')],
      brief: `${outcome}\nOwner on the levers: ${levers}${log()}`,
      judge: { review: B('rubric-log-honest.md'), by: judge },
    });
  },
});
