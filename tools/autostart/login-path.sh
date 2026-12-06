# Sourced by service.sh and update.sh: launchd starts jobs with PATH=/usr/bin:/bin:/usr/sbin:/sbin,
# so pnpm (nvm), claude and codex are invisible. Ask the owner's interactive login shell once,
# as desktop/src/main/login-path.ts does: `-l` alone skips ~/.zshrc, where nvm puts node, which
# is exactly why the first LaunchAgent died with "pnpm: command not found" (2026-12-07).
# The PATH is fenced because rc files print banners; the shell gets 15 s (perl alarm survives exec).
buddies_login_path() {
  local out
  out="$(/usr/bin/perl -e 'alarm 15; exec @ARGV' "${SHELL:-/bin/zsh}" -ilc \
    'printf "%s%s%s" __BUDDIES_PATH_START__ "$PATH" __BUDDIES_PATH_END__' 2>/dev/null </dev/null)"
  case "$out" in
    *__BUDDIES_PATH_START__*__BUDDIES_PATH_END__*)
      out="${out##*__BUDDIES_PATH_START__}"
      export PATH="${out%%__BUDDIES_PATH_END__*}"
      echo "PATH from ${SHELL:-/bin/zsh}"
      ;;
    *)
      # Named fallback, never silent: the newest nvm node plus the usual agent install dirs.
      local nvm
      nvm="$(ls -d "$HOME"/.nvm/versions/node/*/bin 2>/dev/null | sort -V | tail -1)"
      export PATH="${nvm:+$nvm:}$HOME/.local/bin:$HOME/.bun/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
      echo "PATH FALLBACK (login shell gave no PATH)"
      ;;
  esac
}
