#!/usr/bin/env bash
# Tests for runner-watchdog.sh. Run on homelab, where the runner units and
# their journals exist — the idle predicate reads real journal output, which is
# the point: a fake would test the regex, not the log format it has to survive.
#
#   bash ~/repos/jit-runners/services/gh-actions-runner/test-runner-watchdog.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
pass=0; fail=0

ok()   { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
notok(){ printf '  FAIL %s\n    %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
check(){ if [[ "$2" == "$3" ]]; then ok "$1"; else notok "$1" "expected '$3', got '$2'"; fi; }

# Exported before the source below, because the script resolves STATE_FILE
# from it exactly once at load time.
RUNNER_WATCHDOG_STATE="$(mktemp)"
export RUNNER_WATCHDOG_STATE
# shellcheck source=runner-watchdog.sh
source "${SCRIPT_DIR}/runner-watchdog.sh"
# The sourced script sets -e for this shell too; the assertions below rely on
# non-zero returns being data, not fatal.
set +e

echo "unit_is_idle — against real journals"

# A unit whose last job line is a completion is idle.
fake_journalctl_idle() { echo "Sep 13 14:57:37 homelab runsvc.sh[1]: Job Release completed with result: Succeeded"; }
fake_journalctl_busy() { echo "Sep 13 14:52:41 homelab runsvc.sh[1]: Running job: Release"; }
fake_journalctl_empty(){ :; }

journalctl() { "$FAKE_JOURNAL"; }
export -f journalctl 2>/dev/null || true

FAKE_JOURNAL=fake_journalctl_idle
if unit_is_idle dummy; then
    check "last line is a completion -> idle" idle idle
else
    notok "last line is a completion -> idle" "returned busy"
fi

FAKE_JOURNAL=fake_journalctl_busy
if unit_is_idle dummy; then
    notok "last line is 'Running job' -> busy" "returned idle"
else
    check "last line is 'Running job' -> busy" busy busy
fi

FAKE_JOURNAL=fake_journalctl_empty
if unit_is_idle dummy; then
    check "no job lines at all -> idle" idle idle
else
    notok "no job lines at all -> idle" "returned busy"
fi

# Ordering matters, not mere presence: a completion followed by a new job start
# is busy. This is the case that a naive `grep -q 'Running job'` gets wrong.
fake_journalctl_seq() {
    echo "Job Build completed with result: Succeeded"
    echo "Running job: Release"
}
FAKE_JOURNAL=fake_journalctl_seq
if unit_is_idle dummy; then
    notok "completion then a new start -> busy" "returned idle"
else
    check "completion then a new start -> busy" busy busy
fi

fake_journalctl_seq2() {
    echo "Running job: Release"
    echo "Job Release completed with result: Succeeded"
}
FAKE_JOURNAL=fake_journalctl_seq2
if unit_is_idle dummy; then
    check "start then its completion -> idle" idle idle
else
    notok "start then its completion -> idle" "returned busy"
fi

echo "unit_is_idle — a phantom job (worker died at spawn, ADR-008)"

OLD=$(( $(date -u +%s) - 3600 )); NEW=$(( $(date -u +%s) - 10 ))
fake_journal_old_start() { echo "${OLD}.000000 homelab runsvc.sh[1]: 2026-10-08 19:28:46Z: Running job: Bats tests"; }
fake_journal_new_start() { echo "${NEW}.000000 homelab runsvc.sh[1]: 2026-10-08 19:28:46Z: Running job: Bats tests"; }
runner_has_worker() { [[ "$FAKE_WORKER" == yes ]]; }

FAKE_JOURNAL=fake_journal_old_start; FAKE_WORKER=no
if unit_is_idle dummy /home/runner/actions-runner-x; then
    check "old 'Running job' and no worker -> idle (phantom)" idle idle
else
    notok "old 'Running job' and no worker -> idle (phantom)" "returned busy"
fi

FAKE_WORKER=yes
if unit_is_idle dummy /home/runner/actions-runner-x; then
    notok "old 'Running job' with a live worker -> busy" "returned idle"
else
    check "old 'Running job' with a live worker -> busy" busy busy
fi

FAKE_JOURNAL=fake_journal_new_start; FAKE_WORKER=no
if unit_is_idle dummy /home/runner/actions-runner-x; then
    notok "fresh 'Running job', worker not spawned yet -> busy" "returned idle"
else
    check "fresh 'Running job', worker not spawned yet -> busy" busy busy
fi

FAKE_JOURNAL=fake_journal_old_start; FAKE_WORKER=no
if unit_is_idle dummy; then
    notok "no runner dir given -> trust the journal (busy)" "returned idle"
else
    check "no runner dir given -> trust the journal (busy)" busy busy
fi

unset -f runner_has_worker
# shellcheck source=runner-watchdog.sh
source "${SCRIPT_DIR}/runner-watchdog.sh"
set +e

unset -f journalctl

echo "restart bookkeeping"
record_restart "some.unit.service" 1700000000
check "records a restart timestamp" "$(last_restart_of some.unit.service)" "1700000000"
record_restart "some.unit.service" 1700000900
check "overwrites rather than appending" "$(wc -l < "$RUNNER_WATCHDOG_STATE")" "1"
check "reads back the newest timestamp" "$(last_restart_of some.unit.service)" "1700000900"
check "unknown unit has no timestamp" "$(last_restart_of never.seen.service)" ""

echo "unit name derivation"
for d in "${HOME}"/actions-runner*/; do
    [[ -f "${d}.runner" ]] || continue
    url=$(jq -r '.gitHubUrl' "${d}.runner"); agent=$(jq -r '.agentName' "${d}.runner")
    repo="${url#https://github.com/}"
    unit="actions.runner.${repo//\//-}.${agent}.service"
    if systemctl list-unit-files "$unit" >/dev/null 2>&1 && systemctl cat "$unit" >/dev/null 2>&1; then
        ok "derived a real unit for ${repo} (${agent})"
    else
        notok "derived a real unit for ${repo} (${agent})" "no such unit: ${unit}"
    fi
done

echo "live predicate against every registered runner"
for d in "${HOME}"/actions-runner*/; do
    [[ -f "${d}.runner" ]] || continue
    url=$(jq -r '.gitHubUrl' "${d}.runner"); agent=$(jq -r '.agentName' "${d}.runner")
    repo="${url#https://github.com/}"
    unit="actions.runner.${repo//\//-}.${agent}.service"
    if unit_is_idle "$unit"; then state=idle; else state=busy; fi
    printf '  info %-62s %s\n' "$agent" "$state"
done

echo "main() decision table — stubbed API and box, real logic"

# A scratch HOME so the runner enumeration sees exactly one fake registration
# and main() cannot reach the real units.
STUB_HOME=$(mktemp -d)
mkdir -p "$STUB_HOME/actions-runner/"
printf '{"gitHubUrl":"https://github.com/deanjstone/argus","agentName":"homelab"}' \
    > "$STUB_HOME/actions-runner/.runner"
STUB_UNIT=actions.runner.deanjstone-argus.homelab.service

RESTARTS=$(mktemp)
gh()         { case "$*" in *actions/runs*) printf '%s\n' "$GH_QUEUED";; *) :;; esac; }
journalctl() { printf '%s\n' "$JOURNAL_LINE"; }
# shellcheck disable=SC2032  # the sudo stub below intercepts first, so the
# real systemctl is never reached and the function is always the one called.
systemctl()  { [[ "$1" == "is-active" ]] && return "${UNIT_ACTIVE:-0}"; return 0; }
sudo()       { echo "$*" >> "$RESTARTS"; return 0; }
runner_has_worker() { [[ "${FAKE_WORKER:-no}" == yes ]]; }

# The script resolves STATE_FILE/DRY_RUN/QUEUED_THRESHOLD_SEC from the
# environment ONCE, at source time — correct for a one-shot process, but it
# means a per-call `RUNNER_WATCHDOG_*=...` prefix here would be ignored and the
# previous case's state would leak into the next. Set the script's own
# variables instead.
run_main() {
    STATE_FILE="$STATE" DRY_RUN=0 RECHECK_SEC=0 HOME="$STUB_HOME" main 2>&1
}

STALE=$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
FRESH=$(date -u -d '1 minute ago'   +%Y-%m-%dT%H:%M:%SZ)

# 1. Nothing queued -> no action, whatever the box looks like.
STATE=$(mktemp); : > "$RESTARTS"
GH_QUEUED=""; JOURNAL_LINE="Job X completed with result: Succeeded"
out=$(run_main)
[[ "$out" == *"no wedged runners"* && ! -s "$RESTARTS" ]] \
    && ok "nothing queued -> no restart" || notok "nothing queued -> no restart" "$out"

# 2. Queued but under the threshold -> no action. This is ordinary CI latency.
STATE=$(mktemp); : > "$RESTARTS"
GH_QUEUED="$FRESH"
out=$(run_main)
[[ ! -s "$RESTARTS" ]] \
    && ok "queued under threshold -> no restart" || notok "queued under threshold -> no restart" "$out"

# 3. Queued past the threshold, runner mid-job -> the queue is genuine. THIS is
#    the guard that makes unattended restarting safe.
STATE=$(mktemp); : > "$RESTARTS"
GH_QUEUED="$STALE"; JOURNAL_LINE="Running job: Build"
out=$(run_main)
[[ ! -s "$RESTARTS" && "$out" == *"mid-job"* ]] \
    && ok "stale queue but runner mid-job -> no restart" || notok "stale queue but runner mid-job -> no restart" "$out"

# 4. Queued past the threshold, runner idle -> wedged, restart it.
STATE=$(mktemp); : > "$RESTARTS"
GH_QUEUED="$STALE"; JOURNAL_LINE="Job X completed with result: Succeeded"
out=$(run_main)
[[ "$(cat "$RESTARTS")" == *"systemctl restart ${STUB_UNIT}"* ]] \
    && ok "stale queue and runner idle -> restarts the unit" || notok "stale queue and runner idle -> restarts the unit" "$out"

# 5. Same again within the cooldown -> must not restart twice. Deliberately
#    reuses case 4's $STATE, which is where the cooldown record lives.
: > "$RESTARTS"
out=$(run_main)
[[ ! -s "$RESTARTS" && "$out" == *"cooldown"* ]] \
    && ok "second wedge inside cooldown -> no restart" || notok "second wedge inside cooldown -> no restart" "$out"

# 6. Dry run never touches a service.
STATE=$(mktemp); : > "$RESTARTS"
out=$(STATE_FILE="$STATE" DRY_RUN=1 HOME="$STUB_HOME" main 2>&1)
[[ ! -s "$RESTARTS" && "$out" == *"would restart"* ]] \
    && ok "dry run reports but does not act" || notok "dry run reports but does not act" "$out"

# 7. An inactive unit is a different fault and is left alone.
STATE=$(mktemp); : > "$RESTARTS"
UNIT_ACTIVE=1
out=$(run_main)
[[ ! -s "$RESTARTS" && "$out" == *"not active"* ]] \
    && ok "inactive unit -> left alone" || notok "inactive unit -> left alone" "$out"
UNIT_ACTIVE=0

# 8. An API failure must not read as "nothing queued" — that would silently
#    disable the watchdog for the duration of a GitHub outage.
STATE=$(mktemp); : > "$RESTARTS"
gh() { return 1; }
out=$(run_main)
[[ "$out" == *"could not read queued runs"* ]] \
    && ok "API failure warns instead of assuming an empty queue" || notok "API failure warns instead of assuming an empty queue" "$out"

# 9. A phantom job — "Running job" an hour old, no worker — is a wedge.
gh() { case "$*" in *actions/runs*) printf '%s\n' "$GH_QUEUED";; *) :;; esac; }
STATE=$(mktemp); : > "$RESTARTS"
GH_QUEUED="$STALE"; JOURNAL_LINE="${OLD}.000000 homelab runsvc.sh[1]: Running job: Bats tests"; FAKE_WORKER=no
out=$(run_main)
[[ "$(cat "$RESTARTS")" == *"systemctl restart ${STUB_UNIT}"* ]] \
    && ok "phantom job -> restarts the unit" || notok "phantom job -> restarts the unit" "$out"
FAKE_WORKER=no

unset -f gh journalctl systemctl sudo runner_has_worker
rm -rf "$STUB_HOME" "$RESTARTS"

echo "the script run as a process — set -e live, as systemd runs it"

# Everything above sources the script and then runs with set +e, which is how a
# pipefail exit in last_restart_of() went unseen: the watchdog died silently on
# the first wedged unit with no restart on record (an incident, homelab-sys-admin
# queued 2.6h). Run it for real against stub tools on PATH.
PROC_HOME=$(mktemp -d); STUBS=$(mktemp -d)
mkdir -p "$PROC_HOME/actions-runner-x"
printf '{"gitHubUrl":"https://github.com/deanjstone/x","agentName":"homelab-x"}' > "$PROC_HOME/actions-runner-x/.runner"
STALE_TS=$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
printf '#!/bin/sh\necho %s\n' "$STALE_TS" > "$STUBS/gh"
printf '#!/bin/sh\necho "Job X completed with result: Succeeded"\n' > "$STUBS/journalctl"
printf '#!/bin/sh\nexit 0\n' > "$STUBS/systemctl"
printf '#!/bin/sh\nexit 1\n' > "$STUBS/pgrep"
printf '#!/bin/sh\necho "$@" >> "%s/sudo.log"\n' "$STUBS" > "$STUBS/sudo"
chmod +x "$STUBS"/*
out=$(HOME="$PROC_HOME" PATH="$STUBS:$PATH" RUNNER_WATCHDOG_STATE="$PROC_HOME/state" \
      RUNNER_WATCHDOG_RECHECK_SEC=0 bash "${SCRIPT_DIR}/runner-watchdog.sh" 2>&1); rc=$?
check "a first-ever wedge does not kill the script (exit 0)" "$rc" "0"
[[ "$(cat "$STUBS/sudo.log" 2>/dev/null)" == *"systemctl restart actions.runner.deanjstone-x.homelab-x.service"* ]] \
    && ok "a first-ever wedge is restarted" || notok "a first-ever wedge is restarted" "$out"
rm -rf "$PROC_HOME" "$STUBS"

rm -f "$RUNNER_WATCHDOG_STATE"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
