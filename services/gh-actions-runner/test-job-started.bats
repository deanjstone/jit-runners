#!/usr/bin/env bats
# Tests for job-started.sh: it empties the runner's own TMPDIR before every job,
# then takes the job's slots. A runner runs one job at a time, so a TMPDIR under
# the runner's directory is private to the current job.
# Run: bats services/gh-actions-runner/test-job-started.bats

HOOK="$BATS_TEST_DIRNAME/job-started.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    RUNNER="$HOME/actions-runner-x"
    mkdir -p "$RUNNER/_tmp/old-dir"
    : > "$RUNNER/_tmp/gitleaks.tmp"
    : > "$RUNNER/_tmp/old-dir/file"
    : > "$RUNNER/_tmp/.hidden"
    # No capacity file: the slot step is a no-op here.
    export JOB_SLOTS_FILE="$BATS_TEST_TMPDIR/no-such-file"
    export JOB_SLOT_DIR="$BATS_TEST_TMPDIR/slots"
}

@test "a runner TMPDIR is emptied, but the directory itself is kept" {
    TMPDIR="$RUNNER/_tmp" run bash "$HOOK"
    [ "$status" -eq 0 ]
    [ -d "$RUNNER/_tmp" ]
    [ -z "$(ls -A "$RUNNER/_tmp")" ]
}

@test "a missing runner TMPDIR is created" {
    rm -rf "$RUNNER/_tmp"
    TMPDIR="$RUNNER/_tmp" run bash "$HOOK"
    [ "$status" -eq 0 ]
    [ -d "$RUNNER/_tmp" ]
}

@test "a TMPDIR outside a runner directory is never touched" {
    mkdir -p "$BATS_TEST_TMPDIR/shared"
    : > "$BATS_TEST_TMPDIR/shared/keep-me"
    TMPDIR="$BATS_TEST_TMPDIR/shared" run bash "$HOOK"
    [ "$status" -eq 0 ]
    [ -f "$BATS_TEST_TMPDIR/shared/keep-me" ]
}

@test "an unset TMPDIR (system /tmp) is never touched" {
    unset TMPDIR
    run bash "$HOOK"
    [ "$status" -eq 0 ]
}
