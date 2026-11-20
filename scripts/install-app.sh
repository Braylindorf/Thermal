#!/usr/bin/env bash
set -euo pipefail

# Installs `build/Mac Fan Control.app` into `/Applications/Mac Fan Control.app`.
# Intended to be run directly by the Mac's owner after `scripts/build-app.sh`.
#
# Safety guarantees:
# - Validates the built bundle's Info.plist, CFBundleIdentifier, and signature first.
# - Refuses to overwrite anything at `/Applications/Mac Fan Control.app` unless it is
#   a real directory bundle whose CFBundleIdentifier is `dev.braylin.MacFanControl`.
# - Quits a running copy of `dev.braylin.MacFanControl` cleanly before replacing it.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

APP_DISPLAY_NAME="Mac Fan Control"
EXPECTED_BUNDLE_ID="dev.braylin.MacFanControl"

SRC_BUNDLE="${PROJECT_ROOT}/build/${APP_DISPLAY_NAME}.app"
DEST_DIR="/Applications"
DEST_BUNDLE="${DEST_DIR}/${APP_DISPLAY_NAME}.app"

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

read_bundle_id() {
    local plist_path="$1/Contents/Info.plist"
    [[ -f "${plist_path}" ]] || return 1
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${plist_path}" 2>/dev/null
}

# 1. Verify source bundle before touching anything in /Applications.
[[ -d "${SRC_BUNDLE}" && ! -L "${SRC_BUNDLE}" ]] || \
    die "built app not found at ${SRC_BUNDLE} (run scripts/build-app.sh first)"

SRC_BUNDLE_ID="$(read_bundle_id "${SRC_BUNDLE}" || true)"
[[ "${SRC_BUNDLE_ID}" == "${EXPECTED_BUNDLE_ID}" ]] || \
    die "source bundle has unexpected CFBundleIdentifier '${SRC_BUNDLE_ID}' (expected '${EXPECTED_BUNDLE_ID}')"

codesign --verify --deep --strict "${SRC_BUNDLE}" >/dev/null 2>&1 || \
    die "source bundle failed code signature verification: ${SRC_BUNDLE}"

# 2. If a target already exists, verify it is genuinely this app before touching it.
if [[ -e "${DEST_BUNDLE}" || -L "${DEST_BUNDLE}" ]]; then
    [[ ! -L "${DEST_BUNDLE}" ]] || \
        die "refusing to replace symlink at ${DEST_BUNDLE}"
    [[ -d "${DEST_BUNDLE}" ]] || \
        die "refusing to replace non-bundle file at ${DEST_BUNDLE}"

    DEST_BUNDLE_ID="$(read_bundle_id "${DEST_BUNDLE}" || true)"
    [[ "${DEST_BUNDLE_ID}" == "${EXPECTED_BUNDLE_ID}" ]] || \
        die "refusing to replace ${DEST_BUNDLE}: CFBundleIdentifier is '${DEST_BUNDLE_ID:-<missing>}', expected '${EXPECTED_BUNDLE_ID}'"
fi

[[ -w "${DEST_DIR}" ]] || \
    die "${DEST_DIR} is not writable by $(id -un); cannot install without write access to ${DEST_DIR}"

# 3. Quit any running instance of Mac Fan Control cleanly before replacing it.
is_app_running() {
    local running
    running="$(osascript -e "application id \"${EXPECTED_BUNDLE_ID}\" is running" 2>/dev/null || echo "false")"
    [[ "${running}" == "true" ]]
}

if is_app_running; then
    printf 'Quitting running %s...\n' "${APP_DISPLAY_NAME}"
    osascript -e "tell application id \"${EXPECTED_BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true

    for _ in 1 2 3 4 5 6 7 8 9 10; do
        if ! is_app_running; then
            break
        fi
        sleep 0.5
    done

    if is_app_running; then
        die "${APP_DISPLAY_NAME} is still running; please quit it from the menu bar and re-run install-app.sh"
    fi
fi

# 4. Replace the verified old bundle (if any) and copy cleanly with ditto.
if [[ -d "${DEST_BUNDLE}" ]]; then
    printf 'Removing previous installation at %s...\n' "${DEST_BUNDLE}"
    rm -rf "${DEST_BUNDLE}"
fi

printf 'Installing %s to %s...\n' "${APP_DISPLAY_NAME}.app" "${DEST_BUNDLE}"
ditto "${SRC_BUNDLE}" "${DEST_BUNDLE}"

# 5. Verify installed bundle signature.
codesign --verify --deep --strict --verbose=2 "${DEST_BUNDLE}"

printf 'Installed successfully: %s\n' "${DEST_BUNDLE}"
