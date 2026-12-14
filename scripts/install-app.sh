#!/usr/bin/env bash
set -euo pipefail

# Installs `build/Thermal.app` into `/Applications/Thermal.app` by default.
# Set THERMAL_INSTALL_DIR to use another existing directory.
# Run directly for a first install. Local builds use --update-existing to
# refresh an installed copy and reopen it only if it was already running.
#
# Safety guarantees:
# - Validates the built bundle's Info.plist, CFBundleIdentifier, and signature first.
# - Refuses to overwrite anything at the destination unless it is
#   a real directory bundle whose CFBundleIdentifier is `dev.braylin.Thermal`.
# - Copies to a staging folder beside the destination and verifies that copy before
#   quitting or replacing anything.
# - Quits a running copy of `dev.braylin.Thermal` cleanly before replacing it.
# - Restores the previous app if publication fails and leaves its backup in
#   staging if another item has taken its place.
# - Exits 0 and says so whenever the new app is in place, even if a signal arrived
#   while it was being moved there.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"

APP_DISPLAY_NAME="Thermal"
EXPECTED_BUNDLE_ID="dev.braylin.Thermal"

SRC_BUNDLE="${PROJECT_ROOT}/build/${APP_DISPLAY_NAME}.app"
DEST_DIR="${THERMAL_INSTALL_DIR:-/Applications}"
DEST_BUNDLE="${DEST_DIR}/${APP_DISPLAY_NAME}.app"

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

UPDATE_EXISTING=0
if [[ $# -eq 1 && "$1" == --update-existing ]]; then
    UPDATE_EXISTING=1
elif [[ $# -ne 0 ]]; then
    die "usage: install-app.sh [--update-existing] (set THERMAL_INSTALL_DIR to install elsewhere)"
fi

read_bundle_id() {
    local plist_path="$1/Contents/Info.plist"
    [[ -f "${plist_path}" ]] || return 1
    /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${plist_path}" 2>/dev/null
}

check_bundle_to_replace() {
    local bundle="$1"
    [[ -e "${bundle}" || -L "${bundle}" ]] || return 0
    [[ ! -L "${bundle}" ]] || \
        die "refusing to replace symlink at ${bundle}"
    [[ -d "${bundle}" ]] || \
        die "refusing to replace non-bundle file at ${bundle}"

    local bundle_id
    bundle_id="$(read_bundle_id "${bundle}" || true)"
    [[ "${bundle_id}" == "${EXPECTED_BUNDLE_ID}" ]] || \
        die "refusing to replace ${bundle}: CFBundleIdentifier is '${bundle_id:-<missing>}', expected '${EXPECTED_BUNDLE_ID}'"
}

move_exclusive() {
    osascript -l JavaScript - "$1" "$2" <<'JXA'
ObjC.bindFunction('renamex_np', ['int', ['char *', 'char *', 'unsigned int']])
function run(argv) {
    const RENAME_EXCL = 0x00000004
    if ($.renamex_np(argv[0], argv[1], RENAME_EXCL) !== 0) {
        throw new Error('Exclusive rename failed')
    }
}
JXA
}

STAGING_DIR=""
STAGED_BUNDLE=""
PREVIOUS_BUNDLE=""
PUBLISHING=0
REOPEN=0

# The rename that publishes the new app is also what consumes the staged copy.
is_published() {
    [[ "${PUBLISHING}" == "1" && ! -e "${STAGED_BUNDLE}" && -d "${DEST_BUNDLE}" ]]
}

cleanup_install() {
    # From here on nothing may stop a restore halfway.
    trap '' HUP INT PIPE QUIT TERM
    set +e
    [[ -n "${STAGING_DIR}" ]] || return
    if is_published; then
        printf 'Installed successfully: %s\n' "${DEST_BUNDLE}"
        rm -rf "${STAGING_DIR}" || printf 'warning: could not remove %s\n' "${STAGING_DIR}" >&2
        if [[ "${REOPEN}" == 1 ]]; then
            open -g "${DEST_BUNDLE}" || printf 'warning: could not reopen %s\n' "${DEST_BUNDLE}" >&2
        fi
        exit 0
    fi
    if [[ -e "${PREVIOUS_BUNDLE}" || -L "${PREVIOUS_BUNDLE}" ]]; then
        if ! move_exclusive "${PREVIOUS_BUNDLE}" "${DEST_BUNDLE}"; then
            printf 'error: could not put the previous app back at %s; it was kept at %s\n' "${DEST_BUNDLE}" "${PREVIOUS_BUNDLE}" >&2
            return
        fi
        printf 'Put the previous %s back.\n' "${APP_DISPLAY_NAME}.app" >&2
    fi
    rm -rf "${STAGING_DIR}" || printf 'warning: could not remove %s\n' "${STAGING_DIR}" >&2
}

# 1. Verify source bundle before touching the destination.
[[ -d "${SRC_BUNDLE}" && ! -L "${SRC_BUNDLE}" ]] || \
    die "built app not found at ${SRC_BUNDLE} (run scripts/build-app.sh first)"

SRC_BUNDLE_ID="$(read_bundle_id "${SRC_BUNDLE}" || true)"
[[ "${SRC_BUNDLE_ID}" == "${EXPECTED_BUNDLE_ID}" ]] || \
    die "source bundle has unexpected CFBundleIdentifier '${SRC_BUNDLE_ID}' (expected '${EXPECTED_BUNDLE_ID}')"

codesign --verify --deep --strict "${SRC_BUNDLE}" >/dev/null 2>&1 || \
    die "source bundle failed code signature verification: ${SRC_BUNDLE}"

# 2. If a target already exists, verify it is genuinely this app before touching it.
check_bundle_to_replace "${DEST_BUNDLE}"

if [[ "${UPDATE_EXISTING}" == 1 ]]; then
    if [[ ! -e "${DEST_BUNDLE}" ]]; then
        printf 'No existing installation at %s. Run scripts/install-app.sh to install.\n' "${DEST_BUNDLE}"
        exit 0
    fi
    # An unchanged rebuild should not interrupt manual fan control. Development
    # builds can differ even when they have the same short version.
    if [[ -x "${DEST_BUNDLE}/Contents/MacOS/Thermal" && -x "${DEST_BUNDLE}/Contents/MacOS/FanControlHelper" ]] &&
        codesign --verify --deep --strict "${DEST_BUNDLE}" >/dev/null 2>&1 &&
        diff -qr "${SRC_BUNDLE}" "${DEST_BUNDLE}" >/dev/null; then
        printf 'Already up to date: %s\n' "${DEST_BUNDLE}"
        exit 0
    fi
fi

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
    REOPEN="${UPDATE_EXISTING}"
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
check_bundle_to_replace "${DEST_BUNDLE}"
printf 'Installing %s...\n' "${DEST_BUNDLE}"
if [[ -e "${DEST_BUNDLE}" || -L "${DEST_BUNDLE}" ]]; then
    move_exclusive "${DEST_BUNDLE}" "${PREVIOUS_BUNDLE}" || die "could not move the previous app out of the way"
    check_bundle_to_replace "${PREVIOUS_BUNDLE}"
fi

# 6. Verify the staged bundle immediately before publishing it with an atomic rename.
codesign --verify --deep --strict --verbose=2 "${STAGED_BUNDLE}" || \
    die "staged bundle failed code signature verification: ${STAGED_BUNDLE}"
PUBLISHING=1
move_exclusive "${STAGED_BUNDLE}" "${DEST_BUNDLE}" || is_published || die "could not move the new app into place"
