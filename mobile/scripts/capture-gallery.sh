#!/usr/bin/env bash
# Build Buddies.xcodeproj ONCE for iOS Simulator (via agent-build), boot an iPhone 16/17
# Simulator, install Buddies.app, and capture the full design-unification screenshot gallery
# to mobile/dist/gallery/<palette>-<screen>.png.
set -euo pipefail

MOBILE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA="${DERIVED_DATA_PATH:-$MOBILE_DIR/.derived-data}"
GALLERY_DIR="${1:-$MOBILE_DIR/dist/gallery}"
BUNDLE_ID="com.bardy.buddies"
WAIT_SECONDS="${GALLERY_WAIT_SECONDS:-3}"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for candidate in "$HOME/Applications/Developer-26.0.1/Xcode.app/Contents/Developer" /Applications/Xcode.app/Contents/Developer "$HOME"/Applications/Developer-*/Xcode.app/Contents/Developer; do
    if [[ -d "$candidate" ]]; then
      export DEVELOPER_DIR="$candidate"
      break
    fi
  done
fi

echo "[gallery] DEVELOPER_DIR=${DEVELOPER_DIR:-<default>}"

# Find an available iPhone 16/17 simulator (falling back to any available iPhone).
UDID="$(python3 - <<'PY'
import json, subprocess, sys

raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"], text=True)
data = json.loads(raw)
best = None
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devices:
        if not d.get("isAvailable", False):
            continue
        name = d.get("name", "")
        if "iPhone 16" in name or "iPhone 17" in name:
            print(d["udid"])
            sys.exit(0)
        if "iPhone" in name and best is None:
            best = d["udid"]
if best:
    print(best)
    sys.exit(0)
sys.exit(1)
PY
)" || {
  echo "[gallery] ERROR: No available iPhone simulator device found." >&2
  xcrun simctl runtime list >&2
  exit 1
}

echo "[gallery] Target Simulator UDID: $UDID"
mkdir -p "$GALLERY_DIR" "$DERIVED_DATA"

# Shut down any booted simulator BEFORE building so Xcode doesn't contend with ~4 GiB of Simulator RAM.
xcrun simctl shutdown all 2>/dev/null || true

# Build ONCE BEFORE booting the simulator to avoid contending with simulator RAM.
echo "[gallery] Building Buddies for iOS Simulator..."
BUILD_CMD=(
  xcodebuild
  -project "$MOBILE_DIR/Buddies.xcodeproj"
  -scheme Buddies
  -configuration Debug
  -sdk iphonesimulator
  -destination "platform=iOS Simulator,id=$UDID"
  -derivedDataPath "$DERIVED_DATA"
  CODE_SIGNING_ALLOWED=NO
  build
)
if [[ -x "$HOME/.local/bin/agent-build" ]]; then
  "$HOME/.local/bin/agent-build" --cpu-cores 3 --max-wait 30 --reason "Buddies iOS Simulator gallery build" -- "${BUILD_CMD[@]}"
else
  "${BUILD_CMD[@]}"
fi

APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/Buddies.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "[gallery] ERROR: Built app not found at $APP_PATH" >&2
  exit 1
fi

echo "[gallery] Booting simulator $UDID..."
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b

echo "[gallery] Installing $APP_PATH..."
xcrun simctl install "$UDID" "$APP_PATH"

# Full Dracula suite + Solarized Dark and Tokyo Night home theme comparisons.
SHOTS=(
  "dracula:onboarding"
  "dracula:home"
  "dracula:channels"
  "dracula:channel"
  "dracula:thread"
  "dracula:threads"
  "dracula:projectthreads"
  "dracula:chat"
  "dracula:settings"
  "solarized:home"
  "tokyo:home"
)

CAPTURED=0
for entry in "${SHOTS[@]}"; do
  palette="${entry%%:*}"
  screen="${entry##*:}"
  out_file="$GALLERY_DIR/${palette}-${screen}.png"

  echo "[gallery] Capturing ${palette}-${screen}..."
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE_ID" --debug-gallery "$screen" --debug-palette "$palette" >/dev/null
  sleep "$WAIT_SECONDS"
  xcrun simctl io "$UDID" screenshot "$out_file"
  CAPTURED=$((CAPTURED + 1))
done

xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
echo "[gallery] Done! Captured $CAPTURED screenshots in $GALLERY_DIR"
ls -lh "$GALLERY_DIR"
