// Child of `checkPlan` (propose.ts), run as `node --permission` with reads limited to this install
// and the proposal's own folder: it loads a plan the owner has NOT approved, so it can write no
// file, start no process and read no secret. Plain JS on purpose: tsx needs a child process
// (esbuild), which this process may not have; node strips the types of the plan and author.ts.
// Its last stdout line is the answer; whatever the plan prints comes before it.
import { pathToFileURL } from 'node:url';

const [author, plan, repo] = process.argv.slice(2);
// author.ts is CommonJS under tsx and names itself by `__filename`; here it loads as a module.
globalThis.__filename = author;

const answer = (value) =>
  process.stdout.write(`\n${JSON.stringify(value)}\n`, () => process.exit(0));

try {
  const { loadWorkflow, normalizeContract, runInContext } = await import(
    pathToFileURL(author).href
  );
  const config = await loadWorkflow(plan);
  const contract = normalizeContract(config, repo);
  const wave = [];
  const dispatch = (call) => {
    wave.push({
      key: call.key,
      who: call.t === 'agent' ? call.by : call.t === 'command' ? 'command' : 'owner',
      usd: call.usd,
    });
    return new Promise(() => {});
  };
  // A plan that throws before it first waits would fail the same way after approval.
  await Promise.race([
    runInContext({ contract, dispatch }, async () => config.run()),
    new Promise((resolve) => setTimeout(resolve, 100)),
  ]);
  answer({ contract, wave });
} catch (error) {
  answer({ error: error instanceof Error ? error.message : String(error) });
}
