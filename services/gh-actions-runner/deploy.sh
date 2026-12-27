#!/usr/bin/env bash
# Register the runner for each services/gh-actions-runner/.env.<repo> a promotion added or
# changed. Run by .github/workflows/deploy.yml through scripts/deploy-service.sh,
# which passes the instances that changed in that push. By hand:
#
#   bash services/gh-actions-runner/deploy.sh .env.alpha [.env.other ...]
#
# For each instance:
#   - a runner directory that is already registered (it holds a .runner file) is left alone.
#     install.sh would only fail there: config.sh refuses a registered directory. Say so.
#   - otherwise a one-hour registration token is minted from the box's own gh login (the
#     account behind ~/.config/gh, which has repo scope), never from a token the job carries,
#     and passed to install.sh in its environment. Nothing is stored or printed.
#   - install.sh runs exactly as written: it downloads the runner, runs sudo
#     installdependencies.sh, registers, writes the runner's .env and installs the system unit
#     with sudo svc.sh. Then the new unit is read back as active.
#
# install.sh stays the break-glass path for a by-hand registration. This script never touches
# a runner that is already registered, so it can run on every promotion that changes an env file.
set -euo pipefail

# A manual install or deploy ships only what the deploy branch holds.
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/require-deploy-checkout.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }
bad()  { echo "  ✗ $*" >&2; }

summary() {
    echo "$*"
    [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || echo "$*" >> "$GITHUB_STEP_SUMMARY"
}

# A plain .env.<name> in this directory, never the example or a path.
valid_instance() { [[ "$1" =~ ^\.env\.[A-Za-z0-9_.-]+$ && "$1" != .env.example && "$1" != .env. ]]; }

for instance in "$@"; do
    valid_instance "$instance" || { bad "refusing '${instance}': not a plain .env.<name> file of this directory"; exit 1; }
done

if (( $# == 0 )); then
    echo "No runner instance named: nothing to register."
    exit 0
fi

failed=0
for instance in "$@"; do
    step "Runner instance ${instance}"
    if [[ ! -f "${SCRIPT_DIR}/${instance}" ]]; then
        summary "- **${instance}**: the file is no longer in this checkout; nothing to register."
        continue
    fi

    # The same variables install.sh reads, in a subshell so one instance cannot leak into the next.
    mapfile -t fields < <(
        set -a
        # shellcheck disable=SC1090
        source "${SCRIPT_DIR}/${instance}"
        set +a
        echo "${GH_ACTIONS_RUNNER_REPO:-}"
        echo "${GH_ACTIONS_RUNNER_NAME:-}"
        echo "${GH_ACTIONS_RUNNER_DIR:-${HOME}/actions-runner}"
    )
    repo="${fields[0]:-}" name="${fields[1]:-}" runner_dir="${fields[2]:-}"
    if [[ -z "$repo" || -z "$name" ]]; then
        bad "${instance} sets no GH_ACTIONS_RUNNER_REPO or GH_ACTIONS_RUNNER_NAME"
        failed=1
        continue
    fi

    if [[ -f "${runner_dir}/.runner" ]]; then
        summary "- **${name}** (${repo}): already registered in ${runner_dir}, left alone. To re-register it, run install.sh ${instance} by hand."
        continue
    fi

    # The box's gh login only: a GH_TOKEN or GITHUB_TOKEN in the job would override it with a
    # token that cannot mint a registration token.
    if ! token="$(env -u GH_TOKEN -u GITHUB_TOKEN gh api "repos/${repo}/actions/runners/registration-token" -X POST --jq .token)" || [[ -z "$token" ]]; then
        bad "cannot mint a registration token for ${repo}: does the box's gh login have admin rights on it? (gh auth status)"
        summary "- **${name}** (${repo}): **no registration token could be minted**, so nothing was registered."
        failed=1
        continue
    fi
    [[ "${GITHUB_ACTIONS:-}" != true ]] || echo "::add-mask::${token}"
    ok "registration token minted for ${repo}"

    rc=0
    GH_ACTIONS_RUNNER_TOKEN="$token" bash "${SCRIPT_DIR}/install.sh" "$instance" < /dev/null || rc=$?
    unset token
    if (( rc != 0 )); then
        bad "install.sh ${instance} exited ${rc}"
        summary "- **${name}** (${repo}): install.sh exited ${rc}."
        failed=1
        continue
    fi

    unit="$(cat "${runner_dir}/.service" 2> /dev/null || true)"
    if [[ -n "$unit" ]] && systemctl is-active --quiet "$unit"; then
        summary "- **${name}** (${repo}): registered in ${runner_dir}; ${unit} is active."
    else
        bad "${unit:-the runner unit (no ${runner_dir}/.service)} is not active after install.sh"
        summary "- **${name}** (${repo}): install.sh finished but its unit is not active."
        failed=1
    fi
done

exit "$failed"
