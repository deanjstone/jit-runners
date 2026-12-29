#!/usr/bin/env bash
# Runs a heavy timer's job. Inside the post-boot window it takes the catch-up lane, so missed jobs
# run one at a time and wait for I/O to settle. Outside the window it runs the job
# directly, as before, so normal schedules are unchanged.
#
# CATCHUP_JOB_MAX_SEC is the job's own run-time limit. The wrapper applies it to the job itself,
# so the unit's TimeoutStartSec can cover the lane and I/O waits without relaxing the job's limit.
# Unset, the job has no wrapper limit.
#
#   catchup-heavy.sh <command...>
set -euo pipefail

LANE_SCRIPT="$(cd "$(dirname "$0")" && pwd -P)/catchup-lane.sh"
JOB_MAX_SEC="${CATCHUP_JOB_MAX_SEC:-}"

if (( $# == 0 )); then
    echo "usage: $(basename "$0") <command...>" >&2
    exit 2
fi

job=("$@")
if [[ -n "$JOB_MAX_SEC" ]]; then
    job=(timeout --kill-after=30 "$JOB_MAX_SEC" "$@")
fi

if bash "$LANE_SCRIPT" boot-window; then
    exec bash "$LANE_SCRIPT" run "${job[@]}"
fi
exec "${job[@]}"
