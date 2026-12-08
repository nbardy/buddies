// Case 01 rewrite: add practitioner voices after the budget wake.
// Wide organization/forum collection, serial synthesis and three adversarial rounds.
// Codex judges the assumed Claude lead; Claude judges the Codex critic.
// Before launch: same Buddy, tools and repository prerequisites as 01-gtm.workflow.ts.
// No automatic merge or no-retest ledger; see ../gtm/rewrite/REWRITE.md.
// Plan version 1: the leader's rewrite of 01-gtm.workflow.ts at the 50% budget wake. See
// ../gtm/rewrite/REWRITE.md for why and the diff. Changed lines are marked `// v1`.
// Briefs and rubrics are shared with v0 in briefs/01-gtm/ (v1 adds mine.md).
import { agent, ask, confirm, file, parallel, pipeline, workflow } from 'expedition';
import { z } from 'zod';

const BPATH = (name: string) => `docs/expeditions/examples/briefs/01-gtm/${name}`;
const B = (name: string) => file(BPATH(name));
const OUT = 'business/research/2026-11-10_gtm';
const Org = z.object({
  id: z.string(),
  name: z.string(),
  segment: z.enum(['rl-data', 'design-partner']),
  kind: z.enum(['direct', 'substitute', 'comparator']),
});
// v1: where practitioners complain in public. Each is one bounded search with a stop rule.
const THREADS = [
  {
    id: 'rl-forums',
    where: 'r/reinforcementlearning, r/MachineLearning, Hacker News',
    about: 'buying or outsourcing RL environments and evals',
  },
  {
    id: 'vendor-work',
    where: 'r/LocalLLaMA and threads about working for Mercor, Outlier, DataAnnotation',
    about: 'task quality and what the labs reject',
  },
  {
    id: 'cfd-forums',
    where: 'cfd-online.com, r/CFD, Eng-Tips',
    about: 'license cost and workflow pain in hull and foil CFD',
  },
  {
    id: 'naval-forums',
    where: 'boatdesign.net, r/navalarchitecture, r/foiling',
    about: 'which design tools people use and why they give up on them',
  },
];

// Codex judges the Claude steps; Claude judges the Codex critic.
const judge = 'codex:gpt-6.1-sol:low';
const criticJudge = 'claude:claude-sonnet-5-5:low';
const lead = { by: 'buddy:market-research', usd: 8, minutes: 45 };
const scout = { by: 'claude:claude-sonnet-5-5:medium', usd: 1.5, minutes: 15 };
const critic = { by: 'codex:gpt-6.1-sol:high', usd: 4, minutes: 30 };
const traceable = { review: B('rubric-traceable.md'), by: judge };
const anchored = (id: string) => ({ check: `python tools/gtm/anchors.py ${id}` });

export default workflow({
  goal: 'Follow the raw evidence → difficult questions → adversarial revision → buyer conversations method.\n\nProduce one falsifiable engineering RL/data sales hypothesis and one separately judged\ndesign-partner hypothesis. The blocker today is that we lack evidence connecting actual buyer\nworkflows and buying triggers to an offer we can deliver.\n\nI want traceable conclusions, the actual coverage (or candid gaps), the adversarial reasoning kept\non the record, and a buyer test I can run myself.',
  leader: 'buddy:market-research',
  repo: '~/git/wave_sim',
  budget: { usd: 60, hours: 8 },
  pools: { claude: 6, codex: 1 },
  rules: [
    'No paid scraping or enrichment, no GPU, no outreach, no publication. Nick does all external sending.',
    'Tag every claim VERIFIED, CLAIMED or SPECULATION. A polished report does not establish PMF.',
    'Keep RL/data evidence and design-partner evidence separate. Generic data or CAD vendors are comparators, not proof of demand.',
    'Commit on your own branch and never merge or push. Nick merges.',
  ],
  done: [
    { check: `python tools/gtm/audit_ledger.py ${OUT}` },
    traceable,
    { owner: 'Do you accept the packet and the buyer-test plan?' },
  ],
  async run() {
    const orgs = await agent('scope', {
      ...lead,
      reads: ['business/'],
      brief: B('scope.md'),
      returns: z.array(Org),
    });
    const studied = orgs.out.filter((org) => org.kind !== 'comparator'); // v1: comparators taught us nothing about demand

    const [found, voices] = await parallel(
      pipeline(studied, (org) =>
        agent(`collect/${org.id}`, {
          ...scout,
          web: true,
          mode: 'code-only',
          contextFiles: [BPATH('collect.md')],
          brief: `Target organization: ${org.name} (${org.id}, segment=${org.segment}, kind=${org.kind}).`,
          judge: anchored(org.id),
        })
      ), // v1: `studied`
      pipeline(THREADS, (t) =>
        agent(`mine/${t.id}`, {
          ...scout,
          web: true,
          mode: 'code-only',
          contextFiles: [BPATH('mine.md')],
          brief: `Venue: ${t.id}. Search here: ${t.where}. About: ${t.about}.`,
          judge: anchored(t.id),
        })
      ) // v1
    );
    const sources = [...found, ...voices].filter((h) => h !== undefined); // v1
    if (!(await confirm('Is the coverage enough to argue from, with no kind of source missing?')))
      throw new Error('The owner judged the coverage too thin to argue from.');

    let current = await agent('thesis', {
      ...lead,
      reads: ['business/', ...sources],
      brief: B('thesis.md'),
      judge: traceable,
    });

    for (const round of [1, 2, 3]) {
      const hit = await agent.try(`attack/${round}`, {
        ...critic,
        reads: [current],
        brief: B('attack.md'),
        judge: { review: B('rubric-real-counterexample.md'), by: criticJudge },
      });
      if (hit.t !== 'passed') continue;
      current = await agent(`revise/${round}`, {
        ...lead,
        on: current,
        reads: ['business/', current, hit],
        brief: B('revise.md'),
        judge: traceable,
      });
    }
    const verdict = await ask(
      'Did the thesis hold, bend or die? Stopping with "no thesis" is a valid result.'
    );

    return await agent('packet', {
      ...lead,
      mode: 'code-only',
      reads: ['business/', current, ...sources],
      contextFiles: [BPATH('packet.md')],
      brief: `Write the packet. The owner on the duel: ${verdict}`,
      judge: { check: `python tools/gtm/audit_ledger.py ${OUT}` },
    });
  },
});
