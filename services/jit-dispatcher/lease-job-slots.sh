#!/usr/bin/env bash
# Set the box-wide CI job-slot count from who holds the two orchestrator leases (an earlier issue, replacing the
# "laptop is online" rule of an earlier issue). Run every two minutes by lease-job-slots.timer; safe to run by hand.
#
# Why. The JIT dispatcher and job-slot.sh both read ~/.config/homelab-ci/job-slots on every start
# decision. One slot keeps this box inside its memory. While WSL2 holds both
# the `direction` and the `afk` lease, the orchestrator loops run there and this box carries CI only, so
# two jobs fit. When this box holds either lease (a failover) it runs the loops too, and two CI jobs on top
# of that saturate it: the count goes back to one.
#
# What it does. It reads loop-state's `leases` table read-only (`sqlite3 -readonly`, no token, no
# lease_*/slot_*/tick_gate/owner_turn call). A role is held by WSL2 when the holder `thread_id` is the
# lease's `primary_thread_id` and `primary_host` is `wsl2`: a failover changes the holder and never the
# primary, and a reclaim makes the new WSL2 thread the primary again. The count is 2 only when both roles
# are held by WSL2; every other case is 1. It writes the file through a temp file and a rename, only when
# the number changes, and logs each change to the journal.
#
# Fail safe. Anything it cannot read (no db, not a database, no leases table or columns, a lease missing,
# no primary host recorded, sqlite3 missing or hung) is "WSL2 is not known to hold both", so the answer is
# 1. The run still exits 0: writing 1 was its job. The reason goes to stderr, which is the journal. A lease
# whose WSL2 holder has gone quiet is not "stale" to this script: loop-state fails it over to the homelab
# after two missed ticks, and the next run here sees the new holder.
#
# Lowering the count never stops a running job. A job holding a slot keeps it; the dispatcher just starts
# nothing new until the held slots fit under the new count.
#
#   bash services/jit-dispatcher/lease-job-slots.sh
#
# Settings (environment, all optional):
#   JOB_SLOTS_FILE           the file to write (default ~/.config/homelab-ci/job-slots), as job-slot.sh reads it
#   LOOP_STATE_DB            loop-state's db (default ~/.argus/backlog-loop/loop.db, the server's own default)
#   JOB_SLOTS_WSL2_LEASES    the count while WSL2 holds both leases (default 2)
#   JOB_SLOTS_OTHERWISE      the count otherwise, and on any error (default 1)
#   SQLITE3_BIN              the sqlite3 CLI (default sqlite3)
#   LEASE_READ_TIMEOUT_SEC   give up on the db read after this long (default 10)
set -euo pipefail

SLOTS_FILE="${JOB_SLOTS_FILE:-${HOME}/.config/homelab-ci/job-slots}"
LOOP_DB="${LOOP_STATE_DB:-${HOME}/.argus/backlog-loop/loop.db}"
SLOTS_WSL2="${JOB_SLOTS_WSL2_LEASES:-2}"
SLOTS_OTHERWISE="${JOB_SLOTS_OTHERWISE:-1}"
SQLITE3="${SQLITE3_BIN:-sqlite3}"
READ_TIMEOUT="${LEASE_READ_TIMEOUT_SEC:-10}"

say()  { echo "lease-job-slots: $*"; }
warn() { echo "lease-job-slots: $*" >&2; }
fail() { warn "$*"; exit 1; }

# A bad setting is the operator's mistake, not a lease problem: refuse before reading or writing anything.
for setting in "${SLOTS_WSL2}" "${SLOTS_OTHERWISE}" "${READ_TIMEOUT}"; do
  [[ "${setting}" =~ ^[1-9][0-9]*$ ]] || fail "'${setting}' is not a positive integer (JOB_SLOTS_WSL2_LEASES, JOB_SLOTS_OTHERWISE, LEASE_READ_TIMEOUT_SEC)"
done

# Sets `target` and `reason`. Never fails: every path that cannot say "WSL2 holds both" ends at the other count.
decide() {
  target="${SLOTS_OTHERWISE}"
  local rows
  if ! rows="$(timeout "${READ_TIMEOUT}" "${SQLITE3}" -readonly -batch -separator '|' "${LOOP_DB}" \
      "SELECT role, thread_id, COALESCE(primary_thread_id, ''), COALESCE(primary_host, '') FROM leases WHERE role IN ('afk', 'direction') ORDER BY role;" 2> /dev/null)"; then
    reason="could not read the leases from ${LOOP_DB}, so WSL2 is not known to hold both"
    return 0
  fi

  local role holder primary host seen="" not_wsl2=""
  while IFS='|' read -r role holder primary host; do
    [[ -n "${role}" ]] || continue
    seen+=" ${role}"
    if [[ -z "${primary}" || "${holder}" != "${primary}" ]]; then
      not_wsl2+="${not_wsl2:+, }${role} is held by a standby, not its primary"
    elif [[ "${host}" != "wsl2" ]]; then
      not_wsl2+="${not_wsl2:+, }${role} primary host is '${host:-unrecorded}', not wsl2"
    fi
  done <<< "${rows}"

  local needed
  for needed in afk direction; do
    [[ " ${seen} " == *" ${needed} "* ]] || not_wsl2+="${not_wsl2:+, }the ${needed} lease is missing"
  done

  if [[ -n "${not_wsl2}" ]]; then
    reason="${not_wsl2}"
  else
    target="${SLOTS_WSL2}"
    reason="WSL2 holds both the direction and afk leases"
  fi
}

target="" reason=""
decide
case "${reason}" in
  *"is not known to hold both") warn "${reason}" ;;
esac

current=""
[[ -r "${SLOTS_FILE}" ]] && current="$(tr -dc '0-9' < "${SLOTS_FILE}")"
if [[ "${current}" == "${target}" ]]; then
  exit 0
fi

# The temp file lives beside the target so the rename never crosses a filesystem, and is removed if the
# write or the rename fails: no half-written number is ever readable at ${SLOTS_FILE}.
mkdir -p "$(dirname "${SLOTS_FILE}")"
tmp="$(mktemp "${SLOTS_FILE}.XXXXXX")"
trap 'rm -f -- "${tmp}"' EXIT
echo "${target}" > "${tmp}"
chmod 644 "${tmp}"
mv -f "${tmp}" "${SLOTS_FILE}"
say "${current:-none} -> ${target} (${reason})"
