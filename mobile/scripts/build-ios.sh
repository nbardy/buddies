#!/usr/bin/env bash
set -euo pipefail

MOBILE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_PATH="$MOBILE_DIR/Buddies.xcodeproj"
SCHEME="Buddies"
DERIVED_DATA="${DERIVED_DATA_PATH:-$MOBILE_DIR/.derived-data}"
CONFIGURATION="Debug"

DO_SIM=0
DO_DEVICE=0
DO_SDK_SIM=0
DO_SDK_DEVICE=0
DO_MACOS=0
DO_TEST=0

usage() {
  cat <<'EOF'
Usage: build-ios.sh [options] <mode...>

Auto-detects DEVELOPER_DIR (searching /Applications/Xcode*.app and
$HOME/Applications/*/Xcode*.app) and builds/tests the native Buddies app.

Modes:
  --sim                  Build iOS Simulator via xcodebuild (requires iOS platform component)
  --device               Build iOS Device via xcodebuild (unsigned; requires iOS platform component)
  --sdk-sim              Compile all SwiftPM targets against iPhoneSimulator SDK (works without sim runtime)
  --sdk-device           Compile all SwiftPM targets against iPhoneOS SDK (arm64-apple-ios18.0)
  --macos                Build macOS companion app via xcodebuild (platform=macOS, unsigned)
  --test                 Run `swift test` for the BuddiesMobile SwiftPM package
  --all                  Run --test, --macos, --sim, and --device
  --ci                   Run --test, --macos, --sdk-sim, and --sdk-device

Options:
  -c, --configuration    Debug or Release (default: Debug)
  -h, --help             Show this help text

Environment:
  DEVELOPER_DIR          Override auto-detected Xcode Developer directory
  DERIVED_DATA_PATH      Override derivedData path (default: mobile/.derived-data)
EOF
}

if [[ $# -eq 0 ]]; then
  usage >&2
  exit 1
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sim)
      DO_SIM=1
      shift
      ;;
    --device)
      DO_DEVICE=1
      shift
      ;;
    --sdk-sim)
      DO_SDK_SIM=1
      shift
      ;;
    --sdk-device)
      DO_SDK_DEVICE=1
      shift
      ;;
    --macos)
      DO_MACOS=1
      shift
      ;;
    --test)
      DO_TEST=1
      shift
      ;;
    --all)
      DO_TEST=1
      DO_MACOS=1
      DO_SIM=1
      DO_DEVICE=1
      shift
      ;;
    --ci)
      DO_TEST=1
      DO_MACOS=1
      DO_SDK_SIM=1
      DO_SDK_DEVICE=1
      shift
      ;;
    -c|--configuration)
      if [[ $# -lt 2 ]]; then
        echo "Missing argument for $1" >&2
        exit 1
      fi
      CONFIGURATION="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

detect_developer_dir() {
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    if [[ -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]] && DEVELOPER_DIR="$DEVELOPER_DIR" "$DEVELOPER_DIR/usr/bin/xcodebuild" -version >/dev/null 2>&1; then
      echo "$DEVELOPER_DIR"
      return 0
    fi
    echo "[build-ios] Warning: DEVELOPER_DIR='$DEVELOPER_DIR' did not provide a working xcodebuild; searching..." >&2
  fi

  if xcodebuild -version >/dev/null 2>&1; then
    xcode-select -p
    return 0
  fi

  local candidates=()
  shopt -s nullglob
  candidates+=(/Applications/Xcode*.app)
  candidates+=("$HOME"/Applications/Xcode*.app)
  candidates+=("$HOME"/Applications/*/Xcode*.app)
  shopt -u nullglob

  local app dev
  for app in "${candidates[@]}"; do
    dev="$app/Contents/Developer"
    if [[ -x "$dev/usr/bin/xcodebuild" ]] && DEVELOPER_DIR="$dev" "$dev/usr/bin/xcodebuild" -version >/dev/null 2>&1; then
      echo "$dev"
      return 0
    fi
  done

  return 1
}

if ! RESOLVED_DEV_DIR="$(detect_developer_dir)"; then
  echo "[build-ios] ERROR: Could not locate a working Xcode installation." >&2
  echo "[build-ios] Checked DEVELOPER_DIR, active xcode-select, /Applications/Xcode*.app, and \$HOME/Applications/*/Xcode*.app." >&2
  exit 1
fi

export DEVELOPER_DIR="$RESOLVED_DEV_DIR"
echo "[build-ios] DEVELOPER_DIR=$DEVELOPER_DIR"
xcodebuild -version | sed 's/^/[build-ios] /'
echo "[build-ios] Configuration=$CONFIGURATION DerivedData=$DERIVED_DATA"

if [[ "$DO_SIM" -eq 1 || "$DO_DEVICE" -eq 1 || "$DO_MACOS" -eq 1 ]]; then
  if [[ ! -f "$PROJECT_PATH/project.pbxproj" ]]; then
    echo "[build-ios] Generating missing Buddies.xcodeproj..."
    bash "$MOBILE_DIR/scripts/generate-xcodeproj.sh"
  fi
  mkdir -p "$DERIVED_DATA"
fi

if [[ "$DO_TEST" -eq 1 ]]; then
  echo ""
  echo "=== [build-ios] SwiftPM tests (swift test) ==="
  (cd "$MOBILE_DIR" && swift test)
fi

if [[ "$DO_MACOS" -eq 1 ]]; then
  echo ""
  echo "=== [build-ios] macOS build ==="
  xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -destination "platform=macOS" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    build
fi

if [[ "$DO_SIM" -eq 1 ]]; then
  echo ""
  echo "=== [build-ios] iOS Simulator build ==="
  xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -sdk iphonesimulator \
    -destination "generic/platform=iOS Simulator" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    build
fi

if [[ "$DO_DEVICE" -eq 1 ]]; then
  echo ""
  echo "=== [build-ios] iOS Device build (unsigned) ==="
  xcodebuild \
    -project "$PROJECT_PATH" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -sdk iphoneos \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    build
fi

if [[ "$DO_SDK_SIM" -eq 1 ]]; then
  echo ""
  echo "=== [build-ios] SwiftPM iPhoneSimulator SDK compile check ==="
  SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  (cd "$MOBILE_DIR" && swift build --triple arm64-apple-ios18.0-simulator --sdk "$SIM_SDK")
fi

if [[ "$DO_SDK_DEVICE" -eq 1 ]]; then
  echo ""
  echo "=== [build-ios] SwiftPM iPhoneOS Device SDK compile check ==="
  IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  (cd "$MOBILE_DIR" && swift build --triple arm64-apple-ios18.0 --sdk "$IOS_SDK")
fi

echo ""
echo "[build-ios] Done."
