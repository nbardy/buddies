// Case 04: invent a true-3D water representation, or establish a precise no-go.
// Four blind discovery calls are wide; census and <=2 falsifiers are serial.
// Claude re-derives Codex math, Gemini judges Claude claims and the assumed Claude keeper.
// Blindness: no contract-wide context, and discovery reads only BLIND. Read
// briefs/04-frontier-math/NOTES.md before launch: the astra tools it names do not exist yet.
import type { Held, Readable, Result } from 'expedition';
import { agent, ask, cmd, confirm, file, workflow } from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/04-frontier-math/${name}`;
const B = (name: string) => file(BPATH(name));
const RUN_DIR = 'auto_research/experiments/astra_wave_sim_restart_2026-11-10';
const PACKET = 'auto_research/experiments/pending/astra_wave_sim_restart_v1';
const HANDOFF = 'theory/radical_wave_computation/astra_handoff/v1';
const HARDWARE = `${PACKET}/MODEL_AND_HARDWARE_CONTRACT.md`;
const REFERENCE = `${PACKET}/REFERENCE_AND_ACCOUNTING_CONTRACT.md`;
const FROZEN = `bash -c '! rg -q TBD_AT_LAUNCH ${HARDWARE} ${REFERENCE} && test -s ${HARDWARE} && test -s ${REFERENCE}'`;
const RECEIPT = `python3 -c 'import json,subprocess; r=json.loads(subprocess.check_output(["python3","tools/astra/receipt.py","--best","--json"])); assert r["speedup"] >= 10'`;
const BLIND = [`${HANDOFF}/MINIMAL_PROBLEM.md`, HARDWARE];
const TRACKS = ['N00-A', 'N00-B', 'S00-A', 'S00-B'] as const;
const gemini = 'gemini:gemini-3.1-pro-preview';
const inventor = { by: 'codex:gpt-6-astra:high', usd: 30, minutes: 240 };
const outsider = { by: gemini, usd: 8, minutes: 60 };
const builder = { by: 'claude:claude-opus-5-5:high', usd: 25, minutes: 180 };
const keeper = { by: 'buddy:simulation-research', usd: 6, minutes: 45 };
const mathRedTeam = { review: B('rubric-math-red-team.md'), by: 'claude:claude-opus-5-5:high' };
const matchedError = { review: B('rubric-matched-error.md'), by: gemini };
const Pick = z.object({
  id: z.string(),
  source: z.enum(TRACKS),
  premise: z.string(),
  kill: z.string(),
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

export default workflow({
  goal: `I want a materially faster true-3D breaking-water system: new mathematics that gives a 10× to 200×
speedup at matched physical error and complete target-GPU cost, not another tuning pass on what we
have. Everything we have tried so far is in the graveyard, and I think the next real step comes
from a representation we have not looked at.

Run the Astra restart packet the way it was designed. The discovery runs must be blind: they see
the minimal problem and the hardware facts and nothing else of ours, no architecture names, no
attempt ledger, no sibling output. Otherwise I cannot tell invention from our own vocabulary read
back to us. Then a blind census by a different model, then one GPU falsifier per selected
candidate against the best admissible baseline, then a hostile judgment by someone who did not
write it.

I would rather get "nothing survived, and here is the lower bound that says why" than a candidate
that was graded by its author or timed against an unfair baseline. That has happened to us: an
integrator-order result sold as novelty against a first-order baseline, an elimination that cut
iterations 18% and ran 30% slower. If two clean falsifiers fail, stop.

Whatever happens, the refuted representations go into the graveyard with their mechanism, so the
next campaign does not pay for them again.`,
  leader: 'buddy:simulation-research',
  repo: '~/git/wave_sim',
  budget: { usd: 400, hours: 36 },
  pools: { codex: 4, claude: 2, gemini: 2, gpu: 1, falsifiers: 1 },
  done: [
    { check: `python3 tools/astra/audit_run.py ${RUN_DIR}` },
    { check: RECEIPT },
    matchedError,
    { owner: 'Do you accept this candidate (or this no-go) as the result of the campaign?' },
  ],
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'Label every load-bearing statement TEXTBOOK, LITERATURE (with the citation), DERIVATION or CONJECTURE.',
    'Speed counts only at matched physical error and complete cost. Charge setup, compile, adaptation, certification, conversion, rejected work, fallback, readback and output.',
    'A precise no-go or lower bound is a full result. Page count, theorem count and polished prose are not progress.',
    "No Modal and no paid compute. The local GPU is used only by the host's falsifier command. Do not start a GPU run yourself.",
    'Raw responses and run output go to output/ through artifact_store_v1. Tracked summaries go under the run folder and cite a commit, never a dirty tree.',
    'No retry of a spent falsifier. Before launch establish external machine GPU locking and a durable two-use authorization record. Write each prediction, verdict and mechanism in the run ledger from supplied call evidence.',
  ],
  async run() {
    await cmd('frozen', FROZEN, { minutes: 1 });
    // Blind discovery: no checkout, only the BLIND files; each answer is re-derived on another model.
    const challenge = `${HANDOFF}/SUBVOLUMETRIC_CHALLENGE.md`;
    const neutral = {
      ...inventor,
      reads: BLIND,
      brief: B('discover-neutral.md'),
      judge: mathRedTeam,
    };
    const subvolume = {
      ...inventor,
      reads: [...BLIND, challenge],
      brief: B('discover-subvolume.md'),
      judge: mathRedTeam,
    };
    const runs = await Promise.all(
      TRACKS.map((id) => agent.try(`discover/${id}`, id.startsWith('N') ? neutral : subvolume))
    );
    const sound = runs.filter((r) => r.t === 'passed');
    if (!sound.length) throw new Error('No blind discovery survived the math red team.');
    const picks = await agent('census', {
      ...outsider,
      reads: sound,
      brief: B('census.md'),
      returns: z.array(Pick),
    });
    if (
      !(await confirm(
        'Are the picks distinct mechanisms with killing observations, before a falsifier is spent?'
      ))
    )
      throw new Error('The owner stopped the campaign before any falsifier was spent.');

    const trail: Readable[] = runs.flatMap(evidence);
    const log = <T>(r: Result<T>) => {
      trail.push(...evidence(r));
      return r;
    };
    const survivors: { claim: Held; speedup: number }[] = [];
    // Serial, and at most two: only two falsifier runs exist.
    for (const c of picks.out.slice(0, 2)) {
      const origin = runs[TRACKS.indexOf(c.source)];
      if (origin?.t !== 'passed') throw new Error(`Discovery ${c.source} did not pass.`);
      const about = `Candidate \`${c.id}\` from run ${c.source}.\nPremise: ${c.premise}`;
      // The keeper alone sees project history; its family name goes to the host, never the builder.
      const family = z.object({ family: z.string() });
      const kin = log(
        await agent.try(`lineage/${c.id}`, {
          ...keeper,
          reads: ['KEY_LEARNINGS.md', origin],
          contextFiles: [BPATH('lineage.md')],
          brief: about,
          returns: family,
        })
      );
      if (kin.t !== 'passed') continue;
      // verify without the build lock: the known-answer check is CPU-only.
      const knownAnswer = { check: `python3 tools/astra/known_answer.py --candidate ${c.id}` };
      const built = log(
        await agent.try(`build/${c.id}`, {
          ...builder,
          mode: 'verify',
          locks: [],
          reads: [origin],
          contextFiles: [BPATH('build.md')],
          brief: `${about}\nKilling observation: ${c.kill}`,
          judge: knownAnswer,
        })
      );
      if (built.t !== 'passed') continue;
      const falsify = `python3 tools/astra/falsify.py --candidate ${c.id} --json`;
      const run = log(
        await cmd.try(`falsify/${c.id}`, falsify, {
          on: built,
          minutes: 180,
          locks: ['gpu', 'falsifiers'],
          returns: z.object({ speedup: z.number() }),
        })
      );
      if (run.t !== 'passed') continue;
      const claimed = log(
        await agent.try(`claim/${c.id}`, {
          ...builder,
          mode: 'code-only',
          on: built,
          reads: [run],
          contextFiles: [BPATH('claim.md')],
          brief: `Write the claim ledger for \`${c.id}\`.`,
          judge: matchedError,
        })
      );
      if (claimed.t === 'passed') survivors.push({ claim: claimed, speedup: run.out.speedup });
    }

    const review = await ask(
      'Compare receipts to predictions. Two clean failures end this line; a no-go is a result. What must the record say?'
    );
    const winner = survivors.sort((a, b) => b.speedup - a.speedup)[0];
    const outcome = winner
      ? 'A candidate survived.'
      : 'No candidate survived; record every kill and lower bound.';
    const faithful = { review: B('rubric-faithful-record.md'), by: gemini };
    return agent('record', {
      ...keeper,
      mode: 'code-only',
      on: winner?.claim,
      reads: [outcome, `Owner review: ${review}`, ...trail],
      brief: B('record.md'),
      judge: faithful,
    });
  },
});
