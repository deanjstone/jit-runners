#!/usr/bin/env bash
# Host-wide job semaphore for every GitHub Actions runner on this box.
#
# A personal account can only register repo-scoped runners, so the box carries
# one runner per repo and each one takes a job whenever its repo has work. With
# no host-wide cap they all run at once: 6 runners on 4 CPUs reached load 12 on
# an earlier incident, and a Runner.Worker died at spawn under it (ADR-008).
#
# Each runner's .env points ACTIONS_RUNNER_HOOK_JOB_STARTED and _COMPLETED at
# job-started.sh / job-completed.sh, which call this script. A job takes
# JOB_SLOT_WEIGHT of the box's slots before its first step and gives them back
# when it ends, so at most <capacity> slots' worth of jobs run however many
# runners exist.
#
#   job-slot.sh acquire      take this job's slots, waiting for them if needed
#   job-slot.sh release      give them back
#   job-slot.sh held         print how many regular slots are held right now
#   job-slot.sh held-deploy  print how many deploy-only slots are held right now
#
# Slots are flock(1) locks on files in JOB_SLOT_DIR. The hook process exits
# before the job's steps run, so a small holder process keeps the lock fds open
# for the job's lifetime. It exits — and the kernel drops the locks — when the
# completed hook releases it, or when the job's Runner.Worker is gone. A job
# that crashes or is killed cannot leak a slot.
#
# Fails open. A job that waits longer than JOB_SLOT_MAX_WAIT_SEC runs anyway,
# without a slot, and says so as a workflow warning: the scheduler must never be
# the reason CI goes red. The wait counts against the job's timeout-minutes.
set -euo pipefail

SLOT_DIR="${JOB_SLOT_DIR:-/var/tmp/homelab-job-slots}"
SLOTS_FILE="${JOB_SLOTS_FILE:-${HOME}/.config/homelab-ci/job-slots}"
POLL_SEC="${JOB_SLOT_POLL_SEC:-5}"
MAX_WAIT_SEC="${JOB_SLOT_MAX_WAIT_SEC:-2400}"
# A holder never outlives this, even if its worker PID were somehow reused.
# GitHub's own job limit is 6 hours.
MAX_HOLD_SEC="${JOB_SLOT_MAX_HOLD_SEC:-21600}"
# The catch-up lane is one more lock: while a missed
# job after a boot holds it, a regular job waits here, so CI comes last. The same wait limit
# applies, then the job runs anyway with a warning.
CATCHUP_LANE_FILE="${CATCHUP_LANE_FILE:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/catchup-lane.lock}"

log() { printf 'job-slot: %s\n' "$*"; }

# Capacity from the host file, so one edit changes it for every runner.
# JOB_SLOTS overrides it. Neither set means the semaphore is off.
capacity() {
    local value="${JOB_SLOTS:-}"
    if [[ -z "$value" && -r "$SLOTS_FILE" ]]; then
        value="$(tr -dc '0-9' < "$SLOTS_FILE")"
    fi
    [[ "$value" =~ ^[1-9][0-9]*$ ]] && echo "$value"
}

# The job's Runner.Worker: the hook runs as one of its descendants. The PID
# names this job's holder file, and the holder watches it.
worker_pid() {
    if [[ -n "${JOB_SLOT_WORKER_PID:-}" ]]; then
        echo "$JOB_SLOT_WORKER_PID"
        return
    fi
    local pid="$$" comm
    while [[ "$pid" -gt 1 ]]; do
        comm="$(cat "/proc/${pid}/comm" 2>/dev/null || true)"
        if [[ "$comm" == "Runner.Worker" ]]; then
            echo "$pid"
            return
        fi
        pid="$(awk '{print $4}' "/proc/${pid}/stat" 2>/dev/null || echo 1)"
    done
    # Not under a runner (a manual run): our parent stands in for the job.
    echo "$PPID"
}

# Waits while the catch-up lane is held. flock(1) on the lane file is the probe: it succeeds
# only when no catch-up job holds the lock, and releases it as soon as it exits.
wait_for_catchup_lane() {
    local deadline
    mkdir -p "$(dirname "$CATCHUP_LANE_FILE")"
    : >> "$CATCHUP_LANE_FILE"
    deadline=$(( $(date +%s) + MAX_WAIT_SEC ))
    while ! flock -n "$CATCHUP_LANE_FILE" true 2>/dev/null; do
        if (( $(date +%s) >= deadline )); then
            echo "::warning::job-slot: catch-up lane still busy after ${MAX_WAIT_SEC}s — starting the job anyway"
            return 0
        fi
        sleep "$POLL_SEC"
    done
}

count_held() {
    local prefix="$1" count=0 slot
    mkdir -p "$SLOT_DIR"
    for slot in "$SLOT_DIR"/"${prefix}"*; do
        [[ -e "$slot" ]] || continue
        if ! flock -n "$slot" true 2>/dev/null; then
            count=$((count + 1))
        fi
    done
    echo "$count"
}

held() { count_held "slot-"; }
held_deploy() { count_held "deploy-slot-"; }

acquire() {
    local cap weight worker deadline admission fd i got=0 waited start
    local prefix="slot-" admission_file="admission" kind="slots"
    local -a fds=()

    if [[ "${JOB_SLOT_DEPLOY:-0}" == "1" ]]; then
        cap="${JOB_DEPLOY_SLOTS:-1}"
        [[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap=1
        weight=1
        prefix="deploy-slot-"
        admission_file="deploy-admission"
        kind="deploy slots"
    else
        wait_for_catchup_lane
        if ! cap="$(capacity)"; then
            log "no capacity configured (${SLOTS_FILE}) — running without a slot"
            return 0
        fi
        weight="${JOB_SLOT_WEIGHT:-1}"
        [[ "$weight" =~ ^[1-9][0-9]*$ ]] || weight=1
        (( weight <= cap )) || weight="$cap"
    fi
    worker="$(worker_pid)"

    mkdir -p "$SLOT_DIR/holders"
    for (( i = 0; i < cap; i++ )); do : >> "$SLOT_DIR/${prefix}${i}"; done

    start="$(date +%s)"
    deadline=$(( start + MAX_WAIT_SEC ))

    # One job collects slots at a time. A heavy job then gathers its slots as
    # they free up, instead of losing each one to a light job that arrived
    # later, and two heavy jobs can never each hold half of what they need.
    exec {admission}>>"$SLOT_DIR/$admission_file"
    if ! flock -w "$MAX_WAIT_SEC" "$admission"; then
        echo "::warning::job-slot: no slot after ${MAX_WAIT_SEC}s — running without one, the box may be overloaded"
        return 0
    fi

    while :; do
        for (( i = 0; i < cap && got < weight; i++ )); do
            exec {fd}>>"$SLOT_DIR/${prefix}${i}"
            if flock -n "$fd"; then
                fds+=("$fd")
                got=$((got + 1))
            else
                exec {fd}>&-
            fi
        done
        (( got < weight )) || break
        if (( $(date +%s) >= deadline )); then
            for fd in "${fds[@]}"; do exec {fd}>&-; done
            echo "::warning::job-slot: no slot after ${MAX_WAIT_SEC}s — running without one, the box may be overloaded"
            return 0
        fi
        sleep "$POLL_SEC"
    done

    # The holder inherits the slot fds but not the admission lock, which goes
    # back the moment this hook exits. It runs in its own session, outside the
    # runner's orphan-process cleanup, and with no stdio tied to the step.
    # RUNNER_TRACKING_ID is the marker that cleanup looks for.
    RUNNER_TRACKING_ID='' setsid bash -c '
        worker="$1" poll="$2" max_hold="$3"
        end=$(( $(date +%s) + max_hold ))
        while kill -0 "$worker" 2>/dev/null && (( $(date +%s) < end )); do
            sleep "$poll"
        done
    ' job-slot-holder "$worker" "$POLL_SEC" "$MAX_HOLD_SEC" \
        </dev/null >/dev/null 2>&1 {admission}>&- &
    echo "$!" >> "$SLOT_DIR/holders/$worker"

    waited=$(( $(date +%s) - start ))
    log "acquired ${weight} of ${cap} ${kind} after ${waited}s (worker ${worker})"
}

release() {
    local worker file pid
    worker="$(worker_pid)"
    file="$SLOT_DIR/holders/$worker"
    [[ -f "$file" ]] || return 0
    while read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        # The holder leads its own process group; kill its sleep with it, or
        # the sleep keeps the lock fds open until it wakes.
        kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
        # The locks drop when the holder has exited, not when it is signalled.
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2
        done
    done < "$file"
    rm -f "$file"
    log "released (worker ${worker})"
}

main() {
    case "${1:-}" in
        acquire)     acquire ;;
        release)     release ;;
        held)        held ;;
        held-deploy) held_deploy ;;
        *)
            echo "usage: $(basename "$0") acquire|release|held|held-deploy" >&2
            exit 2
            ;;
    esac
}

main "$@"
