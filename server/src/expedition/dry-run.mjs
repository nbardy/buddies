// Child of `checkPlan` (propose.ts), run as `node --permission` with reads limited to this install
// and the proposal's own folder: it loads a plan the owner has NOT approved, so it can write no
// file, start no process, reach no network and read no secret. Plain JS on purpose: tsx needs a child process
// (esbuild), which this process may not have; node strips the types of the plan and author.ts.
// Its last stdout line is the answer; whatever the plan prints comes before it.
import dgram from 'node:dgram';
import net from 'node:net';
import { pathToFileURL } from 'node:url';

// Fix-guard (2026-12-16 audit): node's permission model does not cover the network, so a plan nobody
// had approved could `fetch` at load. fetch, http, tls and WebSocket all connect through net.Socket.
// Guard: `check runs nothing the plan does itself`.
const refuse = () => {
  throw new Error('a plan may not use the network before the owner approves it');
};
for (const [proto, method] of [
  [net.Socket.prototype, 'connect'],
  [net.Server.prototype, 'listen'],
  [dgram.Socket.prototype, 'bind'],
  [dgram.Socket.prototype, 'connect'],
  [dgram.Socket.prototype, 'send'],
])
  Object.defineProperty(proto, method, { value: refuse });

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
      ...(call.usd !== undefined ? { usd: call.usd } : {}),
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
