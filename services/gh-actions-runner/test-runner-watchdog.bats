#!/usr/bin/env bats
# Tests for runner-watchdog.sh run as a process, with gh, journalctl,
# systemctl, pgrep and sudo stubbed on PATH. Nothing reaches a real unit.
# The journal-format cases that need real runner journals stay in
# test-runner-watchdog.sh, which runs on homelab.
# Run: bats services/gh-actions-runner/test-runner-watchdog.bats

SCRIPT="$BATS_TEST_DIRNAME/runner-watchdog.sh"
UNIT=actions.runner.deanjstone-argus.homelab.service

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$HOME/actions-runner" "$STUBS"
    printf '{"gitHubUrl":"https://github.com/deanjstone/argus","agentName":"homelab"}' \
        > "$HOME/actions-runner/.runner"

    # A run queued well past the threshold: the watchdog's GitHub side trips.
    printf '#!/bin/sh\necho %s\n' "$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" > "$STUBS/gh"
    printf '#!/bin/sh\nexit 0\n' > "$STUBS/systemctl"
    printf '#!/bin/sh\necho "$@" >> "%s/sudo.log"\n' "$STUBS" > "$STUBS/sudo"

    # journalctl prints journal-<n> on its n-th call, falling back to the last
    # one written, so a test can change what the journal says between reads.
    cat > "$STUBS/journalctl" <<EOF
#!/bin/sh
n=\$(( \$(cat "$STUBS/journal.calls" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "$STUBS/journal.calls"
while [ "\$n" -gt 1 ] && [ ! -f "$STUBS/journal-\$n" ]; do n=\$((n - 1)); done
cat "$STUBS/journal-\$n"
EOF

    # pgrep finds a Runner.Worker from the n-th call on, if worker.from is set.
    cat > "$STUBS/pgrep" <<EOF
#!/bin/sh
n=\$(( \$(cat "$STUBS/pgrep.calls" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "$STUBS/pgrep.calls"
[ -f "$STUBS/worker.from" ] && [ "\$n" -ge "\$(cat "$STUBS/worker.from")" ]
EOF
    chmod +x "$STUBS"/*

    echo "Job Build (vault-agent) completed with result: Succeeded" > "$STUBS/journal-1"

    export RUNNER_WATCHDOG_STATE="$BATS_TEST_TMPDIR/state"
    export RUNNER_WATCHDOG_RECHECK_SEC=0
}

run_watchdog() {
    PATH="$STUBS:$PATH" run bash "$SCRIPT"
}

restarted() {
    grep -q "systemctl restart ${UNIT}" "$STUBS/sudo.log" 2>/dev/null
}

# A bare `! cmd` never fails a bats test, so the negation lives in a function.
not_restarted() {
    ! restarted
}

@test "idle on both reads -> restarts the unit" {
    run_watchdog
    [ "$status" -eq 0 ]
    restarted
}

@test "a job starts between the idle sample and the restart -> no restart (#188)" {
    echo "Running job: Build (mail)" > "$STUBS/journal-2"
    run_watchdog
    [ "$status" -eq 0 ]
    not_restarted
    [[ "$output" == *"picked up a job"* ]]
}

@test "a Runner.Worker appears before the restart, journal still says idle -> no restart" {
    echo 2 > "$STUBS/worker.from"
    run_watchdog
    [ "$status" -eq 0 ]
    not_restarted
    [[ "$output" == *"picked up a job"* ]]
}

@test "a live Runner.Worker means mid-job, whatever the journal says" {
    echo 1 > "$STUBS/worker.from"
    run_watchdog
    [ "$status" -eq 0 ]
    not_restarted
    [[ "$output" == *"mid-job"* ]]
}

@test "a skipped restart is not recorded, so the cooldown does not start" {
    echo "Running job: Build (mail)" > "$STUBS/journal-2"
    run_watchdog
    [ "$status" -eq 0 ]
    run grep -q "$UNIT" "$RUNNER_WATCHDOG_STATE"
    [ "$status" -ne 0 ]
}

@test "dry run never re-checks or restarts" {
    RUNNER_WATCHDOG_DRY_RUN=1 run_watchdog
    [ "$status" -eq 0 ]
    not_restarted
    [[ "$output" == *"would restart"* ]]
}

# Writes a _diag/Runner_*.log from a fixture, with its timestamps set to the
# given number of seconds ago: diag_log <fixture> <name> <ack-ago> [start-ago]
diag_log() {
    local now stamp
    now=$(date -u +%s)
    stamp() { date -u -d "@$(( now - $1 ))" '+%Y-%m-%d %H:%M:%SZ'; }
    mkdir -p "$HOME/actions-runner/_diag"
    sed -e "s/@PREV@/$(stamp 600)/g" -e "s/@ACK@/$(stamp "$3")/g" \
        -e "s/@START@/$(stamp "${4:-0}")/g" \
        "$BATS_TEST_DIRNAME/fixtures/$1" > "$HOME/actions-runner/_diag/$2"
}

@test "a job acknowledged but not yet started -> no restart (#244)" {
    diag_log diag-ack-pending.txt Runner_20261016-105403-utc.log 30
    run_watchdog
    [ "$status" -eq 0 ]
    not_restarted
    [[ "$output" == *"acknowledged a job 3"*"s ago"* ]]
}

@test "an acknowledgement older than the grace period no longer protects a wedge" {
    diag_log diag-ack-pending.txt Runner_20261016-105403-utc.log 1200
    run_watchdog
    [ "$status" -eq 0 ]
    restarted
}

@test "an acknowledgement followed by its job start is not pending" {
    diag_log diag-ack-started.txt Runner_20261016-105403-utc.log 40 35
    run_watchdog
    [ "$status" -eq 0 ]
    restarted
}

@test "only the newest diag log counts: a pending ack before a restart is gone" {
    diag_log diag-ack-pending.txt Runner_20261016-105403-utc.log 60
    diag_log diag-ack-started.txt Runner_20261017-031416-utc.log 40 35
    run_watchdog
    [ "$status" -eq 0 ]
    restarted
}

@test "an ack that lands between the idle sample and the restart -> no restart" {
    # The first read sees a finished job; the ack is written before the re-check.
    diag_log diag-ack-started.txt Runner_20261016-105403-utc.log 400 390
    cat > "$STUBS/sleep" <<STUB
#!/bin/sh
cp "$BATS_TEST_TMPDIR/pending.log" "$HOME/actions-runner/_diag/Runner_20261016-105403-utc.log"
STUB
    chmod +x "$STUBS/sleep"
    diag_log diag-ack-pending.txt pending.tmp 5
    mv "$HOME/actions-runner/_diag/pending.tmp" "$BATS_TEST_TMPDIR/pending.log"
    RUNNER_WATCHDOG_RECHECK_SEC=1 run_watchdog
    [ "$status" -eq 0 ]
    not_restarted
    [[ "$output" == *"picked up a job"* ]]
}

@test "the ack check costs no REST calls: one gh call per repo, as before" {
    diag_log diag-ack-pending.txt Runner_20261016-105403-utc.log 30
    printf '#!/bin/sh\necho x >> "%s/gh.calls"\necho %s\n' "$STUBS" \
        "$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" > "$STUBS/gh"
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"acknowledged a job"* ]]
    [ "$(wc -l < "$STUBS/gh.calls")" -eq 1 ]
}

@test "the unit loads the optional tailnet host override the board link reads" {
    grep -qxF 'EnvironmentFile=-%h/.config/homelab-ci/links.env' "$BATS_TEST_DIRNAME/runner-watchdog.service"
}
