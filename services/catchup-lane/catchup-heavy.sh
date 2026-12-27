#!/usr/bin/env bash
# Runs a heavy timer's job. Inside the post-boot window it takes the catch-up lane, so missed jobs
# run one at a time and wait for I/O to settle. Outside the window it runs the job
# directly, as before, so normal schedules are unchanged.
#
#   catchup-heavy.sh <command...>
set -euo pipefail

LANE_SCRIPT="$(cd "$(dirname "$0")" && pwd -P)/catchup-lane.sh"

if (( $# == 0 )); then
    echo "usage: $(basename "$0") <command...>" >&2
    exit 2
fi

if bash "$LANE_SCRIPT" boot-window; then
    exec bash "$LANE_SCRIPT" run "$@"
fi
exec "$@"
