#!/usr/bin/env bats
# Tests for job-slot.sh, the host-wide job semaphore every runner's job hooks
# call. Each test gets its own slot directory and capacity file, and stands in
# for a runner's Runner.Worker with a plain `sleep` whose PID is passed in
# JOB_SLOT_WORKER_PID.
# Run: bats services/gh-actions-runner/test-job-slot.bats

SCRIPT="$BATS_TEST_DIRNAME/job-slot.sh"

setup() {
    export JOB_SLOT_DIR="$BATS_TEST_TMPDIR/slots"
    export JOB_SLOTS_FILE="$BATS_TEST_TMPDIR/job-slots"
    export JOB_SLOT_POLL_SEC=1
    export JOB_SLOT_MAX_WAIT_SEC=30
    export CATCHUP_LANE_FILE="$BATS_TEST_TMPDIR/lane/catchup.lock"
    lane_holder=""
    unset JOB_SLOTS JOB_SLOT_WEIGHT JOB_SLOT_WORKER_PID JOB_SLOT_DEPLOY JOB_DEPLOY_SLOTS
    workers=()
}

teardown() {
    local pid
    for pid in "${workers[@]}"; do kill "$pid" 2>/dev/null || true; done
    # Release anything a test left held, so no holder outlives the test.
    for pid in "${workers[@]}"; do JOB_SLOT_WORKER_PID="$pid" bash "$SCRIPT" release >/dev/null 2>&1 || true; done
    if [[ -n "$lane_holder" ]]; then
        pkill -P "$lane_holder" 2>/dev/null || true
        kill "$lane_holder" 2>/dev/null || true
    fi
}

# A stand-in for one job's Runner.Worker process.
start_worker() {
    sleep 300 &
    workers+=("$!")
    worker="$!"
}

capacity() { echo "$1" > "$JOB_SLOTS_FILE"; }

acquire() { JOB_SLOT_WORKER_PID="$1" bash "$SCRIPT" acquire; }
release() { JOB_SLOT_WORKER_PID="$1" bash "$SCRIPT" release; }
held()    { bash "$SCRIPT" held; }

@test "no capacity configured: acquire is a no-op and succeeds" {
    start_worker
    run acquire "$worker"
    [ "$status" -eq 0 ]
    [[ "$output" == *"no capacity configured"* ]]
    [ ! -d "$JOB_SLOT_DIR" ] || [ "$(held)" = 0 ]
}

@test "acquire takes a slot and keeps it after the hook exits" {
    capacity 2
    start_worker
    run acquire "$worker"
    [ "$status" -eq 0 ]
    [[ "$output" == *"acquired 1 of 2"* ]]
    [ "$(held)" = 1 ]
}

@test "release frees the slot at once" {
    capacity 1
    start_worker
    acquire "$worker"
    [ "$(held)" = 1 ]
    run release "$worker"
    [ "$status" -eq 0 ]
    [ "$(held)" = 0 ]
}

@test "a job whose worker dies without the completed hook frees its slot" {
    capacity 1
    start_worker
    acquire "$worker"
    [ "$(held)" = 1 ]
    kill "$worker"
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ "$(held)" = 0 ] && break; sleep 1; done
    [ "$(held)" = 0 ]
}

@test "a second job waits for the first to finish, then takes the slot" {
    capacity 1
    start_worker; first="$worker"
    start_worker; second="$worker"
    acquire "$first"
    ( sleep 3; release "$first" ) &
    start=$(date +%s)
    run acquire "$second"
    waited=$(( $(date +%s) - start ))
    [ "$status" -eq 0 ]
    [[ "$output" == *"acquired 1 of 1"* ]]
    [ "$waited" -ge 2 ]
    [ "$(held)" = 1 ]
}

@test "waiting past the limit fails open: the job runs, with a warning" {
    capacity 1
    export JOB_SLOT_MAX_WAIT_SEC=2
    start_worker; first="$worker"
    start_worker; second="$worker"
    acquire "$first"
    run acquire "$second"
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::"* ]]
    # The over-limit job holds nothing, so it cannot block anyone in turn.
    release "$first"
    [ "$(held)" = 0 ]
}

@test "a weight-2 job takes two slots" {
    capacity 3
    start_worker
    JOB_SLOT_WEIGHT=2 run acquire "$worker"
    [ "$status" -eq 0 ]
    [[ "$output" == *"acquired 2 of 3"* ]]
    [ "$(held)" = 2 ]
}

@test "a weight above capacity is clamped to capacity" {
    capacity 2
    start_worker
    JOB_SLOT_WEIGHT=5 run acquire "$worker"
    [ "$status" -eq 0 ]
    [[ "$output" == *"acquired 2 of 2"* ]]
}

@test "a weight-2 job on a one-slot box still runs, alone, without waiting" {
    capacity 1
    start_worker
    JOB_SLOT_WEIGHT=2 run acquire "$worker"
    [ "$status" -eq 0 ]
    [[ "$output" == *"acquired 1 of 1"* ]]
    [[ "$output" != *"::warning::"* ]]
    [ "$(held)" = 1 ]
}

@test "the installer writes one slot when the capacity file is missing" {
    grep -qx 'DEFAULT_JOB_SLOTS=1' "$BATS_TEST_DIRNAME/install.sh"
}

@test "two jobs in flight never exceed capacity" {
    capacity 2
    start_worker; a="$worker"
    start_worker; b="$worker"
    start_worker; c="$worker"
    acquire "$a"
    acquire "$b"
    [ "$(held)" = 2 ]
    export JOB_SLOT_MAX_WAIT_SEC=2
    run acquire "$c"
    [[ "$output" == *"::warning::"* ]]
    [ "$(held)" = 2 ]
}

@test "release with nothing held succeeds quietly" {
    capacity 1
    start_worker
    run release "$worker"
    [ "$status" -eq 0 ]
}

@test "an unknown action is an error" {
    run bash "$SCRIPT" frobnicate
    [ "$status" -eq 2 ]
}

@test "under a runner, the slot follows the job's Runner.Worker ancestor" {
    capacity 1
    # A bash binary named Runner.Worker gives /proc/<pid>/comm the name the
    # hook walks up to, the way the real worker spawns the hook.
    cp "$(command -v bash)" "$BATS_TEST_TMPDIR/Runner.Worker"
    "$BATS_TEST_TMPDIR/Runner.Worker" -c "bash '$SCRIPT' acquire; sleep 3" &
    fake_worker=$!
    workers+=("$fake_worker")
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ "$(held)" = 1 ] && break; sleep 0.2; done
    [ "$(held)" = 1 ]
    [ -f "$JOB_SLOT_DIR/holders/$fake_worker" ]
    wait "$fake_worker"
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ "$(held)" = 0 ] && break; sleep 1; done
    [ "$(held)" = 0 ]
}

@test "a deploy-slot job acquires its own slot while all regular slots are held" {
    capacity 2
    start_worker; a="$worker"
    start_worker; b="$worker"
    start_worker; deploy="$worker"
    acquire "$a"
    acquire "$b"
    [ "$(held)" = 2 ]
    [ "$(bash "$SCRIPT" held-deploy)" = 0 ]

    JOB_SLOT_DEPLOY=1 run acquire "$deploy"
    [ "$status" -eq 0 ]
    [[ "$output" == *"acquired 1 of 1 deploy slots"* ]]
    [ "$(held)" = 2 ]
    [ "$(bash "$SCRIPT" held-deploy)" = 1 ]

    release "$deploy"
    [ "$(held)" = 2 ]
    [ "$(bash "$SCRIPT" held-deploy)" = 0 ]
}

@test "a second deploy-slot job waits while the deploy slot is held" {
    capacity 2
    export JOB_SLOT_MAX_WAIT_SEC=2
    start_worker; first="$worker"
    start_worker; second="$worker"
    JOB_SLOT_DEPLOY=1 acquire "$first"
    [ "$(bash "$SCRIPT" held-deploy)" = 1 ]

    JOB_SLOT_DEPLOY=1 run acquire "$second"
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::"* ]]
    [ "$(bash "$SCRIPT" held-deploy)" = 1 ]
}

# Hold the catch-up lane from a background process, as a missed job after a boot would.
hold_catchup_lane() {
    mkdir -p "$(dirname "$CATCHUP_LANE_FILE")"
    flock "$CATCHUP_LANE_FILE" sleep 300 >/dev/null 2>&1 &
    lane_holder="$!"
    sleep 0.3
}

@test "a regular job waits while the catch-up lane is held, then runs with a warning at the limit" {
    capacity 2
    export JOB_SLOT_MAX_WAIT_SEC=2
    hold_catchup_lane
    start_worker; worker_under_test="$worker"

    run acquire "$worker_under_test"
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::job-slot: catch-up lane still busy after 2s"* ]]
    [ "$(held)" = 1 ]
}

@test "a regular job starts at once when the catch-up lane is free" {
    capacity 2
    start_worker; worker_under_test="$worker"

    run acquire "$worker_under_test"
    [ "$status" -eq 0 ]
    [[ "$output" != *"catch-up lane"* ]]
    [ "$(held)" = 1 ]
}
