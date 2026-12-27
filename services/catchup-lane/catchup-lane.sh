#!/usr/bin/env bash
# The catch-up lane: missed jobs after a boot run one at a time, and only once disk
# I/O pressure has dropped. Stage 2 of the staged startup.
#
#   catchup-lane.sh run <command...>   wait for the lane and for quiet I/O, then run the command
#   catchup-lane.sh held               print "held" while a job holds the lane, else "free"
#   catchup-lane.sh boot-window        exit 0 while the host is inside its post-boot window, else 1
#
# The lane is one flock(1) lock on CATCHUP_LANE_FILE. job-slot.sh reads the same lock and
# holds CI back while it is held, so CI comes last. Both sides time out: a lane that stays
# busy for LANE_WAIT_SEC fails this job with exit 75, and job-slot.sh starts CI after its own
# MAX_WAIT_SEC with a warning. Nothing waits forever.
#
# I/O quiet means `full avg10` in CATCHUP_PRESSURE_FILE is below CATCHUP_IO_FULL_MAX. If it
# stays above that for CATCHUP_IO_WAIT_SEC, the command runs anyway and the warning says so:
# a missed daily job is never dropped for being slow.
set -euo pipefail

LANE_FILE="${CATCHUP_LANE_FILE:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/catchup-lane.lock}"
PRESSURE_FILE="${CATCHUP_PRESSURE_FILE:-/proc/pressure/io}"
IO_FULL_MAX="${CATCHUP_IO_FULL_MAX:-10}"
IO_WAIT_SEC="${CATCHUP_IO_WAIT_SEC:-900}"
LANE_WAIT_SEC="${CATCHUP_LANE_WAIT_SEC:-7200}"
POLL_SEC="${CATCHUP_POLL_SEC:-5}"
UPTIME_FILE="${CATCHUP_UPTIME_FILE:-/proc/uptime}"
BOOT_WINDOW_SEC="${CATCHUP_BOOT_WINDOW_SEC:-3600}"

log() { printf 'catchup-lane: %s\n' "$*"; }

io_full_avg10() {
    local value
    value="$(sed -n 's/^full avg10=\([0-9.]*\).*/\1/p' "$PRESSURE_FILE" 2>/dev/null || true)"
    echo "${value:-0}"
}

io_is_quiet() {
    awk -v value="$(io_full_avg10)" -v max="$IO_FULL_MAX" 'BEGIN { exit !(value + 0 < max + 0) }'
}

wait_for_quiet_io() {
    local deadline
    deadline=$(( $(date +%s) + IO_WAIT_SEC ))
    while ! io_is_quiet; do
        if (( $(date +%s) >= deadline )); then
            log "::warning::I/O pressure still above ${IO_FULL_MAX} after ${IO_WAIT_SEC}s — running anyway"
            return 0
        fi
        sleep "$POLL_SEC"
    done
}

run() {
    local lane status=0
    if (( $# == 0 )); then
        echo "usage: $(basename "$0") run <command...>" >&2
        return 2
    fi
    mkdir -p "$(dirname "$LANE_FILE")"
    exec {lane}>>"$LANE_FILE"
    if ! flock -w "$LANE_WAIT_SEC" "$lane"; then
        log "::warning::lane not free after ${LANE_WAIT_SEC}s — command not run: $*"
        exec {lane}>&-
        return 75
    fi
    wait_for_quiet_io
    "$@" || status=$?
    exec {lane}>&-
    return "$status"
}

held() {
    mkdir -p "$(dirname "$LANE_FILE")"
    : >> "$LANE_FILE"
    if flock -n "$LANE_FILE" true; then
        echo free
    else
        echo held
    fi
}

boot_window() {
    local uptime_sec
    uptime_sec="$(awk '{ print int($1) }' "$UPTIME_FILE" 2>/dev/null || true)"
    [[ -n "$uptime_sec" ]] || return 1
    (( uptime_sec < BOOT_WINDOW_SEC ))
}

main() {
    case "${1:-}" in
        run)         shift; run "$@" ;;
        held)        held ;;
        boot-window) boot_window ;;
        *)
            echo "usage: $(basename "$0") run <command...> | held | boot-window" >&2
            exit 2
            ;;
    esac
}

main "$@"
