import {
  type OpenConversation,
  buildForkDraft,
  buildThreadTranscript,
} from '../utils/conversation-transcript';
import { loadFullHistory } from './actions';
import { createConversation } from './commands';
import { DRAFT_KEY_PREFIX } from './ui';

/** Load the whole conversation history and format it as a plain-text transcript. */
export async function loadThreadTranscript(
  source: Omit<OpenConversation, 'messages'>
): Promise<string> {
  const messages = await loadFullHistory(source.row.id);
  return buildThreadTranscript({ ...source, messages });
}

/**
 * Chat "Fork" — soft handoff into a new conversation. One implementation for
 * both view trees (desktop Chat.tsx header, mobile ConversationView header).
 * Takes the open conversation (row + loaded detail + bodies), so a fork is only
 * offered once the source is loaded. Callers navigate; this function does not.
 */
export function forkConversation(source: OpenConversation): string {
  const forkedId = createConversation({
    workingDirectory: source.row.cwd,
    config: source.detail.config.config,
    kind: { t: 'fork', from: source.row.id },
  });
  // The composer reads this key on mount, so the transcript must land before
  // the route change that renders it.
  localStorage.setItem(`${DRAFT_KEY_PREFIX}${forkedId}`, buildForkDraft(source));
  return forkedId;
}

/** Load the whole conversation history and fork it into a new conversation draft. */
export async function forkFullConversation(
  source: Omit<OpenConversation, 'messages'>
): Promise<string> {
  const messages = await loadFullHistory(source.row.id);
  return forkConversation({ ...source, messages });
}
