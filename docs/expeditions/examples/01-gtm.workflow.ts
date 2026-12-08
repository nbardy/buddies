// Case 01: traceable GTM hypotheses and a buyer test the owner can run.
// Wide public evidence collection, serial synthesis and three critic/revision rounds.
// Codex judges the assumed Claude lead; Claude judges the Codex critic.
// Before launch: replace market-research with a real Claude Buddy id, verify wave_sim paths,
// artifact_store_v1 and tools/gtm/{anchors,audit_ledger}.py; the gates never execute them.
// No automatic merge or no-retest ledger; source coverage and claim tags are judged.
// Plan version 0, as launched. 01-gtm-rewrite.workflow.ts is the leader's v1 rewrite of this file.
// Briefs and rubrics live in briefs/01-gtm/.
import { agent, ask, confirm, file, pipeline, workflow } from 'expedition';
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

// Codex judges the Claude steps; Claude judges the Codex critic.
const judge = 'codex:gpt-6.1-sol:low';
const criticJudge = 'claude:claude-sonnet-5-5:low';
const lead = { by: 'buddy:market-research', usd: 8, minutes: 45 };
const scout = { by: 'claude:claude-sonnet-5-5:medium', usd: 1.5, minutes: 15 };
const critic = { by: 'codex:gpt-6.1-sol:high', usd: 4, minutes: 30 };
const traceable = { review: B('rubric-traceable.md'), by: judge };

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

    // One scout per organization; a failed one drops out.
    const found = await pipeline(orgs.out, (org) =>
      agent(`collect/${org.id}`, {
        ...scout,
        web: true,
        mode: 'code-only',
        contextFiles: [BPATH('collect.md')],
        brief: `Target organization: ${org.name} (${org.id}, segment=${org.segment}, kind=${org.kind}).`,
        judge: { check: `python tools/gtm/anchors.py ${org.id}` },
      })
    );
    const sources = found.filter((h) => h !== undefined);
    if (!(await confirm('Is the coverage enough to argue from, with no kind of source missing?')))
      throw new Error('The owner judged the coverage too thin to argue from.');

    let current = await agent('thesis', {
      ...lead,
      reads: ['business/', ...sources],
      brief: B('thesis.md'),
      judge: traceable,
    });

    // The duel: three rounds of attack and revision.
    for (const round of [1, 2, 3]) {
      const hit = await agent.try(`attack/${round}`, {
        ...critic,
        reads: [current],
        brief: B('attack.md'),
        judge: { review: B('rubric-real-counterexample.md'), by: criticJudge },
      });
      if (hit.t !== 'passed') continue; // no real, sourced, new counterexample this round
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
