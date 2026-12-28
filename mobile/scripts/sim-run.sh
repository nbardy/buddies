#!/usr/bin/env bash
# Boot an iPhone Simulator, build Buddies.xcodeproj for iphonesimulator,
# install & launch com.bardy.buddies, and capture a live simulator screenshot.
set -euo pipefail

MOBILE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DERIVED_DATA="${DERIVED_DATA_PATH:-$MOBILE_DIR/.derived-data}"
SCREENSHOT_OUT="${1:-$MOBILE_DIR/dist/ios-simulator-launch.png}"
BUNDLE_ID="com.bardy.buddies"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for candidate in "$HOME/Applications/Developer-26.0.1/Xcode.app/Contents/Developer" /Applications/Xcode.app/Contents/Developer "$HOME"/Applications/Developer-*/Xcode.app/Contents/Developer; do
    if [[ -d "$candidate" ]]; then
      export DEVELOPER_DIR="$candidate"
      break
    fi
  done
fi

echo "[sim-run] DEVELOPER_DIR=${DEVELOPER_DIR:-<default>}"

# Find or create an available iPhone Simulator device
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
  echo "[sim-run] No available iPhone simulator device found. Checking runtimes..." >&2
  xcrun simctl runtime list >&2
  exit 1
}

echo "[sim-run] Target Simulator UDID: $UDID"
mkdir -p "$(dirname "$SCREENSHOT_OUT")" "$DERIVED_DATA"

# Build BEFORE booting the simulator so Xcode compilation doesn't contend with ~4 GiB of simulator RAM.
echo "[sim-run] Building Buddies for iOS Simulator..."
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
  "$HOME/.local/bin/agent-build" --cpu-cores 3 --max-wait 30 --reason "Buddies iOS Simulator build" -- "${BUILD_CMD[@]}"
else
  "${BUILD_CMD[@]}"
fi

APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/Buddies.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "[sim-run] ERROR: Built app not found at $APP_PATH" >&2
  exit 1
fi

echo "[sim-run] Booting simulator $UDID..."
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b

echo "[sim-run] Installing $APP_PATH..."
xcrun simctl install "$UDID" "$APP_PATH"
echo "[sim-run] Launching $BUNDLE_ID..."
xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
xcrun simctl launch "$UDID" "$BUNDLE_ID"
sleep 3
xcrun simctl io "$UDID" screenshot "$SCREENSHOT_OUT"
echo "[sim-run] Screenshot saved: $SCREENSHOT_OUT"
