#!/usr/bin/env bash
# Decide what a push to the `deploy` branch deploys on homelab.
#
# Reads the paths that push changed on stdin, one per line, and prints key=value lines
# ready to append to $GITHUB_OUTPUT:
#
#   services=["gh-actions-runner","jit-dispatcher"]   covered services whose files changed, registry order
#   has-services=true|false
#   manual=[]                              services whose files changed but that the runner leaves by
#                                          hand (never deployed; none today)
#   runner-envs=[".env.alpha"]          the gh-actions-runner instances that changed
#
#   git diff --name-only "$before" "$after" | bash scripts/deploy-plan.sh
#   ... | bash scripts/deploy-plan.sh --report   markdown for the job summary: each service the
#                                                runner leaves by hand, the reason
#   bash scripts/deploy-plan.sh --script <name>  the script a covered service runs
#   bash scripts/deploy-plan.sh --ready <name>   exit 0 unless the service's first run is still
#                                                to do (prints why and the command to run).
#                                                Reads the box's own state, so it runs only
#                                                where the service lives: the deploy job
#   bash scripts/deploy-plan.sh --list           every covered service, one per line
#   bash scripts/deploy-plan.sh --check          every services/*/{deploy,install}.sh is
#                                                classified, every covered script exists
#
# An empty list means the diff could not be worked out, so this fails instead of guessing:
# unlike the test scope (scripts/ci-test-scope.sh), "run everything" here would deploy every
# service. A change to the workflow or to these scripts deploys nothing by itself.
#
# A new service with an installer needs a line in COVERED or MANUAL below, or --check (run by
# CI) fails. Covered means the runner can run it unattended as runner, with runner's passwordless
# sudo where it needs root and no secret the runner lacks. A service whose very
# first run needs secrets on stdin or an owner's enrolment
# (jit-dispatcher) is covered too, but is skipped until that run has happened: the deploy job
# on homelab reads the state from the box (--ready), so there is nothing to keep in step. The
# plan itself reads nothing from the machine it runs on.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICES_DIR="${DEPLOY_PLAN_SERVICES_DIR:-$HERE/../services}"

# service -> the script the job runs. Registry order is the order jobs are listed in.
# jit-dispatcher is last: its deploy restarts the dispatcher that started the runner running the
# job, so every other service's job has been served before it.
COVERED_ORDER=(gh-actions-runner jit-dispatcher)
declare -A COVERED=(
    [gh-actions-runner]=deploy.sh
    [jit-dispatcher]=deploy.sh
)

# service -> why the runner does not deploy it, and the by-hand command. The five sudo installers
# moved to COVERED in an earlier issue and jit-dispatcher in an earlier issue. A new installer the runner
# cannot run goes here, with its reason.
MANUAL_ORDER=()
declare -A MANUAL=(
)

# Services whose very first run needs secrets on stdin, or an owner's enrolment. The runner has
# none, so a change is deployed only once the first run has happened (first_run_done, checked
# by the deploy job on homelab with --ready) and is otherwise listed in that job's summary with
# the by-hand command (FIRST_RUN_HELP).
declare -A FIRST_RUN_HELP=(
    [jit-dispatcher]="the owner installs and enrols it first: it needs a Bitwarden secret and an enrolment the runner does not write. Run once, from the deploy copy: bash ~/repos/jit-runners/services/jit-dispatcher/install.sh. After that a promotion deploys it, restarting the dispatcher last; runners with a job are left running"
)

STATE_HOME="${DEPLOY_PLAN_HOME:-$HOME}"
SYSTEMD_DIR="${DEPLOY_PLAN_SYSTEMD_DIR:-/etc/systemd/system}"

# Has this service's first run happened? Read from the box's own state, never from a flag file
# that could drift: jit-dispatcher's install.sh seeds the enrolment file first and installs the system
# unit last, so both being there means the install got to the end. A read that fails (no sudo, no
# Samba) counts as not done.
first_run_done() {
    local listing
    case "$1" in
        jit-dispatcher)
            [[ -f "$STATE_HOME/.config/homelab-ci/jit-dispatcher.json" && -f "$SYSTEMD_DIR/jit-dispatcher.service" ]] ;;
        *) return 0 ;;
    esac
}

# gh-actions-runner registers a runner for each services/gh-actions-runner/.env.<repo> that
# changed (deploy.sh). Nothing else in that directory is deployed: the hooks, timers and
# watchdog run from the checkout, and the instance's own install.sh is for a new registration.
runner_instance() { [[ "$1" =~ ^\.env\.[A-Za-z0-9_.-]+$ && "$1" != .env.example && "$1" != .env. ]]; }

# Files inside a service that are not part of what runs: docs, tests, fixtures.
ignored_in_service() {
    case "$1" in
        *.md | test-* | *.bats | test/* | fixtures/* | */test-* | */fixtures/*) return 0 ;;
    esac
    return 1
}

json_array() {
    local out="" item
    for item in "$@"; do out+="${out:+,}\"${item}\""; done
    printf '[%s]' "$out"
}

mode=plan
case "${1:-}" in
    "") ;;
    --report) mode=report ;;
    --check) mode=check ;;
    --list) printf '%s\n' "${COVERED_ORDER[@]}"; exit 0 ;;
    --ready)
        name="${2:-}"
        if [[ -z "${COVERED[$name]:-}" ]]; then
            echo "deploy-plan: '${name}' is not a covered service" >&2
            exit 1
        fi
        if first_run_done "$name"; then exit 0; fi
        echo "${name}: ${FIRST_RUN_HELP[$name]:-the first run is not done}" >&2
        exit 1 ;;
    --script)
        name="${2:-}"
        if [[ -n "$name" && -n "${COVERED[$name]:-}" ]]; then
            echo "${COVERED[$name]}"
            exit 0
        fi
        echo "deploy-plan: '${name}' is not a covered service" >&2
        exit 1 ;;
    *)
        echo "usage: deploy-plan.sh [--report | --check | --list | --script <service> | --ready <service>]" >&2
        exit 2 ;;
esac

if [[ "$mode" == check ]]; then
    problems=0
    declare -A known=()
    for name in "${COVERED_ORDER[@]}" "${MANUAL_ORDER[@]}"; do known[$name]=1; done
    for name in "${COVERED_ORDER[@]}"; do
        [[ -n "${COVERED[$name]:-}" ]] || { echo "check: ${name} is in COVERED_ORDER but has no script" >&2; problems=1; }
        [[ -f "$SERVICES_DIR/$name/${COVERED[$name]:-}" ]] \
            || { echo "check: covered service ${name} has no ${COVERED[$name]:-script} in ${SERVICES_DIR}" >&2; problems=1; }
    done
    for name in "${MANUAL_ORDER[@]}"; do
        [[ -n "${MANUAL[$name]:-}" ]] || { echo "check: ${name} is in MANUAL_ORDER but has no reason" >&2; problems=1; }
    done
    for name in "${!FIRST_RUN_HELP[@]}"; do
        [[ -n "${COVERED[$name]:-}" ]] || { echo "check: ${name} has a first-run gate but is not covered" >&2; problems=1; }
    done
    for script in "$SERVICES_DIR"/*/deploy.sh "$SERVICES_DIR"/*/install.sh; do
        [[ -f "$script" ]] || continue
        name="$(basename "$(dirname "$script")")"
        [[ -n "${known[$name]:-}" ]] || { echo "check: ${name} has $(basename "$script") but is neither covered nor manual in scripts/deploy-plan.sh" >&2; problems=1; }
    done
    exit "$problems"
fi

declare -A selected=() manual_selected=() runner_seen=()
runner_envs=()
seen=0
while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    seen=1
    # jit-dispatcher/deploy.sh applies the CI slice drop-ins.
    case "$path" in
        config/runner-memory/* | scripts/apply-runner-memory.sh) ignored_in_service "$path" || selected[jit-dispatcher]=1 ;;
    esac
    [[ "$path" =~ ^services/([^/]+)/(.+)$ ]] || continue
    name="${BASH_REMATCH[1]}"
    inside="${BASH_REMATCH[2]}"
    ignored_in_service "$inside" && continue
    if [[ "$name" == gh-actions-runner ]]; then
        if runner_instance "$inside"; then
            selected[$name]=1
            if [[ -z "${runner_seen[$inside]:-}" ]]; then runner_seen[$inside]=1; runner_envs+=("$inside"); fi
        fi
    elif [[ -n "${COVERED[$name]:-}" ]]; then
        selected[$name]=1
    elif [[ -n "${MANUAL[$name]:-}" ]]; then
        manual_selected[$name]=1
    fi
done

if (( ! seen )); then
    echo "deploy-plan: no changed paths: refusing to guess what to deploy. Deploy by hand if this was a first push." >&2
    exit 1
fi

# The first-run gate is not applied here. This runs in the Plan job on a GitHub-hosted runner,
# which has none of the box's files, so reading them there held jit-dispatcher back on every
# promotion. The deploy job runs --ready on homelab, per service, before it runs
# anything.
services=()
for name in "${COVERED_ORDER[@]}"; do [[ -n "${selected[$name]:-}" ]] && services+=("$name"); done
manual=()
for name in "${COVERED_ORDER[@]}" "${MANUAL_ORDER[@]}"; do [[ -n "${manual_selected[$name]:-}" ]] && manual+=("$name"); done

if [[ "$mode" == report ]]; then
    for name in "${manual[@]}"; do
        echo "- **${name}** changed and is not deployed by the runner: ${MANUAL[$name]}"
    done
    exit 0
fi

echo "services=$(json_array "${services[@]}")"
if (( ${#services[@]} )); then echo "has-services=true"; else echo "has-services=false"; fi
echo "manual=$(json_array "${manual[@]}")"
echo "runner-envs=$(json_array "${runner_envs[@]}")"
