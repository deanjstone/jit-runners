#!/usr/bin/env bats
# Tests for runner-prune.sh against throwaway runner directories under a fake $HOME.
# Run: bats services/gh-actions-runner/test-runner-prune.bats

SCRIPT="$BATS_TEST_DIRNAME/runner-prune.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"
    pids=()

    # journalctl prints journal-<n> on its n-th call, falling back to the last
    # one written, so a test can change what the journal says between reads.
    # Every runner's journal says its last job completed unless a test says so.
    STUBS="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$STUBS"
    cat > "$STUBS/journalctl" <<EOF
#!/bin/sh
n=\$(( \$(cat "$STUBS/journal.calls" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "$STUBS/journal.calls"
while [ "\$n" -gt 1 ] && [ ! -f "$STUBS/journal-\$n" ]; do n=\$((n - 1)); done
cat "$STUBS/journal-\$n"
EOF
    chmod +x "$STUBS/journalctl"
    echo "Job Build (x) completed with result: Succeeded" > "$STUBS/journal-1"
    export PATH="$STUBS:$PATH"

    export JOB_SLOT_DIR="$BATS_TEST_TMPDIR/slots"
    export RUNNER_PRUNE_RECHECK_SEC=0
}

teardown() {
    local pid
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
}

# A runner after one self-update: bin and externals are symlinks to the new
# version, and the previous version's directories are left behind.
make_upgraded_runner() {
    local dir="$HOME/$1"
    mkdir -p "$dir/_diag"
    printf '\xEF\xBB\xBF{"gitHubUrl":"https://github.com/deanjstone/%s","agentName":"homelab-%s"}' "$1" "$1" > "$dir/.runner"
    for v in 2.336.0 2.337.0; do
        mkdir -p "$dir/bin.$v" "$dir/externals.$v/node24/bin"
        : > "$dir/bin.$v/Runner.Listener"
    done
    ln -s "$dir/bin.2.337.0" "$dir/bin"
    ln -s "$dir/externals.2.337.0" "$dir/externals"
    echo "$dir"
}

@test "removes the versions bin and externals no longer point at" {
    dir=$(make_upgraded_runner actions-runner-x)
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$dir/bin.2.336.0" ]
    [ ! -e "$dir/externals.2.336.0" ]
    [ -d "$dir/bin.2.337.0" ]
    [ -d "$dir/externals.2.337.0" ]
    [ -L "$dir/bin" ] && [ -L "$dir/externals" ]
}

@test "--check reports what it would remove, exits 1 and removes nothing" {
    dir=$(make_upgraded_runner actions-runner-x)
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"bin.2.336.0"* ]]
    [ -d "$dir/bin.2.336.0" ]
    [ -d "$dir/externals.2.336.0" ]
}

@test "--check on a clean box exits 0" {
    dir=$(make_upgraded_runner actions-runner-x)
    bash "$SCRIPT"
    run bash "$SCRIPT" --check
    [ "$status" -eq 0 ]
}

@test "never removes a version a process is still running from" {
    dir=$(make_upgraded_runner actions-runner-x)
    # A worker that started before the upgrade keeps running from the old bin.
    cp "$(command -v sleep)" "$dir/bin.2.336.0/Runner.Worker"
    "$dir/bin.2.336.0/Runner.Worker" 300 &
    pids+=("$!")
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/bin.2.336.0" ]
    [[ "$output" == *"in use"* ]]
}

@test "a runner whose bin is a real directory is left alone" {
    dir="$HOME/actions-runner-fresh"
    mkdir -p "$dir/bin" "$dir/externals" "$dir/bin.2.337.0" "$dir/_diag"
    echo '{}' > "$dir/.runner"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/bin.2.337.0" ]
}

@test "removes _diag logs older than the retention, keeps recent ones" {
    dir=$(make_upgraded_runner actions-runner-x)
    : > "$dir/_diag/Runner_20260901-000000-utc.log"
    : > "$dir/_diag/Worker_20260901-000000-utc.log"
    : > "$dir/_diag/Runner_20261009-000000-utc.log"
    touch -d '30 days ago' "$dir/_diag/Runner_20260901-000000-utc.log" "$dir/_diag/Worker_20260901-000000-utc.log"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$dir/_diag/Runner_20260901-000000-utc.log" ]
    [ ! -e "$dir/_diag/Worker_20260901-000000-utc.log" ]
    [ -e "$dir/_diag/Runner_20261009-000000-utc.log" ]
}

@test "directories without a .runner are not touched" {
    dir="$HOME/actions-runner-unregistered"
    mkdir -p "$dir/bin.2.336.0" "$dir/bin.2.337.0"
    ln -s "$dir/bin.2.337.0" "$dir/bin"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/bin.2.336.0" ]
}

@test "the timer runs at idle I/O priority" {
    grep -qx 'IOSchedulingClass=idle' "$BATS_TEST_DIRNAME/runner-prune.service"
    grep -q '^OnCalendar=' "$BATS_TEST_DIRNAME/runner-prune.timer"
}

# The runner's self-update leaves its staging copy in _work: _update.sh names
# the version it installed, _update/ holds that release (~678 MB on homelab).
make_update_leftover() {
    local dir="$1" version="$2"
    mkdir -p "$dir/_work/_update/bin" "$dir/_work/_update/externals"
    head -c 4096 /dev/zero > "$dir/_work/_update/bin/Runner.Listener"
    printf '#!/bin/bash\nexistrunnerversion=2.336.0\ndownloadrunnerversion=%s\n' "$version" > "$dir/_work/_update.sh"
}

# A workflow's workspace and the mapping the runner keeps for it. The runner
# rewrites the mapping on every job, so its mtime is the workspace's last use.
make_workspace() {
    local dir="$1" repo="$2" age="${3:-}" pipeline="${4:-$2}"
    local map="$dir/_work/_PipelineMapping/deanjstone/$repo"
    mkdir -p "$dir/_work/$pipeline/$repo/.git" "$map"
    printf '\xEF\xBB\xBF{"repositoryName":"deanjstone/%s","pipelineDirectory":"%s","workspaceDirectory":"%s/%s"}' \
        "$repo" "$pipeline" "$pipeline" "$repo" > "$map/PipelineFolder.json"
    [ -z "$age" ] || touch -d "$age" "$map/PipelineFolder.json"
}

# A process started from inside the runner's directory under the given name.
start_from() {
    local path="$1"
    mkdir -p "$(dirname "$path")"
    cp "$(command -v sleep)" "$path"
    "$path" 300 &
    pids+=("$!")
}

@test "_work: removes the self-update leftovers once the runner runs that version" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.337.0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$dir/_work/_update" ]
    [ ! -e "$dir/_work/_update.sh" ]
}

@test "_work: keeps the self-update staging while the update is unfinished" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.338.0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/_work/_update" ]
    [ -f "$dir/_work/_update.sh" ]
}

@test "_work: keeps the self-update staging when bin is a real directory" {
    dir="$HOME/actions-runner-fresh"
    mkdir -p "$dir/bin" "$dir/externals"
    echo '{"gitHubUrl":"https://github.com/deanjstone/fresh","agentName":"homelab-fresh"}' > "$dir/.runner"
    make_update_leftover "$dir" 2.337.0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/_work/_update" ]
}

@test "_work: removes a workspace unused past the retention, keeps the live one" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_workspace "$dir" argus
    make_workspace "$dir" argus-wiki '30 days ago'
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$dir/_work/argus-wiki" ]
    [ ! -e "$dir/_work/_PipelineMapping/owner/repo" ]
    [ -d "$dir/_work/argus/argus/.git" ]
    [ -f "$dir/_work/_PipelineMapping/deanjstone/argus/PipelineFolder.json" ]
}

@test "_work: a mapping naming anything but a plain workspace directory is not followed" {
    dir=$(make_upgraded_runner actions-runner-x)
    mkdir -p "$dir/_work/_tool/node"
    make_workspace "$dir" evil '30 days ago' '_tool'
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/_work/_tool/node" ]
}

@test "_work: untouched while a Runner.Worker runs from the runner" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.337.0
    make_workspace "$dir" argus-wiki '30 days ago'
    start_from "$dir/bin.2.337.0/Runner.Worker"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/_work/_update" ]
    [ -d "$dir/_work/argus-wiki" ]
    [[ "$output" == *"mid-job"* ]]
}

@test "_work: untouched while the runner's job holds a host-wide slot" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.337.0
    # job-slot.sh names each holder record after the job's worker PID.
    start_from "$dir/_tmp/job"
    mkdir -p "$JOB_SLOT_DIR/holders"
    echo 999999 > "$JOB_SLOT_DIR/holders/${pids[0]}"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/_work/_update" ]
    [[ "$output" == *"mid-job"* ]]
}

@test "_work: untouched while the runner's journal shows a job just started" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.337.0
    echo "$(date +%s) homelab Runner.Listener[1]: Running job: Build (x)" > "$STUBS/journal-1"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/_work/_update" ]
}

@test "_work: a runner that picks up a job during the prune is skipped (#188)" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.337.0
    echo "$(date +%s) homelab Runner.Listener[1]: Running job: Build (x)" > "$STUBS/journal-2"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -d "$dir/_work/_update" ]
    [[ "$output" == *"picked up a job"* ]]
}

@test "--dry-run lists every candidate with its size and the total, exits 0, removes nothing" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.337.0
    make_workspace "$dir" argus-wiki '30 days ago'
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would remove ${dir}/_work/_update "* ]]
    [[ "$output" == *"would remove ${dir}/_work/argus-wiki "* ]]
    [[ "$output" == *"would remove ${dir}/bin.2.336.0 "* ]]
    [[ "$output" == *"would free "* ]]
    [ -d "$dir/_work/_update" ]
    [ -d "$dir/_work/argus-wiki" ]
    [ -d "$dir/bin.2.336.0" ]
}

@test "a real run reports how much it freed" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_update_leftover "$dir" 2.337.0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"freed "* ]]
}

# The one pnpm store every runner shares grows until pruned
# fnm's alias bin is not on a systemd user unit's PATH, so the
# stub lives only there.
make_pnpm_store() {
    PNPM_BIN="$HOME/.local/share/fnm/aliases/default/bin"
    PNPM_LOG="$BATS_TEST_TMPDIR/pnpm.log"
    mkdir -p "$PNPM_BIN" "$HOME/.local/share/pnpm/store/v11"
    cat > "$PNPM_BIN/pnpm" <<EOF
#!/bin/sh
echo "pnpm \$* store_dir=\$pnpm_config_store_dir npm_store_dir=\$npm_config_store_dir" >> "$PNPM_LOG"
echo "Removed 12 files, 3 packages"
exit \$(cat "$STUBS/pnpm.exit" 2>/dev/null || echo 0)
EOF
    chmod +x "$PNPM_BIN/pnpm"
}

@test "pnpm store: pruned when no runner has a Runner.Worker, via the fnm alias bin" {
    make_upgraded_runner actions-runner-x > /dev/null
    make_pnpm_store
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$PNPM_LOG")" = "pnpm store prune store_dir=$HOME/.local/share/pnpm/store npm_store_dir=$HOME/.local/share/pnpm/store" ]
    [[ "$output" == *"pruned pnpm store"* ]]
    [[ "$output" == *"Removed 12 files, 3 packages"* ]]
}

@test "pnpm store: pruned on a box with no runner directories" {
    make_pnpm_store
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -s "$PNPM_LOG" ]
}

@test "pnpm store: untouched while any runner has a Runner.Worker" {
    quiet=$(make_upgraded_runner actions-runner-quiet)
    busy=$(make_upgraded_runner actions-runner-busy)
    make_pnpm_store
    start_from "$busy/bin.2.337.0/Runner.Worker"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$PNPM_LOG" ]
    [[ "$output" == *"kept pnpm store (a runner is mid-job)"* ]]
}

# The JIT dispatcher's runners live under ~/.cache/jit-dispatcher/runs/<name> (services/jit-dispatcher),
# not ~/actions-runner*, and run their jobs against the same shared store.
@test "pnpm store: untouched while a JIT dispatcher runner has a Runner.Worker" {
    make_pnpm_store
    mkdir -p "$HOME/.cache/jit-dispatcher/runs/jit-a-app-abc123/bin.2.337.0"
    start_from "$HOME/.cache/jit-dispatcher/runs/jit-a-app-abc123/bin.2.337.0/Runner.Worker"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$PNPM_LOG" ]
    [[ "$output" == *"kept pnpm store (a runner is mid-job)"* ]]
}

@test "pnpm store: a Runner.Worker that starts during the wait stops the prune" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_pnpm_store
    # The wait is the only gap between the two checks: start a worker in it.
    cat > "$STUBS/sleep" <<EOF
#!/bin/sh
cp /bin/sleep "$dir/bin.2.337.0/Runner.Worker"
"$dir/bin.2.337.0/Runner.Worker" 300 >/dev/null 2>&1 </dev/null &
echo \$! > "$BATS_TEST_TMPDIR/worker.pid"
EOF
    chmod +x "$STUBS/sleep"
    RUNNER_PRUNE_RECHECK_SEC=1 run bash "$SCRIPT"
    pids+=("$(cat "$BATS_TEST_TMPDIR/worker.pid")")
    [ "$status" -eq 0 ]
    [ ! -e "$PNPM_LOG" ]
    [[ "$output" == *"picked up a job during the prune"* ]]
}

@test "pnpm store: --dry-run and --check say what they would do and run nothing" {
    make_pnpm_store
    run bash "$SCRIPT" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"would run pnpm store prune"* ]]
    run bash "$SCRIPT" --check
    [ "$status" -eq 0 ]
    [[ "$output" == *"would run pnpm store prune"* ]]
    [ ! -e "$PNPM_LOG" ]
}

@test "pnpm store: no store directory means nothing to prune, and no pnpm needed" {
    make_upgraded_runner actions-runner-x > /dev/null
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"no pnpm store"* ]]
}

@test "pnpm store: a store with no pnpm to prune it fails the run" {
    make_pnpm_store
    rm "$PNPM_BIN/pnpm"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"pnpm not found"* ]]
}

@test "pnpm store: a failed prune fails the run after the runners were trimmed" {
    dir=$(make_upgraded_runner actions-runner-x)
    make_pnpm_store
    echo 3 > "$STUBS/pnpm.exit"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -e "$dir/bin.2.336.0" ]
    [[ "$output" == *"pnpm store prune failed"* ]]
}

# ~/.npm/_cacache has no prune of its own: it was 8.7 GB at one point, most of
# it untouched for 60 days. A 2 MB cache against a 1 MB cap
# stands in for it.
make_npm_cache() {
    NPM_CACHE="$HOME/.npm/_cacache"
    mkdir -p "$NPM_CACHE/content-v2" "$HOME/.npm/_npx/abc"
    head -c 2097152 /dev/zero > "$NPM_CACHE/content-v2/blob"
    export RUNNER_PRUNE_NPM_CACHE_MB=1
}

@test "npm cache: cleared once it is over the cap and no runner has a Runner.Worker" {
    make_upgraded_runner actions-runner-x > /dev/null
    make_npm_cache
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$NPM_CACHE" ]
    [ -d "$HOME/.npm/_npx/abc" ]
    [[ "$output" == *"removed $NPM_CACHE 2M (npm cache over 1M)"* ]]
}

@test "npm cache: left alone while under the cap" {
    make_npm_cache
    export RUNNER_PRUNE_NPM_CACHE_MB=10
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "$NPM_CACHE/content-v2/blob" ]
}

@test "npm cache: untouched while any runner has a Runner.Worker" {
    busy=$(make_upgraded_runner actions-runner-busy)
    make_npm_cache
    start_from "$busy/bin.2.337.0/Runner.Worker"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -f "$NPM_CACHE/content-v2/blob" ]
    [[ "$output" == *"kept npm cache (a runner is mid-job)"* ]]
}

@test "npm cache: --check reports it, exits 1 and removes nothing" {
    make_npm_cache
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"would remove $NPM_CACHE 2M (npm cache over 1M)"* ]]
    [ -f "$NPM_CACHE/content-v2/blob" ]
}

@test "npm cache: no cache directory is not an error" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
}

@test "CI runs this suite, through scripts/check.sh's host phase" {
    grep -q 'test-runner-prune.bats' "$BATS_TEST_DIRNAME/../../scripts/check.sh"
}
