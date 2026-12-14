#!/bin/bash
# launchd entry for the live Buddies dev runtime (`pnpm dev`, ports 7489/7499). See README.md.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOGS="$HOME/Library/Logs/buddies"
mkdir -p "$LOGS"
LOG="$LOGS/dev.log"
# launchd never rotates and a dev runtime logs every reload: rotate at 50 MB on each start.
if [ -f "$LOG" ] && [ "$(stat -f %z "$LOG")" -gt 52428800 ]; then mv -f "$LOG" "$LOG.1"; fi
exec >>"$LOG" 2>&1
stamp() { date -u +%FT%TZ; }

# A runtime started from a terminal owns the ports. Never --replace it: wait, exit non-zero,
# and launchd (KeepAlive) asks again, so the service takes over once that runtime ends.
if curl -s -o /dev/null --max-time 2 "http://127.0.0.1:${UNLEASHD_DEV_API_PORT:-7499}/"; then
  echo "$(stamp) [autostart] a dev runtime already answers on the API port; checking again later"
  sleep 60
  exit 75
fi

. "$ROOT/tools/autostart/login-path.sh"
# Fix-guard: call it in THIS shell. `$(buddies_login_path)` ran it in a subshell, so its PATH
# export was discarded and every launchd start died with `pnpm: not found` (1,043 restarts
# after the 2026-12-14 reboot).
echo -n "$(stamp) [autostart] "
buddies_login_path
# launchd's default soft limit is 256 files; Vite + tsc watchers + transcript ingest exceed it.
ulimit -n 65536 2>/dev/null || ulimit -n 10240 2>/dev/null || true
cd "$ROOT" || exit 1
echo "$(stamp) [autostart] starting pnpm dev in $ROOT at $(git rev-parse --short HEAD)"
# Named failure, never a bare 127 loop: say which PATH could not find pnpm.
PNPM="$(command -v pnpm)" || { echo "$(stamp) [autostart] pnpm not on PATH=$PATH"; exit 127; }
exec "$PNPM" dev
