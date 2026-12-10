import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);

export const TAILSCALE_CANDIDATES: readonly string[] = [
  'tailscale',
  '/Applications/Tailscale.app/Contents/MacOS/Tailscale',
  '/opt/homebrew/bin/tailscale',
  '/usr/local/bin/tailscale',
];

export type TailnetOwner =
  | { readonly kind: 'known'; readonly login: string }
  | { readonly kind: 'unknown' };

const UNKNOWN: TailnetOwner = { kind: 'unknown' };
const REFRESH_MS = 60_000;

interface TailscaleStatus {
  Self?: { UserID?: number };
  User?: Record<string, { LoginName?: string }>;
}

async function readTailscaleStatus(
  candidates: readonly string[],
  timeoutMs: number
): Promise<TailscaleStatus | null> {
  for (const bin of candidates) {
    try {
      const { stdout } = await execFileAsync(bin, ['status', '--json'], { timeout: timeoutMs });
      return JSON.parse(stdout) as TailscaleStatus;
    } catch (err) {
      if ((err as NodeJS.ErrnoException)?.code === 'ENOENT') continue;
      throw err;
    }
  }
  return null;
}

export async function readTailnetOwner(candidates: readonly string[]): Promise<TailnetOwner> {
  const status = await readTailscaleStatus(candidates, 5_000);
  if (!status) return UNKNOWN;
  const userId = status.Self?.UserID;
  const login = userId === undefined ? undefined : status.User?.[String(userId)]?.LoginName;
  return login ? { kind: 'known', login } : UNKNOWN;
}

export interface TailnetOwnerWatch {
  current(): TailnetOwner;
}

export function watchTailnetOwner(
  candidates: readonly string[] = TAILSCALE_CANDIDATES,
  onChange: (owner: TailnetOwner) => void = () => {}
): TailnetOwnerWatch {
  let owner: TailnetOwner = UNKNOWN;
  const refresh = () => {
    readTailnetOwner(candidates).then(
      (next) => {
        const changed =
          next.kind !== owner.kind ||
          (next.kind === 'known' && owner.kind === 'known' && next.login !== owner.login);
        owner = next;
        if (changed) onChange(next);
      },
      () => {}
    );
  };
  refresh();
  setInterval(refresh, REFRESH_MS).unref();
  return { current: () => owner };
}
