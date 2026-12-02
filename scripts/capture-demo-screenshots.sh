#!/usr/bin/env bash
set -euo pipefail

# Captures fresh screenshots of the current Liquid Glass UI using build/FanControlDemo.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
DEMO_BIN="${PROJECT_ROOT}/build/FanControlDemo"
OUT_DIR="${PROJECT_ROOT}/build/screenshots"

[[ -x "${DEMO_BIN}" ]] || "${SCRIPT_DIR}/build-demo.sh"
mkdir -p -- "${OUT_DIR}"

capture() {
    local filename="$1"
    shift
    local log_file
    log_file="$(mktemp /tmp/fancontrol-demo.XXXXXX)"
    local pid=""

    cleanup_run() {
        if [[ -n "${pid}" ]]; then
            kill "${pid}" 2>/dev/null || true
            wait "${pid}" 2>/dev/null || true
        fi
        rm -f "${log_file}"
    }

    env "$@" FANCONTROL_DEMO_OPEN_PANEL=1 FANCONTROL_DEMO_PRINT_FRAME=1 "${DEMO_BIN}" >"${log_file}" 2>/dev/null &
    pid=$!

    local line=""
    for _ in $(seq 1 40); do
        if grep -q '^PANEL_CAPTURE ' "${log_file}" 2>/dev/null; then
            line="$(grep '^PANEL_CAPTURE ' "${log_file}" | tail -n 1)"
            break
        fi
        sleep 0.15
    done

    if [[ -z "${line}" ]]; then
        printf 'error: timed out waiting for %s\n' "${filename}" >&2
        cleanup_run
        return 1
    fi

    local rect
    rect="$(printf '%s\n' "${line}" | sed -n 's/.*rect=\([^ ]*\).*/\1/p')"
    sleep 0.25
    /usr/sbin/screencapture -x -R "${rect}" "${OUT_DIR}/${filename}"
    printf 'Captured %s (%s)\n' "${filename}" "${rect}"
    cleanup_run
    sleep 0.25
}

capture "01-panel-default.png"          FANCONTROL_DEMO_APPEARANCE=light FANCONTROL_DEMO_INSTALLED=1
capture "02-fan-custom.png"             FANCONTROL_DEMO_APPEARANCE=light FANCONTROL_DEMO_INSTALLED=1 FANCONTROL_DEMO_EXPAND_DETAILS=1 FANCONTROL_DEMO_CUSTOM=1
capture "03-setup-state.png"            FANCONTROL_DEMO_APPEARANCE=light
capture "04-failsafe-notice.png"        FANCONTROL_DEMO_APPEARANCE=light FANCONTROL_DEMO_INSTALLED=1 FANCONTROL_DEMO_FAILSAFE=1
capture "05-temperatures-expanded.png"  FANCONTROL_DEMO_APPEARANCE=light FANCONTROL_DEMO_INSTALLED=1 FANCONTROL_DEMO_EXPAND_DETAILS=1 FANCONTROL_DEMO_EXPAND_SENSORS=1 FANCONTROL_DEMO_CUSTOM=1
capture "06-dark-mode.png"              FANCONTROL_DEMO_APPEARANCE=dark  FANCONTROL_DEMO_INSTALLED=1 FANCONTROL_DEMO_EXPAND_DETAILS=1
capture "07-dark-failsafe.png"          FANCONTROL_DEMO_APPEARANCE=dark  FANCONTROL_DEMO_INSTALLED=1 FANCONTROL_DEMO_FAILSAFE=1
capture "08-settings.png"               FANCONTROL_DEMO_APPEARANCE=light FANCONTROL_DEMO_INSTALLED=1 FANCONTROL_DEMO_SETTINGS=1
capture "09-fanless-dark.png"           FANCONTROL_DEMO_APPEARANCE=dark  FANCONTROL_DEMO_FANLESS=1
capture "10-curve-dark.png"             FANCONTROL_DEMO_APPEARANCE=dark  FANCONTROL_DEMO_INSTALLED=1 FANCONTROL_DEMO_EXPAND_DETAILS=1 FANCONTROL_DEMO_CURVE=1
