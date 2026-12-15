#!/bin/bash
# Start the live Buddies dev runtime at login and keep the checkout on origin/main.
# Usage: tools/autostart/install.sh [install|uninstall|status]   (README.md)
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DOMAIN="gui/$(id -u)"
AGENTS="$HOME/Library/LaunchAgents"
LOGS="$HOME/Library/Logs/buddies"
LABELS="sh.buddies.service sh.buddies.update"
LEGACY="com.nbardy.buddies" # the first hand-installed plist (2026-12-07), replaced by these

plist() { # label script keepalive-or-interval-xml
  cat <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$1</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$ROOT/tools/autostart/$2</string></array>
  <key>RunAtLoad</key><true/>
$3
  <key>StandardErrorPath</key><string>$LOGS/launchd.err.log</string>
</dict>
</plist>
XML
}

unload() { launchctl bootout "$DOMAIN/$1" 2>/dev/null || true; }

status() {
  [ -f "$LOGS/update-blocked.txt" ] && { echo "!! UPDATES BLOCKED since $(sed -n 1p "$LOGS/update-blocked.txt"): $(sed -n 2p "$LOGS/update-blocked.txt")"; }
  for label in $LABELS; do
    echo "== $label"
    launchctl print "$DOMAIN/$label" 2>/dev/null | grep -E '^\t(state|pid|runs|last exit code) =' || echo "  not loaded"
  done
  for log in dev.log update.log launchd.err.log; do
    [ -f "$LOGS/$log" ] && { echo "== $LOGS/$log (tail)"; tail -5 "$LOGS/$log"; }
  done
  return 0
}

case "${1:-install}" in
  install)
    mkdir -p "$AGENTS" "$LOGS"
    unload "$LEGACY"
    rm -f "$AGENTS/$LEGACY.plist"
    # Service: always kept alive; service.sh itself defers to a runtime started in a terminal.
    plist sh.buddies.service service.sh "  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Interactive</string>" >"$AGENTS/sh.buddies.service.plist"
    plist sh.buddies.update update.sh "  <key>StartInterval</key><integer>900</integer>
  <key>ProcessType</key><string>Background</string>" >"$AGENTS/sh.buddies.update.plist"
    for label in $LABELS; do
      plutil -lint -s "$AGENTS/$label.plist"
      unload "$label"
      launchctl bootstrap "$DOMAIN" "$AGENTS/$label.plist"
    done
    echo "Installed. Logs: $LOGS"
    status
    ;;
  uninstall)
    for label in $LABELS $LEGACY; do unload "$label"; rm -f "$AGENTS/$label.plist"; done
    echo "Removed. Logs stay in $LOGS"
    ;;
  status) status ;;
  *) echo "usage: $0 [install|uninstall|status]" >&2; exit 2 ;;
esac
