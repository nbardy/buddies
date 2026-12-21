import { useAtomValue } from 'jotai';
import { transcriptFamily } from '../atoms/conversations';
import {
  type TurnAttemptSnapshotLike,
  type TurnDiagnosticsInput,
  presentTurnDiagnostics,
} from '../utils/turn-diagnostics';

export interface ConversationTurnDiagnostics {
  attempt: TurnAttemptSnapshotLike | null;
  diagnostics: TurnDiagnosticsInput | null;
  error: string | null;
  isLoading: boolean;
}

/** Current attempt arrives with conversation detail and subsequent WS patches. */
export function useTurnDiagnostics(
  conversationId: string | undefined,
  isTurnActive = false
): ConversationTurnDiagnostics {
  const transcript = useAtomValue(transcriptFamily(conversationId ?? ''));
  const attempt = transcript.tag === 'loaded' ? transcript.detail.latestAttempt : null;
  return {
    attempt,
    diagnostics: presentTurnDiagnostics(attempt, isTurnActive),
    error: transcript.tag === 'failed' ? transcript.error : null,
    isLoading: transcript.tag === 'loading',
  };
}
