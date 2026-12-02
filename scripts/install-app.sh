#!/usr/bin/env bash
set -euo pipefail

# Installs `build/Thermal.app` into `/Applications/Thermal.app`.
# Intended to be run directly by the Mac's owner after `scripts/build-app.sh`.
#
# Safety guarantees:
# - Validates the built bundle's Info.plist, CFBundleIdentifier, and signature first.
# - Refuses to overwrite anything at `/Applications/Thermal.app` unless it is
#   a real directory bundle whose CFBundleIdentifier is `dev.braylin.Thermal`.
# - Copies to a staging folder in `/Applications` and verifies that copy before
#   quitting or replacing anything.
# - Quits a running copy of `dev.braylin.Thermal` cleanly before replacing it.
# - Puts the previous app back if anything fails or is interrupted during the swap.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

APP_DISPLAY_NAME="Thermal"
EXPECTED_BUNDLE_ID="dev.braylin.Thermal"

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

check_destination() {
    [[ -e "${DEST_BUNDLE}" || -L "${DEST_BUNDLE}" ]] || return 0
    [[ ! -L "${DEST_BUNDLE}" ]] || \
        die "refusing to replace symlink at ${DEST_BUNDLE}"
    [[ -d "${DEST_BUNDLE}" ]] || \
        die "refusing to replace non-bundle file at ${DEST_BUNDLE}"

    local dest_bundle_id
    dest_bundle_id="$(read_bundle_id "${DEST_BUNDLE}" || true)"
    [[ "${dest_bundle_id}" == "${EXPECTED_BUNDLE_ID}" ]] || \
        die "refusing to replace ${DEST_BUNDLE}: CFBundleIdentifier is '${dest_bundle_id:-<missing>}', expected '${EXPECTED_BUNDLE_ID}'"
}

STAGING_DIR=""
STAGED_BUNDLE=""
PREVIOUS_BUNDLE=""
SWAPPING=0
INSTALLED=0

cleanup_install() {
    # From here on nothing may stop a restore halfway.
    trap '' HUP INT PIPE QUIT TERM
    set +e
    [[ -n "${STAGING_DIR}" ]] || return
    if [[ "${INSTALLED}" == "0" ]]; then
        # Once the swap has begun, a missing staged copy is the one now in place.
        if [[ "${SWAPPING}" == "1" && ! -e "${STAGED_BUNDLE}" ]]; then
            mv "${DEST_BUNDLE}" "${STAGED_BUNDLE}"
        fi
        if [[ -d "${PREVIOUS_BUNDLE}" ]]; then
            # Moving onto an existing folder would put the old app inside it.
            if [[ -e "${DEST_BUNDLE}" || -L "${DEST_BUNDLE}" ]] || ! mv "${PREVIOUS_BUNDLE}" "${DEST_BUNDLE}"; then
                printf 'error: could not put the previous app back at %s; it was kept at %s\n' "${DEST_BUNDLE}" "${PREVIOUS_BUNDLE}" >&2
                return
            fi
            printf 'Put the previous %s back.\n' "${APP_DISPLAY_NAME}.app" >&2
        fi
    fi
    rm -rf "${STAGING_DIR}" || printf 'warning: could not remove %s\n' "${STAGING_DIR}" >&2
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
check_destination

[[ -w "${DEST_DIR}" ]] || \
    die "${DEST_DIR} is not writable by $(id -un); cannot install without write access to ${DEST_DIR}"

# 3. Copy to a staging folder on the same volume and verify the copy. The copy has
#    no .app extension, so macOS doesn't offer it as a second Thermal.
trap cleanup_install EXIT
trap 'exit 1' HUP INT PIPE QUIT TERM

STAGING_DIR="$(mktemp -d "${DEST_DIR}/.${APP_DISPLAY_NAME}.installing.XXXXXX")"
STAGED_BUNDLE="${STAGING_DIR}/new"
PREVIOUS_BUNDLE="${STAGING_DIR}/previous"

printf 'Copying %s to %s...\n' "${APP_DISPLAY_NAME}.app" "${DEST_DIR}"
ditto "${SRC_BUNDLE}" "${STAGED_BUNDLE}" || \
    die "could not copy ${SRC_BUNDLE} to ${DEST_DIR}; nothing was replaced"

STAGED_BUNDLE_ID="$(read_bundle_id "${STAGED_BUNDLE}" || true)"
[[ "${STAGED_BUNDLE_ID}" == "${EXPECTED_BUNDLE_ID}" ]] || \
    die "copied bundle has unexpected CFBundleIdentifier '${STAGED_BUNDLE_ID}' (expected '${EXPECTED_BUNDLE_ID}'); nothing was replaced"

codesign --verify --deep --strict "${STAGED_BUNDLE}" >/dev/null 2>&1 || \
    die "copied bundle failed code signature verification; nothing was replaced"

# 4. Quit any running instance of Thermal cleanly before replacing it.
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

# 5. Swap the verified copy in. The destination may have changed while the app quit.
check_destination
printf 'Installing %s...\n' "${DEST_BUNDLE}"
if [[ -d "${DEST_BUNDLE}" ]]; then
    mv "${DEST_BUNDLE}" "${PREVIOUS_BUNDLE}" || die "could not move the previous app out of the way"
fi
[[ ! -e "${DEST_BUNDLE}" && ! -L "${DEST_BUNDLE}" ]] || die "something else appeared at ${DEST_BUNDLE}"
SWAPPING=1
mv "${STAGED_BUNDLE}" "${DEST_BUNDLE}" || die "could not move the new app into place"

# 6. Verify installed bundle signature. Only then is the previous app deleted.
codesign --verify --deep --strict --verbose=2 "${DEST_BUNDLE}" || \
    die "installed bundle failed code signature verification: ${DEST_BUNDLE}"
INSTALLED=1

printf 'Installed successfully: %s\n' "${DEST_BUNDLE}"
