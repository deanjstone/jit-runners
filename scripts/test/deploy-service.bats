#!/usr/bin/env bats
# Tests for scripts/deploy-service.sh and the ssh/rsync shims it puts on PATH
# The deploy copy is a scratch clone, its origin a bare repo beside it,
# systemctl is a stub and HOME is a throwaway: nothing reaches the box.
# Run: bats scripts/test/deploy-service.bats

load ../test-support/git-isolation

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
DEPLOY_SERVICE="$REPO_ROOT/scripts/deploy-service.sh"
SHIMS="$REPO_ROOT/scripts/deploy-local-shims"
GUARD="$REPO_ROOT/scripts/require-deploy-checkout.sh"

setup() {
    isolate_git_config
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    unset GITHUB_ACTIONS XDG_RUNTIME_DIR
    T="$BATS_TEST_TMPDIR"
    export HOME="$T/home"
    mkdir -p "$HOME"
    export RUN_LOG="$T/run.log"
    : > "$RUN_LOG"

    ORIGIN="$T/origin.git"
    DEV="$T/dev"
    export HOMELAB_REPO="$T/box"
    export DEPLOY_LOCK="$T/deploy.lock"

    git init -q --bare -b main "$ORIGIN"
    git clone -q "$ORIGIN" "$DEV" 2> /dev/null
    git -C "$DEV" checkout -q -b main 2> /dev/null || true
    mkdir -p "$DEV/scripts" "$DEV/services/gh-actions-runner" "$DEV/services/jit-dispatcher"
    cp "$GUARD" "$DEV/scripts/require-deploy-checkout.sh"
    cp "$REPO_ROOT/scripts/check-bws-keys.sh" "$DEV/scripts/"
    write_installer gh-actions-runner deploy.sh
    write_installer jit-dispatcher deploy.sh
    git -C "$DEV" add -A
    git -C "$DEV" commit -q -m "base"
    git -C "$DEV" push -q origin main HEAD:refs/heads/deploy
    git clone -q "$ORIGIN" "$HOMELAB_REPO" 2> /dev/null

    # A newer promotion the box has not caught up with.
    echo "# v2" >> "$DEV/services/jit-dispatcher/deploy.sh"
    git -C "$DEV" commit -q -am "newer"
    git -C "$DEV" push -q origin main HEAD:refs/heads/deploy

    BIN="$T/bin"
    mkdir -p "$BIN"
    # Both services run sudo: runner's passwordless sudo.
    cat > "$BIN/sudo" << 'EOF'
#!/usr/bin/env bash
echo "sudo $*" >> "$RUN_LOG"
[[ -z "${FAKE_NO_SUDO:-}" ]] || exit 1
[[ "${1:-}" == -n ]] && shift
exec "$@"
EOF
    cat > "$BIN/gh" << 'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$RUN_LOG"
[[ -z "${FAKE_GH_UNAUTH:-}" ]]
EOF
    chmod +x "$BIN/sudo" "$BIN/gh"
    # jit-dispatcher: the owner's install left the enrolment file and the system unit.
    export DEPLOY_PLAN_SYSTEMD_DIR="$T/systemd"
    mkdir -p "$DEPLOY_PLAN_SYSTEMD_DIR" "$HOME/.config/homelab-ci"
    touch "$DEPLOY_PLAN_SYSTEMD_DIR/jit-dispatcher.service" "$HOME/.config/homelab-ci/jit-dispatcher.json"
    cat > "$BIN/systemctl" << 'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$RUN_LOG"
case "$*" in
    *"--user is-enabled"*"${FAKE_USER_UNIT_NOT_ENABLED:-@none@}"*) exit 1 ;;
    *is-enabled*) [[ -z "${FAKE_NOT_ENABLED:-}" ]] ;;
    *is-active*) [[ -z "${FAKE_NOT_ACTIVE:-}" ]] ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "$BIN/systemctl"
    # The tools a deploy.sh or installer wants; present so --check can find them.
    for tool in pnpm npx node psql pg_isready; do printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/$tool"; chmod +x "$BIN/$tool"; done
    # bws lists every key the tree declares, unless BWS_LISTING says otherwise.
    cat > "$BIN/bws" <<STUB
#!/usr/bin/env bash
[ -z "\${BWS_FAIL:-}" ] || exit 1
if [ -n "\${BWS_LISTING:-}" ]; then printf '%s' "\$BWS_LISTING"; exit 0; fi
grep -rhoE '^# BWS secret [A-Z][A-Z0-9_]*' "$REPO_ROOT"/services/*/.env.example | awk 'BEGIN { printf "[" } { printf "%s{\\"key\\":\\"%s\\"}", (NR > 1 ? "," : ""), \$4 } END { printf "]" }'
STUB
    chmod +x "$BIN/bws"
    echo 'BWS_ACCESS_TOKEN=machine-token' > "$HOME/.bws_token"
    export PATH="$BIN:$PATH"
    export DEPLOY_SHIM_DIR="$SHIMS"
    export GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/deploy
}

# write_installer SERVICE SCRIPT: a stand-in that runs the guard first, like the real ones, and
# logs where it ran from, its arguments, and what the shims do with ssh and rsync.
write_installer() {
    cat > "$DEV/services/$1/$2" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/require-deploy-checkout.sh"
echo "ran $(basename "$(dirname "$0")")/$(basename "$0") in $(pwd -P) args=[$*] stdin=$(wc -c)" >> "$RUN_LOG"
if [[ "$(basename "$(dirname "$0")")" == jit-dispatcher ]]; then
    ssh homelab 'echo home-is-$HOME' >> "$RUN_LOG"
    mkdir -p "$HOME/dest-src"; echo x > "$HOME/dest-src/f"
    rsync -a "$HOME/dest-src/" "homelab:$HOME/dest/"
    echo "rsynced: $(cat "$HOME/dest/f")" >> "$RUN_LOG"
fi
EOF
}

# Both services need sudo, so a refusal after the preflight has logged `sudo -n true`: no installer ran.
# A function, so that it fails the test from any line (a bare `! grep` does not).
nothing_ran() { ! grep -q '^ran ' "$RUN_LOG"; }

# --- refusals -----------------------------------------------------------------------

@test "a ref other than deploy is refused and nothing runs" {
    GITHUB_REF=refs/heads/main run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"refs/heads/deploy"* ]]
    [ ! -s "$RUN_LOG" ]
}

@test "a pull request ref is refused" {
    GITHUB_REF=refs/pull/9/merge GITHUB_EVENT_NAME=pull_request run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -s "$RUN_LOG" ]
}

@test "an event other than a push or a replay dispatch is refused even on the deploy ref" {
    local event
    for event in pull_request schedule workflow_run none; do
        GITHUB_EVENT_NAME="$event" run bash "$DEPLOY_SERVICE" jit-dispatcher
        [ "$status" -eq 1 ]
        [[ "$output" == *"push"* ]]
        [ ! -s "$RUN_LOG" ]
    done
}

@test "a workflow_dispatch replay on the deploy ref deploys" {
    GITHUB_EVENT_NAME=workflow_dispatch run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q "ran jit-dispatcher/deploy.sh" "$RUN_LOG"
}

@test "a workflow_dispatch from a ref other than deploy is refused" {
    GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REF=refs/heads/main run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"refs/heads/deploy"* ]]
    [ ! -s "$RUN_LOG" ]
}

# --- a rollback: a dispatch at a release tag (argus#1177) ---------------------------
# The hub's "Roll back" card dispatches deploy.yml at a release tag. The deploy copy goes to the
# tag, detached, and the installer's own guard (told DEPLOY_ROLLBACK_TAG) accepts it only because
# deploy already held that commit. `deploy` itself does not move.

# tag_base TAG: tag the promoted base commit on origin, as a release would.
tag_base() {
    git -C "$DEV" tag "$1" HEAD~1
    git -C "$DEV" push -q origin "$1"
}

# at_tag TAG: the environment of a dispatch at that tag.
at_tag() {
    export GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REF="refs/tags/$1" GITHUB_REF_TYPE=tag GITHUB_REF_NAME="$1" DEPLOY_ROLLBACK_TAG="$1"
}

@test "a dispatch at a release tag deploys the tag: the copy goes to it, detached, and deploy stays" {
    tag_base v1.0.0
    deploy_before="$(git -C "$ORIGIN" rev-parse refs/heads/deploy)"
    at_tag v1.0.0
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse 'v1.0.0^{commit}')" ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" != "$deploy_before" ]
    [ -z "$(git -C "$HOMELAB_REPO" branch --show-current)" ]
    [ "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" = "$deploy_before" ]
    grep -q "ran jit-dispatcher/deploy.sh" "$RUN_LOG"
    [[ "$output" == *"rolled back to v1.0.0"* ]]
}

@test "a rollback runs the installer at the tag's code, not deploy's" {
    tag_base v1.0.0
    at_tag v1.0.0
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    ! grep -q '^# v2' "$HOMELAB_REPO/services/jit-dispatcher/deploy.sh"
}

@test "a dispatch at a tag that was never promoted is refused by the installer's guard" {
    git -C "$DEV" commit -q --allow-empty -m "released, never promoted"
    git -C "$DEV" tag v2.0.0
    git -C "$DEV" push -q origin v2.0.0
    at_tag v2.0.0
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -ne 0 ]
    [[ "$output" == *"never promoted"* ]]
    ! grep -q "ran jit-dispatcher" "$RUN_LOG"
}

@test "a tag origin does not have is refused and nothing runs" {
    at_tag v7.7.7
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -ne 0 ]
    nothing_ran
}

@test "a push event at a tag ref is refused" {
    tag_base v1.0.0
    at_tag v1.0.0
    GITHUB_EVENT_NAME=push run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -s "$RUN_LOG" ]
}

@test "a tag dispatch with no DEPLOY_ROLLBACK_TAG is refused" {
    tag_base v1.0.0
    at_tag v1.0.0
    unset DEPLOY_ROLLBACK_TAG
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -s "$RUN_LOG" ]
}

@test "DEPLOY_ROLLBACK_TAG on a branch ref is refused: a branch dispatch cannot pick a tag" {
    tag_base v1.0.0
    export DEPLOY_ROLLBACK_TAG=v1.0.0
    GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REF=refs/heads/deploy run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -s "$RUN_LOG" ]
}

@test "a tag ref that does not match DEPLOY_ROLLBACK_TAG is refused" {
    tag_base v1.0.0
    tag_base v1.0.1
    at_tag v1.0.0
    GITHUB_REF=refs/tags/v1.0.1 run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -s "$RUN_LOG" ]
}

@test "a tag that is not a release name is refused before anything moves" {
    local name before
    before="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    for name in latest v1 "v1.0.0/../x" release-1 main; do
        at_tag "$name"
        run bash "$DEPLOY_SERVICE" jit-dispatcher
        [ "$status" -eq 1 ]
        [[ "$output" == *"not a release tag"* ]]
        [ ! -s "$RUN_LOG" ]
        [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$before" ]
    done
}

@test "a dispatch at a rollback-<12 hex> tag deploys that tag's commit, detached, and deploy stays" {
    local base base_short tag deploy_before
    base="$(git -C "$DEV" rev-parse HEAD~1)"
    base_short="${base:0:12}"
    tag="rollback-${base_short}"
    git -C "$DEV" tag "$tag" "$base"
    git -C "$DEV" push -q origin "$tag"
    deploy_before="$(git -C "$ORIGIN" rev-parse refs/heads/deploy)"
    at_tag "$tag"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$base" ]
    [ -z "$(git -C "$HOMELAB_REPO" branch --show-current)" ]
    [ "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" = "$deploy_before" ]
    grep -q "ran jit-dispatcher/deploy.sh" "$RUN_LOG"
    [[ "$output" == *"rolled back to $tag"* ]]
    [ "$(cat "$(git -C "$HOMELAB_REPO" rev-parse --absolute-git-dir)/rollback-hold")" = "$base $deploy_before $tag" ]
}

@test "a rollback tag that does not name its own commit is refused before anything moves" {
    local one two tag before
    one="$(git -C "$DEV" rev-parse HEAD~1)"
    two="$(git -C "$DEV" rev-parse HEAD)"
    tag="rollback-${two:0:12}"
    git -C "$DEV" tag "$tag" "$one"
    git -C "$DEV" push -q origin "$tag"
    before="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    at_tag "$tag"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -ne 0 ]
    [[ "$output" == *"does not name its own commit"* ]]
    nothing_ran
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$before" ]
}

@test "a rollback tag whose commit deploy never held is refused" {
    local three tag
    git -C "$DEV" commit -q --allow-empty -m "never promoted"
    three="$(git -C "$DEV" rev-parse HEAD)"
    tag="rollback-${three:0:12}"
    git -C "$DEV" tag "$tag" "$three"
    git -C "$DEV" push -q origin "$tag"
    at_tag "$tag"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -ne 0 ]
    [[ "$output" == *"never promoted"* ]]
    ! grep -q "ran jit-dispatcher" "$RUN_LOG"
}

@test "a malformed rollback tag name is refused before anything moves" {
    local name before
    before="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    for name in "rollback-" "rollback-abc" "rollback-ABCDEF123456" "rollback-0123456789abc" "rollback-0123456789ab "; do
        at_tag "$name"
        run bash "$DEPLOY_SERVICE" jit-dispatcher
        [ "$status" -eq 1 ]
        [[ "$output" == *"not a release tag"* ]]
        [ ! -s "$RUN_LOG" ]
        [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$before" ]
    done
}

@test "after a rollback a normal push to deploy moves the copy back to deploy" {
    tag_base v1.0.0
    at_tag v1.0.0
    bash "$DEPLOY_SERVICE" jit-dispatcher
    export GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/deploy
    unset GITHUB_REF_TYPE GITHUB_REF_NAME DEPLOY_ROLLBACK_TAG
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" ]
}

@test "a rollback leaves a hold marker for the deploy sync: head, deploy's tip, tag" {
    tag_base v1.0.0
    at_tag v1.0.0
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    marker="$(git -C "$HOMELAB_REPO" rev-parse --absolute-git-dir)/rollback-hold"
    [ "$(cat "$marker")" = "$(git -C "$ORIGIN" rev-parse 'v1.0.0^{commit}') $(git -C "$ORIGIN" rev-parse refs/heads/deploy) v1.0.0" ]
}

@test "a normal push to deploy removes the rollback hold marker" {
    tag_base v1.0.0
    at_tag v1.0.0
    bash "$DEPLOY_SERVICE" jit-dispatcher
    marker="$(git -C "$HOMELAB_REPO" rev-parse --absolute-git-dir)/rollback-hold"
    [ -f "$marker" ]
    export GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/deploy
    unset GITHUB_REF_TYPE GITHUB_REF_NAME DEPLOY_ROLLBACK_TAG
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [ ! -e "$marker" ]
}

@test "a refused rollback leaves no hold marker" {
    at_tag v9.9.9
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -e "$(git -C "$HOMELAB_REPO" rev-parse --absolute-git-dir)/rollback-hold" ]
}

@test "a normal push still ignores a stray DEPLOY_ROLLBACK_TAG in the environment" {
    tag_base v1.0.0
    export DEPLOY_ROLLBACK_TAG=v1.0.0
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -s "$RUN_LOG" ]
}

@test "no ref at all is refused" {
    unset GITHUB_REF GITHUB_EVENT_NAME
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [ ! -s "$RUN_LOG" ]
}

@test "a service the registry does not know is refused" {
    run bash "$DEPLOY_SERVICE" nonsense
    [ "$status" -eq 1 ]
    [[ "$output" == *"not a covered service"* ]]
    [ ! -s "$RUN_LOG" ]
}

@test "no service name is refused" {
    run bash "$DEPLOY_SERVICE"
    [ "$status" -eq 2 ]
}

@test "a deploy copy on a branch other than main is refused" {
    git -C "$HOMELAB_REPO" switch -q -c feature/x
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"feature/x"* ]]
    [[ "$output" == *"detached"* ]]
    nothing_ran
}

@test "a deploy copy with commits nobody promoted or pushed is refused, on main or detached" {
    git -C "$HOMELAB_REPO" pull -q --ff-only origin deploy 2> /dev/null
    git -C "$HOMELAB_REPO" commit -q --allow-empty -m "unpromoted"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"ahead of deploy"* ]]
    nothing_ran
    git -C "$HOMELAB_REPO" switch -q --detach
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"ahead of deploy"* ]]
    nothing_ran
}

@test "a deploy copy on main at a commit that is pushed but not promoted is moved to deploy, and main is left where it was" {
    git -C "$DEV" commit -q --allow-empty -m "merged, not promoted"
    git -C "$DEV" push -q origin main
    git -C "$HOMELAB_REPO" pull -q --ff-only origin main 2> /dev/null
    main_sha="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    [ "$main_sha" != "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" ]
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" ]
    [ -z "$(git -C "$HOMELAB_REPO" branch --show-current)" ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse refs/heads/main)" = "$main_sha" ]
}

@test "a deploy copy detached behind deploy catches up and stays detached" {
    git -C "$HOMELAB_REPO" switch -q --detach
    behind="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" != "$behind" ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" ]
    [ -z "$(git -C "$HOMELAB_REPO" branch --show-current)" ]
}

@test "a deploy copy detached at exactly deploy runs the installer and is left where it is" {
    git -C "$HOMELAB_REPO" fetch -q origin deploy
    git -C "$HOMELAB_REPO" switch -q --detach origin/deploy
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" ]
    [ -z "$(git -C "$HOMELAB_REPO" branch --show-current)" ]
    grep -q 'ran jit-dispatcher/deploy.sh' "$RUN_LOG"
}

@test "a detached deploy copy with edited tracked files is refused" {
    git -C "$HOMELAB_REPO" switch -q --detach
    echo "local edit" >> "$HOMELAB_REPO/services/jit-dispatcher/deploy.sh"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    nothing_ran
}

@test "a deploy copy with edited tracked files is refused" {
    echo "local edit" >> "$HOMELAB_REPO/services/jit-dispatcher/deploy.sh"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    nothing_ran
}

# --- a deploy -----------------------------------------------------------------------

@test "the deploy copy catches up to deploy, then the installer runs from it" {
    behind="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    now="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    [ "$now" != "$behind" ]
    [ "$now" = "$(git -C "$ORIGIN" rev-parse refs/heads/deploy)" ]
    [ -z "$(git -C "$HOMELAB_REPO" branch --show-current)" ]
    grep -q "ran jit-dispatcher/deploy.sh in $(cd "$HOMELAB_REPO" && pwd -P)/services/jit-dispatcher args=\[\]" "$RUN_LOG"
}

@test "the installer's own guard passes: HEAD is what origin reports for deploy" {
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    [[ "$output" != *"Refusing to deploy"* ]]
}

@test "a failing installer fails the deploy and skips the read-back" {
    sed -i 's|^echo "ran|exit 7\necho "ran|' "$DEV/services/jit-dispatcher/deploy.sh"
    git -C "$DEV" commit -q -am "broken installer"
    git -C "$DEV" push -q origin main HEAD:refs/heads/deploy
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 7 ]
    ! grep -q is-enabled "$RUN_LOG"
}

@test "a deploy.sh service runs deploy.sh with ssh and rsync answered locally" {
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q 'ran jit-dispatcher/deploy.sh' "$RUN_LOG"
    grep -q "home-is-$HOME" "$RUN_LOG"
    grep -q 'rsynced: x' "$RUN_LOG"
}

# --- the sudo installers -------------------------------------------------

@test "an installer gets no stdin, so a first-run prompt cannot read what the job has" {
    run bash -c "echo not-a-secret | bash '$DEPLOY_SERVICE' jit-dispatcher"
    [ "$status" -eq 0 ]
    grep -q 'ran jit-dispatcher/deploy.sh .* stdin=0' "$RUN_LOG"
}

@test "a sudo installer is refused before anything runs when passwordless sudo is gone" {
    for service in gh-actions-runner jit-dispatcher; do
        FAKE_NO_SUDO=1 run bash "$DEPLOY_SERVICE" "$service"
        [ "$status" -eq 1 ]
        [[ "$output" == *"sudo"* ]]
    done
    ! grep -q '^ran ' "$RUN_LOG"
}

@test "gh-actions-runner gets the instances that changed as its arguments" {
    DEPLOY_RUNNER_ENVS=".env.alpha .env.other" run bash "$DEPLOY_SERVICE" gh-actions-runner
    [ "$status" -eq 0 ]
    grep -q 'ran gh-actions-runner/deploy.sh .* args=\[.env.alpha .env.other\]' "$RUN_LOG"
}

@test "gh-actions-runner with no instance named runs with no arguments" {
    run bash "$DEPLOY_SERVICE" gh-actions-runner
    [ "$status" -eq 0 ]
    grep -q 'ran gh-actions-runner/deploy.sh .* args=\[\]' "$RUN_LOG"
}

@test "an instance list is not read for any other service" {
    DEPLOY_RUNNER_ENVS=".env.alpha" run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q 'ran jit-dispatcher/deploy.sh .* args=\[\]' "$RUN_LOG"
}

@test "a second deploy waits for the first instead of overlapping it" {
    exec 9> "$DEPLOY_LOCK"
    flock -n 9
    DEPLOY_LOCK_WAIT=1 run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"another deploy"* ]]
    nothing_ran
    exec 9>&-
}

# --- --check: the read-only preflight -----------------------------------------------

@test "--check passes on a healthy deploy copy, on any ref, and changes nothing" {
    before="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    GITHUB_REF=refs/pull/9/merge GITHUB_EVENT_NAME=pull_request run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$before" ]
    [ ! -s "$RUN_LOG" ] || ! grep -q '^ran ' "$RUN_LOG"
}

@test "--check fails when the deploy copy is missing" {
    rm -rf "$HOMELAB_REPO"
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"$HOMELAB_REPO"* ]]
}

@test "--check accepts a clean deploy copy on main, and one detached at deploy" {
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 0 ]
    [[ "$output" == *"is clean, on main"* ]]
    git -C "$HOMELAB_REPO" fetch -q origin deploy
    git -C "$HOMELAB_REPO" switch -q --detach origin/deploy
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 0 ]
    [[ "$output" == *"is clean, detached"* ]]
}

@test "--check refuses a deploy copy on another branch, and one with unpushed commits, and changes nothing" {
    git -C "$HOMELAB_REPO" switch -q -c feature/x
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"feature/x"* ]]
    git -C "$HOMELAB_REPO" switch -q main
    git -C "$HOMELAB_REPO" commit -q --allow-empty -m "unpushed"
    before="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"ahead of deploy"* ]]
    [ "$(git -C "$HOMELAB_REPO" rev-parse HEAD)" = "$before" ]
    [ "$(git -C "$HOMELAB_REPO" branch --show-current)" = main ]
}

@test "--check fails when the user systemd manager is unreachable" {
    cat > "$BIN/systemctl" << 'EOF'
#!/usr/bin/env bash
exit 1
EOF
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"systemd"* ]]
}

@test "--check on a sudo installer asks for passwordless sudo, read-only" {
    run bash "$DEPLOY_SERVICE" --check gh-actions-runner
    [ "$status" -eq 0 ]
    grep -q '^sudo -n true' "$RUN_LOG"
    ! grep -q '^ran ' "$RUN_LOG"
}

@test "--check fails when the runner cannot sudo" {
    FAKE_NO_SUDO=1 run bash "$DEPLOY_SERVICE" --check gh-actions-runner
    [ "$status" -eq 1 ]
    [[ "$output" == *"sudo"* ]]
}

@test "--check on gh-actions-runner needs a working gh login, and mints nothing" {
    run bash "$DEPLOY_SERVICE" --check gh-actions-runner
    [ "$status" -eq 0 ]
    grep -q '^gh auth status' "$RUN_LOG"
    ! grep -q 'registration-token' "$RUN_LOG"
    FAKE_GH_UNAUTH=1 run bash "$DEPLOY_SERVICE" --check gh-actions-runner
    [ "$status" -eq 1 ]
    [[ "$output" == *"gh"* ]]
}

@test "--check says a first run is still to do, without failing" {
    rm "$HOME/.config/homelab-ci/jit-dispatcher.json"
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 0 ]
    [[ "$output" == *"first run"* ]]
}

@test "--check is silent about the first run once it is done" {
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 0 ]
    [[ "$output" != *"first run"* ]]
}

# --- jit-dispatcher --------------------------------------------------------

@test "jit-dispatcher runs its deploy.sh from the deploy copy and reads its system unit back" {
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q "ran jit-dispatcher/deploy.sh in $(cd "$HOMELAB_REPO" && pwd -P)/services/jit-dispatcher" "$RUN_LOG"
    grep -q 'systemctl is-enabled --quiet jit-dispatcher.service' "$RUN_LOG"
    grep -q 'systemctl is-active --quiet jit-dispatcher.service' "$RUN_LOG"
}

@test "jit-dispatcher also reads back that the Trivy refresh timer is enabled" {
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q 'systemctl --user is-enabled --quiet trivy-refresh.timer' "$RUN_LOG"
}

@test "a dispatcher deploy whose Trivy refresh timer is not enabled fails the job" {
    FAKE_USER_UNIT_NOT_ENABLED=trivy-refresh.timer run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"trivy-refresh.timer"* ]]
}

@test "jit-dispatcher also reads back that the lease job-slots timer is enabled" {
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q 'systemctl --user is-enabled --quiet lease-job-slots.timer' "$RUN_LOG"
}

@test "a dispatcher deploy whose lease job-slots timer is not enabled fails the job" {
    FAKE_USER_UNIT_NOT_ENABLED=lease-job-slots.timer run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"lease-job-slots.timer"* ]]
}

@test "a dispatcher that is not active after its deploy fails the job" {
    FAKE_NOT_ACTIVE=1 run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"jit-dispatcher.service"* ]]
}

@test "jit-dispatcher is refused until the owner has installed it, and nothing runs" {
    rm "$DEPLOY_PLAN_SYSTEMD_DIR/jit-dispatcher.service"
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"first run"* ]]
    ! grep -q '^ran ' "$RUN_LOG"
}

@test "jit-dispatcher is refused before anything runs when passwordless sudo is gone" {
    FAKE_NO_SUDO=1 run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"sudo"* ]]
    ! grep -q '^ran ' "$RUN_LOG"
}

@test "--check on jit-dispatcher asks for sudo and bws, and runs nothing" {
    run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q '^sudo -n true' "$RUN_LOG"
    ! grep -q '^ran ' "$RUN_LOG"
    rm "$BIN/bws"
    run env PATH="$BIN:/usr/bin:/bin" bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"bws"* ]]
}

# --- the shims ----------------------------------------------------------------------

@test "ssh shim: the local host runs the command here, stdin included" {
    run bash -c "printf 'echo from-stdin-\$1\n' | PATH='$SHIMS':\$PATH ssh homelab bash -s -- arg1"
    [ "$status" -eq 0 ]
    [ "$output" = "from-stdin-arg1" ]
}

@test "ssh shim: a command string runs through a shell, as sshd would" {
    run env PATH="$SHIMS:$PATH" ssh homelab 'cd /tmp && echo "in $PWD"'
    [ "$status" -eq 0 ]
    [ "$output" = "in /tmp" ]
}

@test "ssh shim: any other host goes to the real ssh untouched" {
    cat > "$T/real-ssh" << 'EOF'
#!/usr/bin/env bash
echo "real ssh: $*"
EOF
    chmod +x "$T/real-ssh"
    DEPLOY_REAL_SSH="$T/real-ssh" run env PATH="$SHIMS:$PATH" ssh otherhost uptime
    [ "$status" -eq 0 ]
    [ "$output" = "real ssh: otherhost uptime" ]
}

@test "rsync shim: HOST:path becomes path, local paths are left alone" {
    mkdir -p "$T/src"; echo data > "$T/src/f"
    run env PATH="$SHIMS:$PATH" rsync -a "$T/src/" "homelab:$T/out/"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/out/f")" = data ]
}

@test "rsync shim: another host's prefix is passed through to the real rsync" {
    cat > "$T/real-rsync" << 'EOF'
#!/usr/bin/env bash
echo "real rsync: $*"
EOF
    chmod +x "$T/real-rsync"
    DEPLOY_REAL_RSYNC="$T/real-rsync" run env PATH="$SHIMS:$PATH" rsync -a src/ otherhost:/dest/
    [ "$output" = "real rsync: -a src/ otherhost:/dest/" ]
}

@test "jit-dispatcher also reads back that the dispatcher-watch timer is enabled" {
    run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q 'systemctl --user is-enabled --quiet dispatcher-watch.timer' "$RUN_LOG"
}

@test "a dispatcher deploy whose dispatcher-watch timer is not enabled fails the job" {
    FAKE_USER_UNIT_NOT_ENABLED=dispatcher-watch.timer run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"dispatcher-watch.timer"* ]]
}

# --- the BWS key check --------------------------------------------------

@test "a service that declares no BWS key deploys without the check reading BWS" {
    BWS_FAIL=1 run bash "$DEPLOY_SERVICE" jit-dispatcher
    [ "$status" -eq 0 ]
    grep -q "ran jit-dispatcher/" "$RUN_LOG"
}

@test "--check reports a missing declared BWS key as a problem and runs nothing" {
    BWS_LISTING='[]' run bash "$DEPLOY_SERVICE" --check jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"HOMELAB_JIT_DISPATCHER_TOKEN"* ]]
    ! grep -q '^ran ' "$RUN_LOG"
}

# --- every covered service has a read-back ------------------------------

@test "every service in COVERED_ORDER has a VERIFY entry" {
    eval "$(sed -n '/^declare -A VERIFY=(/,/^)/p' "$DEPLOY_SERVICE")"
    services="$(bash "$REPO_ROOT/scripts/deploy-plan.sh" --list)"
    [ -n "$services" ]
    missing=""
    for service in $services; do
        [[ -v "VERIFY[$service]" ]] || missing+=" $service"
    done
    echo "no VERIFY entry:${missing}"
    [ -z "$missing" ]
}

