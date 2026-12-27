#!/usr/bin/env bash
# Cap the self-hosted runners' memory and CPU from config/runner-memory/ (an earlier issue,
# an earlier issue).
#
# A CI job that fills RAM makes the kernel reclaim from the user services, and
# systemd-oomd then kills a user service for pressure the runners caused. Two pieces:
#
#   /etc/systemd/system/homelab-ci.slice
#                                       all of CI: MemoryHigh 3.5G, MemoryMax 5G,
#                                       CPUQuota 200%, CPUWeight 50
#   /etc/systemd/system/actions.runner.deanjstone-.service.d/memory.conf
#                                       every runner unit: into that slice,
#                                       MemoryHigh 3G, MemoryMax 4G
#   /etc/systemd/system/actions.runner.deanjstone-.service.d/kill.conf
#                                       every runner unit: KillMode=mixed, so a stop ends the
#                                       job's whole process tree, not just runsvc.sh
#   /etc/systemd/system/homelab-ci-.slice.d/oomd.conf
#                                       systemd-oomd kills a CI job under memory pressure at 40%,
#                                       below app.slice's 50%, so a re-runnable CI job dies
#                                       before an agent session. A prefix drop-in:
#                                       it applies to each job's own slice, homelab-ci-<job>.slice,
#                                       so a kill reaches that job alone
#   /etc/systemd/system/homelab-ci.slice.d/oomd.conf
#                                       homelab-ci.slice itself is not watched (auto): watching it
#                                       made every job a candidate of one walk
#
# Idempotent: a file already identical to the repo copy is left alone. After
# writing, it runs systemctl daemon-reload. A runner moves into the slice only
# when it restarts, so this prints that reminder. It never restarts a runner
# itself.
#
# services/jit-dispatcher/deploy.sh runs it on every dispatcher promotion.
#
#   apply-runner-memory.sh            apply (needs sudo)
#   apply-runner-memory.sh --check    report drift, exit 1 if any; writes nothing
#
# Tests set RUNNER_MEMORY_ROOT (a fake /) and RUNNER_MEMORY_NO_RELOAD=1.
set -euo pipefail

CONFIG="$(cd "$(dirname "$0")/../config/runner-memory" && pwd)"
ROOT="${RUNNER_MEMORY_ROOT:-}"
NO_RELOAD="${RUNNER_MEMORY_NO_RELOAD:-0}"
check=0
[[ "${1:-}" == "--check" ]] && check=1

# Root-owned targets need sudo; a fake root in tests does not.
as_root() { if [[ -n "$ROOT" ]]; then "$@"; else sudo -n "$@"; fi; }

declare -A targets=(
    [homelab-ci.slice]="/etc/systemd/system/homelab-ci.slice"
    [actions-runner-memory.conf]="/etc/systemd/system/actions.runner.deanjstone-.service.d/memory.conf"
    [actions-runner-kill.conf]="/etc/systemd/system/actions.runner.deanjstone-.service.d/kill.conf"
    [homelab-ci.slice.d-oomd.conf]="/etc/systemd/system/homelab-ci.slice.d/oomd.conf"
    [homelab-ci-.slice.d-oomd.conf]="/etc/systemd/system/homelab-ci-.slice.d/oomd.conf"
)

drift=0
changed=0
for src in homelab-ci.slice actions-runner-memory.conf actions-runner-kill.conf homelab-ci.slice.d-oomd.conf homelab-ci-.slice.d-oomd.conf; do
    dest="${ROOT}${targets[$src]}"
    if [[ -f "$dest" ]] && cmp -s "${CONFIG}/${src}" "$dest"; then
        echo "already in place: ${targets[$src]}"
        continue
    fi
    drift=1
    if (( check )); then
        echo "needs install: ${targets[$src]}"
        continue
    fi
    as_root mkdir -p "$(dirname "$dest")"
    as_root install -m 0644 "${CONFIG}/${src}" "$dest"
    changed=1
    echo "installed: ${targets[$src]}"
done

if (( check )); then
    (( drift )) && exit 1
    exit 0
fi

(( changed )) || exit 0
[[ "$NO_RELOAD" == "1" ]] && exit 0

sudo -n systemctl daemon-reload
echo "runner drop-in: each actions.runner.* unit moves into homelab-ci.slice at its next restart (restart only when idle)"
echo "kill drop-in: KillMode=mixed applies at the next stop of a running unit, no restart needed"
