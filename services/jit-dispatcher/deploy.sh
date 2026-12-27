#!/usr/bin/env bash
# Deploy the JIT-runner dispatcher on a promotion. Run by scripts/deploy-service.sh
# from the deploy copy, on the homelab runner, with runner's passwordless sudo:
#
#   bash services/jit-dispatcher/deploy.sh
#
# It does not install the dispatcher: the first install needs a Bitwarden secret and an
# enrolment the owner writes, so it refuses until
# install.sh has run once. After that, a promotion that changes the service, config/runner-memory/ or
# scripts/apply-runner-memory.sh runs:
#
#   1. scripts/apply-runner-memory.sh: the root drop-ins for CI's slices, then a daemon-reload if one changed
#     . The job-slice drop-in's StopWhenUnneeded=yes is what ends a finished job's slice; on the
#      reload systemd also stops every slice already left behind. A slice an active job's unit requires is
#      needed, so no job is stopped. It reads the setting back and fails here if the manager does not report it.
#   2. install.sh --restart: prerequisites, runner template, a preflight that runs the NEW code
#      (`main.ts --poll-only`) against the real token, then the unit, and last of all a restart
#      of the dispatcher onto the checked-out code. A broken change fails at the preflight and
#      the running dispatcher is left as it was.
#   3. waits for the restarted process to beat: heartbeat.json carrying the new main pid and a
#      state other than `starting`. The dispatcher writes a `starting` beat first and runs its slow
#      stale-run-directory cleanup behind the loop, so the first polling beat comes
#      within seconds; a dispatcher that starts and then cannot poll fails the job here instead of
#      going quiet.
#
# The self-restart. This job runs on a runner this dispatcher started, so it ends the process
# that started it. That is safe, and nothing here depends on that process afterwards:
#   - the runner is a detached process group and the unit has KillMode=process, so a restart
#     ends only the dispatcher's own process; the runner, this job and its post steps go on;
#   - the new dispatcher's start-up sweep leaves a run directory with a live process in it
#     alone (the job's runner has its working directory there);
#   - the job's output goes to the runner, not to the dispatcher, and the runner's registration
#     is its own (a JIT runner deletes itself when the job ends);
#   - scripts/deploy-plan.sh lists this service last, so no other service's job is waiting on it.
# What a restart does lose is the dispatcher's memory of runners it started and that had not
# taken a job yet: it may start one extra runner for a queued job, which idles out
# (JIT_IDLE_TIMEOUT_SEC) and deletes itself.
set -euo pipefail

# A manual install or deploy ships only what the deploy branch holds.
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/require-deploy-checkout.sh"

SRC_DIR="$(cd "$(dirname "$0")" && pwd -P)"
UNIT_DEST_DIR="${JIT_SYSTEMD_DIR:-/etc/systemd/system}"
ENROLMENT="${JIT_ENROLMENT_FILE:-${HOME}/.config/homelab-ci/jit-dispatcher.json}"
HEARTBEAT="${JIT_HEARTBEAT_FILE:-${HOME}/.cache/jit-dispatcher/heartbeat.json}"
UNIT=jit-dispatcher.service
SETTLE_SEC="${JIT_DEPLOY_SETTLE_SEC:-90}"
POLL_SEC="${JIT_DEPLOY_POLL_SEC:-2}"

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }
fail() { echo; echo "✗ $*" >&2; exit 1; }

if [[ ! -f "${UNIT_DEST_DIR}/${UNIT}" || ! -f "${ENROLMENT}" ]]; then
  fail "the dispatcher has not been installed on this box, and the first install is the owner's step: bash ~/repos/jit-runners/services/jit-dispatcher/install.sh. See docs/runbooks/jit-dispatcher.md"
fi

step "[1/3] CI slice drop-ins (scripts/apply-runner-memory.sh)"
bash "${SRC_DIR}/../../scripts/apply-runner-memory.sh"
# A slice name no job uses: systemd answers from the drop-ins alone and starts nothing.
stop_when_unneeded="$(systemctl show --property StopWhenUnneeded --value homelab-ci-jit_probe.slice 2> /dev/null || true)"
[[ "${stop_when_unneeded}" == yes ]] \
  || fail "job slices report StopWhenUnneeded=${stop_when_unneeded:-nothing}, not yes, so finished jobs would leave their slices behind. Run: sudo systemctl daemon-reload, then: systemctl show homelab-ci-jit_probe.slice -p StopWhenUnneeded"
ok "job slices stop when their job ends"

step "[2/3] install.sh --restart"
bash "${SRC_DIR}/install.sh" --restart

step "[3/3] Waiting for the restarted dispatcher to beat"
main_pid="$(systemctl show --property MainPID --value "${UNIT}" 2> /dev/null || true)"
[[ "${main_pid}" =~ ^[1-9][0-9]*$ ]] || fail "${UNIT} has no main process after the restart. See: journalctl -u jit-dispatcher -n 50 --no-pager"
waited=0
while true; do
  if [[ -f "${HEARTBEAT}" ]] && grep -Eq "\"pid\":${main_pid}[,}]" "${HEARTBEAT}" && ! grep -q '"state":"starting"' "${HEARTBEAT}"; then
    ok "pid ${main_pid} polled and wrote ${HEARTBEAT}"
    break
  fi
  if (( waited >= SETTLE_SEC )); then
    fail "no polling heartbeat from pid ${main_pid} in ${SETTLE_SEC}s: the restarted dispatcher is up but not polling. See: journalctl -u jit-dispatcher -n 50 --no-pager"
  fi
  sleep "${POLL_SEC}"
  waited=$(( waited + POLL_SEC ))
done

echo
echo "jit-dispatcher restarted onto $(git -C "${SRC_DIR}" rev-parse --short=12 HEAD); runners with a job were left running"
