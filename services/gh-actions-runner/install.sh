#!/usr/bin/env bash
# First-time setup for a repo-level self-hosted GitHub Actions runner on homelab.
#
# Registration tokens expire in ~1 hour and are never stored on disk, so this
# script does not call `gh` itself — registration needs an authenticated
# account, and pinning that to the box would be a second place to rotate. Fetch the
# token from a machine with `gh auth status` authenticated (e.g. WSL2) and pass
# it straight through in one command:
#
#   ssh homelab "GH_ACTIONS_RUNNER_TOKEN=$(gh api repos/owner/repo/actions/runners/registration-token -X POST --jq .token) bash ~/repos/jit-runners/services/gh-actions-runner/install.sh"
#
# Re-run to re-register (e.g. after a token expired mid-setup); config.sh
# --replace overwrites any prior registration under the same runner name.
#
# Multiple repos each need their own runner instance — the GitHub runner
# binary can only hold one registration per directory/service. Pass an
# alternate env file as $1 (e.g. `install.sh .env.alpha`) so each instance
# gets its own GH_ACTIONS_RUNNER_REPO/NAME/DIR without touching the others.
set -euo pipefail

# A manual install or deploy ships only what the deploy branch holds.
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/require-deploy-checkout.sh"

ENV_FILE_ARG="${1:-.env}"
# Keep at the current release: an older one self-updates before its first job,
# and every update re-flattens the bundled npm shims (runner-node-guard.sh).
RUNNER_VERSION="2.339.1"
# Host-wide job slots, shared by every runner on the box (job-slot.sh, ADR-008).
# Written once with this default; edit the file to change the cap for all runners.
JOB_SLOTS_FILE="${HOME}/.config/homelab-ci/job-slots"
DEFAULT_JOB_SLOTS=1
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/${ENV_FILE_ARG}"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
else
  # shellcheck disable=SC1090
  source "${SCRIPT_DIR}/.env.example"
fi

: "${GH_ACTIONS_RUNNER_TOKEN:?Set GH_ACTIONS_RUNNER_TOKEN to a freshly minted registration token (see header comment above).}"
: "${GH_ACTIONS_RUNNER_REPO:?Set in .env or .env.example}"
: "${GH_ACTIONS_RUNNER_LABELS:?Set in .env or .env.example}"
: "${GH_ACTIONS_RUNNER_NAME:?Set in .env or .env.example}"

RUNNER_DIR="${GH_ACTIONS_RUNNER_DIR:-${HOME}/actions-runner}"

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }

step "[1/4] Downloading actions-runner v${RUNNER_VERSION}"
mkdir -p "${RUNNER_DIR}"
cd "${RUNNER_DIR}"
if [[ ! -f "./config.sh" ]]; then
  curl -fsSL -o runner.tar.gz \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
  tar xzf runner.tar.gz
  rm runner.tar.gz
  ok "extracted to ${RUNNER_DIR}"
else
  ok "already extracted — skipped"
fi

step "[2/4] Installing OS dependencies"
sudo ./bin/installdependencies.sh
ok "dependencies installed"

step "[3/4] Registering with GitHub"
./config.sh \
  --url "https://github.com/${GH_ACTIONS_RUNNER_REPO}" \
  --token "${GH_ACTIONS_RUNNER_TOKEN}" \
  --name "${GH_ACTIONS_RUNNER_NAME}" \
  --labels "${GH_ACTIONS_RUNNER_LABELS}" \
  --work _work \
  --unattended \
  --replace
ok "registered against ${GH_ACTIONS_RUNNER_REPO}"

# Every runner shares $HOME and runs as a system service, so its .env must carry
# what a login shell would: the fnm PATH, a runner-only git config,
# and the job hooks that take a host-wide slot. Weight: how many slots this
# repo's jobs take — 2 for heavy suites (GH_ACTIONS_RUNNER_JOB_WEIGHT).
weight_args=()
[[ -n "${GH_ACTIONS_RUNNER_JOB_WEIGHT:-}" ]] && weight_args=(--weight "${GH_ACTIONS_RUNNER_JOB_WEIGHT}")
bash "${SCRIPT_DIR}/runner-env.sh" "${weight_args[@]}" "${RUNNER_DIR}"
if [[ ! -f "${JOB_SLOTS_FILE}" ]]; then
  mkdir -p "$(dirname "${JOB_SLOTS_FILE}")"
  echo "${DEFAULT_JOB_SLOTS}" > "${JOB_SLOTS_FILE}"
fi
ok "runner .env: fnm PATH, isolated git config, job-slot hooks ($(cat "${JOB_SLOTS_FILE}") slots box-wide)"

step "[4/4] Installing as a system service"
sudo ./svc.sh install "$(whoami)"
sudo ./svc.sh start
ok "service installed and started (runs as $(whoami))"

echo
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Install complete."
echo "  Status:  sudo ${RUNNER_DIR}/svc.sh status"
echo "  Logs:    journalctl -u actions.runner.* -f"
echo "  Runner should now show 'Idle' at:"
echo "  https://github.com/${GH_ACTIONS_RUNNER_REPO}/settings/actions/runners"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
