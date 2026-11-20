#!/usr/bin/env bash
set -euo pipefail

# Builds release binaries (unless prebuilt binaries are provided) and assembles
# and ad-hoc signs `build/Mac Fan Control.app`.
#
# Only writes inside `<project>/build/` and the SwiftPM scratch path.
#
# Usage:
#   scripts/build-app.sh
#   SCRATCH_PATH=.build-custom scripts/build-app.sh
#   scripts/build-app.sh --from-binaries /path/to/bin/dir
#   scripts/build-app.sh --app-binary /path/to/MacFanControl --helper-binary /path/to/FanControlHelper
#
# Environment overrides:
#   SCRATCH_PATH   SwiftPM scratch directory (default: <project>/.build-release)
#   BINARIES_DIR   Directory containing prebuilt MacFanControl and FanControlHelper
#   APP_BINARY     Path to prebuilt MacFanControl executable
#   HELPER_BINARY  Path to prebuilt FanControlHelper executable

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

APP_DISPLAY_NAME="Mac Fan Control"
APP_EXECUTABLE="MacFanControl"
HELPER_EXECUTABLE="FanControlHelper"
EXPECTED_BUNDLE_ID="dev.braylin.MacFanControl"
HELPER_IDENTIFIER="dev.braylin.MacFanControl.helper"

SCRATCH_PATH="${SCRATCH_PATH:-"${PROJECT_ROOT}/.build-release"}"
BINARIES_DIR="${BINARIES_DIR:-}"
APP_BINARY="${APP_BINARY:-}"
HELPER_BINARY="${HELPER_BINARY:-}"

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: build-app.sh [options]

Options:
  --scratch-path <dir>     SwiftPM scratch path (default: <project>/.build-release)
  --from-binaries <dir>    Assemble from already-built binaries in <dir>
  --app-binary <path>      Path to prebuilt MacFanControl binary
  --helper-binary <path>   Path to prebuilt FanControlHelper binary
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --scratch-path)
            [[ $# -ge 2 ]] || die "--scratch-path requires an argument"
            SCRATCH_PATH="$2"
            shift 2
            ;;
        --from-binaries)
            [[ $# -ge 2 ]] || die "--from-binaries requires an argument"
            BINARIES_DIR="$2"
            shift 2
            ;;
        --app-binary)
            [[ $# -ge 2 ]] || die "--app-binary requires an argument"
            APP_BINARY="$2"
            shift 2
            ;;
        --helper-binary)
            [[ $# -ge 2 ]] || die "--helper-binary requires an argument"
            HELPER_BINARY="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1"
            ;;
    esac
done

INFO_PLIST_SRC="${PROJECT_ROOT}/Support/Info.plist"
ICON_SRC="${PROJECT_ROOT}/Support/AppIcon.icns"

[[ -f "${INFO_PLIST_SRC}" ]] || die "missing ${INFO_PLIST_SRC}"
[[ -f "${ICON_SRC}" ]] || die "missing ${ICON_SRC} (run scripts/make-icon.swift to generate it)"

plutil -lint "${INFO_PLIST_SRC}" >/dev/null || die "invalid plist: ${INFO_PLIST_SRC}"

ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${INFO_PLIST_SRC}" 2>/dev/null || true)"
[[ "${ACTUAL_BUNDLE_ID}" == "${EXPECTED_BUNDLE_ID}" ]] || \
    die "unexpected CFBundleIdentifier in ${INFO_PLIST_SRC}: '${ACTUAL_BUNDLE_ID}' (expected '${EXPECTED_BUNDLE_ID}')"

if [[ -n "${BINARIES_DIR}" ]]; then
    [[ -d "${BINARIES_DIR}" ]] || die "binaries directory does not exist: ${BINARIES_DIR}"
    APP_BINARY="${APP_BINARY:-"${BINARIES_DIR}/${APP_EXECUTABLE}"}"
    HELPER_BINARY="${HELPER_BINARY:-"${BINARIES_DIR}/${HELPER_EXECUTABLE}"}"
fi

if [[ -n "${APP_BINARY}" || -n "${HELPER_BINARY}" ]]; then
    [[ -n "${APP_BINARY}" ]] || die "both --app-binary and --helper-binary are required when assembling from prebuilt binaries"
    [[ -n "${HELPER_BINARY}" ]] || die "both --app-binary and --helper-binary are required when assembling from prebuilt binaries"
    printf 'Assembling from prebuilt binaries...\n'
else
    printf 'Building release binaries (scratch path: %s)...\n' "${SCRATCH_PATH}"
    swift build --package-path "${PROJECT_ROOT}" -c release --scratch-path "${SCRATCH_PATH}" --product "${APP_EXECUTABLE}"
    swift build --package-path "${PROJECT_ROOT}" -c release --scratch-path "${SCRATCH_PATH}" --product "${HELPER_EXECUTABLE}"

    RELEASE_BIN_DIR="$(swift build --package-path "${PROJECT_ROOT}" -c release --scratch-path "${SCRATCH_PATH}" --show-bin-path)"
    APP_BINARY="${RELEASE_BIN_DIR}/${APP_EXECUTABLE}"
    HELPER_BINARY="${RELEASE_BIN_DIR}/${HELPER_EXECUTABLE}"
fi

[[ -f "${APP_BINARY}" && -x "${APP_BINARY}" ]] || die "app executable not found or not executable: ${APP_BINARY}"
[[ -f "${HELPER_BINARY}" && -x "${HELPER_BINARY}" ]] || die "helper executable not found or not executable: ${HELPER_BINARY}"

BUILD_DIR="${PROJECT_ROOT}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_DISPLAY_NAME}.app"
STAGING_BUNDLE="${BUILD_DIR}/.${APP_DISPLAY_NAME}.app.staging.$$"

cleanup_staging() {
    rm -rf "${STAGING_BUNDLE}"
}
trap cleanup_staging EXIT

mkdir -p "${BUILD_DIR}"
rm -rf "${STAGING_BUNDLE}"

mkdir -p "${STAGING_BUNDLE}/Contents/MacOS" "${STAGING_BUNDLE}/Contents/Resources"

cp -p "${APP_BINARY}" "${STAGING_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}"
cp -p "${HELPER_BINARY}" "${STAGING_BUNDLE}/Contents/MacOS/${HELPER_EXECUTABLE}"
chmod 755 "${STAGING_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}" "${STAGING_BUNDLE}/Contents/MacOS/${HELPER_EXECUTABLE}"

cp -p "${INFO_PLIST_SRC}" "${STAGING_BUNDLE}/Contents/Info.plist"
cp -p "${ICON_SRC}" "${STAGING_BUNDLE}/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "${STAGING_BUNDLE}/Contents/PkgInfo"

plutil -lint "${STAGING_BUNDLE}/Contents/Info.plist" >/dev/null || die "bundled Info.plist failed plutil -lint"

# Ad-hoc code sign nested helper first, then the app bundle.
printf 'Ad-hoc signing %s...\n' "${APP_DISPLAY_NAME}.app"
codesign --force --sign - --identifier "${HELPER_IDENTIFIER}" --timestamp=none "${STAGING_BUNDLE}/Contents/MacOS/${HELPER_EXECUTABLE}"
codesign --force --sign - --timestamp=none "${STAGING_BUNDLE}"

# Replace any existing bundle cleanly inside build/.
rm -rf "${APP_BUNDLE}"
mv "${STAGING_BUNDLE}" "${APP_BUNDLE}"

# Verify the final bundle signature strictly.
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

printf 'Built and verified: %s\n' "${APP_BUNDLE}"
