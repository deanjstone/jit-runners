#!/usr/bin/env bats
# Tests for runner-env.sh against throwaway runner directories under a fake $HOME.
# Run: bats services/gh-actions-runner/test-runner-env.bats

SCRIPT="$BATS_TEST_DIRNAME/runner-env.sh"
HOOK_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd)"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"
    ALIAS_BIN="$HOME/.local/share/fnm/aliases/default/bin"
}

make_runner() {
    local dir="$HOME/$1"
    mkdir -p "$dir"
    printf 'LANG=en_GB.UTF-8\n' > "$dir/.env"
    echo '{}' > "$dir/.runner"
    echo "$dir"
}

@test "a fresh runner gets PATH, the git config and both job hooks" {
    dir=$(make_runner actions-runner-x)
    run bash "$SCRIPT" "$dir"
    [ "$status" -eq 0 ]
    [[ "$output" == *"restart"* ]]
    grep -qx "PATH=$ALIAS_BIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin:$HOME/.local/bin" "$dir/.env"
    grep -qx "GIT_CONFIG_GLOBAL=$HOME/.gitconfig-runner" "$dir/.env"
    grep -qx "ACTIONS_RUNNER_HOOK_JOB_STARTED=$HOOK_DIR/job-started.sh" "$dir/.env"
    grep -qx "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=$HOOK_DIR/job-completed.sh" "$dir/.env"
    grep -qx 'LANG=en_GB.UTF-8' "$dir/.env"
}

@test "re-running changes nothing and asks for no restart" {
    dir=$(make_runner actions-runner-x)
    bash "$SCRIPT" "$dir"
    before=$(cat "$dir/.env")
    run bash "$SCRIPT" "$dir"
    [ "$status" -eq 0 ]
    [[ "$output" != *"restart"* ]]
    [ "$(cat "$dir/.env")" = "$before" ]
}

@test "an existing PATH keeps its entries, with the fnm alias moved first" {
    dir=$(make_runner actions-runner-x)
    echo "PATH=/usr/bin:/opt/tool/bin:$ALIAS_BIN" >> "$dir/.env"
    bash "$SCRIPT" "$dir"
    grep -qx "PATH=$ALIAS_BIN:/usr/bin:/opt/tool/bin:$HOME/.local/bin" "$dir/.env"
    [ "$(grep -c '^PATH=' "$dir/.env")" -eq 1 ]
}

@test "--weight sets JOB_SLOT_WEIGHT, and a later run without it keeps it" {
    dir=$(make_runner actions-runner-x)
    bash "$SCRIPT" --weight 2 "$dir"
    grep -qx 'JOB_SLOT_WEIGHT=2' "$dir/.env"
    bash "$SCRIPT" "$dir"
    grep -qx 'JOB_SLOT_WEIGHT=2' "$dir/.env"
    bash "$SCRIPT" --weight 1 "$dir"
    grep -qx 'JOB_SLOT_WEIGHT=1' "$dir/.env"
    [ "$(grep -c '^JOB_SLOT_WEIGHT=' "$dir/.env")" -eq 1 ]
}

@test "--check reports drift, exits 1 and writes nothing" {
    dir=$(make_runner actions-runner-x)
    before=$(cat "$dir/.env")
    run bash "$SCRIPT" --check "$dir"
    [ "$status" -eq 1 ]
    [ "$(cat "$dir/.env")" = "$before" ]
}

@test "--check on a configured runner exits 0" {
    dir=$(make_runner actions-runner-x)
    bash "$SCRIPT" "$dir"
    run bash "$SCRIPT" --check "$dir"
    [ "$status" -eq 0 ]
}

@test "--all covers every registered runner and skips unregistered dirs" {
    a=$(make_runner actions-runner)
    b=$(make_runner actions-runner-ledger)
    mkdir -p "$HOME/actions-runner-unregistered"
    run bash "$SCRIPT" --all
    [ "$status" -eq 0 ]
    grep -q '^ACTIONS_RUNNER_HOOK_JOB_STARTED=' "$a/.env"
    grep -q '^ACTIONS_RUNNER_HOOK_JOB_STARTED=' "$b/.env"
    [ ! -e "$HOME/actions-runner-unregistered/.env" ]
}

@test "a directory with no .runner is refused" {
    mkdir -p "$HOME/not-a-runner"
    run bash "$SCRIPT" "$HOME/not-a-runner"
    [ "$status" -eq 2 ]
}

@test "the hooks it points at exist and are executable" {
    [ -x "$HOOK_DIR/job-started.sh" ]
    [ -x "$HOOK_DIR/job-completed.sh" ]
}

@test "each runner gets its own TMPDIR under its directory" {
    dir=$(make_runner actions-runner-x)
    bash "$SCRIPT" "$dir"
    grep -qx "TMPDIR=$dir/_tmp" "$dir/.env"
}

@test "every runner points pnpm at the one persistent store, for pnpm 11 and older" {
    dir=$(make_runner actions-runner-x)
    bash "$SCRIPT" "$dir"
    grep -qx "pnpm_config_store_dir=$HOME/.local/share/pnpm/store" "$dir/.env"
    grep -qx "npm_config_store_dir=$HOME/.local/share/pnpm/store" "$dir/.env"
    [ "$(grep -c '^pnpm_config_store_dir=' "$dir/.env")" -eq 1 ]
}

@test "every runner gets the runner/worker IPC timeout at its 300s maximum" {
    dir=$(make_runner actions-runner-x)
    bash "$SCRIPT" "$dir"
    grep -qx 'GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=300' "$dir/.env"
}

@test "a stale IPC timeout is replaced, not duplicated" {
    dir=$(make_runner actions-runner-x)
    echo 'GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=30' >> "$dir/.env"
    bash "$SCRIPT" "$dir"
    grep -qx 'GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=300' "$dir/.env"
    [ "$(grep -c '^GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=' "$dir/.env")" -eq 1 ]
}

# The JIT dispatcher copies one template directory per job (services/jit-dispatcher). It has no
# .runner, and the slot weight is the dispatcher's to set per repo, never the template's.
@test "--template configures a runner install that has no .runner" {
    mkdir -p "$HOME/jit-template"
    run bash "$SCRIPT" --template "$HOME/jit-template"
    [ "$status" -eq 0 ]
    grep -qx "ACTIONS_RUNNER_HOOK_JOB_STARTED=$HOOK_DIR/job-started.sh" "$HOME/jit-template/.env"
    grep -qx "PATH=$ALIAS_BIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin:$HOME/.local/bin" "$HOME/jit-template/.env"
    grep -qx 'GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=300' "$HOME/jit-template/.env"
}

@test "--template writes no JOB_SLOT_WEIGHT and strips one it finds" {
    mkdir -p "$HOME/jit-template"
    echo 'JOB_SLOT_WEIGHT=2' > "$HOME/jit-template/.env"
    bash "$SCRIPT" --template "$HOME/jit-template"
    ! grep -q '^JOB_SLOT_WEIGHT=' "$HOME/jit-template/.env"
}

@test "--template with --weight is a usage error" {
    mkdir -p "$HOME/jit-template"
    run bash "$SCRIPT" --template --weight 2 "$HOME/jit-template"
    [ "$status" -eq 2 ]
}

@test "--template re-run changes nothing, and --check agrees" {
    mkdir -p "$HOME/jit-template"
    bash "$SCRIPT" --template "$HOME/jit-template"
    before=$(cat "$HOME/jit-template/.env")
    run bash "$SCRIPT" --template "$HOME/jit-template"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/jit-template/.env")" = "$before" ]
    run bash "$SCRIPT" --template --check "$HOME/jit-template"
    [ "$status" -eq 0 ]
}

@test "--template does not stretch to --all" {
    run bash "$SCRIPT" --template --all
    [ "$status" -eq 2 ]
}

# an earlier issue: bws (and pnpm's ~/.local/bin link) live in ~/.local/bin, which a system service's job shell
# never has. A JIT job (one service's deploy) failed on `bws: command not found`.
@test "the job PATH ends with ~/.local/bin, after the system dirs, so it never shadows a system tool" {
    mkdir -p "$HOME/jit-template"
    bash "$SCRIPT" --template "$HOME/jit-template"
    path_line="$(sed -n 's/^PATH=//p' "$HOME/jit-template/.env")"
    [ "${path_line##*:}" = "$HOME/.local/bin" ]
    [[ "$path_line" == "$ALIAS_BIN:"* ]]
}

@test "~/.local/bin is added once, wherever an existing PATH already has it" {
    dir=$(make_runner actions-runner-x)
    echo "PATH=$HOME/.local/bin:/usr/bin" >> "$dir/.env"
    bash "$SCRIPT" "$dir"
    grep -qx "PATH=$ALIAS_BIN:$HOME/.local/bin:/usr/bin" "$dir/.env"
}

@test "a job shell with the template's PATH finds a tool that lives only in ~/.local/bin" {
    mkdir -p "$HOME/jit-template" "$HOME/.local/bin"
    printf '#!/bin/sh\n' > "$HOME/.local/bin/bws"
    chmod +x "$HOME/.local/bin/bws"
    bash "$SCRIPT" --template "$HOME/jit-template"
    path_line="$(sed -n 's/^PATH=//p' "$HOME/jit-template/.env")"
    run env -i PATH="$path_line" "$BASH" -c 'command -v bws'
    [ "$status" -eq 0 ]
    [ "$output" = "$HOME/.local/bin/bws" ]
}
