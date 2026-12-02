#!/usr/bin/env bash
set -euo pipefail

# Builds `FanControlDemo` and stamps the active macOS SDK version on it so
# macOS 26+ renders native Liquid Glass controls (matching `scripts/build-app.sh`).
#
# Usage:
#   scripts/build-demo.sh          # builds build/FanControlDemo
#   scripts/build-demo.sh --run    # builds and launches build/FanControlDemo

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

DEMO_EXECUTABLE="FanControlDemo"
INFO_PLIST_SRC="${PROJECT_ROOT}/Support/Info.plist"
SCRATCH_PATH="${SCRATCH_PATH:-"${PROJECT_ROOT}/.build"}"
BUILD_DIR="${PROJECT_ROOT}/build"
RUN_AFTER_BUILD=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --run)
            RUN_AFTER_BUILD=1
            shift
            ;;
        --scratch-path)
            SCRATCH_PATH="$2"
            shift 2
            ;;
        --output-dir)
            BUILD_DIR="$2"
            shift 2
            ;;
        -h|--help)
            printf 'Usage: build-demo.sh [--run] [--scratch-path <dir>] [--output-dir <dir>]\n'
            exit 0
            ;;
        *)
            printf 'error: unknown option: %s\n' "$1" >&2
            exit 1
            ;;
    esac
done

MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${INFO_PLIST_SRC}")"
SDK_VERSION="$(xcrun --show-sdk-version)"

printf 'Building %s (scratch path: %s)...\n' "${DEMO_EXECUTABLE}" "${SCRATCH_PATH}"
swift build --package-path "${PROJECT_ROOT}" --scratch-path "${SCRATCH_PATH}" --product "${DEMO_EXECUTABLE}"

BIN_DIR="$(swift build --package-path "${PROJECT_ROOT}" --scratch-path "${SCRATCH_PATH}" --show-bin-path)"
SRC_BINARY="${BIN_DIR}/${DEMO_EXECUTABLE}"

mkdir -p -- "${BUILD_DIR}"
OUT_BINARY="${BUILD_DIR}/${DEMO_EXECUTABLE}"
cp -f "${SRC_BINARY}" "${OUT_BINARY}"
chmod 755 "${OUT_BINARY}"

xcrun vtool -set-build-version macos "${MIN_OS}" "${SDK_VERSION}" \
    -replace -output "${OUT_BINARY}" "${OUT_BINARY}"
codesign --force --sign - --timestamp=none "${OUT_BINARY}"

printf 'Built and stamped (SDK %s): %s\n' "${SDK_VERSION}" "${OUT_BINARY}"

if [[ "${RUN_AFTER_BUILD}" == "1" ]]; then
    exec "${OUT_BINARY}"
fi
