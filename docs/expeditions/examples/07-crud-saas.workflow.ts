// Case 07: a repair-workshop CRUD app with one schema and four consistent features. Serial
// foundation and exemplar; remaining features wide, then integration and walkthrough.
// Acceptance tests judge builders; Gemini checks the Claude walkthrough against real screens.
// Prerequisites (none exist yet) and v1 limits: briefs/07-crud-saas/README.md.
import { type Held, agent, file, parallel, workflow } from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/07-crud-saas/${name}`;
const B = (name: string) => file(BPATH(name));

const judge = 'gemini:gemini-3.1-pro-preview';
const lead = 'buddy:product-dev';
const builder = 'claude:claude-sonnet-5-5:medium';
const Entity = z.object({ id: z.string(), name: z.string() });
type Entity = z.infer<typeof Entity>;
const accept = { check: `bash -c 'pnpm typecheck && pnpm accept --all && pnpm build'` };

export default workflow({
  goal: 'A plain repair-workshop web app: customers, vehicles, jobs, invoices, one way (goal.md)',
  leader: lead,
  repo: '~/git/shop-desk',
  budget: { usd: 40, hours: 6 },
  pools: { claude: 4, gemini: 1, build: 4 },
  contextFiles: [BPATH('goal.md')],
  done: [
    accept,
    { review: B('rubric-walkthrough-real.md'), by: judge },
    { owner: 'Does the walkthrough show the app you asked for?' },
  ],
  rules: [
    'Commit on the work branch; never merge main or push. Integrate supplied commits only inside your private checkout.',
    'Keep predictions and every verdict, including failures, in repo records from the supplied call evidence.',
    'One type source. Table shapes live in db/schema.ts and the types derived from it in shared/. Nothing else declares the shape of a record.',
    'Follow docs/CONVENTIONS.md. If it does not cover your case, copy the nearest existing feature. Do not invent a second way.',
    'Test through the real boundary, HTTP against a real database. No mocked database, no mocked router.',
    'Use pnpm. Add no dependency that docs/CONVENTIONS.md does not list.',
    'No deploy, no real email, no real payment. I deploy it myself.',
    'Stop and report an exact foundation fault in your answer. Do not change schema, tests or shared conventions from a feature turn.',
  ],
  async run() {
    const base = await agent('foundation', {
      by: lead,
      mode: 'verify',
      usd: 6,
      minutes: 60,
      brief: B('foundation.md'),
      returns: z.object({ entities: z.array(Entity) }),
      judge: { check: `bash -c 'pnpm typecheck && pnpm test'` },
    });
    const slice = (e: Entity, on: Held, reads: Held[]) =>
      agent(`slice/${e.id}`, {
        by: builder,
        mode: 'verify',
        on,
        reads,
        usd: 3,
        minutes: 40,
        contextFiles: [BPATH('slice.md')],
        brief: `Build the ${e.name} feature, id \`${e.id}\`.`,
        judge: { check: `bash -c 'pnpm typecheck && pnpm accept ${e.id}'` },
      });
    const [first, ...rest] = base.out.entities;
    if (!first) throw new Error('Foundation returned no entities.');
    // The exemplar is built alone; the rest copy it, all starting on its commit.
    const exemplar = await slice(first, base, [base]);
    const slices = await parallel(...rest.map((e) => () => slice(e, exemplar, [base, exemplar])));
    const whole = await agent('integrate', {
      by: lead,
      mode: 'verify',
      on: exemplar,
      reads: [base, exemplar, ...slices],
      usd: 6,
      minutes: 60,
      brief: B('integrate.md'),
      judge: accept,
    });
    return agent('walkthrough', {
      by: builder,
      mode: 'write',
      on: whole,
      reads: [whole],
      usd: 3,
      minutes: 40,
      brief: B('walkthrough.md'),
      judge: { review: B('rubric-walkthrough-real.md'), by: judge },
    });
  },
});
