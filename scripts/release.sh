#!/usr/bin/env bash
set -euo pipefail

# Builds a release Thermal.app bundle and packages a GitHub Release zip + SHA-256 checksum.
#
# Usage:
#   scripts/release.sh
#   SIGNING_IDENTITY="Developer ID Application: ..." scripts/release.sh

[[ $# -eq 0 ]] || { printf 'error: this script takes no arguments\n' >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
INFO_PLIST="${PROJECT_ROOT}/Support/Info.plist"
BUILD_DIR="${PROJECT_ROOT}/build"
APP_BUNDLE="${BUILD_DIR}/Thermal.app"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${INFO_PLIST}")"

"${SCRIPT_DIR}/build-app.sh" --no-install --output-dir "${BUILD_DIR}"

ARCH="$(xcrun lipo -archs "${APP_BUNDLE}/Contents/MacOS/Thermal" | tr ' ' '\n' | LC_ALL=C sort | paste -sd '-' -)"
ARCHIVE_NAME="Thermal-${VERSION}-${ARCH}.zip"
ARCHIVE_PATH="${BUILD_DIR}/${ARCHIVE_NAME}"
CHECKSUM_PATH="${ARCHIVE_PATH}.sha256"

if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    printf 'Signing with identity: %s\n' "${SIGNING_IDENTITY}"
    codesign --force --options runtime --timestamp --sign "${SIGNING_IDENTITY}" \
        --identifier "dev.braylin.Thermal.helper" \
        "${APP_BUNDLE}/Contents/MacOS/FanControlHelper"
    codesign --force --options runtime --timestamp --sign "${SIGNING_IDENTITY}" \
        "${APP_BUNDLE}"
    codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"
fi

rm -f "${ARCHIVE_PATH}" "${CHECKSUM_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ARCHIVE_PATH}"
(cd -- "${BUILD_DIR}" && shasum -a 256 "${ARCHIVE_NAME}" > "${CHECKSUM_PATH}")

printf 'Release archive ready:\n  %s\n  %s\n' "${ARCHIVE_PATH}" "${CHECKSUM_PATH}"
cat "${CHECKSUM_PATH}"
