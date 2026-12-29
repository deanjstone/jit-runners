#!/usr/bin/env bats
# install.sh against a throwaway fake $HOME, a fake /etc/systemd/system, and stubbed sudo, systemctl,
# curl and bws: nothing reaches the box's systemd, GitHub or Bitwarden.
# Run: bats services/jit-dispatcher/test-install.bats
load ../../scripts/test-support/deploy-checkout

REAL_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd -P)"

setup() {
    # The preflight runs src/main.ts, which needs node's type stripping (22.18+).
    node -e 'const [major, minor] = process.versions.node.split(".").map(Number); process.exit(major > 22 || (major === 22 && minor >= 18) ? 0 : 1)' \
        || skip "node >= 22.18 needed"
    service_in_deploy_checkout "$REAL_DIR"
    cp -R "$REAL_DIR/../gh-actions-runner" "$CHECKOUT/services/gh-actions-runner"
    cp "$REAL_DIR/../../scripts/runner-node-guard.sh" "$CHECKOUT/scripts/runner-node-guard.sh"
    SRC_DIR="$SERVICE_COPY"
    SCRIPT="$SRC_DIR/install.sh"
    export HOME="$BATS_TEST_TMPDIR/home"
    export JIT_SYSTEMD_DIR="$BATS_TEST_TMPDIR/systemd"
    export JIT_TOOL_CACHE_DIR="$BATS_TEST_TMPDIR/tool-cache"
    USER_UNITS="$HOME/.config/systemd/user"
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
    cat > "$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
if [[ "\$1" == --user ]]; then
    shift
    verb="\$1"; shift
    [[ "\${1:-}" == --quiet ]] && shift
    case "\$verb" in
        is-enabled) [ -f "$STATE/user-enabled" ] ;;
        enable) touch "$STATE/user-enabled" ;;
        show) if [ -f "$STATE/stale" ] && grep -qx "\${@: -1}" "$STATE/stale"; then echo yes; else echo no; fi ;;
        *) exit 0 ;;
    esac
    exit \$?
fi
verb="\$1"; shift
[[ "\${1:-}" == --quiet ]] && shift
case "\$verb" in
    is-enabled) [ -f "$STATE/enabled" ] ;;
    is-active) [ -f "$STATE/active" ] ;;
    enable) touch "$STATE/enabled"; [[ "\${1:-}" == --now ]] && touch "$STATE/active" ;;
    restart) touch "$STATE/active" ;;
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

@test "installs the unit into the systemd directory" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$SRC_DIR/jit-dispatcher.service" "$UNIT"
}

@test "seeds an empty enrolment, so the dispatcher idles until a repo is enrolled" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/.config/homelab-ci/jit-dispatcher.json")" = '{"repos":[]}' ]
}

@test "an existing enrolment is never touched" {
    mkdir -p "$HOME/.config/homelab-ci"
    echo '{"repos":[]}  ' > "$HOME/.config/homelab-ci/jit-dispatcher.json"
    before=$(cat "$HOME/.config/homelab-ci/jit-dispatcher.json")
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/.config/homelab-ci/jit-dispatcher.json")" = "$before" ]
}

@test "builds the runner template" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "$HOME/.local/share/jit-runner-template/run.sh" ]
}

@test "reloads systemd, then enables and starts the unit" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl daemon-reload' "$CALLS"
    grep -qx 'systemctl enable --now jit-dispatcher.service' "$CALLS"
    [ "$(grep -n 'daemon-reload' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -n 'enable --now' "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "checks the token and enrolment before it touches systemd" {
    cat > "$HOME/.local/bin/bws" <<'STUB'
#!/usr/bin/env bash
echo '[{"key":"something-else","value":"x"}]'
STUB
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"HOMELAB_JIT_DISPATCHER_TOKEN"* ]]
    ! grep -q systemctl "$CALLS"
    [ ! -e "$UNIT" ]
}

@test "re-running with nothing changed restarts nothing" {
    bash "$SCRIPT"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    ! grep -q 'restart' "$CALLS"
    ! grep -q 'daemon-reload' "$CALLS"
}

@test "a changed unit is reinstalled and the dispatcher restarted; its runners are not killed (KillMode=process)" {
    bash "$SCRIPT"
    echo "# changed" >> "$UNIT"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    cmp "$SRC_DIR/jit-dispatcher.service" "$UNIT"
    grep -qx 'systemctl daemon-reload' "$CALLS"
    grep -qx 'systemctl restart jit-dispatcher.service' "$CALLS"
}

@test "--restart restarts an installed, unchanged unit onto the checked-out code" {
    bash "$SCRIPT"
    : > "$CALLS"
    run bash "$SCRIPT" --restart
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'systemctl restart jit-dispatcher.service' "$CALLS")" -eq 1 ]
    ! grep -q 'daemon-reload' "$CALLS"
}

@test "--restart on a changed unit restarts once, not twice" {
    bash "$SCRIPT"
    echo "# changed" >> "$UNIT"
    : > "$CALLS"
    run bash "$SCRIPT" --restart
    [ "$status" -eq 0 ]
    [ "$(grep -cx 'systemctl restart jit-dispatcher.service' "$CALLS")" -eq 1 ]
    grep -qx 'systemctl daemon-reload' "$CALLS"
}

@test "--restart on a first install starts the unit and does not restart it" {
    run bash "$SCRIPT" --restart
    [ "$status" -eq 0 ]
    grep -qx 'systemctl enable --now jit-dispatcher.service' "$CALLS"
    ! grep -q 'systemctl restart' "$CALLS"
}

@test "--restart still checks the token and enrolment before it touches systemd" {
    bash "$SCRIPT"
    cat > "$HOME/.local/bin/bws" <<'STUB'
#!/usr/bin/env bash
echo '[{"key":"something-else","value":"x"}]'
STUB
    : > "$CALLS"
    run bash "$SCRIPT" --restart
    [ "$status" -ne 0 ]
    ! grep -q systemctl "$CALLS"
}

@test "an unknown argument is refused before anything runs" {
    run bash "$SCRIPT" --nonsense
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage"* ]]
    [ ! -e "$UNIT" ]
}

@test "refuses to run without bws" {
    rm "$HOME/.local/bin/bws"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"bws"* ]]
}

@test "refuses to run without the Bitwarden token file" {
    rm "$HOME/.bws_token"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *".bws_token"* ]]
}

@test "never prints a secret" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" != *"ghp_fake"* ]]
    [[ "$output" != *"machine-token"* ]]
}

@test "the unit joins the CI slice and leaves running jobs alone on a restart" {
    grep -qx 'Slice=homelab-ci.slice' "$SRC_DIR/jit-dispatcher.service"
    grep -qx 'KillMode=process' "$SRC_DIR/jit-dispatcher.service"
    grep -qx 'User=runner' "$SRC_DIR/jit-dispatcher.service"
    grep -qx 'ExecStart=/home/runner/.local/share/fnm/aliases/default/bin/node src/main.ts' "$SRC_DIR/jit-dispatcher.service"
}

@test "the V8 heap is capped, so a leak ends in a restart and not a slow climb" {
    grep -qx 'Environment=NODE_OPTIONS=--max-old-space-size=160' "$SRC_DIR/jit-dispatcher.service"
}

@test "oomd leaves the dispatcher for last: its runners are units of their own, not part of its cgroup" {
    grep -qx 'ManagedOOMPreference=avoid' "$SRC_DIR/jit-dispatcher.service"
}

@test "the unit is not hardened in a way that would break the jobs it runs" {
    ! grep -Eq '^(NoNewPrivileges|ProtectHome|ProtectSystem|PrivateTmp)=' "$SRC_DIR/jit-dispatcher.service"
}

@test "the unit passes systemd-analyze verify" {
    command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
    sed "s#/home/runner#$HOME#g" "$SRC_DIR/jit-dispatcher.service" > "$BATS_TEST_TMPDIR/jit-dispatcher.service"
    mkdir -p "$HOME/repos/jit-runners/services/jit-dispatcher"
    run systemd-analyze verify "$BATS_TEST_TMPDIR/jit-dispatcher.service"
    [ -z "$output" ] || [[ "$output" != *"jit-dispatcher.service"* ]]
}

@test "links the Trivy refresh units into the user's systemd directory, so a pull updates them" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(readlink "$USER_UNITS/trivy-refresh.service")" = "$SRC_DIR/trivy-refresh.service" ]
    [ "$(readlink "$USER_UNITS/trivy-refresh.timer")" = "$SRC_DIR/trivy-refresh.timer" ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    grep -qx 'systemctl --user enable --now trivy-refresh.timer' "$CALLS"
}

@test "a cold Trivy cache starts one refresh now, without waiting for it" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user start --no-block trivy-refresh.service' "$CALLS"
}

@test "a warm Trivy cache is not refreshed on install" {
    mkdir -p "$JIT_TOOL_CACHE_DIR/trivy.generations/20260101T000000Z/db"
    echo database > "$JIT_TOOL_CACHE_DIR/trivy.generations/20260101T000000Z/db/trivy.db"
    ln -s "$JIT_TOOL_CACHE_DIR/trivy.generations/20260101T000000Z" "$JIT_TOOL_CACHE_DIR/trivy"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    if grep -q 'start --no-block trivy-refresh.service' "$CALLS"; then false; fi
}

@test "re-running changes nothing about the Trivy units" {
    bash "$SCRIPT"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    if grep -q -- '--user' "$CALLS" && grep -q -- '--user daemon-reload\|--user enable' "$CALLS"; then false; fi
}

@test "a failure to start the first refresh does not fail the install: the timer retries" {
    cat > "$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
[[ "\$*" == *"--no-block"* ]] && exit 1
case "\$*" in *is-enabled*) [ -f "$STATE/enabled" ] ;; *enable*) touch "$STATE/enabled" ;; *) exit 0 ;; esac
STUB
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "the Trivy refresh service runs at idle I/O priority and is a oneshot" {
    grep -qx 'Type=oneshot' "$SRC_DIR/trivy-refresh.service"
    grep -qx 'IOSchedulingClass=idle' "$SRC_DIR/trivy-refresh.service"
    grep -qx 'ExecStart=%h/repos/jit-runners/services/catchup-lane/catchup-heavy.sh %h/repos/jit-runners/services/jit-dispatcher/trivy-refresh.sh' "$SRC_DIR/trivy-refresh.service"
    [ -x "$SRC_DIR/trivy-refresh.sh" ]
}

@test "the Trivy refresh service starts after the network and its neighbours, with its own job limit and a start timeout that covers the lane wait" {
    grep -qx 'After=network-online.target loop-state-mcp.service ops-hub.service t3code.service' "$SRC_DIR/trivy-refresh.service"
    grep -qx 'Environment=CATCHUP_JOB_MAX_SEC=1200' "$SRC_DIR/trivy-refresh.service"
    # Lane wait 7200 + I/O wait 900 + job limit 1200 + kill grace 30 = 9330 s.
    grep -qx 'TimeoutStartSec=156min' "$SRC_DIR/trivy-refresh.service"
}

@test "the catch-up wrapper stops a job at its own run-time limit" {
    printf '7200.00 0.00\n' > "$BATS_TEST_TMPDIR/uptime"
    CATCHUP_UPTIME_FILE="$BATS_TEST_TMPDIR/uptime" CATCHUP_JOB_MAX_SEC=1 \
        run bash "$BATS_TEST_DIRNAME/../catchup-lane/catchup-heavy.sh" sleep 30
    [ "$status" -eq 124 ]
}

@test "the Trivy refresh timer runs every six hours, in Sydney time, and catches up after downtime" {
    grep -Fqx 'OnCalendar=*-*-* 00/6:20:00 Australia/Sydney' "$SRC_DIR/trivy-refresh.timer"
    grep -qx 'Persistent=true' "$SRC_DIR/trivy-refresh.timer"
    grep -qx 'WantedBy=timers.target' "$SRC_DIR/trivy-refresh.timer"
}

@test "the Trivy refresh units pass systemd-analyze verify" {
    command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
    local repo="$BATS_TEST_TMPDIR/repo"
    mkdir -p "$repo/services/jit-dispatcher" "$repo/services/catchup-lane"
    cp "$SRC_DIR/trivy-refresh.sh" "$repo/services/jit-dispatcher/trivy-refresh.sh"
    cp "$REAL_DIR/../catchup-lane/catchup-heavy.sh" "$REAL_DIR/../catchup-lane/catchup-lane.sh" "$repo/services/catchup-lane/"
    sed "s|%h/repos/jit-runners|$repo|" "$SRC_DIR/trivy-refresh.service" > "$BATS_TEST_TMPDIR/trivy-refresh.service"
    cp "$SRC_DIR/trivy-refresh.timer" "$BATS_TEST_TMPDIR/"
    run systemd-analyze verify --user "$BATS_TEST_TMPDIR/trivy-refresh.service" "$BATS_TEST_TMPDIR/trivy-refresh.timer"
    [ -z "$output" ] || [[ "$output" != *"trivy-refresh"* ]]
}

@test "links the lease job-slots units into the user's systemd directory, so a pull updates them" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(readlink "$USER_UNITS/lease-job-slots.service")" = "$SRC_DIR/lease-job-slots.service" ]
    [ "$(readlink "$USER_UNITS/lease-job-slots.timer")" = "$SRC_DIR/lease-job-slots.timer" ]
    grep -qx 'systemctl --user enable --now lease-job-slots.timer' "$CALLS"
}

@test "the retired laptop job-slots timer is disabled and unlinked before the lease timer is enabled, so two timers never write job-slots" {
    mkdir -p "$USER_UNITS/timers.target.wants"
    ln -s "$SRC_DIR/laptop-job-slots.service" "$USER_UNITS/laptop-job-slots.service"
    ln -s "$SRC_DIR/laptop-job-slots.timer" "$USER_UNITS/laptop-job-slots.timer"
    ln -s "$USER_UNITS/laptop-job-slots.timer" "$USER_UNITS/timers.target.wants/laptop-job-slots.timer"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$USER_UNITS/laptop-job-slots.service" ] && [ ! -L "$USER_UNITS/laptop-job-slots.service" ]
    [ ! -e "$USER_UNITS/laptop-job-slots.timer" ] && [ ! -L "$USER_UNITS/laptop-job-slots.timer" ]
    [ ! -L "$USER_UNITS/timers.target.wants/laptop-job-slots.timer" ]
    grep -qx 'systemctl --user disable --now laptop-job-slots.timer' "$CALLS"
    disable_line=$(grep -nx 'systemctl --user disable --now laptop-job-slots.timer' "$CALLS" | head -1 | cut -d: -f1)
    enable_line=$(grep -nx 'systemctl --user enable --now lease-job-slots.timer' "$CALLS" | head -1 | cut -d: -f1)
    [ "$disable_line" -lt "$enable_line" ]
}

@test "with no retired laptop units on the box, nothing is disabled or stopped" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    if grep -E '(disable|stop).*laptop-job-slots' "$CALLS"; then false; fi
}

@test "a retired laptop unit left in the failed state is reset, even once its links are already gone" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user reset-failed laptop-job-slots.service laptop-job-slots.timer' "$CALLS"
}

@test "a failing reset-failed of the retired laptop units does not stop the install" {
    cat > "$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
[[ "\$*" == *"reset-failed"* ]] && exit 1
case "\$*" in *is-enabled*) [ -f "$STATE/enabled" ] ;; *enable*) touch "$STATE/enabled" ;; *) exit 0 ;; esac
STUB
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user enable --now lease-job-slots.timer' "$CALLS"
}

@test "a failure to disable the retired laptop timer does not stop the install, and its links still go" {
    mkdir -p "$USER_UNITS"
    ln -s "$SRC_DIR/laptop-job-slots.timer" "$USER_UNITS/laptop-job-slots.timer"
    cat > "$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
[[ "\$*" == *"disable --now laptop-job-slots.timer"* ]] && exit 1
case "\$*" in *is-enabled*) [ -f "$STATE/enabled" ] ;; *enable*) touch "$STATE/enabled" ;; *) exit 0 ;; esac
STUB
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -L "$USER_UNITS/laptop-job-slots.timer" ]
    grep -qx 'systemctl --user enable --now lease-job-slots.timer' "$CALLS"
}

@test "a newly enabled lease job-slots timer runs the script once now, without waiting for it" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user start --no-block lease-job-slots.service' "$CALLS"
}

@test "re-running changes nothing about the lease job-slots units, and does not run the script again" {
    bash "$SCRIPT"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    if grep -Eq -- '--user (enable|start).*lease-job-slots|--user daemon-reload' "$CALLS"; then false; fi
}

@test "a failure to start the first lease job-slots run does not fail the install: the timer runs it within two minutes" {
    cat > "$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
[[ "\$*" == *"start --no-block lease-job-slots.service"* ]] && exit 1
case "\$*" in *is-enabled*) [ -f "$STATE/enabled" ] ;; *enable*) touch "$STATE/enabled" ;; *) exit 0 ;; esac
STUB
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user enable --now lease-job-slots.timer' "$CALLS"
}

@test "the lease job-slots service is a oneshot at idle priority running the script from the deploy copy" {
    grep -qx 'Type=oneshot' "$SRC_DIR/lease-job-slots.service"
    grep -qx 'IOSchedulingClass=idle' "$SRC_DIR/lease-job-slots.service"
    grep -qx 'ExecStart=%h/repos/jit-runners/services/jit-dispatcher/lease-job-slots.sh' "$SRC_DIR/lease-job-slots.service"
    [ -x "$SRC_DIR/lease-job-slots.sh" ]
}

@test "the lease job-slots timer fires every two minutes, from boot, and is not Persistent" {
    grep -qx 'OnBootSec=30s' "$SRC_DIR/lease-job-slots.timer"
    grep -qx 'OnUnitInactiveSec=2min' "$SRC_DIR/lease-job-slots.timer"
    grep -qx 'WantedBy=timers.target' "$SRC_DIR/lease-job-slots.timer"
    if grep -q '^Persistent=' "$SRC_DIR/lease-job-slots.timer"; then false; fi
}

@test "the lease job-slots units pass systemd-analyze verify" {
    command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
    mkdir -p "$HOME/repos/jit-runners/services/jit-dispatcher"
    cp "$SRC_DIR/lease-job-slots.sh" "$HOME/repos/jit-runners/services/jit-dispatcher/lease-job-slots.sh"
    cp "$SRC_DIR/lease-job-slots.service" "$SRC_DIR/lease-job-slots.timer" "$BATS_TEST_TMPDIR/"
    run systemd-analyze verify --user "$BATS_TEST_TMPDIR/lease-job-slots.service" "$BATS_TEST_TMPDIR/lease-job-slots.timer"
    [ -z "$output" ] || [[ "$output" != *"lease-job-slots"* ]]
}

@test "links the queue-watch units into the user's systemd directory and enables the weekly timer" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(readlink "$USER_UNITS/queue-watch.service")" = "$SRC_DIR/queue-watch.service" ]
    [ "$(readlink "$USER_UNITS/queue-watch.timer")" = "$SRC_DIR/queue-watch.timer" ]
    grep -qx 'systemctl --user enable --now queue-watch.timer' "$CALLS"
}

@test "installing the queue-watch timer does not run the check now: it reads a week of GitHub history" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    if grep -q 'queue-watch.service' <(grep -E 'systemctl --user (start|restart)' "$CALLS"); then false; fi
}

@test "re-running changes nothing about the queue-watch units" {
    bash "$SCRIPT"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    if grep -Eq -- '--user (enable|start).*queue-watch|--user daemon-reload' "$CALLS"; then false; fi
}

@test "the queue-watch service is a oneshot at idle priority running the check with the fnm node alias, from the deploy copy" {
    grep -qx 'Type=oneshot' "$SRC_DIR/queue-watch.service"
    grep -qx 'IOSchedulingClass=idle' "$SRC_DIR/queue-watch.service"
    grep -qx 'WorkingDirectory=%h/repos/jit-runners/services/jit-dispatcher' "$SRC_DIR/queue-watch.service"
    grep -qx 'ExecStart=%h/.local/share/fnm/aliases/default/bin/node src/queue-watch-main.ts' "$SRC_DIR/queue-watch.service"
    [ -f "$SRC_DIR/src/queue-watch-main.ts" ]
}

@test "the queue-watch service retries a run that read only some repos, so a spent rate-limit window does not leave it failed" {
    # 23 Nov 2026: the token had 499 calls left at 09:35 and its window reset at 09:38, so 17 of 19 repos went
    # unread and the unit sat failed until the next Monday.
    grep -qx 'Restart=on-failure' "$SRC_DIR/queue-watch.service"
    grep -qx 'RestartSec=10min' "$SRC_DIR/queue-watch.service"
    grep -qx 'StartLimitBurst=3' "$SRC_DIR/queue-watch.service"
    grep -qx 'StartLimitIntervalSec=2h' "$SRC_DIR/queue-watch.service"
    # The limit and interval are unit settings: under [Service] systemd ignores them.
    awk '/^\[/{section=$0} /^StartLimit/{print section}' "$SRC_DIR/queue-watch.service" | sort -u | grep -qx '\[Unit\]'
}

@test "the queue-watch service timeout leaves room to pause across hourly rate-limit resets without restarting from repo 1" {
    grep -qx 'TimeoutStartSec=3h' "$SRC_DIR/queue-watch.service"
}

@test "the queue-watch timer fires Mondays 09:30 Sydney, and catches up after downtime" {
    grep -qx 'OnCalendar=Mon \*-\*-\* 09:30:00 Australia/Sydney' "$SRC_DIR/queue-watch.timer"
    grep -qx 'Persistent=true' "$SRC_DIR/queue-watch.timer"
    grep -qx 'WantedBy=timers.target' "$SRC_DIR/queue-watch.timer"
}

@test "the queue-watch units pass systemd-analyze verify" {
    command -v systemd-analyze >/dev/null || skip "systemd-analyze not installed"
    mkdir -p "$HOME/repos/jit-runners/services/jit-dispatcher"
    cp "$SRC_DIR/queue-watch.service" "$SRC_DIR/queue-watch.timer" "$BATS_TEST_TMPDIR/"
    run systemd-analyze verify --user "$BATS_TEST_TMPDIR/queue-watch.service" "$BATS_TEST_TMPDIR/queue-watch.timer"
    [ -z "$output" ] || [[ "$output" != *"queue-watch"* ]]
}

@test "a promotion that changes the Trivy refresh timer under a correct link reloads systemd and restarts it" {
    bash "$SCRIPT"
    echo trivy-refresh.timer > "$STATE/stale"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    grep -qx 'systemctl --user restart trivy-refresh.timer' "$CALLS"
    [ "$(grep -c -- '--user restart' "$CALLS")" -eq 1 ]
    [ "$(grep -n -- '--user daemon-reload' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -n -- '--user restart' "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "a promotion that changes the Trivy refresh service under a correct link reloads systemd and restarts no timer" {
    bash "$SCRIPT"
    echo trivy-refresh.service > "$STATE/stale"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    if grep -q -- '--user restart' "$CALLS"; then false; fi
}

@test "a promotion that changes the lease job-slots timer under a correct link reloads systemd and restarts it" {
    bash "$SCRIPT"
    echo lease-job-slots.timer > "$STATE/stale"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    grep -qx 'systemctl --user restart lease-job-slots.timer' "$CALLS"
    [ "$(grep -c -- '--user restart' "$CALLS")" -eq 1 ]
    [ "$(grep -n -- '--user daemon-reload' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -n -- '--user restart' "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "a promotion that changes the lease job-slots service under a correct link reloads systemd and restarts no timer" {
    bash "$SCRIPT"
    echo lease-job-slots.service > "$STATE/stale"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    if grep -q -- '--user restart' "$CALLS"; then false; fi
}

@test "a promotion that changes the queue-watch timer under a correct link reloads systemd and restarts it" {
    bash "$SCRIPT"
    echo queue-watch.timer > "$STATE/stale"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    grep -qx 'systemctl --user restart queue-watch.timer' "$CALLS"
    [ "$(grep -c -- '--user restart' "$CALLS")" -eq 1 ]
    [ "$(grep -n -- '--user daemon-reload' "$CALLS" | head -1 | cut -d: -f1)" -lt "$(grep -n -- '--user restart' "$CALLS" | head -1 | cut -d: -f1)" ]
}

@test "a promotion that changes the queue-watch service under a correct link reloads systemd and restarts no timer" {
    bash "$SCRIPT"
    echo queue-watch.service > "$STATE/stale"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
    if grep -q -- '--user restart' "$CALLS"; then false; fi
}

@test "links the dispatcher-watch units into the user's systemd directory and enables the five-minute timer" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(readlink "$USER_UNITS/dispatcher-watch.service")" = "$SRC_DIR/dispatcher-watch.service" ]
    [ "$(readlink "$USER_UNITS/dispatcher-watch.timer")" = "$SRC_DIR/dispatcher-watch.timer" ]
    grep -qx 'systemctl --user enable --now dispatcher-watch.timer' "$CALLS"
}

@test "re-running changes nothing about the dispatcher-watch units" {
    bash "$SCRIPT"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    if grep -Eq -- '--user (enable|start).*dispatcher-watch|--user daemon-reload' "$CALLS"; then false; fi
}

@test "the dispatcher-watch timer is installed after the dispatcher is up, so a first install never alerts on a unit it has not started" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    start_line="$(grep -n 'systemctl enable --now jit-dispatcher.service' "$CALLS" | head -1 | cut -d: -f1)"
    watch_line="$(grep -n 'enable --now dispatcher-watch.timer' "$CALLS" | head -1 | cut -d: -f1)"
    [ -n "$start_line" ] && [ -n "$watch_line" ] && [ "$start_line" -lt "$watch_line" ]
}
