#!/usr/bin/env bash
set -euo pipefail

temp="$(mktemp -d)"
trap 'rm -rf "${temp}"' EXIT
mkdir -p "${temp}"/{bin,scripts,build}
cp "$(dirname "${BASH_SOURCE[0]}")/install-app.sh" "${temp}/scripts/"
export THERMAL_INSTALL_DIR="${temp}/Install Dir"
export TEST_DEST="${THERMAL_INSTALL_DIR}/Thermal.app"
export PATH="${temp}/bin:${PATH}"

make_bundle() {
    local bundle="$1"
    mkdir -p "${bundle}/Contents/"{MacOS,Resources}
    cp /usr/bin/true "${bundle}/Contents/MacOS/Thermal"
    cp /usr/bin/true "${bundle}/Contents/MacOS/FanControlHelper"
    printf '%s\n' "$2" > "${bundle}/Contents/Resources/version"
    cat > "${bundle}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>dev.braylin.Thermal</string>
    <key>CFBundleExecutable</key><string>Thermal</string>
    <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
    /usr/bin/codesign --force --sign - "${bundle}"
}

cat > "${temp}/bin/codesign" <<'SH'
#!/bin/bash
if [[ " $* " == *" --verbose=2 "* ]]; then
    if [[ "${TEST_CASE}" == bad-signature || ( "${TEST_CASE}" == collision && "${@: -1}" == "${TEST_DEST}" ) ]]; then
        exit 1
    fi
fi
exec /usr/bin/codesign "$@"
SH

cat > "${temp}/bin/appear" <<'SH'
#!/bin/bash
if [[ "${TEST_CASE}" == collision && "${1##*/}" == new && "$2" == "${TEST_DEST}" ]]; then
    mkdir "${TEST_DEST}"
    printf 'unrelated\n' > "${TEST_DEST}/keep"
fi
SH

cat > "${temp}/bin/mv" <<'SH'
#!/bin/bash
appear "$1" "$2"
exec /bin/mv "$@"
SH

cat > "${temp}/bin/osascript" <<'SH'
#!/bin/bash
if [[ "$1" == -l ]]; then
    appear "${@: -2}"
    if [[ "${TEST_CASE}" == swapped && "${@: -2:1}" == "${TEST_DEST}" ]]; then
        rm -rf "${TEST_DEST}"
        mkdir "${TEST_DEST}"
        printf 'unrelated\n' > "${TEST_DEST}/keep"
    fi
    if [[ "${TEST_CASE}" == signal-* && "${@: -1}" == "${TEST_DEST}" ]]; then
        # The shell acts on a signal only once this process has ended.
        [[ "${TEST_CASE}" != signal-during ]] || kill -TERM "${PPID}"
        /usr/bin/osascript "$@" || exit 1
        [[ "${TEST_CASE}" != signal-after ]] || kill -TERM "${PPID}"
        [[ "${TEST_CASE}" != signal-group ]] || kill -INT "${PPID}" $$
        exit 0
    fi
    exec /usr/bin/osascript "$@"
fi
if [[ -e "${TEST_DEST%/*}/running" ]]; then
    if [[ "$2" == *"to quit" ]]; then
        mv "${TEST_DEST%/*}/running" "${TEST_DEST%/*}/quit"
    else
        echo true
    fi
    exit 0
fi
echo false
SH

cat > "${temp}/bin/open" <<'SH'
#!/bin/bash
touch "${TEST_DEST%/*}/opened"
[[ "$1" == -g && "$2" == "${TEST_DEST}" && -f "${TEST_DEST%/*}/quit" ]] || exit 1
cat "${TEST_DEST}/Contents/Resources/version" > "${TEST_DEST%/*}/opened"
SH
chmod +x "${temp}"/bin/*

make_bundle "${temp}/build/Thermal.app" new
fail() {
    cat "${temp}/output" >&2
    printf 'FAIL (%s): %s\n' "${TEST_CASE}" "$*" >&2
    exit 1
}

shopt -s nullglob
for TEST_CASE in success argument update-running update-closed unchanged missing bad-signature collision swapped signal-during signal-after signal-group; do
    export TEST_CASE
    rm -rf "${THERMAL_INSTALL_DIR}"
    mkdir "${THERMAL_INSTALL_DIR}"
    status=0
    arguments=()
    case "${TEST_CASE}" in
        missing) ;;
        unchanged) ditto "${temp}/build/Thermal.app" "${TEST_DEST}" ;;
        *) make_bundle "${TEST_DEST}" previous ;;
    esac
    case "${TEST_CASE}" in
        argument) arguments=(--help) ;;
        update-* | unchanged | missing) arguments=(--update-existing) ;;
    esac
    if [[ "${TEST_CASE}" == update-running || "${TEST_CASE}" == unchanged ]]; then
        touch "${THERMAL_INSTALL_DIR}/running"
    fi
    /bin/bash "${temp}/scripts/install-app.sh" ${arguments[@]+"${arguments[@]}"} > "${temp}/output" 2>&1 || status=$?
    staging=("${THERMAL_INSTALL_DIR}"/.Thermal.installing.*)
    case "${TEST_CASE}" in
        success | update-* | signal-*)
            [[ "${status}" == 0 && "$(cat "${TEST_DEST}/Contents/Resources/version")" == new ]] ||
                fail "expected status 0 and the new bundle at the destination, got status ${status}"
            [[ "$(/usr/bin/grep -c "^Installed successfully: ${TEST_DEST}$" "${temp}/output")" == 1 ]] ||
                fail "expected one line saying that the new app was installed"
            [[ "${#staging[@]}" == 0 ]] || fail "staging should be cleaned up"
            if [[ "${TEST_CASE}" == update-running ]]; then
                [[ "$(cat "${THERMAL_INSTALL_DIR}/opened")" == new ]] || fail "reopen the updated copy after quitting"
            else
                [[ ! -e "${THERMAL_INSTALL_DIR}/opened" ]] || fail "a closed app should stay closed"
            fi
            ;;
        unchanged)
            [[ "${status}" == 0 && -f "${THERMAL_INSTALL_DIR}/running" ]] || fail "an identical build should not interrupt Thermal"
            ;;
        missing)
            [[ "${status}" == 0 && ! -e "${TEST_DEST}" ]] || fail "an update should not create a new installation"
            ;;
        argument)
            [[ "${status}" != 0 && "$(cat "${TEST_DEST}/Contents/Resources/version")" == previous ]] ||
                fail "expected an argument to be refused and nothing installed"
            ;;
        bad-signature)
            [[ "${status}" != 0 && "$(cat "${TEST_DEST}/Contents/Resources/version")" == previous ]] ||
                fail "expected signature failure and the previous bundle restored"
            /usr/bin/grep -q 'failed code signature verification' "${temp}/output" || fail "expected final signature error"
            /usr/bin/grep -q 'Put the previous Thermal.app back.' "${temp}/output" || fail "expected rollback to run"
            [[ "${#staging[@]}" == 0 ]] || fail "staging should be cleaned up"
            ;;
        collision)
            [[ "${status}" != 0 && -f "${TEST_DEST}/keep" && ! -e "${TEST_DEST}/new" ]] ||
                fail "expected the competing directory to be left in place"
            [[ "${#staging[@]}" == 1 && "$(cat "${staging[0]}/previous/Contents/Resources/version")" == previous ]] ||
                fail "expected the previous bundle to be preserved in staging"
            ;;
        swapped)
            [[ "${status}" != 0 && -f "${TEST_DEST}/keep" ]] ||
                fail "expected the folder swapped in before the rename to be put back"
            /usr/bin/grep -q 'refusing to replace' "${temp}/output" || fail "expected the replacement to be refused"
            [[ "${#staging[@]}" == 0 ]] || fail "staging should be cleaned up"
            ;;
    esac
    printf 'PASS %s\n' "${TEST_CASE}"
done
