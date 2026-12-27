#!/usr/bin/env bash
# Write the settings every homelab runner needs into its .env (ADR-008).
#
# The runner applies <runner-dir>/.env to every job it runs. Five lines matter:
#
#   PATH                  fnm's default alias first, ~/.local/bin last. The runner
#                         is a system service and never sources a login shell, so
#                         without the alias node, pnpm and claude are missing and
#                         pnpm/action-setup falls back to the runner's broken
#                         bundled npm. ~/.local/bin holds bws (a release binary,
#                         no apt package): without it one service's deploy
#                         died on `bws: command not found`. It goes
#                         last so it never shadows a system tool.
#   GIT_CONFIG_GLOBAL     keeps actions/checkout's safe.directory lines out of
#                         the tracked config gitconfig.
#   ACTIONS_RUNNER_HOOK_JOB_STARTED / _COMPLETED
#                         take and return the job's host-wide slots (job-slot.sh).
#   TMPDIR                <runner-dir>/_tmp, emptied by the started hook before
#                         each job. Every runner shared /tmp, where fixed-name
#                         temp files (gitleaks-action's gitleaks.tmp) collided.
#   pnpm_config_store_dir / npm_config_store_dir
#                         ~/.local/share/pnpm/store, one store every runner
#                         shares. pnpm/action-setup with `dest:
#                         runner.temp` sets PNPM_HOME under _work/_temp, and
#                         pnpm then keeps its store there. The runner empties
#                         _temp after each job, so every job downloaded and
#                         wrote its whole store again (~1.5 GB for example).
#                         pnpm 11 reads only pnpm_config_*; older pnpm reads
#                         npm_config_*.
#   GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT
#                         300, the listener's maximum. It kills a Runner.Worker
#                         that has not read its job message within this many
#                         seconds (default 30). On a box starved of disk I/O the
#                         worker's start-up can outlast 30 s; the kill then
#                         strands the job in "Set up job" and the listener
#                         stops polling until the watchdog restarts it
#
# Plus JOB_SLOT_WEIGHT when --weight is given: how many slots this runner's jobs
# take. A later run without --weight keeps the existing value.
#
#   runner-env.sh [--check] [--weight N] <runner-dir>...
#   runner-env.sh [--check] [--weight N] --all     every registered ~/actions-runner*
#   runner-env.sh [--check] --template <dir>       the JIT dispatcher's runner template
#                                                  (services/jit-dispatcher): no .runner needed,
#                                                  and no JOB_SLOT_WEIGHT, which the dispatcher
#                                                  sets per repo in each job's own copy
#
# It never restarts a runner. A changed .env takes effect at the runner's next
# start, and it prints which runners need one. --check writes nothing and exits
# 1 if any runner needs a change.
set -euo pipefail

HOOK_DIR="$(cd "$(dirname "$0")" && pwd)"
ALIAS_BIN="${HOME}/.local/share/fnm/aliases/default/bin"
USER_BIN="${HOME}/.local/bin"
PNPM_STORE="${HOME}/.local/share/pnpm/store"
DEFAULT_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"

check=0
template=0
all=0
weight=""
dirs=()

usage() {
    echo "usage: $(basename "$0") [--check] [--weight N] <runner-dir>... | --all | --template <dir>..." >&2
    exit 2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check)  check=1 ;;
        --template) template=1 ;;
        --weight)
            [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || usage
            weight="$2"; shift ;;
        --all)
            all=1
            for d in "${HOME}"/actions-runner*/; do
                [[ -f "${d}.runner" ]] && dirs+=("${d%/}")
            done ;;
        -*) usage ;;
        *)  dirs+=("${1%/}") ;;
    esac
    shift
done
[[ ${#dirs[@]} -gt 0 ]] || usage
if (( template )) && { [[ -n "$weight" ]] || (( all )); }; then usage; fi

# PATH with the fnm alias first and every other entry kept, in order, once; ~/.local/bin is added
# at the end when the PATH has no entry for it.
merged_path() {
    local current="$1" entry out="$ALIAS_BIN"
    [[ -n "$current" ]] || current="$DEFAULT_PATH"
    local IFS=:
    for entry in $current "$USER_BIN"; do
        [[ -z "$entry" || "$entry" == "$ALIAS_BIN" ]] && continue
        [[ ":${out}:" == *":${entry}:"* ]] || out="${out}:${entry}"
    done
    echo "$out"
}

# The .env this runner should have: existing lines kept, managed keys set.
desired_env() {
    local env_file="$1" current_path existing_weight
    current_path="$(sed -n 's/^PATH=//p' "$env_file" 2>/dev/null | tail -1)"
    existing_weight="$(sed -n 's/^JOB_SLOT_WEIGHT=//p' "$env_file" 2>/dev/null | tail -1)"

    grep -vE '^(PATH|GIT_CONFIG_GLOBAL|ACTIONS_RUNNER_HOOK_JOB_STARTED|ACTIONS_RUNNER_HOOK_JOB_COMPLETED|JOB_SLOT_WEIGHT|TMPDIR|pnpm_config_store_dir|npm_config_store_dir|GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT)=' \
        "$env_file" 2>/dev/null || true
    echo "PATH=$(merged_path "$current_path")"
    echo "GIT_CONFIG_GLOBAL=${HOME}/.gitconfig-runner"
    echo "ACTIONS_RUNNER_HOOK_JOB_STARTED=${HOOK_DIR}/job-started.sh"
    echo "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=${HOOK_DIR}/job-completed.sh"
    echo "TMPDIR=$(dirname "$env_file")/_tmp"
    echo "pnpm_config_store_dir=${PNPM_STORE}"
    echo "npm_config_store_dir=${PNPM_STORE}"
    echo "GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=300"
    if (( template )); then
        :   # the dispatcher sets the weight per repo
    elif [[ -n "$weight" ]]; then
        echo "JOB_SLOT_WEIGHT=${weight}"
    elif [[ -n "$existing_weight" ]]; then
        echo "JOB_SLOT_WEIGHT=${existing_weight}"
    fi
}

drift=0
for dir in "${dirs[@]}"; do
    if (( ! template )) && [[ ! -f "${dir}/.runner" ]]; then
        echo "${dir}: not a registered runner (no .runner) — refusing" >&2
        exit 2
    fi
    env_file="${dir}/.env"
    desired="$(desired_env "$env_file")"
    if [[ -f "$env_file" && "$(cat "$env_file")" == "$desired" ]]; then
        echo "${dir}: ok"
        continue
    fi
    drift=1
    if (( check )); then
        echo "${dir}: .env needs updating"
        diff <(cat "$env_file" 2>/dev/null) <(echo "$desired") | sed 's/^/    /' || true
        continue
    fi
    printf '%s\n' "$desired" > "${env_file}.tmp"
    mv "${env_file}.tmp" "$env_file"
    echo "${dir}: .env updated — restart this runner's service when it is idle"
done

if (( check && drift )); then
    exit 1
fi
