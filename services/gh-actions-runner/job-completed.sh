#!/usr/bin/env bash
# ACTIONS_RUNNER_HOOK_JOB_COMPLETED for every homelab runner (runner-env.sh sets
# it). Gives this job's host-wide slots back — see job-slot.sh.
exec bash "$(dirname "$0")/job-slot.sh" release
