// A Buddy reply or should-reply check that failed can be rerun with a selected model. The
// server refuses any other failure; the client shows the retry button only for these.

/** The harness's usage or session limit (the runtime prefixes "Out of tokens:"). */
export function isOutOfTokensFailure(text: string): boolean {
  return /out_of_tokens|out of tokens/i.test(text);
}

/** Match the server's HARNESS_RETRY and the native app's PostFailure. */
export function isHarnessRetryFailure(text: string): boolean {
  return (
    isOutOfTokensFailure(text) ||
    // Claude emits a plain weekly-limit provider error rather than out_of_tokens.
    // Guard: ReplyRetry renders the exact weekly-limit envelope (straight/curly apostrophe).
    /you['’]ve hit your weekly limit/i.test(text) ||
    // Older Gemini turns hit quota but reported only the missing channel post.
    /\bGemini individual quota reached\b/i.test(text) ||
    /^(?:Couldn['’]t reply: )?the turn ended without a channel post(?: — last output: .+)?$/i.test(
      text
    ) ||
    // Gate errors include usage limits, timeouts and config resolution failures. They used to
    // render without recovery. Guard: ReplyRetry renders for failed should-reply checks.
    /could not decide whether to reply/i.test(text) ||
    /Model is unavailable for/i.test(text) ||
    // A provider's capacity error ("Selected model is at capacity"): retry on another model.
    /at capacity/i.test(text) ||
    /completed the turn with reason:\s*error/i.test(text) ||
    /not supported when using/i.test(text) ||
    /provider|workspace routing discovery|reconnect|timed? ?out|connection|network/i.test(text) ||
    // A harness that could not start (a missing CLI): retry on another harness. It showed
    // "Couldn't reply: spawn_failed: …" with no Retry button (2026-12-15).
    /spawn_failed/i.test(text)
  );
}

/** Provider reconnect attempts are recoverable status, not a terminal turn failure. */
export function isProviderRetryMessage(text: string): boolean {
  return /^Reconnecting[.…]*\s*\d+\/\d+\b/i.test(text.trim());
}
