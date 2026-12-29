import type { ExpeditionRow } from '@unleashd/shared';
import { useAtomValue } from 'jotai';
import { type RefObject, useLayoutEffect, useRef, useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { listField } from '../../atoms/conversations';
import { useBuddyOverview } from '../../hooks/useBuddyData';
import { useScrollActivity } from '../../hooks/useScrollActivity';
import { ChannelComposer, type ComposerSubmit } from './ChannelComposer';
import { ChannelHistory, ChannelLoader } from './ChannelLoader';
import { RefreshError, Replying, type RowContext, renderRow } from './ChannelRows';
import { type WorkspaceDirectory, useThreadView, useWorkspaceDirectory } from './channel-data';
import { channelsHref } from './channels-view';
import {
  type ExpeditionChatThread,
  type WorkspaceRef,
  openExpeditionChat,
  resolveExpeditionWorkspace,
} from './expedition-data';

const NO_WORKSPACES: readonly WorkspaceRef[] = [];

// The owner's chat about one expedition, on every surface that shows one (the workspace view,
// /expeditions, the chip's modal, both shells): a thread in the owner's DM with the Buddy that
// answers for the run, made on the first message (crates/unleashd-server/src/expedition.rs
// `chat`). Fix-guard: the chat was lost twice when its surface was rebuilt (15d4041, then
// ec9cf66/c85ce2b shipped without it); it lives inside ExpeditionDetail so a new surface gets it,
// and client/test/expeditions-view.test.tsx fails when a detail renders without it.

function ChatThread({
  thread,
  directory,
  posted,
}: {
  thread: ExpeditionChatThread;
  directory: WorkspaceDirectory;
  posted: RefObject<(() => void) | undefined>;
}) {
  const navigate = useNavigate();
  const ids = useAtomValue(listField('idSet'));
  const scroll = useScrollActivity();
  const view = useThreadView(thread.channelId, thread.rootId, null, directory.buddyNames);
  useLayoutEffect(() => {
    posted.current = view.onPosted;
  }, [posted, view.onPosted]);
  const { workspaceId } = directory;
  const context: RowContext = {
    workspaceId,
    directory,
    availableConversationIds: ids,
    linkedPostId: null,
    openDm: (conversationId) => navigate(channelsHref(workspaceId, { kind: 'dm', conversationId })),
    place: { kind: 'thread' },
  };
  return (
    <div
      className="expedition-chat-scroll channel-browser-scroll ui-stack ui-scroll-quiet"
      data-scrolling={scroll['data-scrolling']}
      ref={view.follow.scrollRef}
      onScroll={(event) => {
        view.follow.onScroll(event);
        scroll.onScroll();
      }}
    >
      <RefreshError state={view.thread.latest} what="Chat" className="channel-browser-error" />
      {view.thread.latest.kind === 'loading' && <ChannelLoader label="Loading chat…" />}
      {view.root && <ChannelHistory {...view.older} />}
      {view.root && view.replyRows.length === 0 && view.replying === undefined && (
        <p className="ui-muted expedition-note">No messages yet.</p>
      )}
      <ol className="channel-browser-messages">
        {view.replyRows.map((row) => renderRow(row, context))}
      </ol>
      {view.replying !== undefined && <Replying note={view.replying} />}
    </div>
  );
}

function ChatPane({
  row,
  workspaceId,
  submit,
  refetch,
}: {
  row: ExpeditionRow;
  workspaceId: string;
  submit: ComposerSubmit;
  refetch: () => Promise<void>;
}) {
  const directory = useWorkspaceDirectory(workspaceId);
  const [opened, setOpened] = useState<ExpeditionChatThread>();
  const [picked, setPicked] = useState<string | null>(null);
  const posted = useRef<() => void>(undefined);
  const thread = row.chat ?? opened;
  // A run started from the CLI has no manager: the owner picks who answers, once.
  const choosing = !thread && !row.managerId;
  const partner = thread?.buddyId || row.managerId || picked || directory.activeMembers[0]?.id;
  const name = partner ? (directory.buddyNames[partner] ?? row.managerName) : undefined;
  return (
    <section className="expedition-chat ui-card ui-stack" aria-label="Chat about this expedition">
      <header className="expedition-chat-header ui-row">
        <strong>Chat{name ? ` with ${name}` : ''}</strong>
        {choosing && directory.activeMembers.length > 1 && (
          <select
            aria-label="Chat with"
            value={partner ?? ''}
            onChange={(event) => setPicked(event.target.value)}
          >
            {directory.activeMembers.map((buddy) => (
              <option key={buddy.id} value={buddy.id}>
                {buddy.name}
              </option>
            ))}
          </select>
        )}
        {thread && (
          <Link
            className="ui-muted"
            to={channelsHref(workspaceId, {
              kind: 'thread',
              channelId: thread.channelId,
              rootId: thread.rootId,
              linkedPostId: null,
            })}
          >
            Open in Channels
          </Link>
        )}
      </header>
      {thread ? (
        <ChatThread thread={thread} directory={directory} posted={posted} />
      ) : (
        <p className="ui-muted expedition-note">
          {partner
            ? `Ask ${name ?? 'the Buddy'} about this expedition: how it is going, what failed, what to change.`
            : `${directory.workspaceName} has no Buddy to chat with yet; hire one there.`}
          {choosing && partner
            ? ' It was started from the CLI; the Buddy you pick can read and act on it (pause, resume, continue, rewrite, stop).'
            : ''}
        </p>
      )}
      {partner && (
        <ChannelComposer
          {...(thread
            ? { channelId: thread.channelId }
            : {
                channelId: null,
                prepareDestination: async () => {
                  const made = await openExpeditionChat(row.id, row.managerId ? null : partner);
                  setOpened(made);
                  void refetch();
                  return made;
                },
              })}
          rootId={thread?.rootId ?? null}
          // One draft key from before the thread exists to after.
          draftId={`expedition-chat:${row.id}`}
          placeholder={name ? `Message ${name}` : 'Message'}
          references={directory.references}
          submit={submit}
          onPosted={() => posted.current?.()}
        />
      )}
    </section>
  );
}

export function ExpeditionChat({
  row,
  submit,
  refetch,
}: {
  row: ExpeditionRow;
  submit: ComposerSubmit;
  refetch: () => Promise<void>;
}) {
  // A CLI run's workspace is the one holding its repo; resolved here so every surface (the chip's
  // modal passes no workspace list) answers alike.
  const overview = useBuddyOverview(30_000);
  const workspaceId =
    row.workspaceId !== 'local'
      ? row.workspaceId
      : (resolveExpeditionWorkspace(row, overview.data ?? NO_WORKSPACES)?.id ?? null);
  if (!workspaceId)
    return (
      <section className="expedition-chat ui-card" aria-label="Chat about this expedition">
        <p className="ui-muted expedition-note">
          {overview.data
            ? `No workspace holds ${row.repo ?? 'this run'}; add it as a workspace to chat about this expedition.`
            : 'Loading chat…'}
        </p>
      </section>
    );
  return <ChatPane row={row} workspaceId={workspaceId} submit={submit} refetch={refetch} />;
}
