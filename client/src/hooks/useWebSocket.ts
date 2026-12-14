import {
  type ServerFrame,
  type ServerMessage,
  classifyServerFrame,
  classifySocketClose,
} from '@unleashd/shared';
import { useCallback, useEffect, useRef } from 'react';
import { noteClientOutdated, noteProtocolMismatch, setSocket } from '../atoms/actions';
import { probeSessionAfterSocketFailure } from '../auth/session';
import { resumeNeedsSocketReconnect } from '../pwa/resume';

// Pattern: parse-dont-validate (docs/patterns.md#parse-dont-validate)
// A streamed reply is 100-200 `chunk` frames, and running the whole
// ServerMessage union (a 13-way Zod parse) on each was the hot spot of the
// stream path (06-target-client §1.4). A chunk is checked by its type tag and
// two string fields; every other frame — hello, rows, patches, acks — still
// gets the full schema once at this boundary. Guard:
// client/test/stream-frame-validation.test.ts.
type ChunkMessage = Extract<ServerMessage, { type: 'chunk' }>;

export function parseServerFrame(raw: unknown): ServerFrame {
  const record = raw as Partial<Record<keyof ChunkMessage, unknown>> | null;
  if (record !== null && typeof record === 'object' && record.type === 'chunk') {
    return typeof record.conversationId === 'string' &&
      record.conversationId.length > 0 &&
      typeof record.text === 'string'
      ? {
          t: 'message',
          message: { type: 'chunk', conversationId: record.conversationId, text: record.text },
        }
      : { t: 'invalid', issues: 'chunk: conversationId and text must be strings' };
  }
  return classifyServerFrame(raw);
}

/**
 * The one WebSocket (AGENTS.md: one bridge). Socket state and the send
 * function go straight into connectionAtom (setSocket); frames go to
 * `onMessage` (the handleMessage spine).
 */
export function useWebSocket(url: string, onMessage: (data: ServerMessage) => void): void {
  const wsRef = useRef<WebSocket | null>(null);
  // window.setTimeout returns a number; ReturnType<typeof setTimeout> resolves to
  // NodeJS.Timeout once @types/node is in scope (client/tsconfig.test.json).
  const reconnectTimeout = useRef<number | null>(null);
  const initialConnectTimeout = useRef<number | null>(null);
  const isMounted = useRef(true);
  const isIntentionalClose = useRef(false);
  // STABILITY FIX: Use ref for callback to avoid reconnecting when callback changes.
  // Without this, any state change that causes handleMessage to be recreated
  // (like the active route) would cause WebSocket to disconnect/reconnect.
  const onMessageRef = useRef(onMessage);
  onMessageRef.current = onMessage;

  const connect = useCallback(() => {
    // Don't connect if already connected or connecting
    if (wsRef.current?.readyState === WebSocket.OPEN) return;
    if (wsRef.current?.readyState === WebSocket.CONNECTING) return;

    setSocket({ tag: 'connecting' });
    const ws = new WebSocket(url);

    ws.onopen = () => {
      if (wsRef.current !== ws) return;
      if (isMounted.current) {
        setSocket({ tag: 'open', send: (message) => ws.send(JSON.stringify(message)) });
      }
    };

    // A large hello arrives as ONE gzipped binary frame (the Rust server has no permessage-deflate).
    // Inflating is async, so every frame goes through one chain to keep arrival order: a patch
    // must never be applied before the hello it follows.
    ws.binaryType = 'arraybuffer';
    let inbound: Promise<void> = Promise.resolve();
    const dispatch = (raw: string) => {
      if (wsRef.current !== ws) return;
      try {
        const frame = parseServerFrame(JSON.parse(raw));
        switch (frame.t) {
          case 'message':
            onMessageRef.current(frame.message);
            return;
          case 'skew':
            // An older backend is still up (dev reload in flight). Keep every
            // row; close so onclose reconnects until the v3 backend answers.
            noteProtocolMismatch(frame.serverVersion);
            ws.close();
            return;
          case 'invalid':
            console.error('Rejected invalid WebSocket server message:', frame.issues);
            return;
        }
      } catch (e) {
        console.error('Failed to parse WebSocket message:', e);
      }
    };
    ws.onmessage = (event) => {
      if (wsRef.current !== ws) return;
      const data: unknown = event.data;
      if (typeof data === 'string') {
        // Text frames queue behind any pending inflate.
        inbound = inbound.then(() => dispatch(data));
        return;
      }
      inbound = inbound.then(async () => {
        try {
          const stream = new Blob([data as ArrayBuffer])
            .stream()
            .pipeThrough(new DecompressionStream('gzip'));
          dispatch(await new Response(stream).text());
        } catch (e) {
          console.error('Failed to inflate WebSocket frame:', e);
        }
      });
    };

    ws.onclose = (event) => {
      if (wsRef.current !== ws) return;
      wsRef.current = null;
      if (isMounted.current && !isIntentionalClose.current) {
        // A newer server refuses this tab's protocol (shared
        // PROTOCOL_MISMATCH_CLOSE_CODE). Reconnecting cannot help — only
        // loading the new client does — so stop and show UpdateBanner.
        const closed = classifySocketClose(event.code, event.reason);
        if (closed.t === 'outdated') {
          noteClientOutdated(closed.serverVersion);
          return;
        }
        if (closed.t === 'skew') noteProtocolMismatch(closed.serverVersion);
        setSocket({ tag: 'closed' });
        // A rejected (401) upgrade looks identical to a dead server here.
        void probeSessionAfterSocketFailure();
        // Reconnect after 2 seconds
        reconnectTimeout.current = window.setTimeout(() => {
          if (isMounted.current) {
            connect();
          }
        }, 2000);
      }
    };

    ws.onerror = (error) => {
      if (wsRef.current !== ws) return;
      if (isMounted.current) {
        console.error('WebSocket error:', error);
      }
    };

    wsRef.current = ws;
  }, [url]); // Only reconnect when URL changes, not when callback changes

  useEffect(() => {
    isMounted.current = true;
    isIntentionalClose.current = false;
    // Defer the initial connection by one task. React Strict Mode immediately
    // cleans up and re-runs effects in development; deferring prevents that
    // probe from opening a throwaway socket that is closed mid-handshake.
    initialConnectTimeout.current = window.setTimeout(() => {
      initialConnectTimeout.current = null;
      if (isMounted.current) connect();
    }, 0);

    // iOS freezes the 2s reconnect timer while the installed app is
    // backgrounded, so the socket is already closed when the page is visible
    // again. Connect on resume. Leave an open socket alone: replacing it
    // during the iOS resume transition fails and loops.
    // Guard: client/test/keep-on-resume.test.ts
    const onResume = () => {
      if (!isMounted.current || isIntentionalClose.current) return;
      if (document.visibilityState !== 'visible') return;
      if (!resumeNeedsSocketReconnect(wsRef.current?.readyState)) return;
      if (reconnectTimeout.current) {
        clearTimeout(reconnectTimeout.current);
        reconnectTimeout.current = null;
      }
      connect();
    };
    const onVisibility = () => {
      if (document.visibilityState === 'visible') onResume();
    };
    const onPageShow = (event: PageTransitionEvent) => {
      if (event.persisted) onResume();
    };
    document.addEventListener('visibilitychange', onVisibility);
    window.addEventListener('pageshow', onPageShow);

    return () => {
      isMounted.current = false;
      isIntentionalClose.current = true;
      document.removeEventListener('visibilitychange', onVisibility);
      window.removeEventListener('pageshow', onPageShow);
      if (initialConnectTimeout.current) {
        clearTimeout(initialConnectTimeout.current);
        initialConnectTimeout.current = null;
      }
      if (reconnectTimeout.current) {
        clearTimeout(reconnectTimeout.current);
        reconnectTimeout.current = null;
      }
      if (wsRef.current) {
        const ws = wsRef.current;
        wsRef.current = null;
        ws.close();
      }
    };
  }, [connect]);
}
