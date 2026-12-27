#!/usr/bin/env bash
# Install the JIT-runner dispatcher as a system service.
# Run by hand as runner, with passwordless sudo, from a checkout at origin/deploy:
#
#   bash ~/repos/jit-runners/services/jit-dispatcher/install.sh [--restart]
#
# In order, and it stops at the first thing that is wrong:
#   1. needs node (fnm default alias), bws, ~/.bws_token
#   2. seeds ~/.config/homelab-ci/jit-dispatcher.json with no repos, if there is none, so the
#      dispatcher idles until you enrol one (README.md: Enrolment). An existing file is never touched.
#   3. builds the runner template (refresh-template.sh)
#   4. preflight: `main.ts --poll-only` fetches the GitHub token from Bitwarden by name, reads the
#      enrolment and lists what is queued. It starts no runner. A missing secret fails here, before
#      systemd is touched.
#   5. installs /etc/systemd/system/jit-dispatcher.service, reloads systemd, enables and starts it.
#      A changed unit restarts the dispatcher only; the runners it started finish their jobs.
#   6. links trivy-refresh.service and .timer into ~/.config/systemd/user and enables the timer: the one
#      Trivy binary and vulnerability database every job reads instead of downloading its own
#     . On a box with no database yet it starts one refresh now, without waiting, and a
#      failure there does not fail the install: the timer tries again.
#   7. links lease-job-slots.service and .timer the same way and enables the timer: every two minutes it
#      sets ~/.config/homelab-ci/job-slots to 2 while WSL2 holds both orchestrator leases and to 1
#      otherwise. A newly enabled timer runs
#      it once now, without waiting. First it retires the old laptop-job-slots timer and unit links, so two
#      timers never write the file.
#
#   8. links queue-watch.service and .timer the same way and enables the timer: Mondays 09:30 Sydney it reads the
#      last 7 days of runs on every enrolled repo, works out the p90 queue wait per job class and posts to the
#      notice board when a class misses the owner's target. It does not run the check on install:
#      that is a week of GitHub reads, and the timer's first Monday is soon enough.
#
#   9. links dispatcher-watch.service and .timer the same way and enables the timer: every five minutes it checks that
#      jit-dispatcher.service is active and its heartbeat fresh, and pushes through brrr when it is not.
#
# Steps 6 to 9 link their units into this checkout, so a promotion changes a unit's content with the link
# already correct. systemd reads it only on a daemon-reload and a running timer re-reads its calendar only
# when restarted, so a timer whose unit changed is reloaded and restarted.
#
# --restart also restarts a dispatcher that is already running on an unchanged unit, so it runs
# the code now checked out: the process loaded its modules at start and a changed source file
# means nothing to it until then. deploy.sh passes it on every promotion. A first
# install starts the unit once and a changed unit restarts once, with or without the flag.
#
# It registers no runner, enrols no repo and retires nothing: that is docs/runbooks/jit-dispatcher.md.
# Idempotent.
set -euo pipefail

# A manual install or deploy ships only what the deploy branch holds.
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/require-deploy-checkout.sh"

restart_onto_new_code=0
case "${1:-}" in
  "") ;;
  --restart) restart_onto_new_code=1 ;;
  *) echo "usage: $(basename "$0") [--restart]" >&2; exit 2 ;;
esac

SRC_DIR="$(cd "$(dirname "$0")" && pwd -P)"
source "$(cd "${SRC_DIR}/../.." && pwd)/scripts/systemd-user-reload.sh"
UNIT=jit-dispatcher.service
UNIT_DEST_DIR="${JIT_SYSTEMD_DIR:-/etc/systemd/system}"
USER_UNIT_DEST_DIR="${HOME}/.config/systemd/user"
TRIVY_UNITS=(trivy-refresh.service trivy-refresh.timer)
LEASE_UNITS=(lease-job-slots.service lease-job-slots.timer)
QUEUE_WATCH_UNITS=(queue-watch.service queue-watch.timer)
DISPATCHER_WATCH_UNITS=(dispatcher-watch.service dispatcher-watch.timer)
RETIRED_LAPTOP_UNITS=(laptop-job-slots.service laptop-job-slots.timer)
TOOL_CACHE_DIR="${JIT_TOOL_CACHE_DIR:-${HOME}/.cache/jit-dispatcher/tool-cache}"
CONFIG_DIR="${HOME}/.config/homelab-ci"
ENROLMENT="${JIT_ENROLMENT_FILE:-${CONFIG_DIR}/jit-dispatcher.json}"
NODE="${HOME}/.local/share/fnm/aliases/default/bin/node"
BWS_TOKEN_FILE="${HOME}/.bws_token"
SECRET_NAME="${JIT_SECRET_NAME:-HOMELAB_JIT_DISPATCHER_TOKEN}"
SECRET_NAME_HL="${JIT_SECRET_NAME_HL:-HOMELAB_JIT_DISPATCHER_TOKEN_HL}"

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }
fail() { echo; echo "✗ $*" >&2; exit 1; }

as_root() { if [[ "$(id -u)" -eq 0 ]]; then "$@"; else sudo -n "$@"; fi; }

step "[1/9] Prerequisites"
[[ -x "${NODE}" ]] || fail "node not found at ${NODE} (the fnm default alias; install Node first)"
command -v bws &> /dev/null || fail "bws not found on PATH (Bitwarden Secrets Manager CLI, expected in ~/.local/bin)"
[[ -f "${BWS_TOKEN_FILE}" ]] || fail "${BWS_TOKEN_FILE} not found (a BWS_ACCESS_TOKEN=... line)"
ok "node $("${NODE}" --version), bws, ${BWS_TOKEN_FILE}"

step "[2/9] Enrolment file"
mkdir -p "${CONFIG_DIR}"
if [[ -e "${ENROLMENT}" ]]; then
  ok "${ENROLMENT} already exists: left alone"
else
  printf '{"repos":[]}' > "${ENROLMENT}"
  ok "${ENROLMENT} written with no repos: the dispatcher idles until you enrol one"
fi

step "[3/9] Runner template"
bash "${SRC_DIR}/refresh-template.sh"

step "[4/9] Preflight (starts no runner)"
if ! (cd "${SRC_DIR}" && "${NODE}" src/main.ts --poll-only); then
  fail "preflight failed. A poll held back by the GitHub rate-limit reserve is not a failure (it prints a warning and passes), so this is a real error: read the line above. A missing token names its Bitwarden Secrets Manager secret (${SECRET_NAME}, and ${SECRET_NAME_HL} if a deanjstone-hl repo is enrolled); otherwise check the enrolment parses. See README.md."
fi
ok "token fetched by name, enrolment read"

step "[5/9] systemd unit"
# The optional LINKS_TAILNET_HOST: rendered from BWS (HOMELAB_LINKS_TAILNET_HOST) when BWS holds it, else left
# blank, which keeps the links.json registry's host. Only a failure to write the file is reported; the install goes on.
if bash "${SRC_DIR}/../../scripts/render-service-env.sh" --example "${SRC_DIR}/links.env.example" --out "${CONFIG_DIR}/links.env"; then
  ok "${CONFIG_DIR}/links.env rendered (LINKS_TAILNET_HOST, optional)"
else
  echo "  - ${CONFIG_DIR}/links.env not written: the registry's tailnet host stands"
fi
changed=0
if cmp -s "${SRC_DIR}/${UNIT}" "${UNIT_DEST_DIR}/${UNIT}" 2> /dev/null; then
  ok "${UNIT} already installed"
else
  as_root install -m 644 "${SRC_DIR}/${UNIT}" "${UNIT_DEST_DIR}/${UNIT}"
  as_root systemctl daemon-reload
  changed=1
  ok "${UNIT} installed in ${UNIT_DEST_DIR}"
fi
if ! systemctl is-enabled --quiet "${UNIT}"; then
  as_root systemctl enable --now "${UNIT}"
  ok "${UNIT} enabled and started"
elif (( changed )); then
  as_root systemctl restart "${UNIT}"
  ok "${UNIT} restarted onto the new unit; runners with a job were left running"
elif (( restart_onto_new_code )); then
  as_root systemctl restart "${UNIT}"
  ok "${UNIT} restarted onto the checked-out code; runners with a job were left running"
elif ! systemctl is-active --quiet "${UNIT}"; then
  as_root systemctl start "${UNIT}"
  ok "${UNIT} started"
else
  ok "${UNIT} already enabled and running"
fi

step "[6/9] Trivy refresh timer"
mkdir -p "${USER_UNIT_DEST_DIR}"
user_units_changed=0
for trivy_unit in "${TRIVY_UNITS[@]}"; do
  if [[ -L "${USER_UNIT_DEST_DIR}/${trivy_unit}" && "$(readlink "${USER_UNIT_DEST_DIR}/${trivy_unit}")" == "${SRC_DIR}/${trivy_unit}" ]]; then
    ok "${trivy_unit} already linked"
  else
    ln -sfn "${SRC_DIR}/${trivy_unit}" "${USER_UNIT_DEST_DIR}/${trivy_unit}"
    user_units_changed=1
    ok "${trivy_unit} linked into ${USER_UNIT_DEST_DIR}"
  fi
done
if reload_user_units "${user_units_changed}" "${TRIVY_UNITS[@]}"; then
  ok "user units reloaded"
fi
if (( user_units_changed )) || ! systemctl --user is-enabled --quiet trivy-refresh.timer; then
  # A changed link can leave an enable entry pointing at the old target: drop it first, as install-user-units.sh does.
  rm -f "${USER_UNIT_DEST_DIR}/timers.target.wants/trivy-refresh.timer"
  systemctl --user enable --now trivy-refresh.timer
  # `enable --now` leaves a timer that is already running on its old calendar.
  if unit_is_stale trivy-refresh.timer; then
    systemctl --user restart trivy-refresh.timer
  fi
  ok "trivy-refresh.timer enabled and started"
elif unit_is_stale trivy-refresh.timer; then
  systemctl --user restart trivy-refresh.timer
  ok "trivy-refresh.timer restarted onto its changed unit"
else
  ok "trivy-refresh.timer already enabled"
fi
if [[ ! -s "${TOOL_CACHE_DIR}/trivy/db/trivy.db" ]]; then
  if systemctl --user start --no-block trivy-refresh.service; then
    ok "no Trivy database yet: a first refresh is running (journalctl --user -u trivy-refresh)"
  else
    echo "  ! could not start the first Trivy refresh: the timer will run it at its next check" >&2
  fi
else
  ok "the Trivy database is in place: $(readlink "${TOOL_CACHE_DIR}/trivy")"
fi

step "[7/9] Lease job-slots timer"
# an earlier issue's timer did this job from the laptop tailnet state. It is retired before the new one is
# enabled, so the two never fight over the file. A failure to disable it is not the install's: the links
# go either way and the next daemon-reload drops the unit.
retired_changed=0
for retired_unit in "${RETIRED_LAPTOP_UNITS[@]}"; do
  if [[ -e "${USER_UNIT_DEST_DIR}/${retired_unit}" || -L "${USER_UNIT_DEST_DIR}/${retired_unit}" ]]; then
    if [[ "${retired_unit}" == *.timer ]]; then
      systemctl --user disable --now "${retired_unit}" || echo "  ! could not disable ${retired_unit}: its links are removed anyway" >&2
    else
      systemctl --user stop "${retired_unit}" || true
    fi
    rm -f "${USER_UNIT_DEST_DIR}/${retired_unit}" "${USER_UNIT_DEST_DIR}/timers.target.wants/${retired_unit}"
    retired_changed=1
    ok "retired ${retired_unit} removed from ${USER_UNIT_DEST_DIR}"
  fi
done
# Removing the links does not clear a failed state systemd already holds: a retired unit that failed
# before it was removed stays in `systemctl --user --failed` as not-found until reset
# Run every time, since the links are usually gone by then.
systemctl --user reset-failed "${RETIRED_LAPTOP_UNITS[@]}" 2>/dev/null || true
lease_changed=0
for lease_unit in "${LEASE_UNITS[@]}"; do
  if [[ -L "${USER_UNIT_DEST_DIR}/${lease_unit}" && "$(readlink "${USER_UNIT_DEST_DIR}/${lease_unit}")" == "${SRC_DIR}/${lease_unit}" ]]; then
    ok "${lease_unit} already linked"
  else
    ln -sfn "${SRC_DIR}/${lease_unit}" "${USER_UNIT_DEST_DIR}/${lease_unit}"
    lease_changed=1
    ok "${lease_unit} linked into ${USER_UNIT_DEST_DIR}"
  fi
done
if reload_user_units "$(( lease_changed || retired_changed ))" "${LEASE_UNITS[@]}"; then
  ok "user units reloaded"
fi
if (( lease_changed )) || ! systemctl --user is-enabled --quiet lease-job-slots.timer; then
  rm -f "${USER_UNIT_DEST_DIR}/timers.target.wants/lease-job-slots.timer"
  systemctl --user enable --now lease-job-slots.timer
  if unit_is_stale lease-job-slots.timer; then
    systemctl --user restart lease-job-slots.timer
  fi
  ok "lease-job-slots.timer enabled and started"
  # Without this the count stays whatever it was until the timer's first tick. A failure here is not the install's.
  if systemctl --user start --no-block lease-job-slots.service; then
    ok "first run started: cat ${CONFIG_DIR}/job-slots"
  else
    echo "  ! could not start the first run: the timer runs it within two minutes" >&2
  fi
elif unit_is_stale lease-job-slots.timer; then
  systemctl --user restart lease-job-slots.timer
  ok "lease-job-slots.timer restarted onto its changed unit"
else
  ok "lease-job-slots.timer already enabled"
fi

step "[8/9] Queue-wait check timer"
queue_changed=0
for queue_unit in "${QUEUE_WATCH_UNITS[@]}"; do
  if [[ -L "${USER_UNIT_DEST_DIR}/${queue_unit}" && "$(readlink "${USER_UNIT_DEST_DIR}/${queue_unit}")" == "${SRC_DIR}/${queue_unit}" ]]; then
    ok "${queue_unit} already linked"
  else
    ln -sfn "${SRC_DIR}/${queue_unit}" "${USER_UNIT_DEST_DIR}/${queue_unit}"
    queue_changed=1
    ok "${queue_unit} linked into ${USER_UNIT_DEST_DIR}"
  fi
done
if reload_user_units "${queue_changed}" "${QUEUE_WATCH_UNITS[@]}"; then
  ok "user units reloaded"
fi
if (( queue_changed )) || ! systemctl --user is-enabled --quiet queue-watch.timer; then
  rm -f "${USER_UNIT_DEST_DIR}/timers.target.wants/queue-watch.timer"
  systemctl --user enable --now queue-watch.timer
  if unit_is_stale queue-watch.timer; then
    systemctl --user restart queue-watch.timer
  fi
  ok "queue-watch.timer enabled and started"
elif unit_is_stale queue-watch.timer; then
  systemctl --user restart queue-watch.timer
  ok "queue-watch.timer restarted onto its changed unit"
else
  ok "queue-watch.timer already enabled"
fi

step "[9/9] Dispatcher watch timer"
# After step 5, so a first install has started the dispatcher before the watch looks at it. Every five minutes it
# pushes (brrr, time-sensitive) when the unit is not active or its heartbeat is stale.
watch_changed=0
for watch_unit in "${DISPATCHER_WATCH_UNITS[@]}"; do
  if [[ -L "${USER_UNIT_DEST_DIR}/${watch_unit}" && "$(readlink "${USER_UNIT_DEST_DIR}/${watch_unit}")" == "${SRC_DIR}/${watch_unit}" ]]; then
    ok "${watch_unit} already linked"
  else
    ln -sfn "${SRC_DIR}/${watch_unit}" "${USER_UNIT_DEST_DIR}/${watch_unit}"
    watch_changed=1
    ok "${watch_unit} linked into ${USER_UNIT_DEST_DIR}"
  fi
done
if reload_user_units "${watch_changed}" "${DISPATCHER_WATCH_UNITS[@]}"; then
  ok "user units reloaded"
fi
if (( watch_changed )) || ! systemctl --user is-enabled --quiet dispatcher-watch.timer; then
  rm -f "${USER_UNIT_DEST_DIR}/timers.target.wants/dispatcher-watch.timer"
  systemctl --user enable --now dispatcher-watch.timer
  if unit_is_stale dispatcher-watch.timer; then
    systemctl --user restart dispatcher-watch.timer
  fi
  ok "dispatcher-watch.timer enabled and started"
elif unit_is_stale dispatcher-watch.timer; then
  systemctl --user restart dispatcher-watch.timer
  ok "dispatcher-watch.timer restarted onto its changed unit"
else
  ok "dispatcher-watch.timer already enabled"
fi

echo
echo "Status:  systemctl status ${UNIT}"
echo "Logs:    journalctl -u ${UNIT} -f"
echo "Slots:   cat ~/.config/homelab-ci/job-slots   (set by lease-job-slots.timer: journalctl --user -u lease-job-slots)"
echo "Queue:   node ${SRC_DIR}/src/queue-watch-main.ts --dry-run   (the weekly check by hand; posts nothing)"
echo "Pause:   touch ~/.config/homelab-ci/jit-dispatcher.drain   (starts no new runner; remove to resume)"
echo "Next:    enrol a repo and retire its standing runner: docs/runbooks/jit-dispatcher.md"
