// Case 08: preserve the finite D2 analytic boundary under 256 MiB and 60 seconds.
// All work is serial: one engineer's derivation, <=3 probe rounds, then one replay.
// Codex independently re-derives Claude's geometry and audits the source plus replay receipt.
// Exactly one replay: an owner confirm guards it, and a failed probe loop never spends it.
// Before launch: verify_receipt.py does not exist yet, the Buddy id is assumed, and the replay's
// one-use authorization lives outside the host. Limits and prerequisites are in NOTES.md, and
// briefs and rubrics in briefs/08-geometry-engine/. The gates never execute these tools.
import {
  type Held,
  type Readable,
  type Result,
  agent,
  cmd,
  confirm,
  file,
  workflow,
} from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/08-geometry-engine/${name}`;
const B = (name: string) => file(BPATH(name));
const NG = 'studio/design_kernel/native_geometry';
const GUARD = 'python3 oompa/geometry/guard.py --';

const engineer = {
  by: 'claude:claude-opus-5-5:high',
  minutes: 90,
  mode: 'write' as const,
};
const reviewer = 'codex:gpt-6.3-astra:high';
const preserved = { review: B('rubric-preserved-geometry.md'), by: reviewer };

// Keep failed outputs as evidence too: filtering for passes alone would erase the refutations.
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
  goal: `I decided on 30 October that internal geometry runs on our own implementation and OCCT stays only
at explicit external CAD exchange. The first replacement is the finite D2 analytic boundary: the
curved wall with the cylindrical bore, with real faces, trim curves, adjacency and meshes at the
0.45 m and 0.60 m radii. The code exists in \`native_geometry/boundary.ts\`. What does not exist is
a pass: the known-answer suite was killed by the guard at 270,024,704 B after 1.42 s, just over
the cap, with zero tests complete.

I want every original boundary case passing from a committed candidate under the unchanged caps,
and an independent reviewer confirming that the geometry behaviour is preserved. Then it goes to
Product for edit, Undo, publish and cold reopen, which are their tasks and not this one.

I authorized exactly one replay of the suite. The last expedition never used it: it spent its
attempts and ended on the deadline. So do the thinking first. The correctness here rests on
geometry that has to be derived (the bore cap meets the inner wall above a certain radius, and
that case must refuse), and the memory has to be shown to fit by construction before the replay is
spent, with checks that do not run the full geometry. If the replay fails, stop and tell me what
it showed. Do not ask the host for another.`,
  leader: 'buddy:document-model-lead',
  repo: '~/git/wave_sim',
  budget: { hours: 6 },
  pools: { claude: 1, codex: 1, guard: 1, replay: 1 },
  done: [
    {
      check:
        'python3 tools/geometry/verify_receipt.py agent_notes/2026-10-30_own_geometry/G0_RECEIPT.json',
    },
    preserved,
    {
      owner:
        'Do you accept the G0 boundary candidate and hand it to Product for the receiving checks?',
    },
  ],
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'The guard caps are 268,435,456 B aggregate RSS and 60 s. Do not raise, bypass or split them. A guard stop is final for that run.',
    'Never run boundary.test.ts, local.test.ts, occt.test.ts or any Product test yourself. The host runs boundary.test.ts once.',
    'No OCCT, FreeCAD or native CAD, no GPU, no Modal, no new package. An unsupported shape refuses with a typed error; it never falls back to OCCT or to a sampled grid.',
    'Do not edit boundary.test.ts, oompa/geometry/, field_core/ or any Product file. Do not weaken a tolerance or drop a refusal case.',
    'The claim flags validatedPhysics, emergenceClaim, acceptedPhysics, objectiveComplete and matchedErrorSpeedup stay false.',
    'Exactly one boundary replay is authorized. Persist external one-use authorization before live launch; no retry after failure or guard stop. Write predictions, mechanisms and verdicts in WORK.md from the supplied call evidence.',
  ],
  async run() {
    const derived = await agent('derive', {
      ...engineer,
      brief: B('derive.md'),
      judge: { review: B('rubric-derivation-holds.md'), by: reviewer },
    });
    // One conversation throughout: each round runs `on` the last commit and continues it.
    const trail: Readable[] = [];
    let last: Held = derived;
    let green: Held | undefined;
    for (const round of [1, 2, 3]) {
      const made = await agent.try(`implement/${round}`, {
        ...engineer,
        on: last,
        reads: [derived, ...trail],
        brief: B('implement.md'),
        returns: z.object({ family: z.string(), idea: z.string() }),
      });
      trail.push(...evidence(made));
      if (made.t !== 'passed') break;
      last = made;
      const probed = await cmd.try(`probe/${round}`, `${GUARD} bun test ./${NG}/derived.test.ts`, {
        on: last,
        minutes: 2,
        locks: ['guard'],
      });
      trail.push(...evidence(probed));
      if (probed.t === 'passed') {
        green = last;
        break;
      }
    }
    if (!green)
      return {
        status: 'stopped',
        reason: 'No round passed the guarded probe; the replay was not spent.',
        trail,
      };
    if (
      !(await confirm(
        'Before spending the one replay: is the full suite bounded by construction, rather than inferred from small cases?'
      ))
    )
      return {
        status: 'stopped',
        reason: 'Replay withheld; it was not spent.',
        trail,
      };
    const replayed = await cmd('replay', `${GUARD} bun test ./${NG}/boundary.test.ts`, {
      on: green,
      minutes: 2,
      locks: ['guard', 'replay'],
    });
    return agent('receipt', {
      ...engineer,
      on: green,
      reads: [derived, replayed, ...trail],
      brief: B('receipt.md'),
      judge: preserved,
    });
  },
});
