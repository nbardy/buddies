import { type OwnerUnread, OwnerUnreadSchema } from '@unleashd/shared';
import { useEffect, useRef } from 'react';
import { z } from 'zod';
import { usePolledFetch, wire } from '../../hooks/usePolledFetch';

// The owner's unread state: the tab title, the sidebar and rail badges. Its own module, not
// channel-data, because App mounts the title hook on every launch and channel-data (posts,
// composer, feeds) would ride in the entry chunk with it (perf, 2026-12-14).

// Channels are pushed (`channel_changed`, `buddies_changed`; atoms/resources.ts); this poll is
// only a backstop for a lost push.
export const CHANNEL_BACKSTOP_MS = 30_000;
// Pattern: patches-not-snapshots (docs/patterns.md#patches-not-snapshots)
// Navigation loads counts in one request; full inboxes load only in views that display them.
const OWNER_UNREAD = wire('/api/buddies/unread', z.array(OwnerUnreadSchema));
export const useOwnerUnread = () => usePolledFetch(OWNER_UNREAD, CHANNEL_BACKSTOP_MS);

/** The workspace badge, or the total across every workspace when `workspaceId` is null. */
export type OwnerUnreadTotal = Omit<OwnerUnread, 'workspaceId'>;
export function ownerUnreadTotal(
  rows: readonly OwnerUnread[] | null,
  workspaceId: string | null
): OwnerUnreadTotal {
  const total: OwnerUnreadTotal = { requests: 0, unreadChannels: 0, unreadThreads: 0 };
  for (const row of rows ?? []) {
    if (workspaceId !== null && row.workspaceId !== workspaceId) continue;
    total.requests += row.requests;
    total.unreadChannels += row.unreadChannels;
    total.unreadThreads += row.unreadThreads;
  }
  return total;
}

/** New posts in a channel or new replies in a followed thread: the one "something is new" dot. */
export const anyUnread = (total: OwnerUnreadTotal) =>
  total.unreadChannels > 0 || total.unreadThreads > 0;

/** The tab title carries the owner's unread state: `(3) Unleashd` for requests, `• Unleashd` for
 * new posts only. Mounted once, in AppInner. */
export function useOwnerUnreadTitle(): void {
  const total = ownerUnreadTotal(useOwnerUnread().data, null);
  const baseTitle = useRef(document.title);
  useEffect(() => {
    const prefix = total.requests > 0 ? `(${total.requests}) ` : anyUnread(total) ? '• ' : '';
    document.title = `${prefix}${baseTitle.current}`;
  }, [total.requests, total.unreadChannels, total.unreadThreads, total]);
}
