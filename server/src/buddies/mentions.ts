// Pattern: one-definition (docs/patterns.md#one-definition). Guard: buddies-v2 "plain @Name mentions".
import type { Actor, BuddiesCore, Channel, Mention, PostKind } from '@unleashd/buddies-core';
import { mentionedIds, resolveReferences } from '@unleashd/shared';
import { requireCanonicalPostMedia } from './channel-media';
import { CoreError } from './core';
import type { MentionPicks } from './events';
import { runConfigOfPick } from './worker-config';

// A `buddy:<id>` off the live roster is REFUSED. Guard: "an explicit id that is not on the roster …".
type Roster = Pick<BuddiesCore, 'listBuddies'>;
export async function resolveForWorkspace(core: Roster, workspaceId: string, body: string) {
  const roster = (await core.listBuddies(workspaceId)).filter((b) => b.status !== 'archived');
  const resolved = resolveReferences(
    body,
    roster.map((buddy) => ({ kind: 'buddy', id: buddy.id, name: buddy.name }))
  );
  if (resolved.rejected.length > 0)
    throw new CoreError(
      'invalid',
      `${resolved.rejected.map(({ label }) => `@${label}`).join(', ')} names a Buddy that is not in this workspace (removed, archived, or from elsewhere); nothing was posted. Edit the mention to pick a current Buddy.`
    );
  return resolved;
}
export const resolvePost = (deps: PostDeps, workspaceId: string, channelId: string, body: string) =>
  resolveForWorkspace(
    deps.core,
    workspaceId,
    requireCanonicalPostMedia(body, { uploadsRoot: deps.uploadsRoot(), channelId })
  );
type PostDeps = { core: Roster; uploadsRoot(): string };
// Pattern: route-at-send (docs/patterns.md#route-at-send) — a Buddy's DM inform wakes nobody.
export function wakes(
  channel: Channel,
  author: Actor,
  kind: PostKind,
  body: string,
  picks: MentionPicks
): Mention[] {
  const { kind: to } = channel;
  const ids =
    to.type !== 'direct'
      ? mentionedIds(body).filter((id) => author.kind !== 'buddy' || author.id !== id)
      : author.kind === 'owner' && kind === 'inform'
        ? to.members.flatMap((member) => (member.kind === 'buddy' ? [member.id] : []))
        : [];
  return ids.map((buddyId) => {
    const pick = picks.get(buddyId);
    return { buddyId, config: pick && runConfigOfPick(pick) };
  });
}
