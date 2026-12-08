// Survey, four barrierless code→verify lanes, one integrator, then the suite. Run from the target
// repo: `expedition run <this file>`. Needs AGENTS.md, docs/spec/core.md, notes/style.md and
// briefs/<lane>.md there; an edited brief takes effect on `expedition rewrite`, never a restart.
import { agent, cmd, file, parallel, pipeline, workflow } from 'expedition';
import { z } from 'zod';

const coder = 'codex:gpt-6.2-sol:low';
const lead = 'claude:claude-opus-5-5:high';
const lanes = ['builtins', 'motion_mood', 'context', 'splitter'];

export default workflow({
  goal: 'Loft v1.5: split-first lean core',
  base: 'origin/main',
  budget: { usd: 40, hours: 6 },
  pools: { codex: 6, claude: 2, build: 1, gpu: 1 },
  contextFiles: ['AGENTS.md', 'docs/spec/core.md'],
  unkeyedContext: ['notes/style.md'],
  reflect: { by: 'claude:claude-haiku-5-5:low', every: 10 },
  async run() {
    const seams = await agent('survey', {
      by: lead,
      reads: ['crates/core/'],
      brief: 'List the seams to split along. Cite files.',
      returns: z.object({ seams: z.array(z.string()) }),
    });
    // Barrierless: each lane verifies as soon as its own code lands.
    const landed = await pipeline(
      lanes,
      (lane) =>
        agent(`code/${lane}`, {
          by: coder,
          mode: 'code-only',
          brief: file(`briefs/${lane}.md`),
          reads: [seams],
          retries: 2,
        }),
      (code, lane) =>
        agent(`verify/${lane}`, {
          by: coder,
          mode: 'verify',
          on: code,
          brief: 'Build, run the lane tests, fix what fails.',
          judge: { check: 'cargo test -p core --quiet' },
        })
    );
    const good = landed.filter((h) => h !== undefined); // a failed or aborted lane drops out
    const merged = await agent('integrate', {
      by: lead,
      mode: 'verify',
      locks: ['build', 'gpu'],
      reads: good,
      brief: 'Merge every READS commit onto your branch, resolve conflicts, make the suite green.',
    });
    await parallel(
      cmd('test', 'cargo test --workspace --quiet', { on: merged, locks: ['build'], retries: 1 }),
      cmd('lint', 'cargo clippy --workspace -- -D warnings', { on: merged, locks: ['build'] })
    );
    return merged;
  },
});
