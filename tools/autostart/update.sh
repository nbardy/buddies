#!/bin/bash
# launchd job (every 15 min): fast-forward the live checkout to origin/main. See README.md.
# It only ever fast-forwards: no reset, stash, rebase or merge commit, because the checkout
# carries other sessions' uncommitted work (CLAUDE.md). Anything else is logged and skipped, and a
# skip that needs the owner is also written to update-blocked.txt and shown as a notification.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOGS="$HOME/Library/Logs/buddies"
mkdir -p "$LOGS"
LOG="$LOGS/update.log"
if [ -f "$LOG" ] && [ "$(stat -f %z "$LOG")" -gt 5242880 ]; then mv -f "$LOG" "$LOG.1"; fi
exec >>"$LOG" 2>&1
say() { echo "$(date -u +%FT%TZ) $*"; }
SERVICE="gui/$(id -u)/sh.buddies.service"
BLOCKED="$LOGS/update-blocked.txt" # present exactly while updates are stuck; install.sh status shows it
FETCHED="$LOGS/update-fetched"     # touched by every successful fetch
PENDING="$LOGS/update-pending"     # updated paths whose follow-up step (install, submodule) has not succeeded
# A TRACKED file a build or generator rewrites is the updater's to refresh, never a blocker:
# crates/unleashd-buddies/index.d.ts (since deleted) blocked 31 runs to 2026-12-15. Cargo.lock is
# here because the dev server's `cargo build` is not --locked. Anything else is somebody's work and
# is only ever reported.
GENERATED_RE='^(shared/src/generated/|crates/Cargo\.lock$)'

# Report that updates are stuck. Notifies once per distinct reason, so a reason must not name
# anything that moves while the cause stays the same (a sha). Line 1 keeps when it first got stuck.
blocked() {
  say "BLOCKED: $1"
  if [ "$(sed -n 2p "$BLOCKED" 2>/dev/null)" != "$1" ]; then
    since="$(sed -n 1p "$BLOCKED" 2>/dev/null)"
    printf '%s\n%s\n' "${since:-$(date -u +%FT%TZ)}" "$1" >"$BLOCKED"
    [ -n "${BUDDIES_UPDATE_NO_NOTIFY:-}" ] ||
      osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "Buddies updates are blocked"' -e 'end run' "$1" >/dev/null 2>&1 ||
      say "could not show the notification"
  fi
}
unblocked() { rm -f "$BLOCKED"; }
cd "$ROOT" || exit 1
# A background fetch must fail, not wait on a prompt nobody sees (git-upstream.ts does the same).
export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes}"

branch="$(git symbolic-ref --short -q HEAD)"
[ "$branch" = main ] || { blocked "checkout is on '${branch:-detached HEAD}', not main; switch it back to main"; exit 0; }
if ! git fetch --quiet origin main; then
  # One failure is a sleeping or offline laptop; a day of them is a stuck updater (expired key).
  say "skip: git fetch origin main failed"
  [ -f "$FETCHED" ] || touch "$FETCHED"
  [ -z "$(find "$FETCHED" -mmin +1440)" ] || blocked "git fetch origin main has failed for over a day; see update.log"
  exit 0
fi
touch "$FETCHED"
old="$(git rev-parse HEAD)"
new="$(git rev-parse origin/main)"
[ "$old" = "$new" ] && [ ! -f "$PENDING" ] && { unblocked; exit 0; }
if ! git merge-base --is-ancestor "$old" "$new"; then
  ahead="$(git rev-list --count "$new..$old")"
  blocked "local main has $ahead commit(s) not on origin/main; rebase, verify and push them"
  exit 0
fi
if [ "$old" != "$new" ] && ! refusal="$(git merge --ff-only --quiet "$new" 2>&1)"; then
  # Which uncommitted files (edited, staged or untracked) does the update touch?
  clash="$(comm -12 <(git diff --name-only --no-renames "$old" "$new" | sort) \
    <({ git diff --name-only --no-renames HEAD; git ls-files --others --exclude-standard; } | sort -u))"
  theirs="$(grep -vE "$GENERATED_RE" <<<"$clash" | grep . | paste -sd ' ' -)"
  if [ -n "$theirs" ]; then
    # Generated files stay too: they belong with the edit that blocks.
    blocked "uncommitted edits in files the update changes: $theirs; commit or revert them"
    exit 0
  fi
  # Only generated files: keep a copy of each, put back the committed one, and merge again.
  keep="$LOGS/discarded/$(date -u +%Y%m%dT%H%M%SZ)"
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    mkdir -p "$(dirname "$keep/$f")" && cp "$f" "$keep/$f" || continue
    if git cat-file -e "HEAD:$f" 2>/dev/null; then git checkout --quiet HEAD -- "$f"; else git rm --cached --quiet --ignore-unmatch -- "$f"; rm -f "$f"; fi
    say "generated file $f had uncommitted changes; kept a copy in $keep and took the update's"
  done <<<"$clash"
  if ! refusal="$(git merge --ff-only --quiet "$new" 2>&1)"; then
    echo "$refusal"
    blocked "git refused the fast-forward: $(grep -m1 -E '^(error|fatal)' <<<"$refusal" || echo 'see update.log')"
    exit 0
  fi
fi
# Fix-guard (2026-12-16 audit): a failed `pnpm install` or a submodule left behind was one log line, and
# the next run (nothing new to merge) cleared the report: new code ran on old dependencies, unseen.
# What failed is kept in PENDING, tried again every run and reported until it succeeds.
# Guard: tools/update-sh.test.mjs "a failed install is reported and retried until it succeeds".
changed="$({ git diff --name-only "$old" "$new"; cat "$PENDING" 2>/dev/null; } | sort -u)"
pending="" why=""
# Written before the steps, so a run killed inside one is also picked up again.
grep -E '^vendor/agent-cli-tool$|(^|/)(pnpm-lock\.yaml|package\.json)$' <<<"$changed" >"$PENDING"
[ "$old" = "$new" ] || say "updated ${old:0:7} -> ${new:0:7} ($(git rev-list --count "$old..$new") commits)"

# TypeScript and client changes need nothing: the dev runtime's watchers reload them.
restart=0
if grep -qx 'vendor/agent-cli-tool' <<<"$changed"; then
  if [ -z "$(git -C vendor/agent-cli-tool status --porcelain)" ]; then
    if git submodule update --init vendor/agent-cli-tool; then
      say "submodule vendor/agent-cli-tool updated"
      restart=1
    else
      pending="vendor/agent-cli-tool" why="git submodule update failed for vendor/agent-cli-tool; see update.log"
    fi
  else
    pending="vendor/agent-cli-tool" why="vendor/agent-cli-tool has uncommitted edits, so its update was not checked out; commit or revert them"
  fi
fi
if grep -qE '(^|/)(pnpm-lock\.yaml|package\.json)$' <<<"$changed"; then
  . "$ROOT/tools/autostart/login-path.sh"
  buddies_login_path >/dev/null
  if pnpm install --frozen-lockfile; then
    say "dependencies installed"
    restart=1
  else
    pending="$pending${pending:+$'\n'}pnpm-lock.yaml" why="$why${why:+; }the code was updated but pnpm install failed; see update.log"
  fi
fi
if [ -n "$pending" ]; then
  printf '%s\n' "$pending" >"$PENDING"
  blocked "$why"
else
  rm -f "$PENDING"
  unblocked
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
