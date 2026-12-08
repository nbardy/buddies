import { createRequire, registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';

const [file, authoring] = process.argv.slice(2);
const library = pathToFileURL(authoring).href;
const requireFromLibrary = createRequire(authoring);
const host = process;
registerHooks({
  resolve(specifier, context, next) {
    if (
      context.parentURL === pathToFileURL(file).href &&
      !['expedition', 'zod'].includes(specifier)
    )
      throw new TypeError(
        `An expedition file may import only expedition and zod, got ${specifier}.`
      );
    if (specifier === 'expedition') return { url: library, shortCircuit: true };
    if (specifier === 'zod' || specifier.startsWith('zod/'))
      return [...context.conditions].includes('require') // an array for import, a Set for require
        ? { url: pathToFileURL(requireFromLibrary.resolve(specifier)).href, shortCircuit: true }
        : next(specifier, { ...context, parentURL: library });
    return next(specifier, context);
  },
});
// A plan is replayed from its log, so anything that differs between two runs of the same source
// would fork the replay. Installed after the library import (author.ts and zod call none of these)
// and in the gates dry run too. Guard: expedition-author "determinism guard".
function guardDeterminism() {
  const refuse = (name) => () => {
    throw new Error(`${name} is nondeterministic: a replay would diverge. Get it from a step.`);
  };
  const lock = (target, key, value) =>
    Object.defineProperty(target, key, { value, writable: false, configurable: false });
  lock(Math, 'random', refuse('Math.random'));
  const RealDate = Date;
  lock(RealDate, 'now', refuse('Date.now'));
  // new Date(ms), new Date('2026-01-01'), Date.parse and Date.UTC stay; only the clock reads go.
  const GuardedDate = new Proxy(RealDate, {
    apply: refuse('Date()'),
    construct(target, args, newTarget) {
      if (args.length === 0) refuse('new Date()')();
      return Reflect.construct(target, args, newTarget);
    },
  });
  lock(RealDate.prototype, 'constructor', GuardedDate);
  lock(globalThis, 'Date', GuardedDate);
  const { crypto } = globalThis;
  lock(crypto, 'randomUUID', refuse('crypto.randomUUID'));
  lock(crypto, 'getRandomValues', refuse('crypto.getRandomValues'));
  lock(globalThis, 'crypto', crypto);
}
const threw = (message) => host.send({ t: 'error', why: message }, () => host.exit(0));
const START = Symbol.for('expedition.start');
try {
  await import(library);
  // The library owns IPC. Plan code gets ordinary JS, without a way to forge host messages.
  Object.defineProperty(globalThis, 'process', { value: undefined, configurable: false });
  guardDeterminism();
  const mod = await import(pathToFileURL(file).href);
  const plan = [mod.default, mod.default?.default].find((c) => typeof c?.[START] === 'function');
  if (plan) await plan[START]();
  else
    threw(
      'The file must `export default workflow({ goal, run })` or `export default expedition({ contract, agents, steps, plan })` from "expedition".'
    );
} catch (error) {
  threw(error instanceof Error ? (error.stack ?? error.message) : String(error));
}
