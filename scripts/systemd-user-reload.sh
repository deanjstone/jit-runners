#!/usr/bin/env bash
# Sourced by the installers that link systemd user units into this checkout.
#
#   source "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/systemd-user-reload.sh"
#
# Such a unit is a symlink into the checkout, so a promotion changes its content with the link
# already correct: "link unchanged" is not "unit unchanged". systemd then holds the old loaded
# copy (NeedDaemonReload=yes), and an enabled timer keeps its old calendar until it is restarted
# (a timer kept its old calendar after its OnCalendar was changed).
#
#   reload_user_units <relinked 0|1> <unit>...
#       Runs `systemctl --user daemon-reload` when a link was rewritten or any unit is stale.
#       Returns 0 when it reloaded and 1 when nothing changed. Leaves the stale units in
#       STALE_USER_UNITS, read before the reload.
#   unit_is_stale <unit>
#       True when that unit was in STALE_USER_UNITS: restart it if it is a timer already running,
#       because only a restart makes a running timer re-read its calendar.
#   stale_user_units <unit>...
#       Prints each unit systemd reports as needing a reload.
#
# The installers that copy their units cannot lean on NeedDaemonReload:
# a cp always bumps the mtime, so every install would then restart every timer. They compare
# content instead. Their `enable --now` does nothing to a timer that is already running, so a
# changed OnCalendar / OnUnitActiveSec keeps the old schedule until the timer is restarted.
#
#   copy_user_unit <source file> <dest dir>
#       Copies the unit only when the installed copy is missing or differs (cmp -s), and
#       records its name in COPIED_USER_UNITS. Always returns 0, so `set -e` callers survive.
#   unit_was_copied <unit>
#       True when copy_user_unit copied that unit in this run.
#   restart_copied_timer <timer>
#       Restarts the timer when its own file was copied and it is running, so it re-reads its
#       schedule; call it after `systemctl --user daemon-reload`. Returns 0 when it restarted,
#       1 otherwise (use it in an `if`). A stopped timer stays stopped: a restart would start it.

STALE_USER_UNITS=()
COPIED_USER_UNITS=()

stale_user_units() {
  local unit
  for unit in "$@"; do
    if [[ "$(systemctl --user show -p NeedDaemonReload --value "${unit}" 2>/dev/null || true)" == yes ]]; then
      echo "${unit}"
    fi
  done
}

reload_user_units() {
  local relinked="$1" unit
  shift
  STALE_USER_UNITS=()
  while IFS= read -r unit; do
    STALE_USER_UNITS+=("${unit}")
  done < <(stale_user_units "$@")
  if (( relinked )) || (( ${#STALE_USER_UNITS[@]} > 0 )); then
    systemctl --user daemon-reload
    return 0
  fi
  return 1
}

unit_is_stale() {
  local unit
  for unit in "${STALE_USER_UNITS[@]}"; do
    [[ "${unit}" == "$1" ]] && return 0
  done
  return 1
}

copy_user_unit() {
  local src="$1" dest_dir="$2" unit
  unit="$(basename "${src}")"
  if [[ -f "${dest_dir}/${unit}" ]] && cmp -s "${src}" "${dest_dir}/${unit}"; then
    return 0
  fi
  cp "${src}" "${dest_dir}/"
  COPIED_USER_UNITS+=("${unit}")
}

unit_was_copied() {
  local unit
  for unit in "${COPIED_USER_UNITS[@]}"; do
    [[ "${unit}" == "$1" ]] && return 0
  done
  return 1
}

restart_copied_timer() {
  if unit_was_copied "$1" && systemctl --user is-active --quiet "$1"; then
    systemctl --user restart "$1"
    return 0
  fi
  return 1
}
