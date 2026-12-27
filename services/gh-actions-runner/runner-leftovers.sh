#!/usr/bin/env bash
# List processes still in the cgroup of a runner unit that is not running.
#
# A runner unit with KillMode=process leaves its job's node, pnpm and vitest processes in the
# cgroup after `systemctl stop`, holding memory for as long as the runner is "paused". The kill
# drop-in (config/runner-memory/actions-runner-kill.conf) ends that; this check is for the pause
# procedure until the drop-in is applied, and a standing check after it. Read-only: it signals
# nothing, and a leftover is for the owner to kill.
#
#   runner-leftovers.sh      exit 0 = none; exit 1 = leftovers, listed per unit with RSS and age
#
# Tests set CGROUP_ROOT (a fake /sys/fs/cgroup) and put a stub systemctl on PATH.
set -euo pipefail

CGROUP_ROOT="${CGROUP_ROOT:-/sys/fs/cgroup}"
found=0

# A runner's cgroup is under homelab-ci.slice, or under system.slice before the memory drop-in
# moved it, so look in both without naming either.
while IFS= read -r procs_file; do
    unit="$(basename "$(dirname "$procs_file")")"
    systemctl is-active --quiet "$unit" && continue
    mapfile -t pids < "$procs_file"
    (( ${#pids[@]} )) || continue
    found=1
    echo "$unit: ${#pids[@]} process(es) left after stop"
    total_kib=0
    for pid in "${pids[@]}"; do
        if row="$(ps -o pid=,rss=,etime=,args= -p "$pid" 2>/dev/null)" && [[ -n "$row" ]]; then
            echo "  $(cut -c1-160 <<< "$row")"
            read -r _ rss _ <<< "$row"
            total_kib=$(( total_kib + rss ))
        else
            echo "  $pid (gone)"
        fi
    done
    echo "  resident: $(( total_kib / 1024 )) MiB"
done < <(find "$CGROUP_ROOT" -maxdepth 4 -path '*/actions.runner.*.service/cgroup.procs' -type f 2>/dev/null | sort)

(( found )) || echo "no leftover processes in any stopped runner unit"
exit "$found"
