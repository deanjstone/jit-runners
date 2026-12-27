#!/usr/bin/env bats
# runner-watchdog.sh's cover for the JIT dispatcher (an earlier issue, ADR-008: "a dispatcher outage would
# stop all CI, so the watchdog's two-sided check has to cover it"), run as a process with gh,
# systemctl, sudo and jq stubbed or fake-homed. Nothing reaches a real unit.
# Run: bats services/gh-actions-runner/test-runner-watchdog-jit.bats

SCRIPT="$BATS_TEST_DIRNAME/runner-watchdog.sh"
UNIT=jit-dispatcher.service

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$HOME/.config/homelab-ci" "$HOME/.cache/jit-dispatcher" "$STUBS"
    ENROLMENT="$HOME/.config/homelab-ci/jit-dispatcher.json"
    DRAIN="$HOME/.config/homelab-ci/jit-dispatcher.drain"
    HEARTBEAT="$HOME/.cache/jit-dispatcher/heartbeat.json"
    echo '{"repos":[{"repo":"deanjstone/a-app"},{"repo":"deanjstone/l-app","weight":2}]}' > "$ENROLMENT"

    # gh: a runs call prints $STUBS/runs-<name>, a jobs call $STUBS/jobs-<run id>, with the call's --jq run through
    # the real jq, so the filter the script ships is the one under test. A file holding `fail` fails the call.
    # Defaults: nothing queued, and a run with no jobs file has one queued homelab job.
    echo '{"workflow_runs":[]}' > "$STUBS/no-runs"
    echo '{"jobs":[{"status":"queued","labels":["self-hosted","homelab","Linux","X64"]}]}' > "$STUBS/eligible-jobs"
    cat > "$STUBS/gh" <<STUB
#!/usr/bin/env bash
[ "\$1" = api ] || exit 0
args=("\$@")
jq_expr=""
for i in "\${!args[@]}"; do [ "\${args[\$i]}" = --jq ] && jq_expr="\${args[\$((i+1))]}"; done
path="\$2"
if [[ "\$path" == */actions/runs/*/jobs* ]]; then
    id="\${path#*/actions/runs/}"; file="$STUBS/jobs-\${id%%/*}"
    [ -f "\$file" ] || file="$STUBS/eligible-jobs"
else
    name="\${path#repos/*/}"; file="$STUBS/runs-\${name%%/*}"
    [ -f "\$file" ] || file="$STUBS/no-runs"
fi
[ "\$(cat "\$file")" = fail ] && exit 1
if [ -n "\$jq_expr" ]; then jq -r "\$jq_expr" "\$file"; else cat "\$file"; fi
STUB
    # systemctl: enabled and the active state come from files, so a test sets the box's view.
    cat > "$STUBS/systemctl" <<STUB
#!/usr/bin/env bash
verb="\$1"; shift
[ "\${1:-}" = --quiet ] && shift
case "\$verb" in
    is-enabled) [ -f "$STUBS/unit.enabled" ] ;;
    is-active) cat "$STUBS/unit.state"; [ "\$(cat "$STUBS/unit.state")" = active ] ;;
    *) exit 0 ;;
esac
STUB
    printf '#!/bin/sh\necho "$@" >> "%s/sudo.log"\n' "$STUBS" > "$STUBS/sudo"
    chmod +x "$STUBS"/*
    touch "$STUBS/unit.enabled"
    echo active > "$STUBS/unit.state"
    : > "$STUBS/sudo.log"

    queued_run a-app 1 30
    beat 5

    printf '#!/bin/sh\necho "$@" >> "%s/curl.log"\n' "$STUBS" > "$STUBS/curl"
    chmod +x "$STUBS/curl"
    : > "$STUBS/curl.log"
    echo device-token-value > "$HOME/board-token"

    export RUNNER_WATCHDOG_STATE="$BATS_TEST_TMPDIR/state"
    export RUNNER_WATCHDOG_RECHECK_SEC=0
    export RUNNER_WATCHDOG_BOARD_TOKEN_FILE="$HOME/board-token"
    export RUNNER_WATCHDOG_BOARD_URL=https://board.test
    export RUNNER_WATCHDOG_RATE_ALERT_STATE="$BATS_TEST_TMPDIR/rate-alert"
}

# A heartbeat that says the dispatcher is holding back its polls for GitHub's rate limit, as in an earlier issue.
rate_limited_beat() {
    echo '{"state":"idle","waiting":"GitHub rate limit reserve: 59 of 60 left, polling resumes at 2026-11-30T21:48:53.000Z"}' > "$HEARTBEAT"
}

# A heartbeat last written this many seconds ago.
beat() {
    echo '{"state":"running","waiting":"no free slot (0 of 2 free, job needs 1)"}' > "$HEARTBEAT"
    touch -d "$1 seconds ago" "$HEARTBEAT"
}

run_watchdog() {
    PATH="$STUBS:$PATH" run bash "$SCRIPT"
}

# A run $2 queued $3 minutes ago in repo $1. Its jobs are a queued homelab job unless jobs_of or no_queued_jobs says otherwise.
queued_run() {
    local file="$STUBS/runs-$1" stamp
    stamp=$(date -u -d "$3 minutes ago" +%Y-%m-%dT%H:%M:%SZ)
    [ -f "$file" ] || echo '{"workflow_runs":[]}' > "$file"
    jq -c --argjson id "$2" --arg at "$stamp" '.workflow_runs += [{id:$id, name:"Lint", created_at:$at}]' "$file" > "$file.tmp"
    mv "$file.tmp" "$file"
}

# The jobs of run $1, with queued jobs carrying the labels $2 (a JSON list).
jobs_of() {
    printf '{"jobs":[{"status":"queued","labels":%s},{"status":"completed","labels":["self-hosted","homelab"]}]}\n' "$2" > "$STUBS/jobs-$1"
}

# Run $1 has no queued job at all: the ghost shape, a run GitHub holds with its jobs already finished or never listed.
no_queued_jobs() {
    echo '{"jobs":[{"status":"completed","labels":["self-hosted","homelab"]}]}' > "$STUBS/jobs-$1"
}

did() { grep -q "$1" "$STUBS/sudo.log"; }
# A bare `! cmd` never fails a bats test, so the negation lives in a function.
did_not() { ! did "$1"; }

@test "a stale heartbeat with work queued restarts the dispatcher" {
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    did "systemctl restart $UNIT"
}

@test "a missing heartbeat with work queued restarts the dispatcher" {
    rm "$HEARTBEAT"
    run_watchdog
    [ "$status" -eq 0 ]
    did "systemctl restart $UNIT"
}

@test "a fresh heartbeat with work queued leaves it alone and says what it is waiting for" {
    run_watchdog
    [ "$status" -eq 0 ]
    did_not "restart"
    [[ "$output" == *"alive"* ]]
    [[ "$output" == *"no free slot"* ]]
}

@test "a stale heartbeat with nothing queued is not acted on: the GitHub side must agree" {
    beat 900
    rm "$STUBS/runs-a-app"
    run_watchdog
    [ "$status" -eq 0 ]
    did_not "restart"
}

@test "a failed unit with work queued is reset and started" {
    echo failed > "$STUBS/unit.state"
    run_watchdog
    [ "$status" -eq 0 ]
    did "systemctl reset-failed $UNIT"
    did "systemctl start $UNIT"
}

@test "a stopped unit with work queued is started: only the drain file pauses it" {
    echo inactive > "$STUBS/unit.state"
    run_watchdog
    [ "$status" -eq 0 ]
    did "systemctl start $UNIT"
}

@test "a unit that is not enabled is none of the watchdog's business" {
    rm "$STUBS/unit.enabled"
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    [ ! -s "$STUBS/sudo.log" ]
}

@test "the drain file is the owner's pause: nothing is restarted or started" {
    touch "$DRAIN"
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    [ ! -s "$STUBS/sudo.log" ]
    [[ "$output" == *"drain"* ]]
}

@test "a restart inside the cooldown is not repeated" {
    beat 900
    run_watchdog
    : > "$STUBS/sudo.log"
    run_watchdog
    [ "$status" -eq 0 ]
    [ ! -s "$STUBS/sudo.log" ]
    [[ "$output" == *"cooldown"* ]]
}

@test "dry run reports what it would do and does nothing" {
    beat 900
    RUNNER_WATCHDOG_DRY_RUN=1 PATH="$STUBS:$PATH" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -s "$STUBS/sudo.log" ]
    [[ "$output" == *"would restart"* ]]
}

@test "a heartbeat written between the sample and the restart cancels it" {
    beat 900
    cat > "$STUBS/sleep" <<STUB
#!/bin/sh
touch "$HEARTBEAT"
STUB
    chmod +x "$STUBS/sleep"
    RUNNER_WATCHDOG_RECHECK_SEC=1 PATH="$STUBS:$PATH" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    did_not "restart"
    [[ "$output" == *"ticked since"* ]]
}

@test "it still watches the dispatcher when no standing runner is left" {
    beat 900
    [ ! -e "$HOME/actions-runner" ]
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to watch"* ]]
    did "systemctl restart $UNIT"
}

@test "a repo whose queue cannot be read is skipped, never read as an empty queue" {
    echo fail > "$STUBS/runs-a-app"
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not read queued runs"* ]]
    did_not "restart"
}

@test "an enrolment that lists no repos means nothing to watch" {
    echo '{"repos":[]}' > "$ENROLMENT"
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    did_not "restart"
}

@test "an enrolment that does not parse is reported, not restarted over" {
    echo '{nope' > "$ENROLMENT"
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"cannot read"* ]]
    did_not "restart"
}

@test "work queued in the second repo trips the check, not just the first" {
    rm "$STUBS/runs-a-app"
    queued_run l-app 2 30
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    did "systemctl restart $UNIT"
}

@test "a run queued for less than the threshold is not a stall" {
    rm "$STUBS/runs-a-app"
    queued_run a-app 1 2
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    did_not "restart"
}

@test "a dispatcher waiting on the GitHub rate limit with a run queued is flagged, not called the box being full" {
    rate_limited_beat
    run_watchdog
    [ "$status" -eq 0 ]
    did_not "restart"
    [[ "$output" == *"WARN"* ]]
    [[ "$output" == *"59 of 60 left"* ]]
    [[ "$output" != *"the box being full"* ]]
}

@test "a rate-limit wait is posted to the notice board once per interval" {
    rate_limited_beat
    run_watchdog
    grep -q "board_post" "$STUBS/curl.log"
    run_watchdog
    [ "$(grep -c board_post "$STUBS/curl.log")" -eq 1 ]
}

@test "a rate-limit wait with nothing queued is not flagged" {
    rate_limited_beat
    rm "$STUBS/runs-a-app"
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" != *"WARN"* ]]
    [ ! -s "$STUBS/curl.log" ]
}

@test "a ghost run with no queued homelab job does not pin the queue signal" {
    rm "$STUBS/runs-a-app"
    queued_run a-app 9 40
    no_queued_jobs 9
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    did_not "restart"
    [[ "$output" != *"has had a run queued"* ]]
}

@test "a queued run on other runners' labels is not the box's wait" {
    rm "$STUBS/runs-a-app"
    queued_run a-app 9 40
    jobs_of 9 '["self-hosted","gpu"]'
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    did_not "restart"
    [[ "$output" != *"has had a run queued"* ]]
}

@test "the oldest run holding a queued homelab job trips the check, past a ghost, and is named" {
    rm "$STUBS/runs-a-app"
    queued_run a-app 9 40
    no_queued_jobs 9
    queued_run a-app 2 30
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    did "systemctl restart $UNIT"
    [[ "$output" == *"has had a run queued"* ]]
    [[ "$output" == *"a-app run 2 (Lint)"* ]]
}

@test "a run whose jobs cannot be read is a warning, not an empty queue" {
    rm "$STUBS/runs-a-app"
    queued_run a-app 9 40
    echo fail > "$STUBS/jobs-9"
    beat 900
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"could not read queued runs or their jobs"* ]]
    did_not "restart"
}

@test "a rate-limit wait in a dry run is logged and posts nothing" {
    rate_limited_beat
    RUNNER_WATCHDOG_DRY_RUN=1 run_watchdog
    [[ "$output" == *"would post to the notice board"* ]]
    [ ! -s "$STUBS/curl.log" ]
}
