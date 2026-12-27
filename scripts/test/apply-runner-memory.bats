#!/usr/bin/env bats
# Tests for scripts/apply-runner-memory.sh against a throwaway root
# (RUNNER_MEMORY_ROOT). Nothing here touches the real /etc or systemd.
# Run: bats scripts/test/apply-runner-memory.bats

SCRIPT="$BATS_TEST_DIRNAME/../apply-runner-memory.sh"
CONFIG="$BATS_TEST_DIRNAME/../../config/runner-memory"

setup() {
    export RUNNER_MEMORY_ROOT="$BATS_TEST_TMPDIR/root"
    export RUNNER_MEMORY_NO_RELOAD=1
    mkdir -p "$RUNNER_MEMORY_ROOT/etc"
}

# Bytes for a systemd size value (K/M/G suffix, base 1024).
bytes() {
    local value="$1"
    case "$value" in
        *K) echo $(( ${value%K} * 1024 )) ;;
        *M) echo $(( ${value%M} * 1024 * 1024 )) ;;
        *G) echo $(( ${value%G} * 1024 * 1024 * 1024 )) ;;
        *) echo "$value" ;;
    esac
}

setting() { sed -n "s/^$2=//p" "$CONFIG/$1"; }

@test "installs the CI slice and the runner drop-in" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CONFIG/homelab-ci.slice" "$RUNNER_MEMORY_ROOT/etc/systemd/system/homelab-ci.slice"
    cmp "$CONFIG/actions-runner-memory.conf" "$RUNNER_MEMORY_ROOT/etc/systemd/system/actions.runner.deanjstone-.service.d/memory.conf"
}

@test "re-running changes nothing and reports it" {
    bash "$SCRIPT"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already in place"* ]]
    [[ "$output" != *"installed"* ]]
}

@test "--check reports drift, exits 1 and writes nothing" {
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"needs install"* ]]
    [ ! -e "$RUNNER_MEMORY_ROOT/etc/systemd/system/homelab-ci.slice" ]
}

@test "--check on an applied root exits 0" {
    bash "$SCRIPT"
    run bash "$SCRIPT" --check
    [ "$status" -eq 0 ]
}

@test "a changed file on disk is replaced by the repo copy" {
    bash "$SCRIPT"
    echo "[Slice]" > "$RUNNER_MEMORY_ROOT/etc/systemd/system/homelab-ci.slice"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CONFIG/homelab-ci.slice" "$RUNNER_MEMORY_ROOT/etc/systemd/system/homelab-ci.slice"
}

@test "leaves the io-tuning drop-in beside it alone" {
    dropins="$RUNNER_MEMORY_ROOT/etc/systemd/system/actions.runner.deanjstone-.service.d"
    mkdir -p "$dropins"
    echo "io" > "$dropins/io.conf"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$dropins/io.conf")" = "io" ]
}

@test "the drop-in moves every runner into the CI slice" {
    grep -qx '\[Service\]' "$CONFIG/actions-runner-memory.conf"
    [ "$(setting actions-runner-memory.conf Slice)" = "homelab-ci.slice" ]
}

@test "every cap sits below its hard limit, and one runner below the slice" {
    unit_high=$(bytes "$(setting actions-runner-memory.conf MemoryHigh)")
    unit_max=$(bytes "$(setting actions-runner-memory.conf MemoryMax)")
    slice_high=$(bytes "$(setting homelab-ci.slice MemoryHigh)")
    slice_max=$(bytes "$(setting homelab-ci.slice MemoryMax)")
    [ "$unit_high" -gt 0 ]
    [ "$slice_high" -gt 0 ]
    [ "$unit_high" -lt "$unit_max" ]
    [ "$slice_high" -lt "$slice_max" ]
    [ "$unit_high" -lt "$slice_high" ]
    [ "$unit_max" -le "$slice_max" ]
}

@test "the slice leaves at least half of homelab's 7.6 GiB outside CI" {
    slice_high=$(bytes "$(setting homelab-ci.slice MemoryHigh)")
    total=$(( 7833 * 1024 * 1024 ))
    [ "$slice_high" -gt 0 ]
    [ $(( total - slice_high )) -ge $(( total / 2 )) ]
}

@test "the slice file and the per-runner drop-in carry no ManagedOOM (the policy is its own drop-in)" {
    [ -f "$CONFIG/actions-runner-memory.conf" ]
    [ -f "$CONFIG/homelab-ci.slice" ]
    [ -z "$(grep '^ManagedOOM' "$CONFIG/actions-runner-memory.conf")" ]
    [ -z "$(grep '^ManagedOOM' "$CONFIG/homelab-ci.slice")" ]
}


@test "the slice bounds CPU: two cores' worth at half the default weight" {
    [ "$(setting homelab-ci.slice CPUQuota)" = "200%" ]
    [ "$(setting homelab-ci.slice CPUWeight)" = "50" ]
    [ "$(setting homelab-ci.slice CPUAccounting)" = "yes" ]
}

@test "the per-runner drop-in sets no CPU limit of its own" {
    [ -z "$(grep '^CPU' "$CONFIG/actions-runner-memory.conf")" ]
}

@test "the slice file passes systemd-analyze verify" {
    command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
    run systemd-analyze verify "$CONFIG/homelab-ci.slice"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "the slice quota covers job-slot's default capacity" {
    default=$(sed -n 's/^DEFAULT_JOB_SLOTS=//p' "$BATS_TEST_DIRNAME/../../services/gh-actions-runner/install.sh")
    [[ "$default" =~ ^[1-9][0-9]*$ ]]
    quota=$(setting homelab-ci.slice CPUQuota)
    [ $(( ${quota%\%} / 100 )) -ge "$default" ]
}

# an earlier issue, #488: the oomd policy sits on each job's own slice (homelab-ci-<job>.slice), never on
# homelab-ci.slice itself. oomd walks every descendant of the slice it watches past each kill that
# reports an error, so watching the shared slice killed every JIT job at once.
OOMD_SRC=homelab-ci.slice.d-oomd.conf
OOMD_DEST=etc/systemd/system/homelab-ci.slice.d/oomd.conf
JOB_OOMD_SRC=homelab-ci-.slice.d-oomd.conf
JOB_OOMD_DEST=etc/systemd/system/homelab-ci-.slice.d/oomd.conf

@test "installs the oomd drop-in under homelab-ci.slice.d" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CONFIG/$OOMD_SRC" "$RUNNER_MEMORY_ROOT/$OOMD_DEST"
}

@test "installs the per-job oomd drop-in under homelab-ci-.slice.d, which every job's slice matches" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CONFIG/$JOB_OOMD_SRC" "$RUNNER_MEMORY_ROOT/$JOB_OOMD_DEST"
}

@test "a second run leaves both oomd drop-ins alone" {
    bash "$SCRIPT"
    before="$(stat -c %Y:%i "$RUNNER_MEMORY_ROOT/$OOMD_DEST" "$RUNNER_MEMORY_ROOT/$JOB_OOMD_DEST")"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already in place: /etc/systemd/system/homelab-ci.slice.d/oomd.conf"* ]]
    [[ "$output" == *"already in place: /etc/systemd/system/homelab-ci-.slice.d/oomd.conf"* ]]
    [ "$(stat -c %Y:%i "$RUNNER_MEMORY_ROOT/$OOMD_DEST" "$RUNNER_MEMORY_ROOT/$JOB_OOMD_DEST")" = "$before" ]
}

@test "--check reports a missing oomd drop-in on an otherwise applied root" {
    bash "$SCRIPT"
    rm "$RUNNER_MEMORY_ROOT/$OOMD_DEST"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"needs install: /etc/systemd/system/homelab-ci.slice.d/oomd.conf"* ]]
}

@test "--check reports a missing per-job oomd drop-in on an otherwise applied root" {
    bash "$SCRIPT"
    rm "$RUNNER_MEMORY_ROOT/$JOB_OOMD_DEST"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"needs install: /etc/systemd/system/homelab-ci-.slice.d/oomd.conf"* ]]
}

@test "a drifted oomd drop-in is replaced by the repo copy" {
    bash "$SCRIPT"
    printf '[Slice]\nManagedOOMMemoryPressureLimit=90%%\n' > "$RUNNER_MEMORY_ROOT/$OOMD_DEST"
    printf '[Slice]\nManagedOOMMemoryPressureLimit=90%%\n' > "$RUNNER_MEMORY_ROOT/$JOB_OOMD_DEST"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CONFIG/$OOMD_SRC" "$RUNNER_MEMORY_ROOT/$OOMD_DEST"
    cmp "$CONFIG/$JOB_OOMD_SRC" "$RUNNER_MEMORY_ROOT/$JOB_OOMD_DEST"
}

@test "the per-job drop-in makes oomd kill the job under pressure, at 40%" {
    grep -qx '\[Slice\]' "$CONFIG/$JOB_OOMD_SRC"
    [ "$(setting "$JOB_OOMD_SRC" ManagedOOMMemoryPressure)" = "kill" ]
    [ "$(setting "$JOB_OOMD_SRC" ManagedOOMMemoryPressureLimit)" = "40%" ]
}

@test "the per-job slice stops when its job ends, so no empty monitored slice is left behind" {
    grep -qx '\[Unit\]' "$CONFIG/$JOB_OOMD_SRC"
    [ "$(setting "$JOB_OOMD_SRC" StopWhenUnneeded)" = "yes" ]
}

@test "the shared CI slice is not watched: kill there takes every job at once" {
    [ "$(setting "$OOMD_SRC" ManagedOOMMemoryPressure)" = "auto" ]
    [ -z "$(grep -E '^ManagedOOMMemoryPressure(Limit)?=' "$CONFIG/$OOMD_SRC" | grep -v '=auto$')" ]
}

@test "no file under runner-memory sets kill on homelab-ci.slice itself" {
    [ -z "$(grep -l '^ManagedOOMMemoryPressure=kill' "$CONFIG"/* | grep -v "$JOB_OOMD_SRC")" ]
}


@test "the oomd policy is a separate drop-in: the slice file itself stays free of ManagedOOM" {
    [ -z "$(grep '^ManagedOOM' "$CONFIG/homelab-ci.slice")" ]
}

@test "the per-job drop-in is accepted by systemd-analyze on a job slice" {
    command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
    dir="$BATS_TEST_TMPDIR/u"
    mkdir -p "$dir/homelab-ci-.slice.d"
    printf '[Slice]\n' > "$dir/homelab-ci-jit_ops_hub_ead99c.slice"
    cp "$CONFIG/$JOB_OOMD_SRC" "$dir/homelab-ci-.slice.d/oomd.conf"
    run systemd-analyze verify "$dir/homelab-ci-jit_ops_hub_ead99c.slice"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# an earlier issue: a stopped runner must not leave its job processes holding memory. The generated
# unit has KillMode=process, so `systemctl stop` ended only runsvc.sh.
KILL_SRC=actions-runner-kill.conf
KILL_DEST=etc/systemd/system/actions.runner.deanjstone-.service.d/kill.conf

@test "installs the runner kill drop-in beside memory.conf" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CONFIG/$KILL_SRC" "$RUNNER_MEMORY_ROOT/$KILL_DEST"
}

@test "a second run leaves the kill drop-in alone" {
    bash "$SCRIPT"
    before="$(stat -c %Y:%i "$RUNNER_MEMORY_ROOT/$KILL_DEST")"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already in place: /etc/systemd/system/actions.runner.deanjstone-.service.d/kill.conf"* ]]
    [ "$(stat -c %Y:%i "$RUNNER_MEMORY_ROOT/$KILL_DEST")" = "$before" ]
}

@test "--check reports a missing kill drop-in on an otherwise applied root" {
    bash "$SCRIPT"
    rm "$RUNNER_MEMORY_ROOT/$KILL_DEST"
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"needs install: /etc/systemd/system/actions.runner.deanjstone-.service.d/kill.conf"* ]]
}

@test "a drifted kill drop-in is replaced by the repo copy" {
    bash "$SCRIPT"
    printf '[Service]\nKillMode=process\n' > "$RUNNER_MEMORY_ROOT/$KILL_DEST"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CONFIG/$KILL_SRC" "$RUNNER_MEMORY_ROOT/$KILL_DEST"
}

@test "the kill drop-in ends the whole job tree: mixed, so the listener still gets its SIGTERM alone" {
    grep -qx '\[Service\]' "$CONFIG/$KILL_SRC"
    [ "$(setting "$KILL_SRC" KillMode)" = "mixed" ]
}

@test "the kill drop-in bounds the stop and keeps the final SIGKILL on" {
    timeout=$(setting "$KILL_SRC" TimeoutStopSec)
    [[ "$timeout" =~ ^[0-9]+$ ]]
    [ "$timeout" -ge 30 ]
    [ "$timeout" -le 120 ]
    [ -z "$(grep '^SendSIGKILL' "$CONFIG/$KILL_SRC")" ]
}

@test "the kill drop-in is for the standing runners only: the dispatcher keeps KillMode=process" {
    grep -qx 'KillMode=process' "$BATS_TEST_DIRNAME/../../services/jit-dispatcher/jit-dispatcher.service"
    [ "$(grep -c '^\[' "$CONFIG/$KILL_SRC")" -eq 1 ]
}
