// Pattern: capability-grants (docs/patterns.md#capability-grants)
// Runtime seam keeping core expedition modules free of server/observability imports.
// server.ts wires the real event-loop stall labeller at boot; standalone CLI uses the identity.
export type Labelled = <F>(label: string, fn: F) => F;

export let labelled: Labelled = (_label, fn) => fn;

export function setLabelled(fn: Labelled): void {
  labelled = fn;
}
