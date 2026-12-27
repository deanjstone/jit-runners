#!/usr/bin/env bash
# ACTIONS_RUNNER_HOOK_JOB_STARTED for every homelab runner (runner-env.sh sets
# it). Two things, before the job's first step:
#
# 1. Empty this runner's own TMPDIR (<runner-dir>/_tmp, set by runner-env.sh).
#    Actions that write fixed names under os.tmpdir() — gitleaks-action's
#    gitleaks.tmp — collided with a copy left by an earlier job when every
#    runner shared /tmp . A runner runs one job at a time,
#    so its TMPDIR belongs to the current job alone. Anything that is not under
#    an actions-runner* directory is left alone.
# 2. Take this job's host-wide slots — see job-slot.sh.
set -euo pipefail

tmp="${TMPDIR:-}"
if [[ "$tmp" =~ /actions-runner[^/]*/_tmp/?$ ]]; then
    mkdir -p "$tmp"
    find "$tmp" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
fi

exec bash "$(dirname "$0")/job-slot.sh" acquire
