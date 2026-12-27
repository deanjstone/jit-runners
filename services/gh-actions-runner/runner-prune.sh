#!/usr/bin/env bash
# Reclaim disk the Actions runners leave behind.
#
# A runner self-update extracts the new release into bin.<ver>/ and
# externals.<ver>/, repoints the bin and externals symlinks, and never deletes
# the previous version: about 0.75 GB per runner per upgrade. It also leaves its
# staging copy of the new release in _work/_update/ (678 MB) with the
# _work/_update.sh that installed it. _diag/ keeps every Runner_ and Worker_ log
# for good (up to ~950 files per runner in one incident). The root LV went from
# 66% to 80% in a day as runners were added.
#
# For every registered ~/actions-runner*/:
#   - remove bin.<ver>/ and externals.<ver>/ that bin/externals no longer point
#     at, unless a process is still running from one (a job that started before
#     the upgrade). A runner whose bin is a real directory (never upgraded) is
#     left alone: there is no symlink to say which copy is live.
#   - remove _diag logs older than RUNNER_PRUNE_DIAG_DAYS (default 14).
#   - trim _work, only while the runner has no job:
#       _update/ and _update.sh, once bin points at the version _update.sh
#       installed. Before that the update may still be running.
#       a workspace whose _PipelineMapping entry is older than
#       RUNNER_PRUNE_WORK_DAYS (default 14), with that entry. The runner
#       rewrites the entry on every job, so this is a workflow that stopped
#       running here (a renamed repo, say), not a cold cache.
#     The live workspaces, _tool and _actions stay: they keep the next job's
#     checkout and install fast.
#
# Last, the one pnpm store every runner shares (~/.local/share/pnpm/store,
# an earlier issue) gets a `pnpm store prune`, because it only ever grows.
# Prune deletes packages no project links to, so it must not run under a job's
# `pnpm install`: it is skipped while any runner has a Runner.Worker, and that is
# checked again RUNNER_PRUNE_RECHECK_SEC later, right before pruning. pnpm comes
# from fnm's alias bin, which a systemd user unit's PATH lacks.
#
# Then npm's content cache (~/.npm/_cacache) is removed whole once it is over
# RUNNER_PRUNE_NPM_CACHE_MB (default 2048). npm has no age-based prune, and
# `npm cache clean --force` is the same rm. It was 8.7 GB at one point, 5.8 GB
# of it untouched for 60 days. It has the pnpm store's
# Runner.Worker gate, so no job's `npm ci` reads it mid-delete. ~/.npm/_npx,
# where running npx servers live, is never touched.
#
# "No job" is the watchdog's idle verdict: no Runner.Worker under
# the runner's directory, and no unfinished "Running job" line in its journal.
# A runner whose worker holds a job-slot.sh slot also counts as mid-job. The
# verdict is taken again RUNNER_PRUNE_RECHECK_SEC (default 15) later, right
# before deleting, so a runner that picked up a job in between is skipped.
#
#   runner-prune.sh              prune
#   runner-prune.sh --dry-run    report what would go and how much it frees; writes nothing
#   runner-prune.sh --check      as --dry-run, but exit 1 if anything would go
set -euo pipefail

# unit_is_idle and runner_has_worker: the watchdog's mid-job detection, so the
# two can never disagree about whether a runner is busy. Sourcing runs nothing.
# shellcheck source=runner-watchdog.sh
source "$(dirname "${BASH_SOURCE[0]}")/runner-watchdog.sh"

DIAG_DAYS="${RUNNER_PRUNE_DIAG_DAYS:-14}"
WORK_DAYS="${RUNNER_PRUNE_WORK_DAYS:-14}"
PRUNE_RECHECK_SEC="${RUNNER_PRUNE_RECHECK_SEC:-15}"
SLOT_DIR="${JOB_SLOT_DIR:-/var/tmp/homelab-job-slots}"
ALIAS_BIN="${HOME}/.local/share/fnm/aliases/default/bin"
PNPM_STORE="${HOME}/.local/share/pnpm/store"
NPM_CACHE="${HOME}/.npm/_cacache"
NPM_CACHE_MB="${RUNNER_PRUNE_NPM_CACHE_MB:-2048}"

check=0
fail_if_found=0
case "${1:-}" in
    --check) check=1; fail_if_found=1 ;;
    --dry-run) check=1 ;;
    "") ;;
    *)
        echo "usage: $(basename "$0") [--dry-run|--check]" >&2
        exit 2
        ;;
esac

found=0
freed_kb=0

remove() {
    local path="$1" why="$2" kb
    found=1
    kb="$(du -sk -- "$path" 2>/dev/null | cut -f1)"
    kb="${kb:-0}"
    freed_kb=$(( freed_kb + kb ))
    if (( check )); then
        echo "would remove ${path} $(( kb / 1024 ))M (${why})"
    else
        rm -rf -- "$path"
        echo "removed ${path} $(( kb / 1024 ))M (${why})"
    fi
}

in_use() {
    pgrep -f "^${1%/}/" >/dev/null 2>&1
}

# A JSON field from a runner file. The runner writes them with a UTF-8 BOM.
json_field() {
    jq -r "$2 // empty" < <(sed '1s/^\xEF\xBB\xBF//' "$1") 2>/dev/null || true
}

# The version bin points at: bin -> <dir>/bin.<ver>. Empty when bin is a real
# directory.
live_version() {
    local link="$1/bin"
    [[ -L "$link" ]] || return 0
    local target
    target="$(readlink -f "$link")"
    [[ "${target##*/}" == bin.* ]] && echo "${target##*/bin.}"
}

# Does a job-slot.sh holder record belong to a job running from this runner?
# Each record is named after its job's worker PID.
holds_slot() {
    local dir="$1" record pid cmd
    for record in "${SLOT_DIR}"/holders/*; do
        [[ -f "$record" ]] || continue
        pid="${record##*/}"
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        cmd="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null)" || continue
        [[ "$cmd" == "${dir}/"* ]] && return 0
    done
    return 1
}

runner_is_idle() {
    local dir="$1" unit="$2"
    holds_slot "$dir" && return 1
    unit_is_idle "$unit" "$dir"
}

# Print the _work paths this runner no longer needs, one per line as
# "<path>\t<reason>".
work_candidates() {
    local dir="$1" work="$1/_work" live download map pipeline fresh=()

    live="$(live_version "$dir")"
    if [[ -f "${work}/_update.sh" || -d "${work}/_update" ]]; then
        download="$(sed -n 's/^downloadrunnerversion=//p' "${work}/_update.sh" 2>/dev/null | head -1)"
        if [[ -n "$live" && "$download" == "$live" ]] && ! pgrep -f "${work}/_update" >/dev/null 2>&1; then
            [[ -e "${work}/_update" ]] && printf '%s\t%s\n' "${work}/_update" "self-update to ${live} finished"
            [[ -e "${work}/_update.sh" ]] && printf '%s\t%s\n' "${work}/_update.sh" "self-update to ${live} finished"
        fi
    fi

    [[ -d "${work}/_PipelineMapping" ]] || return 0
    # A workspace any recent mapping still names is live, whatever else says.
    while IFS= read -r -d '' map; do
        fresh+=("$(json_field "$map" .pipelineDirectory)")
    done < <(find "${work}/_PipelineMapping" -mindepth 3 -maxdepth 3 -name PipelineFolder.json -mtime -"$((WORK_DAYS + 1))" -print0)
    while IFS= read -r -d '' map; do
        pipeline="$(json_field "$map" .pipelineDirectory)"
        # Only a plain name under _work, never _tool, _actions or a path.
        [[ "$pipeline" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
        [[ " ${fresh[*]} " == *" ${pipeline} "* ]] && continue
        [[ -e "${work}/${pipeline}" ]] && printf '%s\t%s\n' "${work}/${pipeline}" "no job here in ${WORK_DAYS} days"
        printf '%s\t%s\n' "$(dirname "$map")" "mapping for a workspace unused in ${WORK_DAYS} days"
    done < <(find "${work}/_PipelineMapping" -mindepth 3 -maxdepth 3 -name PipelineFolder.json -mtime +"$WORK_DAYS" -print0)
}

trim_work() {
    local dir="$1" url agent unit path why
    local -a candidates=()

    [[ -d "${dir}/_work" ]] || return 0
    url="$(json_field "${dir}/.runner" .gitHubUrl)"
    agent="$(json_field "${dir}/.runner" .agentName)"
    if [[ -z "$url" || -z "$agent" ]]; then
        echo "kept ${dir}/_work (no unit name in .runner, so no way to tell it is idle)"
        return 0
    fi
    url="${url#https://github.com/}"
    unit="actions.runner.${url//\//-}.${agent}.service"

    mapfile -t candidates < <(work_candidates "$dir")
    (( ${#candidates[@]} )) || return 0

    if ! runner_is_idle "$dir" "$unit"; then
        echo "kept ${dir}/_work (mid-job)"
        return 0
    fi
    if (( ! check )); then
        # The verdict is a sample. Take it again just before deleting (#188).
        (( PRUNE_RECHECK_SEC > 0 )) && sleep "$PRUNE_RECHECK_SEC"
        if ! runner_is_idle "$dir" "$unit"; then
            echo "kept ${dir}/_work (picked up a job during the prune)"
            return 0
        fi
    fi
    for path in "${candidates[@]}"; do
        why="${path#*$'\t'}"
        path="${path%%$'\t'*}"
        [[ -e "$path" ]] && remove "$path" "$why"
    done
}

# A standing runner's worker, or one of the JIT dispatcher's throwaway runners', which run under
# ~/.cache/jit-dispatcher/runs/<name> (services/jit-dispatcher) against the same shared pnpm store.
any_runner_has_worker() {
    pgrep -f "^(${HOME}/actions-runner[^/]*|${HOME}/.cache/jit-dispatcher/runs/[^/]+)/bin[^/]*/Runner\.Worker" >/dev/null 2>&1
}

# Returns 1 only when pnpm is missing or the prune fails, so the runners have
# already been trimmed by the time a failure is reported.
prune_pnpm_store() {
    local pnpm="${ALIAS_BIN}/pnpm"

    if [[ ! -d "$PNPM_STORE" ]]; then
        echo "no pnpm store at ${PNPM_STORE}"
        return 0
    fi
    if (( check )); then
        echo "would run pnpm store prune on ${PNPM_STORE} (only while no runner has a Runner.Worker)"
        return 0
    fi
    if any_runner_has_worker; then
        echo "kept pnpm store (a runner is mid-job)"
        return 0
    fi
    (( PRUNE_RECHECK_SEC > 0 )) && sleep "$PRUNE_RECHECK_SEC"
    if any_runner_has_worker; then
        echo "kept pnpm store (picked up a job during the prune)"
        return 0
    fi
    if [[ ! -x "$pnpm" ]]; then
        echo "pnpm not found at ${pnpm}" >&2
        return 1
    fi
    # pnpm 11 reads only pnpm_config_*, older pnpm npm_config_*: the same pair
    # runner-env.sh gives the runners.
    if PATH="${ALIAS_BIN}:${PATH}" pnpm_config_store_dir="$PNPM_STORE" npm_config_store_dir="$PNPM_STORE" "$pnpm" store prune; then
        echo "pruned pnpm store ${PNPM_STORE}"
    else
        echo "pnpm store prune failed" >&2
        return 1
    fi
}

clear_npm_cache() {
    local mb

    [[ -d "$NPM_CACHE" ]] || return 0
    mb="$(du -sm -- "$NPM_CACHE" 2>/dev/null | cut -f1)"
    (( ${mb:-0} > NPM_CACHE_MB )) || return 0
    if (( ! check )); then
        if any_runner_has_worker; then
            echo "kept npm cache (a runner is mid-job)"
            return 0
        fi
        (( PRUNE_RECHECK_SEC > 0 )) && sleep "$PRUNE_RECHECK_SEC"
        if any_runner_has_worker; then
            echo "kept npm cache (picked up a job during the prune)"
            return 0
        fi
    fi
    remove "$NPM_CACHE" "npm cache over ${NPM_CACHE_MB}M"
}

for dir in "${HOME}"/actions-runner*/; do
    dir="${dir%/}"
    [[ -f "${dir}/.runner" ]] || continue

    for kind in bin externals; do
        link="${dir}/${kind}"
        [[ -L "$link" ]] || continue
        live="$(readlink -f "$link")"
        for versioned in "${dir}/${kind}".*/; do
            versioned="${versioned%/}"
            [[ -d "$versioned" ]] || continue
            [[ "$(readlink -f "$versioned")" == "$live" ]] && continue
            if in_use "$versioned"; then
                echo "kept ${versioned} (in use by a running process)"
                continue
            fi
            remove "$versioned" "superseded by ${live##*/}"
        done
    done

    if [[ -d "${dir}/_diag" ]]; then
        while IFS= read -r -d '' log; do
            remove "$log" "older than ${DIAG_DAYS} days"
        done < <(find "${dir}/_diag" -maxdepth 1 -type f \( -name 'Runner_*.log' -o -name 'Worker_*.log' \) -mtime +"$DIAG_DAYS" -print0)
    fi

    trim_work "$dir"
done

store_failed=0
prune_pnpm_store || store_failed=1
clear_npm_cache

if (( found )); then
    if (( check )); then
        echo "would free $(( freed_kb / 1024 ))M"
    else
        echo "freed $(( freed_kb / 1024 ))M"
    fi
fi

if (( fail_if_found && found )); then
    exit 1
fi
if (( store_failed )); then
    exit 1
fi
