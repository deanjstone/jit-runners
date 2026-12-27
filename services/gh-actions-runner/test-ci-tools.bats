#!/usr/bin/env bats
# Tests for check-ci-tools.sh and ci-tools.list: a runner job shell, which has no
# ~/.local/bin and no login-shell PATH, must find every tool CI relies on. The script is run against
# a throwaway tool directory standing in for the system PATH, and a throwaway list.
# Run: bats services/gh-actions-runner/test-ci-tools.bats

DIR="$BATS_TEST_DIRNAME"
SCRIPT="$DIR/check-ci-tools.sh"
LIST="$DIR/ci-tools.list"

setup() {
    WORK="$(mktemp -d)"
    SYSTEM_BIN="$WORK/system-bin"
    USER_BIN="$WORK/home/.local/bin"
    mkdir -p "$SYSTEM_BIN" "$USER_BIN"
    FAKE_LIST="$WORK/ci-tools.list"
    printf '# a comment\n\nalpha alpha-pkg\nbeta -\n' > "$FAKE_LIST"
}

teardown() {
    rm -rf "$WORK"
}

stub() {
    printf '#!/bin/sh\n' > "$1/$2"
    chmod +x "$1/$2"
}

run_check() {
    run env CI_TOOLS_LIST="$FAKE_LIST" CI_JOB_PATH="$SYSTEM_BIN" bash "$SCRIPT" "$@"
}

@test "passes when every listed tool is on the job PATH" {
    stub "$SYSTEM_BIN" alpha
    stub "$SYSTEM_BIN" beta
    run_check
    [ "$status" -eq 0 ]
    grep -q "✓ alpha → $SYSTEM_BIN/alpha" <<< "$output"
    grep -q "✓ beta → $SYSTEM_BIN/beta" <<< "$output"
    [ "${lines[-1]}" = "ci-tools: ok (2 tools)" ]
}

@test "fails and names the tool when one is missing, with its apt package" {
    stub "$SYSTEM_BIN" beta
    run_check
    [ "$status" -eq 1 ]
    grep -q "✗ alpha: not on the job PATH ($SYSTEM_BIN); apt package alpha-pkg" <<< "$output"
    [ "${lines[-1]}" = "ci-tools: 1 of 2 tools missing: alpha" ]
}

@test "reports every missing tool, not just the first" {
    run_check
    [ "$status" -eq 1 ]
    [ "${lines[-1]}" = "ci-tools: 2 of 2 tools missing: alpha beta" ]
}

@test "a tool with no apt package is reported without one" {
    stub "$SYSTEM_BIN" alpha
    run_check
    [ "$status" -eq 1 ]
    grep -q "✗ beta: not on the job PATH ($SYSTEM_BIN)$" <<< "$output"
}

@test "a tool only in ~/.local/bin does not count when the job PATH lacks it (the #492 failure)" {
    stub "$USER_BIN" alpha
    stub "$SYSTEM_BIN" beta
    run env HOME="$WORK/home" PATH="$USER_BIN:$PATH" CI_TOOLS_LIST="$FAKE_LIST" CI_JOB_PATH="$SYSTEM_BIN" bash "$SCRIPT"
    [ "$status" -eq 1 ]
    grep -q '✗ alpha' <<< "$output"
}

@test "the caller's PATH does not leak into the job shell" {
    stub "$USER_BIN" alpha
    stub "$SYSTEM_BIN" beta
    run env PATH="$USER_BIN:$PATH" CI_TOOLS_LIST="$FAKE_LIST" CI_JOB_PATH="$SYSTEM_BIN" bash "$SCRIPT"
    [ "$status" -eq 1 ]
}

@test "default job PATH is the one the runner template's .env gives a job: fnm alias, system dirs, ~/.local/bin" {
    run env HOME="$WORK/home" CI_TOOLS_LIST="$FAKE_LIST" bash "$SCRIPT" --print-path
    [ "$status" -eq 0 ]
    [ "$output" = "$WORK/home/.local/share/fnm/aliases/default/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$WORK/home/.local/bin" ]
}

@test "the default job PATH matches the PATH runner-env.sh --template writes, so the check cannot drift from a real job" {
    mkdir -p "$WORK/home/template"
    run env HOME="$WORK/home" bash "$DIR/runner-env.sh" --template "$WORK/home/template"
    [ "$status" -eq 0 ]
    env_path="$(sed -n 's/^PATH=//p' "$WORK/home/template/.env")"
    run env HOME="$WORK/home" CI_TOOLS_LIST="$FAKE_LIST" bash "$SCRIPT" --print-path
    [ "$status" -eq 0 ]
    # runner-env.sh also keeps /snap/bin; the check's PATH is that one without it.
    [ "${env_path/:\/snap\/bin/}" = "$output" ]
}

@test "--apt-packages prints the list's apt packages, one per line" {
    run env CI_TOOLS_LIST="$FAKE_LIST" bash "$SCRIPT" --apt-packages
    [ "$status" -eq 0 ]
    [ "$output" = "alpha-pkg" ]
}

@test "a missing list file is an error, not a pass" {
    run env CI_TOOLS_LIST="$WORK/nope" bash "$SCRIPT"
    [ "$status" -eq 2 ]
    grep -q 'ci-tools: no list at' <<< "$output"
}

@test "an empty list is an error, not a pass" {
    printf '# nothing\n' > "$FAKE_LIST"
    run_check
    [ "$status" -eq 2 ]
    grep -q 'ci-tools: no tools in' <<< "$output"
}

@test "an unknown argument is a usage error" {
    run bash "$SCRIPT" --nope
    [ "$status" -eq 2 ]
}

@test "the real list names sqlite3, bats, jq, gh, pwsh, pnpm and bws" {
    for tool in sqlite3 bats jq gh pwsh pnpm bws; do
        grep -qE "^$tool( |$)" "$LIST"
    done
}

@test "the real list puts sqlite3, bats and jq under apt, so a rebuilt host gets them" {
    run env CI_TOOLS_LIST="$LIST" bash "$SCRIPT" --apt-packages
    [ "$status" -eq 0 ]
    for pkg in sqlite3 bats jq; do
        grep -qx "$pkg" <<< "$output"
    done
}

@test "provision-ci-tools.sh installs the list's apt packages" {
    grep -q -e 'check-ci-tools.sh" --apt-packages' "$DIR/provision-ci-tools.sh"
    grep -q 'apt-get install' "$DIR/provision-ci-tools.sh"
}
