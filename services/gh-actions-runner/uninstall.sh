#!/usr/bin/env bash
# Removes the self-hosted runner service and de-registers it from GitHub.
#
# Needs a fresh removal token (same expiry/fetch pattern as install.sh):
#
#   ssh homelab "GH_ACTIONS_RUNNER_TOKEN=$(gh api repos/owner/repo/actions/runners/remove-token -X POST --jq .token) bash ~/repos/jit-runners/services/gh-actions-runner/uninstall.sh"
#
# For a non-default instance, pass the same env file used at install time as
# $1 (e.g. `uninstall.sh .env.alpha`).
set -euo pipefail

ENV_FILE_ARG="${1:-.env}"
ENV_FILE="$(cd "$(dirname "$0")" && pwd)/${ENV_FILE_ARG}"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
else
  # shellcheck disable=SC1090
  source "$(dirname "$0")/.env.example"
fi

: "${GH_ACTIONS_RUNNER_TOKEN:?Set GH_ACTIONS_RUNNER_TOKEN to a freshly minted remove-token (see header comment above).}"

RUNNER_DIR="${GH_ACTIONS_RUNNER_DIR:-${HOME}/actions-runner}"

cd "${RUNNER_DIR}"
sudo ./svc.sh stop || true
sudo ./svc.sh uninstall
./config.sh remove --token "${GH_ACTIONS_RUNNER_TOKEN}"

echo "Runner de-registered and service removed. ${RUNNER_DIR} left on disk; delete manually if no longer needed."
