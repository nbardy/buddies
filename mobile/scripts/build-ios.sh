#!/usr/bin/env bash
set -euo pipefail

MOBILE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_PATH="$MOBILE_DIR/Buddies.xcodeproj"
SCHEME="Buddies"
DERIVED_DATA="${DERIVED_DATA_PATH:-$MOBILE_DIR/.derived-data}"
CONFIGURATION="Debug"
BUILD_ARGS=("$@")
TEST_FILTER=""

DO_SIM=0
DO_DEVICE=0
DO_SDK_SIM=0
DO_SDK_DEVICE=0
DO_MACOS=0
DO_TEST=0
DO_RC=0
DO_STATUS=0

usage() {
  cat <<'EOF'
Usage: build-ios.sh [options] <mode...>

Queues one build across linked worktrees, then takes the agent-build slot.
Run directly. Use --status to see pending work and the last RC result.
Auto-detects DEVELOPER_DIR (searching /Applications/Xcode*.app and
$HOME/Applications/*/Xcode*.app) and builds/tests the native Buddies app.

Modes:
  --sim                  Build iOS Simulator via xcodebuild (requires iOS platform component)
  --device               Build iOS Device via xcodebuild (unsigned; requires iOS platform component)
  --sdk-sim              Compile all SwiftPM targets against iPhoneSimulator SDK (works without sim runtime)
  --sdk-device           Compile all SwiftPM targets against iPhoneOS SDK (arm64-apple-ios18.0)
  --macos                Build macOS companion app via xcodebuild (platform=macOS, unsigned)
  --test                 Run `swift test` for the BuddiesMobile SwiftPM package
  --filter PATTERN       Run matching Swift tests (implies --test)
  --all                  Run --test, --macos, --sim, and --device
  --ci                   Run --test, --macos, --sdk-sim, and --sdk-device
  --rc                   Test in Release and build an unsigned iOS release candidate (alone)
  --status               Show the shared queue and release candidate status (alone)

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
    --filter)
      if [[ -n "$TEST_FILTER" || -z "${2:-}" || "${2:-}" == -* ]]; then
        echo "Expected a single --filter PATTERN" >&2
        exit 1
      fi
      TEST_FILTER="$2"
      DO_TEST=1
      shift 2
      ;;
    --rc|--status)
      if [[ ${#BUILD_ARGS[@]} -ne 1 ]]; then
        echo "Run $1 on its own" >&2
        exit 1
      fi
      if [[ "$1" == --rc ]]; then
        DO_RC=1
        DO_TEST=1
        DO_DEVICE=1
        CONFIGURATION="Release"
      else
        DO_STATUS=1
      fi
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
      if [[ -z "${2:-}" || "${2:-}" == -* ]]; then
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

if (( !(DO_TEST || DO_MACOS || DO_SIM || DO_DEVICE || DO_SDK_SIM || DO_SDK_DEVICE || DO_STATUS) )); then
  usage >&2
  exit 1
fi

# Pattern: one-write-path (docs/patterns.md#one-write-path)
# Queue before taking a host slot. Swift defaulted to ten compiler jobs even
# for a single reserved core, so pass the worker's budget to both build tools.
if [[ "$DO_STATUS" == 1 ]]; then
  exec uv run --offline --no-project python "$MOBILE_DIR/scripts/build_queue.py" --status
fi
if [[ -z "${BUDDIES_MOBILE_WORKER:-}" ]]; then
  stages=()
  (( DO_TEST )) && stages+=(test)
  (( DO_MACOS )) && stages+=(macos)
  (( DO_SIM )) && stages+=(sim)
  (( DO_DEVICE )) && stages+=(device)
  (( DO_SDK_SIM )) && stages+=(sdk-sim)
  (( DO_SDK_DEVICE )) && stages+=(sdk-device)
  exec uv run --offline --no-project python "$MOBILE_DIR/scripts/build_queue.py" "${stages[*]}" "${BUILD_ARGS[@]}"
fi
stage="$BUDDIES_MOBILE_WORKER"
unset BUDDIES_MOBILE_WORKER
if [[ ! "${AGENT_BUILD_CPU_CORES:-}" =~ ^[1-9][0-9]*$ ]]; then
  echo "Expected a positive AGENT_BUILD_CPU_CORES from the build queue" >&2
  exit 1
fi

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

if [[ "$stage" == sim || "$stage" == device || "$stage" == macos ]]; then
  if [[ ! -f "$PROJECT_PATH/project.pbxproj" ]]; then
    echo "[build-ios] Generating missing Buddies.xcodeproj..."
    bash "$MOBILE_DIR/scripts/generate-xcodeproj.sh"
  fi
  mkdir -p "$DERIVED_DATA"
fi

if [[ "$stage" == test ]]; then
  echo ""
  echo "=== [build-ios] SwiftPM tests (swift test) ==="
  TEST_ARGS=(-j "$AGENT_BUILD_CPU_CORES")
  if [[ "$DO_RC" -eq 1 ]]; then
    TEST_ARGS+=(-c release)
  fi
  if [[ -n "$TEST_FILTER" ]]; then
    TEST_ARGS+=(--filter "$TEST_FILTER")
  fi
  (cd "$MOBILE_DIR" && swift test "${TEST_ARGS[@]}")
fi

build_xcode() {
  xcodebuild \
    -jobs "$AGENT_BUILD_CPU_CORES" \
    -project "$PROJECT_PATH" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    "$@" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    build
}

if [[ "$stage" == macos ]]; then
  echo ""
  echo "=== [build-ios] macOS build ==="
  build_xcode -destination "platform=macOS"
fi

if [[ "$stage" == sim ]]; then
  echo ""
  echo "=== [build-ios] iOS Simulator build ==="
  SIM_DESTINATION="generic/platform=iOS Simulator"
  if [[ -n "${BUDDIES_SIMULATOR_UDID:-}" ]]; then
    SIM_DESTINATION="platform=iOS Simulator,id=$BUDDIES_SIMULATOR_UDID"
  fi
  build_xcode -sdk iphonesimulator -destination "$SIM_DESTINATION"
fi

if [[ "$stage" == device ]]; then
  echo ""
  echo "=== [build-ios] iOS Device build (unsigned) ==="
  build_xcode -sdk iphoneos -destination "generic/platform=iOS"
fi

if [[ "$stage" == sdk-sim ]]; then
  echo ""
  echo "=== [build-ios] SwiftPM iPhoneSimulator SDK compile check ==="
  SIM_SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  (cd "$MOBILE_DIR" && swift build -j "$AGENT_BUILD_CPU_CORES" --triple arm64-apple-ios18.0-simulator --sdk "$SIM_SDK")
fi

if [[ "$stage" == sdk-device ]]; then
  echo ""
  echo "=== [build-ios] SwiftPM iPhoneOS Device SDK compile check ==="
  IOS_SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
  (cd "$MOBILE_DIR" && swift build -j "$AGENT_BUILD_CPU_CORES" --triple arm64-apple-ios18.0 --sdk "$IOS_SDK")
fi

echo ""
echo "[build-ios] Done."
