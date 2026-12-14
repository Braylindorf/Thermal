#!/usr/bin/env bash
set -euo pipefail

# Builds release binaries (unless prebuilt binaries are provided) and assembles
# and ad-hoc signs `build/Thermal.app`.
#
# Local source builds also refresh an existing installation after verification.
# CI, custom output directories and prebuilt binaries only produce artifacts.
#
# Usage:
#   scripts/build-app.sh
#   scripts/build-app.sh --no-install
#   scripts/build-app.sh --output-dir build/icon-test
#   SCRATCH_PATH=.build-custom scripts/build-app.sh
#   scripts/build-app.sh --from-binaries /path/to/bin/dir
#   scripts/build-app.sh --app-binary /path/to/Thermal --helper-binary /path/to/FanControlHelper
#
# Environment overrides:
#   SCRATCH_PATH   SwiftPM scratch directory (default: <project>/.build-release)
#   BINARIES_DIR   Directory containing prebuilt Thermal and FanControlHelper
#   APP_BINARY     Path to prebuilt Thermal executable
#   HELPER_BINARY  Path to prebuilt FanControlHelper executable
#   THERMAL_INSTALL_DIR  Directory of the installed copy (default: /Applications)

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

APP_DISPLAY_NAME="Thermal"
APP_EXECUTABLE="Thermal"
HELPER_EXECUTABLE="FanControlHelper"
EXPECTED_BUNDLE_ID="dev.braylin.Thermal"
HELPER_IDENTIFIER="dev.braylin.Thermal.helper"

SCRATCH_PATH="${SCRATCH_PATH:-"${PROJECT_ROOT}/.build-release"}"
BINARIES_DIR="${BINARIES_DIR:-}"
APP_BINARY="${APP_BINARY:-}"
HELPER_BINARY="${HELPER_BINARY:-}"
BUILD_DIR="${PROJECT_ROOT}/build"
UPDATE_INSTALLED=1

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: build-app.sh [options]

Local source builds update an existing Thermal.app in /Applications and reopen
it if running. CI, --output-dir and prebuilt binaries skip installation.

Options:
  --no-install             Build and verify without updating the installed app
  --output-dir <dir>       Destination for the app bundle (default: <project>/build)
  --scratch-path <dir>     SwiftPM scratch path (default: <project>/.build-release)
  --from-binaries <dir>    Assemble from already-built binaries in <dir>
  --app-binary <path>      Path to prebuilt Thermal binary
  --helper-binary <path>   Path to prebuilt FanControlHelper binary
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-install)
            UPDATE_INSTALLED=0
            shift
            ;;
        --output-dir)
            [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die "--output-dir requires a directory"
            BUILD_DIR="$2"
            UPDATE_INSTALLED=0
            shift 2
            ;;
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

if [[ "${CI:-false}" != false ]]; then UPDATE_INSTALLED=0; fi

INFO_PLIST_SRC="${PROJECT_ROOT}/Support/Info.plist"
ICON_SRC="${PROJECT_ROOT}/Support/AppIcon.icns"
COMPOSER_SRC="${PROJECT_ROOT}/Support/AppIcon.icon"
LEGAL_FILES=(LICENSE NOTICE)

[[ -f "${INFO_PLIST_SRC}" ]] || die "missing ${INFO_PLIST_SRC}"
[[ -f "${ICON_SRC}" ]] || die "missing ${ICON_SRC} (run scripts/make-icon.swift to generate it)"
for legal_file in "${LEGAL_FILES[@]}"; do
    [[ -f "${PROJECT_ROOT}/${legal_file}" && -s "${PROJECT_ROOT}/${legal_file}" ]] || \
        die "missing or empty ${PROJECT_ROOT}/${legal_file} (every copy of the app must include it)"
done

SDK_VERSION="$(xcrun --show-sdk-version)"
[[ "${SDK_VERSION}" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "could not determine active macOS SDK version"
SDK_MAJOR="${SDK_VERSION%%.*}"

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
    UPDATE_INSTALLED=0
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

binary_archs() {
    xcrun lipo -archs "$1" | tr ' ' '\n' | LC_ALL=C sort | paste -sd '-' -
}

APP_ARCHS="$(binary_archs "${APP_BINARY}")" || die "could not read app architectures: ${APP_BINARY}"
HELPER_ARCHS="$(binary_archs "${HELPER_BINARY}")" || die "could not read helper architectures: ${HELPER_BINARY}"
[[ "${APP_ARCHS}" == "${HELPER_ARCHS}" ]] || die "architecture mismatch: app has ${APP_ARCHS}, helper has ${HELPER_ARCHS}"

mkdir -p -- "${BUILD_DIR}"
BUILD_DIR="$(cd -- "${BUILD_DIR}" && pwd -P)"
[[ "${BUILD_DIR}" != /Applications && ! "${BUILD_DIR}" -ef "${THERMAL_INSTALL_DIR:-/Applications}" ]] || \
    die "build into a separate directory and use scripts/install-app.sh to update an installation"
APP_BUNDLE="${BUILD_DIR}/${APP_DISPLAY_NAME}.app"
STAGING_BUNDLE="${BUILD_DIR}/.${APP_DISPLAY_NAME}.app.staging.$$"
STAGING_DSYMS="${BUILD_DIR}/.${APP_DISPLAY_NAME}.dSYMs.staging.$$"

cleanup_staging() {
    rm -rf "${STAGING_BUNDLE}" "${STAGING_DSYMS}"
}
trap cleanup_staging EXIT

rm -rf "${STAGING_BUNDLE}" "${STAGING_DSYMS}"

mkdir -p "${STAGING_BUNDLE}/Contents/MacOS" "${STAGING_BUNDLE}/Contents/Resources" "${STAGING_DSYMS}"

cp -p "${APP_BINARY}" "${STAGING_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}"
cp -p "${HELPER_BINARY}" "${STAGING_BUNDLE}/Contents/MacOS/${HELPER_EXECUTABLE}"
chmod 755 "${STAGING_BUNDLE}/Contents/MacOS/${APP_EXECUTABLE}" "${STAGING_BUNDLE}/Contents/MacOS/${HELPER_EXECUTABLE}"

STAGED_INFO_PLIST="${STAGING_BUNDLE}/Contents/Info.plist"
cp -p "${INFO_PLIST_SRC}" "${STAGED_INFO_PLIST}"

compile_icon() {
    local icon_plist="${STAGING_BUNDLE}/Contents/icon-partial.plist"
    local icon_key compiled_value bundle_value
    xcrun actool --compile "${STAGING_BUNDLE}/Contents/Resources" \
        --platform macosx --minimum-deployment-target "${MIN_OS}" --app-icon AppIcon \
        --output-partial-info-plist "${icon_plist}" --output-format human-readable-text \
        "${COMPOSER_SRC}"
    [[ -s "${STAGING_BUNDLE}/Contents/Resources/Assets.car" ]] || die "actool did not produce Assets.car"
    for icon_key in CFBundleIconName CFBundleIconFile; do
        compiled_value="$(/usr/libexec/PlistBuddy -c "Print :${icon_key}" "${icon_plist}")"
        bundle_value="$(/usr/libexec/PlistBuddy -c "Print :${icon_key}" "${STAGED_INFO_PLIST}")"
        [[ "${compiled_value}" == "${bundle_value}" ]] || die "actool and Info.plist disagree on ${icon_key}"
    done
    rm "${icon_plist}"
}

MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${INFO_PLIST_SRC}")"
if (( SDK_MAJOR >= 26 )); then
    [[ -f "${COMPOSER_SRC}/icon.json" ]] || die "missing ${COMPOSER_SRC} (run scripts/make-icon.swift to generate it)"
    if [[ "${UPDATE_INSTALLED}" == 1 ]]; then
        # actool generates fresh IDs even for identical artwork. Reuse only the
        # exact catalog we verified for these inputs, so a rebuild can skip quit.
        ICON_STAMP="${BUILD_DIR}/.Thermal.icon.sha256"
        CATALOG="${APP_BUNDLE}/Contents/Resources/Assets.car"
        ICON_INPUTS="$({
            xcodebuild -version
            printf '%s\n' "${SDK_VERSION}"
            shasum -a 256 "${SCRIPT_DIR}/build-app.sh" "${INFO_PLIST_SRC}"
            find "${COMPOSER_SRC}" -type f -exec shasum -a 256 {} + | LC_ALL=C sort
        } | shasum -a 256)"
        if [[ -s "${CATALOG}" && -f "${ICON_STAMP}" &&
              "$(cat "${ICON_STAMP}")" == "${ICON_INPUTS} $(shasum -a 256 < "${CATALOG}")" ]]; then
            cp -p "${CATALOG}" "${STAGING_BUNDLE}/Contents/Resources/Assets.car"
        else
            compile_icon
        fi
    else
        compile_icon
    fi
else
    printf 'Using the standalone app icon (SDK %s).\n' "${SDK_VERSION}"
    plutil -remove CFBundleIconName "${STAGED_INFO_PLIST}"
fi

# Preserve the hand-rendered small sizes in the standalone pre-Liquid Glass icon.
cp -p "${ICON_SRC}" "${STAGING_BUNDLE}/Contents/Resources/AppIcon.icns"

# Redistributed copies must carry the license and attribution, so the signature covers them.
for legal_file in "${LEGAL_FILES[@]}"; do
    cp -p "${PROJECT_ROOT}/${legal_file}" "${STAGING_BUNDLE}/Contents/Resources/${legal_file}"
done

printf 'APPL????' > "${STAGING_BUNDLE}/Contents/PkgInfo"

plutil -lint "${STAGED_INFO_PLIST}" >/dev/null || die "bundled Info.plist failed plutil -lint"

# Stamp the active macOS SDK version on the staged binaries so macOS 26+ enables
# native Liquid Glass controls (SwiftPM otherwise leaves LC_BUILD_VERSION.sdk at minos).
# Preserve debug symbols alongside the app and discard local symbols before signing.
for executable in "${APP_EXECUTABLE}" "${HELPER_EXECUTABLE}"; do
    staged_binary="${STAGING_BUNDLE}/Contents/MacOS/${executable}"
    if [[ "${APP_ARCHS}" == *-* ]]; then
        # Reorder universal slices before vtool, which can corrupt a differently ordered binary.
        xcrun lipo -create "${staged_binary}" -output "${staged_binary}"
    fi
    xcrun vtool -set-build-version macos "${MIN_OS}" "${SDK_VERSION}" \
        -replace -output "${staged_binary}" "${staged_binary}"
    xcrun dsymutil "${staged_binary}" -o "${STAGING_DSYMS}/${executable}.dSYM"
    xcrun strip -x "${staged_binary}"
done

# Ad-hoc code sign nested helper first, then the app bundle.
printf 'Ad-hoc signing %s...\n' "${APP_DISPLAY_NAME}.app"
codesign --force --sign - --identifier "${HELPER_IDENTIFIER}" --timestamp=none "${STAGING_BUNDLE}/Contents/MacOS/${HELPER_EXECUTABLE}"
codesign --force --sign - --timestamp=none "${STAGING_BUNDLE}"

# Replace any existing bundle in the output directory.
rm -rf "${APP_BUNDLE}"
mv "${STAGING_BUNDLE}" "${APP_BUNDLE}"

# Verify the final bundle signature strictly.
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

for executable in "${APP_EXECUTABLE}" "${HELPER_EXECUTABLE}"; do
    rm -rf "${BUILD_DIR}/${executable}.dSYM"
    mv "${STAGING_DSYMS}/${executable}.dSYM" "${BUILD_DIR}/"
done

printf 'Built and verified: %s\n' "${APP_BUNDLE}"

if [[ "${UPDATE_INSTALLED}" == 1 ]]; then
    if (( SDK_MAJOR >= 26 )); then
        printf '%s %s\n' "${ICON_INPUTS}" "$(shasum -a 256 < "${CATALOG}")" > "${STAGING_DSYMS}/icon.sha256"
        mv "${STAGING_DSYMS}/icon.sha256" "${ICON_STAMP}"
    fi
    "${SCRIPT_DIR}/install-app.sh" --update-existing
fi
