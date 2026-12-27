#!/usr/bin/env bash
# Install the runner housekeeping timers as systemd user units:
#
#   runner-watchdog.{service,timer}    clears a wedged runner listener (argus#403)
#   runner-node-guard.{service,timer}  repairs flattened npm shims and the fnm PATH (#73)
#   runner-prune.{service,timer}       removes what runner upgrades and jobs leave behind (#158)
#   runner-git-config-prune.{service,timer}
#                                      dedupes the safe.directory lines checkout appends (#138)
#
# Unlike install.sh, this needs no registration token and no sudo, so phase 10
# runs it on a rebuild. Run by hand as runner:
#
#   bash ~/repos/jit-runners/services/gh-actions-runner/install-user-units.sh
#
# Each unit is a symlink from ~/.config/systemd/user/ into this checkout, so a
# pull updates its file without re-running anything. systemd only reads the new
# content on a daemon-reload, and a running timer only re-reads its calendar
# when restarted, so a unit whose content changed under a correct link is
# reloaded and its enabled timer restarted. Idempotent: a correct
# link and unchanged units are left alone, so a re-run makes no changes.
# A dangling, wrong or copied unit is replaced by the link and its timer
# re-enabled.
set -euo pipefail

# A manual install or deploy ships only what the deploy branch holds.
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/require-deploy-checkout.sh"

SRC_DIR="$(cd "$(dirname "$0")" && pwd -P)"
source "$(cd "${SRC_DIR}/../.." && pwd)/scripts/systemd-user-reload.sh"
UNIT_DEST="${HOME}/.config/systemd/user"
UNITS=(runner-watchdog.service runner-watchdog.timer runner-node-guard.service runner-node-guard.timer runner-prune.service runner-prune.timer runner-git-config-prune.service runner-git-config-prune.timer)
TIMERS=(runner-watchdog.timer runner-node-guard.timer runner-prune.timer runner-git-config-prune.timer)

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }

step "[1/3] Linking units into ${UNIT_DEST}"
mkdir -p "${UNIT_DEST}"
declare -A repaired=()
for unit in "${UNITS[@]}"; do
  target="${SRC_DIR}/${unit}"
  link="${UNIT_DEST}/${unit}"
  if [[ -L "${link}" && "$(readlink "${link}")" == "${target}" ]]; then
    ok "${unit} already linked"
    continue
  fi
  ln -sfn "${target}" "${link}"
  repaired["${unit}"]=1
  ok "${unit} → ${target}"
done
if reload_user_units "${#repaired[@]}" "${UNITS[@]}"; then
  ok "daemon reloaded"
fi

step "[2/3] Enabling timers"
for timer in "${TIMERS[@]}"; do
  if [[ ! -v "repaired[${timer}]" ]] && systemctl --user is-enabled --quiet "${timer}"; then
    if unit_is_stale "${timer}"; then
      systemctl --user restart "${timer}"
      ok "${timer} restarted onto its changed unit"
    else
      ok "${timer} already enabled"
    fi
    continue
  fi
  # A repaired link can leave a timers.target.wants entry pointing at the old
  # target, so drop it before enabling. Not `reenable`: it disables first, and
  # disabling a linked unit deletes the unit's own link — which left
  # runner-node-guard.timer unlinked on its first install.
  rm -f "${UNIT_DEST}/timers.target.wants/${timer}"
  systemctl --user enable "${timer}"
  if unit_is_stale "${timer}"; then
    # `start` leaves a timer that is already running on its old calendar.
    systemctl --user restart "${timer}"
  else
    systemctl --user start "${timer}"
  fi
  ok "${timer} enabled and started"
done

step "[3/3] Verifying links resolve"
broken=0
for unit in "${UNITS[@]}"; do
  if [[ "$(readlink -f "${UNIT_DEST}/${unit}")" != "${SRC_DIR}/${unit}" || ! -f "${SRC_DIR}/${unit}" ]]; then
    echo "  ✗ ${UNIT_DEST}/${unit} does not resolve to ${SRC_DIR}/${unit}" >&2
    broken=1
  fi
done
(( broken == 0 )) || exit 1
ok "every unit resolves into ${SRC_DIR}"

echo
echo "Timers: systemctl --user list-timers 'runner-*'"
echo "Logs:   journalctl --user -u runner-watchdog.service -u runner-node-guard.service -n 50"
