#!/bin/bash
# launchd job (every 15 min): fast-forward the live checkout to origin/main. See README.md.
# It only ever fast-forwards: no reset, stash, rebase or merge commit, because the checkout
# carries other sessions' uncommitted work (CLAUDE.md). Anything else is logged and skipped.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOGS="$HOME/Library/Logs/buddies"
mkdir -p "$LOGS"
LOG="$LOGS/update.log"
if [ -f "$LOG" ] && [ "$(stat -f %z "$LOG")" -gt 5242880 ]; then mv -f "$LOG" "$LOG.1"; fi
exec >>"$LOG" 2>&1
say() { echo "$(date -u +%FT%TZ) $*"; }
SERVICE="gui/$(id -u)/sh.buddies.service"
cd "$ROOT" || exit 1
# A background fetch must fail, not wait on a prompt nobody sees (git-upstream.ts does the same).
export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}"

branch="$(git symbolic-ref --short -q HEAD)"
[ "$branch" = main ] || { say "skip: checkout is on '${branch:-detached HEAD}', not main"; exit 0; }
git fetch --quiet origin main || { say "skip: git fetch origin main failed"; exit 0; }
old="$(git rev-parse HEAD)"
new="$(git rev-parse origin/main)"
[ "$old" = "$new" ] && exit 0
if ! git merge-base --is-ancestor "$old" "$new"; then
  ahead="$(git rev-list --count "$new..$old")"
  say "skip: local main has $ahead commit(s) not on origin/main; rebase, verify and push them (CLAUDE.md) and updates resume"
  exit 0
fi
if ! git merge --ff-only --quiet "$new"; then
  say "skip: fast-forward to ${new:0:7} refused (uncommitted edits touch incoming files)"
  exit 0
fi
changed="$(git diff --name-only "$old" "$new")"
say "updated ${old:0:7} -> ${new:0:7} ($(git rev-list --count "$old..$new") commits)"

# TypeScript and client changes need nothing: the dev runtime's watchers reload them.
restart=0
if grep -qx 'vendor/agent-cli-tool' <<<"$changed"; then
  if [ -z "$(git -C vendor/agent-cli-tool status --porcelain)" ]; then
    git submodule update --init vendor/agent-cli-tool && say "submodule vendor/agent-cli-tool updated"
    restart=1
  else
    say "submodule pointer moved, but vendor/agent-cli-tool has uncommitted edits; left as is"
  fi
fi
if grep -qE '(^|/)(pnpm-lock\.yaml|package\.json)$' <<<"$changed"; then
  . "$ROOT/tools/autostart/login-path.sh"
  buddies_login_path >/dev/null
  if pnpm install --frozen-lockfile; then say "dependencies installed"; else say "pnpm install failed"; fi
  restart=1
fi
# The Rust server is rebuilt by `pnpm dev` at start, and the dev tools are this process's own code.
grep -qE '^(crates/|tools/dev-|tools/lib/|tools/watch-|tools/client-build|client/vite\.config)' <<<"$changed" && restart=1

if [ "$restart" = 1 ]; then
  pid="$(launchctl print "$SERVICE" 2>/dev/null | awk '/^\tpid = /{print $3}')"
  if [ -n "$pid" ] && ps -o command= -p "$pid" | grep -q pnpm; then
    # A running turn survives a backend exit (execution journal adoption, CLAUDE.md Misc).
    launchctl kickstart -k "$SERVICE" && say "restarted the service for native/dependency changes"
  else
    say "restart needed for native/dependency changes, but the runtime is not the service's (a terminal pnpm dev?); restart it yourself"
  fi
fi
