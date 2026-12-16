# Autostart: live Buddies at login, kept on origin/main

```bash
tools/autostart/install.sh            # install (or reinstall) both LaunchAgents
tools/autostart/install.sh status     # state, pids, last exits, log tails
tools/autostart/install.sh uninstall
```

Two user LaunchAgents (user, not root: turns need the login keychain), pointing at this checkout:

- `sh.buddies.service` runs `service.sh` → `pnpm dev` (ports 7489/7499) at login, restarted 30 s
  after any exit. PATH comes from your interactive login shell (`login-path.sh`; `-l` alone skips
  `~/.zshrc`, where nvm lives, and the first plist died with `pnpm: command not found`). If a
  runtime started in a terminal already answers on 7499, the service waits and asks again every
  ~90 s, never `--replace`s it, and takes over when that runtime ends. To stop it for real:
  `install.sh uninstall`.
- `sh.buddies.update` runs `update.sh` at login and every 15 min: `git fetch origin main`, then a
  fast-forward only. It skips, with a line in the log, when the checkout is off `main`, when local
  `main` has unpushed commits, or when uncommitted edits touch incoming files; it never resets,
  stashes, rebases or merges (the checkout carries other sessions' work). TypeScript and client
  changes reload through the dev watchers. A moved submodule pointer (only if the submodule is
  clean), a lockfile change, or a change to `crates/` or the dev tools restarts the service; running
  turns survive that through execution adoption.

When an update cannot proceed (off `main`, unpushed commits on `main`, uncommitted or untracked files
the update changes, a day of failed fetches), or cannot finish (a failed `pnpm install`, uncommitted edits in the
submodule; both are tried again every run), the updater writes
`~/Library/Logs/buddies/update-blocked.txt`, posts a macOS notification once per distinct reason, and
`install.sh status` prints it first; the file is removed when updates resume. Generated files
(`shared/src/generated/*`, `crates/Cargo.lock`) never block on their own: the updater keeps the edited
copy under `~/Library/Logs/buddies/discarded/<time>/` and takes the update's version. While somebody's
own edit blocks, it touches nothing. Guard: `tools/update-sh.test.mjs`.

Logs: `~/Library/Logs/buddies/` (`dev.log` rotates at 50 MB, `update.log` at 5 MB,
`launchd.err.log` for failures before a script's own redirect).

This is the CLI checkout and its stores (`~/.agent-viewer`, `~/.buddies`). The desktop app
(`desktop/`, `docs/desktop-source-updates.md`) has its own runtime, stores and update path.
