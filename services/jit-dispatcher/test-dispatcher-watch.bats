#!/usr/bin/env bats
# dispatcher-watch.sh against a stubbed systemctl, journalctl and curl, a fake $HOME and a fixture heartbeat
# Run: bats services/jit-dispatcher/test-dispatcher-watch.bats

SCRIPT="$BATS_TEST_DIRNAME/dispatcher-watch.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    STUB_BIN="$BATS_TEST_TMPDIR/stub-bin"
    SENT="$BATS_TEST_TMPDIR/sent.log"
    UNIT_STATE="$BATS_TEST_TMPDIR/unit-state"
    mkdir -p "$HOME/.argus" "$STUB_BIN"
    : >"$SENT"
    export DISPATCHER_WATCH_STATE="$BATS_TEST_TMPDIR/state"
    export DISPATCHER_WATCH_ENV_FILE="$HOME/.argus/brrr-webhook-secret.env"
    export DISPATCHER_WATCH_HEARTBEAT="$BATS_TEST_TMPDIR/heartbeat.json"
    export DISPATCHER_WATCH_NOW=1000000
    export DISPATCHER_WATCH_RECHECK_SEC=0
    printf 'BRRR_WEBHOOK_SECRET=br_usr_testsecret\n' >"$DISPATCHER_WATCH_ENV_FILE"
    printf 'active running 0\n' >"$UNIT_STATE"
    printf '{"at":"x"}\n' >"$DISPATCHER_WATCH_HEARTBEAT"
    touch -d "@$((DISPATCHER_WATCH_NOW - 20))" "$DISPATCHER_WATCH_HEARTBEAT"

    cat >"$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
# systemctl show -p ActiveState -p SubState -p NRestarts <unit>: Key=Value lines.
read -r active sub restarts < "$UNIT_STATE"
for arg in "\$@"; do
    case "\$arg" in
        ActiveState) echo "ActiveState=\$active" ;;
        SubState) echo "SubState=\$sub" ;;
        NRestarts) echo "NRestarts=\$restarts" ;;
    esac
done
STUB
    cat >"$STUB_BIN/journalctl" <<'STUB'
#!/usr/bin/env bash
echo "dispatcher failed: no Bitwarden secret named HOMELAB_JIT_DISPATCHER_TOKEN"
STUB
    cat >"$STUB_BIN/curl" <<STUB
#!/usr/bin/env bash
[[ -n "\${CURL_FAIL:-}" ]] && exit 22
while [[ \$# -gt 0 ]]; do
    case "\$1" in
        -H) echo "header: \$2" >>"$SENT"; shift 2 ;;
        -d) echo "body: \$2" >>"$SENT"; shift 2 ;;
        *) [[ "\$1" == http* ]] && echo "url: \$1" >>"$SENT"; shift ;;
    esac
done
STUB
    chmod +x "$STUB_BIN/systemctl" "$STUB_BIN/journalctl" "$STUB_BIN/curl"
    export PATH="$STUB_BIN:$PATH"
}

sent_count() { grep -c '^body:' "$SENT" || true; }
last_body() { grep '^body:' "$SENT" | tail -n1 | sed 's/^body: //'; }
field() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1" <<<"$(last_body)"; }

@test "an active dispatcher with a fresh heartbeat sends nothing and exits 0" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(sent_count)" -eq 0 ]
}

@test "a failed unit sends one time-sensitive failure push naming the state and the last journal line" {
    printf 'failed failed 5\n' >"$UNIT_STATE"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(sent_count)" -eq 1 ]
    [ "$(field interruption_level)" = "time-sensitive" ]
    [ "$(field filter_criteria)" = "failure" ]
    [ "$(field thread_id)" = "dispatcher-watch" ]
    [[ "$(field message)" == *"failed"* ]]
    [[ "$(field message)" == *"no Bitwarden secret named HOMELAB_JIT_DISPATCHER_TOKEN"* ]]
}

@test "a unit crash-looping in auto-restart is down too: the 26 Nov 2026 start-limit loop" {
    printf 'activating auto-restart 4\n' >"$UNIT_STATE"
    run bash "$SCRIPT"
    [ "$(sent_count)" -eq 1 ]
    [[ "$(field message)" == *"activating"* ]]
}

@test "never sends a critical push" {
    printf 'failed failed 5\n' >"$UNIT_STATE"
    run bash "$SCRIPT"
    ! grep -q critical "$SENT"
}

@test "authenticates with the bearer secret from the env file, not the command line" {
    printf 'failed failed 5\n' >"$UNIT_STATE"
    run bash "$SCRIPT"
    grep -q '^header: Authorization: Bearer br_usr_testsecret$' "$SENT"
    grep -q '^url: https://api.brrr.now/v1/send$' "$SENT"
}

@test "a unit that is down on the first look and active on the recheck is a restart, not an alert" {
    cat >"$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
# First look down, every later look up: a deploy restart.
count_file="$BATS_TEST_TMPDIR/calls"
n=\$(( \$(cat "\$count_file" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "\$count_file"
if [ "\$n" -le 1 ]; then active=activating; sub=start; else active=active; sub=running; fi
for arg in "\$@"; do
    case "\$arg" in
        ActiveState) echo "ActiveState=\$active" ;;
        SubState) echo "SubState=\$sub" ;;
        NRestarts) echo NRestarts=0 ;;
    esac
done
STUB
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(sent_count)" -eq 0 ]
}

@test "an active unit whose heartbeat is older than ten minutes is alive but not polling" {
    touch -d "@$((DISPATCHER_WATCH_NOW - 700))" "$DISPATCHER_WATCH_HEARTBEAT"
    run bash "$SCRIPT"
    [ "$(sent_count)" -eq 1 ]
    [[ "$(field message)" == *"not polling"* ]]
}

@test "an active unit with no heartbeat file is alive but not polling" {
    rm -f "$DISPATCHER_WATCH_HEARTBEAT"
    run bash "$SCRIPT"
    [ "$(sent_count)" -eq 1 ]
    [[ "$(field message)" == *"not polling"* ]]
}

@test "the same problem is pushed once, then again only after six hours" {
    printf 'failed failed 5\n' >"$UNIT_STATE"
    bash "$SCRIPT"
    DISPATCHER_WATCH_NOW=$((1000000 + 3600)) bash "$SCRIPT"
    [ "$(sent_count)" -eq 1 ]
    DISPATCHER_WATCH_NOW=$((1000000 + 21600)) bash "$SCRIPT"
    [ "$(sent_count)" -eq 2 ]
}

@test "a recovery after an alert sends one passive done push, then stays quiet" {
    printf 'failed failed 5\n' >"$UNIT_STATE"
    bash "$SCRIPT"
    printf 'active running 0\n' >"$UNIT_STATE"
    touch -d "@$((1000000 + 300 - 20))" "$DISPATCHER_WATCH_HEARTBEAT"
    DISPATCHER_WATCH_NOW=$((1000000 + 300)) bash "$SCRIPT"
    [ "$(sent_count)" -eq 2 ]
    [ "$(field interruption_level)" = "passive" ]
    [ "$(field filter_criteria)" = "done" ]
    DISPATCHER_WATCH_NOW=$((1000000 + 600)) bash "$SCRIPT"
    [ "$(sent_count)" -eq 2 ]
}

@test "a push that was not delivered is retried on the next run" {
    printf 'failed failed 5\n' >"$UNIT_STATE"
    CURL_FAIL=1 run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -s "$DISPATCHER_WATCH_STATE" ]
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(sent_count)" -eq 1 ]
}

@test "--dry-run prints the push, sends nothing and keeps no state" {
    printf 'failed failed 5\n' >"$UNIT_STATE"
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] would send"* ]]
    [ "$(sent_count)" -eq 0 ]
    [ ! -e "$DISPATCHER_WATCH_STATE" ]
}

@test "without a brrr env file the alert goes to the journal and the run still succeeds" {
    rm -f "$DISPATCHER_WATCH_ENV_FILE"
    printf 'failed failed 5\n' >"$UNIT_STATE"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(sent_count)" -eq 0 ]
    [[ "$output" == *"no brrr env file"* ]]
}

@test "the service is a oneshot at idle priority running the script from the deploy copy" {
    grep -qx 'Type=oneshot' "$BATS_TEST_DIRNAME/dispatcher-watch.service"
    grep -qx 'IOSchedulingClass=idle' "$BATS_TEST_DIRNAME/dispatcher-watch.service"
    grep -qx 'ExecStart=%h/repos/jit-runners/services/jit-dispatcher/dispatcher-watch.sh' "$BATS_TEST_DIRNAME/dispatcher-watch.service"
}

@test "the timer fires every five minutes in calendar time and catches up after downtime" {
    grep -qx 'OnCalendar=\*:0/5' "$BATS_TEST_DIRNAME/dispatcher-watch.timer"
    grep -qx 'Persistent=true' "$BATS_TEST_DIRNAME/dispatcher-watch.timer"
    grep -qx 'WantedBy=timers.target' "$BATS_TEST_DIRNAME/dispatcher-watch.timer"
}
