#!/usr/bin/env bats
# Tests for runner-leftovers.sh: it lists processes still in the cgroup of a runner
# unit that is not running, which is what KillMode=process left behind after a pause. Read-only.
# cgroup.procs files live under a throwaway CGROUP_ROOT; systemctl is a stub on PATH.
# Run: bats services/gh-actions-runner/test-runner-leftovers.bats

SCRIPT="$BATS_TEST_DIRNAME/runner-leftovers.sh"

setup() {
    export CGROUP_ROOT="$BATS_TEST_TMPDIR/cgroup"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$CGROUP_ROOT/homelab.slice/homelab-ci.slice" "$STUBS"
    ACTIVE_FILE="$BATS_TEST_TMPDIR/active-units"
    : > "$ACTIVE_FILE"
    export ACTIVE_FILE
    cat > "$STUBS/systemctl" <<'STUB'
#!/usr/bin/env bash
# systemctl is-active [--quiet] <unit>: active only when listed in $ACTIVE_FILE.
[[ "$1" == "is-active" ]] || exit 2
shift
[[ "$1" == "--quiet" ]] && shift
grep -qxF "$1" "$ACTIVE_FILE" && exit 0
exit 3
STUB
    chmod +x "$STUBS/systemctl"
    export PATH="$STUBS:$PATH"
    sleep 300 &
    SLEEPER=$!
}

teardown() {
    kill "$SLEEPER" 2>/dev/null || true
}

# unit_dir <unit> [pid...]: a runner unit's cgroup holding the given pids.
unit_dir() {
    local unit="$1"; shift
    local dir="$CGROUP_ROOT/homelab.slice/homelab-ci.slice/$unit"
    mkdir -p "$dir"
    : > "$dir/cgroup.procs"
    local pid
    for pid in "$@"; do echo "$pid" >> "$dir/cgroup.procs"; done
}

@test "a stopped runner with processes left in its cgroup is reported and exits 1" {
    unit_dir actions.runner.deanjstone-config.homelab-config.service "$SLEEPER"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"actions.runner.deanjstone-config.homelab-config.service"* ]]
    [[ "$output" == *"$SLEEPER"* ]]
    [[ "$output" == *"sleep 300"* ]]
}

@test "a stopped runner with an empty cgroup is clean" {
    unit_dir actions.runner.deanjstone-ledger.homelab-ledger.service
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"no leftover"* ]]
}

@test "a running runner's processes are its job, not leftovers" {
    unit=actions.runner.deanjstone-argus.homelab.service
    echo "$unit" > "$ACTIVE_FILE"
    unit_dir "$unit" "$SLEEPER"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"$unit"* ]]
}

@test "only the stopped unit is named when a running one sits beside it" {
    active=actions.runner.deanjstone-argus.homelab.service
    stopped=actions.runner.deanjstone-example.homelab-example.service
    echo "$active" > "$ACTIVE_FILE"
    unit_dir "$active" "$SLEEPER"
    unit_dir "$stopped" "$SLEEPER"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$stopped"* ]]
    [[ "$output" != *"$active"* ]]
}

@test "a runner still in system.slice is checked too" {
    mkdir -p "$CGROUP_ROOT/system.slice/actions.runner.deanjstone-x.homelab-x.service"
    echo "$SLEEPER" > "$CGROUP_ROOT/system.slice/actions.runner.deanjstone-x.homelab-x.service/cgroup.procs"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"actions.runner.deanjstone-x.homelab-x.service"* ]]
}

@test "units that are not runners are ignored" {
    unit_dir jit-dispatcher.service "$SLEEPER"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "a pid that has exited since the read is shown, not an error" {
    unit_dir actions.runner.deanjstone-x.homelab-x.service 2147483000
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"2147483000"* ]]
    [[ "$output" == *"gone"* ]]
}

@test "it only reads: cgroup.procs is unchanged and the process is still alive" {
    unit_dir actions.runner.deanjstone-x.homelab-x.service "$SLEEPER"
    before="$(cat "$CGROUP_ROOT"/homelab.slice/homelab-ci.slice/*/cgroup.procs)"
    run bash "$SCRIPT"
    [ "$(cat "$CGROUP_ROOT"/homelab.slice/homelab-ci.slice/*/cgroup.procs)" = "$before" ]
    kill -0 "$SLEEPER"
}
