#!/usr/bin/env bats
# deploy.sh: what a promotion runs for the dispatcher. It wraps install.sh --restart
# and waits for the new process to beat. Same fakes as test-install.bats: a throwaway $HOME, a fake
# /etc/systemd/system, and stubbed sudo, systemctl, curl and bws. Nothing reaches the box.
# Run: bats services/jit-dispatcher/test-deploy.bats
load ../../scripts/test-support/deploy-checkout

REAL_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd -P)"

setup() {
    node -e 'const [major, minor] = process.versions.node.split(".").map(Number); process.exit(major > 22 || (major === 22 && minor >= 18) ? 0 : 1)' \
        || skip "node >= 22.18 needed"
    service_in_deploy_checkout "$REAL_DIR"
    cp -R "$REAL_DIR/../gh-actions-runner" "$CHECKOUT/services/gh-actions-runner"
    cp "$REAL_DIR/../../scripts/runner-node-guard.sh" "$CHECKOUT/scripts/runner-node-guard.sh"
    cp "$REAL_DIR/../../scripts/apply-runner-memory.sh" "$CHECKOUT/scripts/apply-runner-memory.sh"
    mkdir -p "$CHECKOUT/config"
    cp -R "$REAL_DIR/../../config/runner-memory" "$CHECKOUT/config/runner-memory"
    # A throwaway / for the root-owned drop-ins: nothing is written under the real /etc.
    export RUNNER_MEMORY_ROOT="$BATS_TEST_TMPDIR/root"
    SLICE_DROPIN="$RUNNER_MEMORY_ROOT/etc/systemd/system/homelab-ci-.slice.d/oomd.conf"
    SRC_DIR="$SERVICE_COPY"
    SCRIPT="$SRC_DIR/deploy.sh"
    export HOME="$BATS_TEST_TMPDIR/home"
    export JIT_SYSTEMD_DIR="$BATS_TEST_TMPDIR/systemd"
    export JIT_HEARTBEAT_FILE="$BATS_TEST_TMPDIR/heartbeat.json"
    export JIT_DEPLOY_SETTLE_SEC=2 JIT_DEPLOY_POLL_SEC=1
    UNIT="$JIT_SYSTEMD_DIR/jit-dispatcher.service"
    STUB_BIN="$BATS_TEST_TMPDIR/stub-bin"
    CALLS="$BATS_TEST_TMPDIR/calls.log"
    STATE="$BATS_TEST_TMPDIR/state"
    mkdir -p "$HOME/.local/bin" "$HOME/.local/share/fnm/aliases/default/bin" "$STUB_BIN" "$JIT_SYSTEMD_DIR" "$STATE"
    : > "$CALLS"
    ln -s "$(command -v node)" "$HOME/.local/share/fnm/aliases/default/bin/node"
    echo "BWS_ACCESS_TOKEN=machine-token" > "$HOME/.bws_token"

    cat > "$HOME/.local/bin/bws" <<'STUB'
#!/usr/bin/env bash
[ -n "$BWS_ACCESS_TOKEN" ] || exit 9
echo '[{"key":"HOMELAB_JIT_DISPATCHER_TOKEN","value":"ghp_fake"}]'
STUB
    cat > "$STUB_BIN/sudo" <<STUB
#!/usr/bin/env bash
echo "sudo \$*" >> "$CALLS"
[[ "\$1" == -n ]] && shift
exec "\$@"
STUB
    # A restart gives the unit a new main pid and, unless FAKE_NO_BEAT, the new process beats at once.
    # FAKE_OLD_BEAT_ONLY leaves the previous process's heartbeat in place. FAKE_BEAT_STATE sets the beat's state.
    cat > "$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
verb="\$1"; shift
[[ "\${1:-}" == --quiet ]] && shift
case "\$verb" in
    is-enabled) [ -f "$STATE/enabled" ] ;;
    is-active) [ -f "$STATE/active" ] ;;
    show)
        case "\$*" in
            *StopWhenUnneeded*) echo "\${FAKE_STOP_WHEN_UNNEEDED:-yes}" ;;
            *) cat "$STATE/mainpid" ;;
        esac ;;
    enable|restart)
        [[ "\$verb" == enable ]] && touch "$STATE/enabled"
        touch "$STATE/active"
        [[ -z "\${FAKE_RESTART_DELAY:-}" ]] || /bin/sleep "\$FAKE_RESTART_DELAY"
        pid=\$(( \$(cat "$STATE/mainpid" 2> /dev/null || echo 4000) + 1 ))
        echo "\$pid" > "$STATE/mainpid"
        [[ -n "\${FAKE_NO_BEAT:-}" ]] || printf '{"at":"2026-11-04T10:00:00.000Z","pid":%s,"state":"%s"}\n' "\$pid" "\${FAKE_BEAT_STATE:-idle}" > "$JIT_HEARTBEAT_FILE"
        ;;
    *) exit 0 ;;
esac
STUB
    RUNNER_TAR="$BATS_TEST_TMPDIR/fixture"
    mkdir -p "$RUNNER_TAR/bin"
    printf '#!/bin/sh\n' > "$RUNNER_TAR/run.sh"
    printf 'binary' > "$RUNNER_TAR/bin/Runner.Listener"
    tar czf "$BATS_TEST_TMPDIR/runner.tar.gz" -C "$RUNNER_TAR" .
    cat > "$STUB_BIN/curl" <<STUB
#!/usr/bin/env bash
out=""
while [[ \$# -gt 0 ]]; do case "\$1" in -o) out="\$2"; shift ;; esac; shift; done
cp "$BATS_TEST_TMPDIR/runner.tar.gz" "\$out"
STUB
    chmod +x "$HOME/.local/bin/bws" "$STUB_BIN"/*
    export PATH="$STUB_BIN:$HOME/.local/bin:$PATH"
}

# The owner's install, which a promotion never does itself.
owner_install() {
    bash "$SRC_DIR/install.sh" > /dev/null
    : > "$CALLS"
}

@test "refuses to run before the owner has installed the dispatcher, and touches nothing" {
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"install.sh"* ]]
    [ ! -s "$CALLS" ]
    [ ! -e "$UNIT" ]
}

# an earlier issue: the per-job slice policy (StopWhenUnneeded=yes) is a root drop-in that only a by-hand step
# installed, and it was never run, so every finished job left its slice behind.
@test "installs the job-slice drop-in and reloads the manager before the restart" {
    owner_install
    rm -rf "$RUNNER_MEMORY_ROOT"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$CHECKOUT/config/runner-memory/homelab-ci-.slice.d-oomd.conf" "$SLICE_DROPIN"
    grep -qx 'StopWhenUnneeded=yes' "$SLICE_DROPIN"
    mutating="$(grep -E '^systemctl (restart|start|stop|enable|disable|daemon-reload)' "$CALLS")"
    [ "$(head -1 <<< "$mutating")" = 'systemctl daemon-reload' ]
}

@test "leaves stopping slices to systemd: it never stops, kills or resets one" {
    owner_install
    rm -rf "$RUNNER_MEMORY_ROOT"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -cE '^systemctl (stop|kill|reset-failed)' "$CALLS")" -eq 0 ]
}

@test "fails, and does not restart, when the manager does not report the drop-in on a job slice" {
    owner_install
    export FAKE_STOP_WHEN_UNNEEDED=no
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"StopWhenUnneeded"* ]]
    [ "$(grep -c '^systemctl restart' "$CALLS")" -eq 0 ]
}

@test "restarts an installed dispatcher onto the checked-out code" {
    owner_install
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'systemctl restart jit-dispatcher.service' "$CALLS")" -eq 1 ]
}

@test "the restart is the last change made to systemd" {
    owner_install
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    mutating=$(grep -E '^systemctl (restart|start|stop|enable|disable|daemon-reload)' "$CALLS" | tail -1)
    [ "$mutating" = 'systemctl restart jit-dispatcher.service' ]
}

@test "never stops the unit or signals a runner: only the dispatcher's own process restarts" {
    owner_install
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    ! grep -Eq 'systemctl (stop|kill|disable)|^sudo (kill|pkill)' "$CALLS"
}

@test "a changed unit is reinstalled and the dispatcher restarted once" {
    owner_install
    echo "# changed" >> "$UNIT"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$SRC_DIR/jit-dispatcher.service" "$UNIT"
    [ "$(grep -cx 'systemctl restart jit-dispatcher.service' "$CALLS")" -eq 1 ]
}

@test "a failed preflight stops it before the dispatcher is restarted" {
    owner_install
    cat > "$HOME/.local/bin/bws" <<'STUB'
#!/usr/bin/env bash
echo '[{"key":"something-else","value":"x"}]'
STUB
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    ! grep -q 'systemctl restart' "$CALLS"
}

@test "succeeds only once the new process has beat" {
    owner_install
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '"pid":4002' "$JIT_HEARTBEAT_FILE"
    [[ "$output" == *"4002"* ]]
}

@test "fails when the restarted dispatcher never beats" {
    owner_install
    FAKE_NO_BEAT=1 run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"heartbeat"* ]]
    [[ "$output" == *"journalctl -u jit-dispatcher"* ]]
}

@test "a heartbeat left by the previous process does not count" {
    owner_install
    printf '{"at":"2026-11-04T09:00:00.000Z","pid":4001,"state":"idle"}\n' > "$JIT_HEARTBEAT_FILE"
    FAKE_NO_BEAT=1 run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"heartbeat"* ]]
}

@test "a pid that only starts with the new pid's digits does not count" {
    owner_install
    printf '{"at":"2026-11-04T09:00:00.000Z","pid":40021,"state":"idle"}\n' > "$JIT_HEARTBEAT_FILE"
    FAKE_NO_BEAT=1 run bash "$SCRIPT"
    [ "$status" -ne 0 ]
}

@test "a starting heartbeat from the new pid does not count: the loop has not polled yet" {
    owner_install
    FAKE_BEAT_STATE=starting run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"heartbeat"* ]]
}

# The fake dispatcher takes its first poll when the deploy waits: the first `sleep` the deploy makes
# while the heartbeat is the new process's `starting` one. Nothing here counts seconds, so a busy
# runner that slows the install or the restart cannot reorder the two. Any other sleep
# (the deploy lock's) is a real one.
first_poll_when_the_deploy_waits() {
    cat > "$STUB_BIN/sleep" <<STUB
#!/usr/bin/env bash
echo "sleep \$*" >> "$CALLS"
if grep -q '"state":"starting"' "$JIT_HEARTBEAT_FILE" 2> /dev/null; then
    echo "first poll" >> "$CALLS"
    printf '{"at":"2026-11-04T10:00:03.000Z","pid":4002,"state":"idle"}\n' > "$JIT_HEARTBEAT_FILE"
    exit 0
fi
exec /bin/sleep "\$@"
STUB
    chmod +x "$STUB_BIN/sleep"
}

@test "waits past a starting heartbeat for the first polling one" {
    owner_install
    first_poll_when_the_deploy_waits
    FAKE_BEAT_STATE=starting run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'first poll' "$CALLS")" -eq 1 ]
    grep -q '"state":"idle"' "$JIT_HEARTBEAT_FILE"
    [[ "$output" == *"polled"* ]]
}

@test "a slow restart does not make it miss the first polling heartbeat" {
    owner_install
    first_poll_when_the_deploy_waits
    FAKE_RESTART_DELAY=3 FAKE_BEAT_STATE=starting run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'first poll' "$CALLS")" -eq 1 ]
    grep -q '"state":"idle"' "$JIT_HEARTBEAT_FILE"
}

@test "never prints a secret" {
    owner_install
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"ghp_fake"* ]]
    [[ "$output" != *"machine-token"* ]]
}
