#!/usr/bin/env bats
# runner-watchdog.sh's check for a homelab job queued in a repo the JIT dispatcher does not serve
# (an earlier issue: deanjstone-hl/atto was missing from the enrolment, its first install sat queued for 409 minutes and held the
# promotion queue). Run as a process with gh, curl, systemctl and sudo stubbed and HOME faked; nothing reaches GitHub.
# Run: bats services/gh-actions-runner/test-runner-watchdog-unenrolled.bats

SCRIPT="$BATS_TEST_DIRNAME/runner-watchdog.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    STUBS="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$HOME/.config/homelab-ci" "$HOME/.cache/jit-dispatcher" "$STUBS"
    echo '{"repos":[{"repo":"deanjstone/a-app"},{"repo":"deanjstone-hl/t-app"}]}' > "$HOME/.config/homelab-ci/jit-dispatcher.json"
    echo '{"state":"running"}' > "$HOME/.cache/jit-dispatcher/heartbeat.json"
    echo device-token-value > "$HOME/board-token"

    # gh: `repo list <owner>` prints $STUBS/repos-<owner>; a runs call prints $STUBS/runs-<name>, a jobs call
    # $STUBS/jobs-<run id>. A file holding `fail` fails the call. The call's --jq runs through the real jq, so the
    # filter the script ships is the one under test. Every call is logged.
    cat > "$STUBS/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$STUBS/gh.log"
args=("\$@")
jq_expr=""
for i in "\${!args[@]}"; do [ "\${args[\$i]}" = --jq ] && jq_expr="\${args[\$((i+1))]}"; done
case "\$1 \$2" in
    "repo list") file="$STUBS/repos-\$3" ;;
    "api repos/"*)
        path="\$2"
        if [[ "\$path" == */actions/runs/*/jobs* ]]; then
            id="\${path#*/actions/runs/}"; file="$STUBS/jobs-\${id%%/*}"
        else
            name="\${path#repos/*/}"; file="$STUBS/runs-\${name%%/*}"
        fi ;;
    *) exit 1 ;;
esac
if [ ! -f "\$file" ]; then
    [ "\$1" = repo ] && exit 1
    file="$STUBS/empty"; echo '{"workflow_runs":[],"jobs":[]}' > "\$file"
fi
[ "\$(cat "\$file")" = fail ] && exit 1
if [ "\$1" = repo ]; then
    jq -R '{nameWithOwner: .}' "\$file" | jq -s . > "$STUBS/listing"; file="$STUBS/listing"
fi
if [ -n "\$jq_expr" ]; then jq -r "\$jq_expr" "\$file"; else cat "\$file"; fi
STUB
    cat > "$STUBS/systemctl" <<STUB
#!/usr/bin/env bash
[ "\$1" = is-enabled ] && [ -f "$STUBS/unit.enabled" ] && exit 0
[ "\$1" = is-active ] && { echo active; exit 0; }
exit 1
STUB
    printf '#!/bin/sh\necho "$@" >> "%s/curl.log"\n' "$STUBS" > "$STUBS/curl"
    printf '#!/bin/sh\necho "$@" >> "%s/sudo.log"\n' "$STUBS" > "$STUBS/sudo"
    chmod +x "$STUBS"/*
    touch "$STUBS/unit.enabled" "$STUBS/gh.log" "$STUBS/curl.log" "$STUBS/sudo.log"

    export RUNNER_WATCHDOG_STATE="$BATS_TEST_TMPDIR/state"
    export RUNNER_WATCHDOG_UNENROLLED_STATE="$BATS_TEST_TMPDIR/unenrolled"
    export RUNNER_WATCHDOG_UNENROLLED_INTERVAL_SEC=0
    export RUNNER_WATCHDOG_BOARD_TOKEN_FILE="$HOME/board-token"
    export RUNNER_WATCHDOG_BOARD_URL=https://board.test
    export RUNNER_WATCHDOG_RECHECK_SEC=0

    echo deanjstone-hl/atto > "$STUBS/repos-deanjstone-hl"
    echo deanjstone-hl/t-app >> "$STUBS/repos-deanjstone-hl"
    echo deanjstone/a-app > "$STUBS/repos-deanjstone"
}

# A queued run $2 in repo $1, created $3 minutes ago.
queued_run() {
    printf '{"workflow_runs":[{"id":%s,"created_at":"%s"}]}\n' "$2" "$(date -u -d "$3 minutes ago" +%Y-%m-%dT%H:%M:%SZ)" > "$STUBS/runs-$1"
}

# The jobs of run $1, with queued jobs carrying the labels $2 (a JSON list).
jobs_of() {
    printf '{"jobs":[{"status":"queued","labels":%s},{"status":"completed","labels":["self-hosted","homelab","deploy"]}]}\n' "$2" > "$STUBS/jobs-$1"
}

run_watchdog() {
    PATH="$STUBS:$PATH" run bash "$SCRIPT"
}

called() { grep -q -- "$1" "$STUBS/$2.log"; }
not_called() { ! called "$@"; }

@test "a homelab deploy job queued in a repo outside the enrolment is flagged, naming the repo and the run" {
    queued_run atto 45389078809 409
    jobs_of 45389078809 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"deanjstone-hl/atto"* ]]
    [[ "$output" == *"45389078809"* ]]
    [[ "$output" == *"not in the dispatcher enrolment"* ]]
}

@test "the flag is posted to the notice board as a warning for the homelab repo" {
    queued_run atto 45389078809 409
    jobs_of 45389078809 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    called "https://board.test/mcp" curl
    called "board_post" curl
    called "warning" curl
    called "deanjstone-hl/atto" curl
}

@test "the board token never reaches the transcript or the journal" {
    queued_run atto 45389078809 409
    jobs_of 45389078809 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [[ "$output" != *"device-token-value"* ]]
    # Nor the process list: curl gets the header on stdin, never in its arguments.
    not_called device-token-value curl
}

@test "a repo that is enrolled is not looked at here: the dispatcher's own checks cover it" {
    queued_run t-app 111 409
    jobs_of 111 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" != *"not in the dispatcher enrolment"* ]]
    # The dispatcher's check reads this run's jobs once; the unenrolled check must not read them a second time.
    [ "$(grep -c "actions/runs/111/jobs" "$STUBS/gh.log")" -eq 1 ]
}

@test "the enrolment match ignores letter case" {
    echo '{"repos":[{"repo":"Acme/Atto"}]}' > "$HOME/.config/homelab-ci/jit-dispatcher.json"
    queued_run atto 222 409
    jobs_of 222 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" != *"not in the dispatcher enrolment"* ]]
}

@test "a queued job for a GitHub-hosted runner is not flagged" {
    queued_run atto 333 409
    jobs_of 333 '["ubuntu-latest"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" != *"not in the dispatcher enrolment"* ]]
    [ ! -s "$STUBS/curl.log" ]
}

@test "a run queued for less than the threshold is not flagged and its jobs are not read" {
    queued_run atto 444 2
    jobs_of 444 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" != *"not in the dispatcher enrolment"* ]]
    not_called "actions/runs/444/jobs" gh
}

@test "an archived repo is never asked about: the listing leaves archived repos out" {
    run_watchdog
    [ "$status" -eq 0 ]
    called "repo list deanjstone-hl" gh
    called "no-archived" gh
}

@test "both owners of the enrolment are listed" {
    run_watchdog
    called "repo list deanjstone " gh
    called "repo list deanjstone-hl " gh
}

@test "the same queued run is posted once however often the watchdog sees it" {
    queued_run atto 555 409
    jobs_of 555 '["self-hosted","homelab","deploy"]'
    run_watchdog
    run_watchdog
    [ "$(grep -c board_post "$STUBS/curl.log")" -eq 1 ]
}

@test "a second pass inside the interval makes no GitHub call" {
    export RUNNER_WATCHDOG_UNENROLLED_INTERVAL_SEC=1800
    queued_run atto 666 409
    jobs_of 666 '["self-hosted","homelab","deploy"]'
    run_watchdog
    : > "$STUBS/gh.log"
    run_watchdog
    [ "$status" -eq 0 ]
    not_called "repo list" gh
}

@test "a repo listing that fails is a warning, not a pass and not a crash" {
    echo fail > "$STUBS/repos-deanjstone-hl"
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN"* ]]
    [[ "$output" == *"could not list"* ]]
}

@test "a queued-runs read that fails is a warning and the next repo is still checked" {
    echo fail > "$STUBS/runs-config"
    echo fail > "$STUBS/runs-atto"
    echo deanjstone-hl/aaa-first > "$STUBS/repos-deanjstone-hl"
    echo deanjstone-hl/atto >> "$STUBS/repos-deanjstone-hl"
    queued_run aaa-first 777 409
    jobs_of 777 '["self-hosted","homelab"]'
    echo fail > "$STUBS/runs-atto"
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARN deanjstone-hl/atto: could not read queued runs"* ]]
    [[ "$output" == *"deanjstone-hl/aaa-first"* ]]
}

@test "a board that cannot be reached leaves the flag in the journal" {
    printf '#!/bin/sh\nexit 7\n' > "$STUBS/curl"
    queued_run atto 888 409
    jobs_of 888 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"not in the dispatcher enrolment"* ]]
    [[ "$output" == *"could not post"* ]]
}

@test "with no board token file the flag is journal only" {
    rm "$HOME/board-token"
    queued_run atto 999 409
    jobs_of 999 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" == *"not in the dispatcher enrolment"* ]]
    [ ! -s "$STUBS/curl.log" ]
}

@test "dry run reports the flag and posts nothing" {
    queued_run atto 1010 409
    jobs_of 1010 '["self-hosted","homelab","deploy"]'
    RUNNER_WATCHDOG_DRY_RUN=1 PATH="$STUBS:$PATH" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"not in the dispatcher enrolment"* ]]
    [ ! -s "$STUBS/curl.log" ]
}

@test "a dispatcher that is not enabled is none of the watchdog's business" {
    rm "$STUBS/unit.enabled"
    queued_run atto 1111 409
    jobs_of 1111 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" != *"not in the dispatcher enrolment"* ]]
    not_called "repo list" gh
}

@test "an unreadable enrolment skips the check rather than flagging every repo" {
    echo 'not json' > "$HOME/.config/homelab-ci/jit-dispatcher.json"
    queued_run atto 1212 409
    jobs_of 1212 '["self-hosted","homelab","deploy"]'
    run_watchdog
    [ "$status" -eq 0 ]
    [[ "$output" != *"not in the dispatcher enrolment"* ]]
}
