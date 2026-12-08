// Case 09: ratify one Studio document model and a plan that retires what runs.
// Serial design/critique/referee rounds; owner questions and independent spikes run side by side.
// Gemini judges Claude designs, Codex critiques and the assumed Claude lead's ledger.
// Adapted from wave_sim's document-model-next.expedition.ts (2026-11-11). Before launch: the
// document-model-lead Buddy id is assumed (its provider must not be gemini), no coverage checker
// or Z5/Z9 benchmark exists, and every output under agent_notes/2026-11-10_document_model/ is
// written by this run. Provenance, limits and prerequisites are in NOTES.md, and briefs and
// rubrics in briefs/09-document-model/. The gates never execute these tools.
import {
  type Held,
  type Readable,
  type Result,
  agent,
  ask,
  confirm,
  file,
  parallel,
  workflow,
} from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/09-document-model/${name}`;
const B = (name: string) => file(BPATH(name));
const PRIOR = [
  'studio/',
  'product/MASTER_TASKS.md',
  'agent_notes/2026-10-09_document_model_parity/',
  'agent_notes/2026-10-11_model_comparison/',
  'agent_notes/2026-10-12_reset/',
  'agent_notes/2026-10-14_document_model_owner_decisions.md',
];
const Verdict = z.object({
  blocking: z.number(),
  questions: z.array(
    z.object({ id: z.string(), question: z.string(), options: z.string(), fallback: z.string() })
  ),
  spikes: z.array(z.object({ id: z.string(), claim: z.string(), measure: z.string() })),
});

const referee = 'gemini:gemini-3.1-pro-preview';
const lead = { by: 'buddy:document-model-lead', usd: 8, minutes: 60, mode: 'code-only' as const };
const designer = {
  by: 'claude:claude-sonnet-5-5:high',
  usd: 12,
  minutes: 90,
  mode: 'code-only' as const,
};
const critic = { by: 'codex:gpt-6.1-sol:high', usd: 6, minutes: 45 };
const reflect = { by: 'gemini:gemini-3.1-pro-preview', usd: 4, minutes: 30 };
const builder = { by: 'codex:gpt-6.1-sol:medium', usd: 3, minutes: 30, mode: 'verify' as const };
const covers = { review: B('rubric-covers-ledger.md'), by: referee };
const replaces = { review: B('rubric-replaces-running.md'), by: referee };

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
  goal: `I want one document model for Studio that I can ratify and that actually replaces what runs: the
capacity of Zoo or Onshape for the things we do, behind a much leaner interface.

We have designed this roughly eight times. Authoring v1–v4 and v7, L6, Marine v0.5,
feature_program, PR146, ae4487, DG and cleanroom: none of them replaced what runs in the app. I do
not want a ninth design document. I want the argument had properly, on the record, against the
requirement rows and use cases we already wrote down, by models that do not share each other's
blind spots, and then I want the questions that are really mine put to me with options and a
default.

The result is a model I ratify, with every inherited requirement row either covered or explicitly
scoped out, plus a retirement plan that names what gets deleted and in what order. If the critique
and the design cannot be reconciled, or I do not ratify it, tell me exactly what the open
disagreement is. That is a useful result. A polished design nobody adopted is not.`,
  leader: 'buddy:document-model-lead',
  repo: '~/git/wave_sim',
  budget: { usd: 120, hours: 72 },
  pools: { claude: 1, codex: 2, gemini: 1, cpu: 2 },
  done: [
    covers,
    replaces,
    {
      owner:
        'Do you ratify this model and its retirement plan as the replacement for what runs in the app today?',
    },
  ],
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'studio/DOCUMENT_MODEL.md owns the facts about what runs today. Older design documents are history, not instructions.',
    'Every ledger row ends each round as covered (with the section that covers it), scoped out (with the reason and who decided), or open for the owner. No row is dropped silently.',
    'Owner rulings are fixed inputs, quoted with their date. A design may propose changing one; it may not assume the change.',
    'Tag every claim VERIFIED (run, or read in the code at a commit), CLAIMED or SPECULATION. A claim about Zoo or Onshape needs a source you opened.',
    "No changes to app, kernel or solver code. Spikes live under the expedition's spikes folder and are thrown away.",
    'A design that would sit beside the running model is not a result.',
  ],
  async run() {
    const rows = await agent('ledger', {
      ...lead,
      reads: PRIOR,
      brief: B('ledger.md'),
      judge: { review: B('rubric-ledger-complete.md'), by: referee },
    });
    // The designer is one conversation: every revise and the retirement run `on` its last model.
    let current: Held = await agent('design', {
      ...designer,
      on: rows,
      reads: [...PRIOR, rows],
      brief: B('design.md'),
      judge: covers,
    });
    let open: Readable[] = [];
    let clean = false;
    for (const round of [1, 2, 3]) {
      const model = current;
      const hit = await agent.try(`attack/${round}`, {
        ...critic,
        web: true,
        reads: [...PRIOR, model, rows, ...open],
        brief: B('attack.md'),
        judge: { review: B('rubric-real-defect.md'), by: referee },
      });
      // A critique the referee fails means no real defect was found: the rounds end clean.
      if (hit.t === 'failed') {
        open = evidence(hit);
        clean = true;
        break;
      }
      if (hit.t !== 'passed')
        throw new Error(`Attack round ${round} did not produce a judged answer.`);
      const verdict = await agent(`adjudicate/${round}`, {
        ...reflect,
        reads: [...PRIOR, model, hit, rows],
        brief: B('adjudicate.md'),
        returns: Verdict,
      });
      open = [hit, verdict];
      const { blocking, questions, spikes } = verdict.out;
      if (!blocking && !questions.length && !spikes.length) {
        clean = true;
        break;
      }
      const [answers, probes] = await parallel(
        parallel(
          ...questions.map(
            async (q) =>
              `Owner ruling on ${q.id}: ${await ask(`${q.id}. ${q.question} Options: ${q.options} Default: ${q.fallback}`)}`
          )
        ),
        parallel(
          ...spikes.map((s) =>
            agent.try(`spike/${round}/${s.id}`, {
              ...builder,
              locks: ['cpu'],
              on: model,
              reads: [model],
              contextFiles: [BPATH('spike.md')],
              brief: `Spike ${s.id} (work only under agent_notes/2026-11-10_document_model/spikes/${s.id}/).\nClaim: ${s.claim}\nMeasure: ${s.measure}`,
            })
          )
        )
      );
      open.push(...answers, ...probes.flatMap(evidence));
      current = await agent(`revise/${round}`, {
        ...designer,
        on: model,
        reads: [...PRIOR, rows, ...open],
        brief: B('revise.md'),
        judge: covers,
      });
      const progress = `Round ${round}: did a blocking defect close, rather than only the wording move? Answer no to stop the rounds and rule on the model as it stands; a ninth unadopted design is the failure.`;
      if (!(await confirm(progress))) break;
    }
    const note = await ask(
      'What conditions or remaining disagreement should accompany your document-model ratification?'
    );
    const ratified = await confirm(
      `Do you ratify this model as the replacement for what runs? Last round ended ${clean ? 'with no referee-supported blocking defect' : 'on a revision not attacked again'}. Conditions: ${note}`
    );
    if (!ratified)
      throw new Error(`The owner did not ratify. Open disagreement and conditions: ${note}`);
    return agent('retire', {
      ...designer,
      on: current,
      reads: [...PRIOR, current, rows, ...open, `Owner ratification note: ${note}`],
      brief: B('retire.md'),
      judge: replaces,
    });
  },
});
