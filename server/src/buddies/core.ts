import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type * as C from '@unleashd/buddies-core';
import { BuddiesCore } from '@unleashd/buddies-core';
import type { BuddyChangesSchema, TaskChangesSchema as TaskChangesWire } from '@unleashd/shared';
import type { z } from 'zod';

export type { BuddiesCore } from '@unleashd/buddies-core';
export {
  BuddyChangesSchema,
  BuddyCreateFieldsSchema,
  ChannelArchiveSchema,
  ChannelRenameSchema,
  ScheduleFieldsSchema,
  TaskChangesSchema,
  evidence,
  key,
} from '@unleashd/shared';
export const OWNER: C.Actor = { kind: 'owner' };
export const buddyActor = (id: string): C.Actor => ({ kind: 'buddy', id });
/** Who sent a request message addressed `to` an endpoint: the other end (crate messages.rs). */
type Endpoint = C.RequestEndpoint;
export const SENDER: Record<Endpoint, Endpoint> = { worker: 'parent', parent: 'worker' };
/** κ for a profile field: absent = unchanged, `null` = the default, a string = that value. */
export const settingOf = (value: string | null | undefined): C.Setting | undefined =>
  value === undefined ? undefined : value === null ? { kind: 'default' } : { kind: 'set', value };
export const managerRef = (id: string | null): C.ManagerRef =>
  id === null ? { kind: 'nobody' } : { kind: 'buddy', id };
/** κ for a task change: wire `parentId` (absent = no move, null = top level) as a `ParentRef`. */
export function taskChanges({ parentId, ...rest }: z.infer<typeof TaskChangesWire>) {
  if (parentId === undefined) return rest;
  const parent: C.ParentRef = parentId === null ? { kind: 'top' } : { kind: 'task', id: parentId };
  return { ...rest, parent };
}
export function buddyChanges(input: z.infer<typeof BuddyChangesSchema>): C.BuddyChanges {
  const { managerId, provider, model, reasoningEffort, ...rest } = input;
  const manager = managerId === undefined ? undefined : managerRef(managerId);
  const [p, m, r] = [provider, model, reasoningEffort].map(settingOf);
  return { ...rest, manager, provider: p, model: m, reasoningEffort: r };
}
export const droppedFields = (fields: Record<string, unknown>) =>
  Object.keys(fields)
    .filter((name) => fields[name] !== undefined)
    .join(', ');
export const pick = <T, S extends string>(from: T, keys: S) =>
  Object.fromEntries(keys.split(' ').map((k) => [k, from[k as keyof T]])) as unknown as Pick<
    T,
    Extract<Words<S>, keyof T>
  >;
type Words<S extends string> = S extends `${infer H} ${infer T}` ? H | Words<T> : S;
export async function taskDetail(core: BuddiesCore, reader: C.Actor, id: string, comments: number) {
  const task = await core.getTask(id);
  const channel = await core.openChannel(reader, { kind: 'task', taskId: task.id });
  const [children, page] = await Promise.all([
    core.listTasks({ kind: 'children', parentId: task.id }),
    core.listPosts(reader, { kind: 'channel', channelId: channel.id }, null, comments),
  ]);
  return { task, channel, children, comments: page.posts };
}
// Pattern: table-driven (docs/patterns.md#table-driven) — crate error codes (`[code] detail`) by status.
const STATUS_CODES = {
  400: ['invalid'],
  403: ['denied'],
  404: ['not_found'],
  409: ['revision_conflict', 'idempotency_conflict', 'conversation_busy', 'lease_lost'],
  500: ['corrupt', 'wrong_database', 'sqlite', 'json', 'io'],
} as const;
export type CoreErrorCode = (typeof STATUS_CODES)[keyof typeof STATUS_CODES][number];
export class CoreError extends Error {
  name = 'CoreError';
  constructor(
    readonly code: CoreErrorCode,
    readonly detail: string
  ) {
    super(`[${code}] ${detail}`);
  }
  get httpStatus(): number {
    const codes = Object.entries(STATUS_CODES) as [string, readonly string[]][];
    return Number(codes.find(([, names]) => names.includes(this.code))?.[0]);
  }
}
export function coreError(error: unknown): CoreError | null {
  if (error instanceof CoreError) return error;
  const match = error instanceof Error ? /^\[([a-z_]+)\] ([\s\S]*)$/.exec(error.message) : null;
  return match ? new CoreError(match[1] as CoreErrorCode, match[2]) : null;
}
/** The new-schema database, never the v33 file (the swap is the owner-gated import). */
export const buddiesDatabasePath = (env: NodeJS.ProcessEnv = process.env): string =>
  env.UNLEASHD_BUDDIES_DB ?? path.join(os.homedir(), '.buddies', 'buddies-v3.sqlite');
export type BuddiesLocation =
  | { t: 'database'; file: string }
  | { t: 'fresh'; file: string }
  | { t: 'unimported'; file: string; legacy: string };
/** The v33 file under `$BUDDIES_HOME` (default `~/.buddies`): ignoring it once ran an EMPTY DB. */
export function legacyBuddiesDatabasePath(env: NodeJS.ProcessEnv = process.env): string {
  const home = env.BUDDIES_HOME?.trim() || path.join(os.homedir(), '.buddies');
  return path.join(home, 'buddies.sqlite');
}
export function buddiesLocation(
  file: string,
  legacy = legacyBuddiesDatabasePath()
): BuddiesLocation {
  if (fs.existsSync(file)) return { t: 'database', file };
  return fs.existsSync(legacy) ? { t: 'unimported', file, legacy } : { t: 'fresh', file };
}
// Pattern: fix-guards (docs/patterns.md#fix-guards). Guard: buddies-v2 "missing Buddies database".
export async function openBuddiesCore(location: BuddiesLocation): Promise<BuddiesCore> {
  if (location.t === 'unimported')
    throw new Error(
      `Buddies database ${location.file} does not exist, but ${location.legacy} does. It needs the one-time v33/v34 import, whose tools
(crates/unleashd-buddies-import) were deleted after the 2026-09-27 swap: check out archive/t15-importer-93367be and follow
agent_notes/2026-09-25_lean-rewrite/T15-RUNBOOK.md (or set UNLEASHD_BUDDIES_DB).`
    );
  if (location.t === 'fresh') fs.mkdirSync(path.dirname(location.file), { recursive: true });
  return BuddiesCore.open(location.file);
}
export function lateBoundCore(ready: Promise<BuddiesCore>): BuddiesCore {
  return new Proxy({} as BuddiesCore, {
    // Not a thenable: `await lateBoundCore(...)` must not treat the proxy as a promise.
    get: (_target, name) =>
      name === 'then'
        ? undefined
        : (...args: unknown[]) =>
            ready.then((core) => Reflect.apply(Reflect.get(core, name), core, args)),
  });
}
export async function archivedBuddyIds(core: BuddiesCore): Promise<Set<string>> {
  const workspaces = await core.listWorkspaces();
  const buddies = (await Promise.all(workspaces.map((w) => core.listBuddies(w.id)))).flat();
  return new Set(buddies.filter((buddy) => buddy.status === 'archived').map((buddy) => buddy.id));
}
