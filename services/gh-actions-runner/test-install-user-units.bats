#!/usr/bin/env bats
# Tests for install-user-units.sh against a throwaway fake $HOME and a stubbed
# systemctl that records every call and keeps enabled timers in a state file.
# Run: bats services/gh-actions-runner/test-install-user-units.bats
load ../../scripts/test-support/deploy-checkout

REAL_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd -P)"
SRC_DIR="$REAL_DIR"
SCRIPT="$SRC_DIR/install-user-units.sh"
UNITS=(runner-watchdog.service runner-watchdog.timer runner-node-guard.service runner-node-guard.timer runner-prune.service runner-prune.timer runner-git-config-prune.service runner-git-config-prune.timer)
TIMERS=(runner-watchdog.timer runner-node-guard.timer runner-prune.timer runner-git-config-prune.timer)

setup() {
    # The scripts refuse unless their checkout is at origin/deploy, so run a copy.
    service_in_deploy_checkout "$REAL_DIR"
    SRC_DIR="$SERVICE_COPY"
    SCRIPT="$SRC_DIR/install-user-units.sh"
    FAKE_HOME="$(mktemp -d)"
    UNIT_DIR="$FAKE_HOME/.config/systemd/user"
    STUB_BIN="$FAKE_HOME/stub-bin"
    CALLS="$FAKE_HOME/calls.log"
    ENABLED="$FAKE_HOME/enabled"
    STALE="$FAKE_HOME/stale"
    mkdir -p "$STUB_BIN"
    touch "$CALLS" "$ENABLED" "$STALE"

    # systemctl --user is-enabled answers from $ENABLED; enable adds to it.
    # disable and reenable delete a *linked* unit's own link, as real systemd
    # does: reenable is disable-then-enable, so on a unit file that is a symlink
    # out of the search path it removed the link it was meant to enable.
    cat > "$STUB_BIN/systemctl" <<EOF
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
[[ "\$1" == --user ]] || { echo "stub: system scope called" >&2; exit 99; }
shift
verb="\$1"; shift
[[ "\$1" == --quiet ]] && shift
case "\$verb" in
    is-enabled) grep -qx "\$1" "$ENABLED" ;;
    enable) grep -qx "\$1" "$ENABLED" || echo "\$1" >> "$ENABLED" ;;
    show) if grep -qx "\${@: -1}" "$STALE"; then echo yes; else echo no; fi ;;
    disable|reenable)
        [[ -L "$UNIT_DIR/\$1" ]] && rm -f "$UNIT_DIR/\$1"
        sed -i "/^\$1\$/d" "$ENABLED"
        [[ "\$verb" == reenable ]] || exit 0
        [[ -e "$UNIT_DIR/\$1" ]] || { echo "Unit file \$1 does not exist." >&2; exit 1; }
        echo "\$1" >> "$ENABLED" ;;
    *) exit 0 ;;
esac
EOF
    # Anything the registration path uses must not run here.
    local tool
    for tool in sudo curl gh tar; do
        printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\nexit 99\n' "$tool" "$CALLS" > "$STUB_BIN/$tool"
    done
    chmod +x "$STUB_BIN"/*
}

teardown() {
    rm -rf "$FAKE_HOME"
}

run_install() {
    HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" run bash "$SCRIPT"
}

snapshot() {
    (cd "$FAKE_HOME" && find . -path ./stub-bin -prune -o \( -type l -printf '%p -> %l\n' \) -o \( -type f ! -name calls.log -printf '%p %s\n' \) | sort)
}

writes() {
    grep -vE '^systemctl --user (is-enabled|show) ' "$CALLS" || true
}

@test "first run links every unit into ~/.config/systemd/user, reloads and enables every timer" {
    run_install
    [ "$status" -eq 0 ]
    local unit
    for unit in "${UNITS[@]}"; do
        [ -L "$UNIT_DIR/$unit" ]
        [ "$(readlink "$UNIT_DIR/$unit")" = "$SRC_DIR/$unit" ]
    done
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    for unit in "${TIMERS[@]}"; do
        grep -qx "$unit" "$ENABLED"
        grep -qx "systemctl --user start $unit" "$CALLS"
    done
}

@test "second run changes nothing and makes no systemctl writes" {
    run_install
    [ "$status" -eq 0 ]
    local before; before="$(snapshot)"
    : > "$CALLS"

    run_install
    [ "$status" -eq 0 ]
    [ "$(snapshot)" = "$before" ]
    [ -z "$(writes)" ]
}

@test "a dangling link is repaired and its timer re-enabled" {
    mkdir -p "$UNIT_DIR"
    ln -s /nonexistent/runner-watchdog.timer "$UNIT_DIR/runner-watchdog.timer"
    mkdir -p "$UNIT_DIR/timers.target.wants"
    ln -s /nonexistent/runner-watchdog.timer "$UNIT_DIR/timers.target.wants/runner-watchdog.timer"
    echo runner-watchdog.timer >> "$ENABLED"

    run_install
    [ "$status" -eq 0 ]
    [ "$(readlink "$UNIT_DIR/runner-watchdog.timer")" = "$SRC_DIR/runner-watchdog.timer" ]
    grep -qx 'systemctl --user enable runner-watchdog.timer' "$CALLS"
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    # The stale wants entry is gone, and the unit's own link survived enabling.
    [ ! -L "$UNIT_DIR/timers.target.wants/runner-watchdog.timer" ] || \
        [ "$(readlink "$UNIT_DIR/timers.target.wants/runner-watchdog.timer")" != /nonexistent/runner-watchdog.timer ]
    [ -L "$UNIT_DIR/runner-watchdog.timer" ]
}

@test "a promotion that changes a unit already linked is reloaded, and its enabled timer restarted" {
    run_install
    [ "$status" -eq 0 ]
    echo runner-prune.timer > "$STALE"
    : > "$CALLS"

    run_install
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    grep -qx 'systemctl --user restart runner-prune.timer' "$CALLS"
    [ "$(grep -c 'restart' "$CALLS")" -eq 1 ]
    ! grep -q 'systemctl --user enable' "$CALLS"
    [ "$(grep -n 'daemon-reload' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -n 'restart' "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "a changed service unit is reloaded but restarts no timer" {
    run_install
    [ "$status" -eq 0 ]
    echo runner-prune.service > "$STALE"
    : > "$CALLS"

    run_install
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    ! grep -q 'restart' "$CALLS"
}

@test "a repaired link whose running timer is stale is restarted, not just started" {
    run_install
    rm "$UNIT_DIR/runner-watchdog.timer"
    ln -s /nonexistent/runner-watchdog.timer "$UNIT_DIR/runner-watchdog.timer"
    echo runner-watchdog.timer > "$STALE"
    : > "$CALLS"

    run_install
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user restart runner-watchdog.timer' "$CALLS"
}

@test "a link pointing at the wrong checkout is repointed" {
    mkdir -p "$UNIT_DIR" "$FAKE_HOME/old-checkout"
    cp "$SRC_DIR/runner-node-guard.service" "$FAKE_HOME/old-checkout/"
    ln -s "$FAKE_HOME/old-checkout/runner-node-guard.service" "$UNIT_DIR/runner-node-guard.service"

    run_install
    [ "$status" -eq 0 ]
    [ "$(readlink "$UNIT_DIR/runner-node-guard.service")" = "$SRC_DIR/runner-node-guard.service" ]
}

@test "a copied unit file is replaced by the link" {
    mkdir -p "$UNIT_DIR"
    cp "$SRC_DIR/runner-watchdog.service" "$UNIT_DIR/"

    run_install
    [ "$status" -eq 0 ]
    [ -L "$UNIT_DIR/runner-watchdog.service" ]
    [ "$(readlink "$UNIT_DIR/runner-watchdog.service")" = "$SRC_DIR/runner-watchdog.service" ]
}

@test "the runner-registration path is untouched: no token, sudo, download or runner dir" {
    run_install
    [ "$status" -eq 0 ]
    [ -z "$(grep -E '^(sudo|curl|gh|tar) ' "$CALLS")" ]
    [ -z "$(grep -E '^systemctl [^-]' "$CALLS")" ]
    [ -z "$(compgen -G "$FAKE_HOME/actions-runner*")" ]
}

@test "install.sh still refuses to run without a registration token" {
    HOME="$FAKE_HOME" PATH="$STUB_BIN:$PATH" GH_ACTIONS_RUNNER_TOKEN= run bash "$SRC_DIR/install.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *GH_ACTIONS_RUNNER_TOKEN* ]]
    [ ! -e "$UNIT_DIR/runner-watchdog.timer" ]
    [ -z "$(compgen -G "$FAKE_HOME/actions-runner*")" ]
}

@test "the git-config prune timer runs the script's --prune mode, which exists" {
    grep -qx 'ExecStart=%h/repos/jit-runners/scripts/runner-git-config.sh --prune' "$SRC_DIR/runner-git-config-prune.service"
    # ExecStart runs the file directly, so a missing exec bit is a 203/EXEC at 15-minute intervals.
    [ -x "$REAL_DIR/../../scripts/runner-git-config.sh" ]
    grep -q -- '--prune' "$REAL_DIR/../../scripts/runner-git-config.sh"
    grep -q '^OnUnitActiveSec=' "$SRC_DIR/runner-git-config-prune.timer"
    grep -q '^WantedBy=timers.target' "$SRC_DIR/runner-git-config-prune.timer"
}
