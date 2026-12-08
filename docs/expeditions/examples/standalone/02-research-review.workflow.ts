// Two harnesses research the same question; each answer is reviewed by the other provider, so
// neither grades its own blind spots; the owner confirms the memo. Run: `expedition run <this file>`,
// then `expedition answer <id> '<confirm key>' true` (status lists the key).
import { agent, confirm, parallel, workflow } from 'expedition';
import { z } from 'zod';

const claude = 'claude:claude-opus-5-5:high';
const codex = 'codex:gpt-6.2-sol:high';
const findings = z.object({
  findings: z.array(z.object({ claim: z.string(), source: z.string() })),
});
const verdict = z.object({ rejected: z.array(z.string()), why: z.string() });
const question =
  'Compare Node --permission, Landlock and bubblewrap for sandboxing a plan child on Linux: ' +
  'what each blocks (fs, net, spawn), setup cost, and failure modes. Cite primary sources.';

export default workflow({
  goal: 'Choose the Linux sandbox for the expedition plan child',
  budget: { usd: 12, hours: 3 },
  rules: ['Every claim cites a primary source: a man page, kernel doc, Node doc or source line.'],
  async run() {
    const research = (by: string, who: string) =>
      agent(`research/${who}`, { by, web: true, brief: question, returns: findings });
    const [a, b] = await parallel(research(claude, 'claude'), research(codex, 'codex'));
    const review = (by: string, who: string, work: typeof a) =>
      agent(`review/${who}`, {
        by,
        reads: [work],
        returns: verdict,
        brief: 'Check every claim in READS against its source. List the claims you reject.',
      });
    // Opposite provider: codex reviews claude's findings and claude reviews codex's.
    const reviews = await parallel(review(codex, 'claude', a), review(claude, 'codex', b));
    const memo = await agent('memo', {
      by: claude,
      reads: [a, b, ...reviews],
      returns: z.object({ recommendation: z.string(), dissent: z.array(z.string()) }),
      brief: 'Write the recommendation from the surviving claims only; record open dissent.',
    });
    if (!(await confirm(`Adopt this recommendation? ${memo.out.recommendation}`)))
      throw new Error('The owner rejected the recommendation');
    return memo;
  },
});
