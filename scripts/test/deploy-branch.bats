#!/usr/bin/env bats
# Tests for the deploy-branch model on homelab: promote.sh, the
# require-deploy-checkout.sh guard, and the wiring that puts the guard in front of every
# manual deploy and install path. Everything runs against throwaway repos.
# Run: bats scripts/test/deploy-branch.bats

load ../test-support/git-isolation

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
PROMOTE="$REPO_ROOT/scripts/promote.sh"
GUARD="$REPO_ROOT/scripts/require-deploy-checkout.sh"
MAKE_CHECKOUT="$REPO_ROOT/scripts/test-support/make-deploy-checkout.sh"

setup() {
    isolate_git_config
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    export ARGUS_DEPLOY_LOCK_FILE="$BATS_TEST_TMPDIR/argus-deploy.lock"
    unset GITHUB_ACTIONS
    WORK="$BATS_TEST_TMPDIR"
    ORIGIN="$WORK/origin.git"
    CLONE="$WORK/clone"
    git init -q --bare -b main "$ORIGIN"
    git clone -q "$ORIGIN" "$CLONE" 2> /dev/null
    git -C "$CLONE" checkout -q -b main 2> /dev/null || true
    commit "base"
    git -C "$CLONE" push -q origin main
}

# commit MESSAGE: an empty commit on the clone's current branch.
commit() { git -C "$CLONE" commit -q --allow-empty -m "$1"; }
sha_of() { git -C "$CLONE" rev-parse "$1"; }
deploy_on_origin() { git -C "$ORIGIN" rev-parse --verify -q refs/heads/deploy || true; }

# --- promote.sh -----------------------------------------------------------------

@test "promote: the first promotion creates deploy at the SHA" {
    cd "$CLONE"
    run bash "$PROMOTE" main
    [ "$status" -eq 0 ]
    [[ "$output" == *"creating deploy at $(sha_of main) (first promotion)"* ]]
    [ "$(deploy_on_origin)" = "$(sha_of main)" ]
}

@test "promote: a fast-forward lists what ships" {
    cd "$CLONE"
    bash "$PROMOTE" main > /dev/null
    commit "second"; commit "third"
    git push -q origin main
    run bash "$PROMOTE" main
    [ "$status" -eq 0 ]
    [[ "$output" == *"second"* && "$output" == *"third"* ]]
    [ "$(deploy_on_origin)" = "$(sha_of main)" ]
}

@test "promote: a SHA that is not on main is refused" {
    cd "$CLONE"
    git switch -q -c feature/x
    commit "unmerged"
    git push -q origin feature/x
    run bash "$PROMOTE" "$(sha_of HEAD)"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not on origin/main"* ]]
    [ -z "$(deploy_on_origin)" ]
}

@test "promote: deploy never moves backwards, and the refusal says how to roll back" {
    cd "$CLONE"
    first="$(sha_of main)"
    commit "second"; git push -q origin main
    bash "$PROMOTE" main > /dev/null
    run bash "$PROMOTE" "$first"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not a fast-forward"* && "$output" == *"git revert"* ]]
    [ "$(deploy_on_origin)" = "$(sha_of main)" ]
}

@test "promote: promoting the SHA deploy already holds is a no-op" {
    cd "$CLONE"
    bash "$PROMOTE" main > /dev/null
    run bash "$PROMOTE" main
    [ "$status" -eq 0 ]
    [[ "$output" == *"already at"* ]]
}

@test "promote: --dry-run shows the push and changes nothing" {
    cd "$CLONE"
    run bash "$PROMOTE" --dry-run main
    [ "$status" -eq 0 ]
    [[ "$output" == *"dry run, would run: git push origin $(sha_of main):refs/heads/deploy"* ]]
    [ -z "$(deploy_on_origin)" ]
}

@test "promote: refuses to run in GitHub Actions" {
    cd "$CLONE"
    GITHUB_ACTIONS=true run bash "$PROMOTE" main
    [ "$status" -eq 1 ]
    [[ "$output" == *"refusing to run in GitHub Actions"* ]]
    [ -z "$(deploy_on_origin)" ]
}

@test "promote: an unknown ref and a missing argument are refused" {
    cd "$CLONE"
    run bash "$PROMOTE" no-such-ref
    [ "$status" -eq 1 ]
    [[ "$output" == *"unknown commit"* ]]
    run bash "$PROMOTE"
    [ "$status" -eq 2 ]
}

# --- promote.sh: the skip-CI marker guard --------------------
# GitHub runs no workflow for a push whose head commit carries the skip-CI marker, so
# promoting such a commit deploys nothing and the next promotion plans from the wrong
# base. The marker text is built from parts so this file never carries a literal one.

# marked_commit SUBJECT MARKER: a commit whose message carries MARKER.
marked_commit() { git -C "$CLONE" commit -q --allow-empty -m "$1 $2"; }
bracketed() { printf '[%s]' "$1"; }
checks_trailer() { local key="skip-checks"; printf '%s: true' "$key"; }

# A deployed base, one ordinary change after it, then a commit carrying $1 as its marker.
marker_over_change() {
    cd "$CLONE"
    bash "$PROMOTE" main > /dev/null
    commit "ordinary change"; ordinary="$(sha_of HEAD)"
    marked_commit "chore(release): 1.0.0" "$1"
    git push -q origin main
}

@test "promote: each skip-CI spelling is refused" {
    local spelling
    for spelling in "skip ci" "ci skip" "no ci" "skip actions" "actions skip" "SKIP CI"; do
        cd "$WORK" && rm -rf "$ORIGIN" "$CLONE"
        setup
        marker_over_change "$(bracketed "$spelling")"
        run bash "$PROMOTE" main
        [ "$status" -eq 1 ] || { echo "not refused: $spelling" >&2; return 1; }
        [[ "$output" == *"scripts/promote.sh $ordinary"* ]]
    done
}

@test "promote: the skip-checks trailer is refused too" {
    marker_over_change "

$(checks_trailer)"
    run bash "$PROMOTE" main
    [ "$status" -eq 1 ]
    [[ "$output" == *"scripts/promote.sh $ordinary"* ]]
}

@test "promote: the refusal names the command with the SHA to run, and ships nothing" {
    marker_over_change "$(bracketed "skip ci")"
    before="$(deploy_on_origin)"
    run bash "$PROMOTE" main
    [ "$status" -eq 1 ]
    [[ "$output" == *"carries the skip-CI marker"* ]]
    [[ "$output" == *"GitHub runs no workflow"* ]]
    [[ "$output" == *"  scripts/promote.sh $ordinary"* ]]
    [ "$(deploy_on_origin)" = "$before" ]
}

@test "promote: it walks past two stacked marker commits" {
    marker_over_change "$(bracketed "skip ci")"
    marked_commit "chore(release): 1.0.1" "$(bracketed "ci skip")"
    git -C "$CLONE" push -q origin main
    run bash "$PROMOTE" main
    [ "$status" -eq 1 ]
    [[ "$output" == *"scripts/promote.sh $ordinary"* ]]
}

@test "promote: a marker commit directly above the deploy tip has nothing deployable ahead" {
    cd "$CLONE"
    bash "$PROMOTE" main > /dev/null
    marked_commit "chore(release): 1.0.0" "$(bracketed "skip ci")"
    git push -q origin main
    before="$(deploy_on_origin)"
    run bash "$PROMOTE" main
    [ "$status" -eq 1 ]
    [[ "$output" == *"no deployable commit ahead of deploy"* ]]
    [[ "$output" != *"scripts/promote.sh "* ]]
    [ "$(deploy_on_origin)" = "$before" ]
}

@test "promote: with no deploy branch and no clean ancestor there is nothing to suggest" {
    cd "$CLONE"
    git switch -q --orphan root
    marked_commit "chore: first" "$(bracketed "no ci")"
    git push -q origin root:main --force
    git switch -q main 2> /dev/null || git checkout -q -B main origin/main
    run bash "$PROMOTE" main
    [ "$status" -eq 1 ]
    [[ "$output" == *"no deployable commit ahead of deploy"* ]]
    [ -z "$(deploy_on_origin)" ]
}

@test "promote: an ordinary head commit still promotes" {
    cd "$CLONE"
    commit "feat: ordinary"
    git push -q origin main
    run bash "$PROMOTE" main
    [ "$status" -eq 0 ]
    [ "$(deploy_on_origin)" = "$(sha_of main)" ]
}

@test "promote: marker text in a non-head commit of the range does not block" {
    cd "$CLONE"
    bash "$PROMOTE" main > /dev/null
    marked_commit "chore(release): 1.0.0" "$(bracketed "skip ci")"
    commit "feat: after the release"
    git push -q origin main
    run bash "$PROMOTE" main
    [ "$status" -eq 0 ]
    [ "$(deploy_on_origin)" = "$(sha_of main)" ]
}

@test "promote: --dry-run refuses a marker commit too" {
    marker_over_change "$(bracketed "skip actions")"
    run bash "$PROMOTE" --dry-run main
    [ "$status" -eq 1 ]
    [[ "$output" == *"scripts/promote.sh $ordinary"* ]]
    [[ "$output" != *"dry run, would run"* ]]
}

# --- require-deploy-checkout.sh -------------------------------------------------

# A checkout whose guard copy sits under scripts/, with origin's deploy at HEAD.
deploy_checkout() {
    CHECKOUT="$WORK/checkout"
    bash "$MAKE_CHECKOUT" "$CHECKOUT"
}

@test "guard: passes on a clean checkout at origin/deploy" {
    deploy_checkout
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 0 ]
}

@test "guard: untracked files do not block it" {
    deploy_checkout
    echo scratch > "$CHECKOUT/scratch.txt"
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 0 ]
}

@test "guard: refuses when origin has no deploy branch" {
    deploy_checkout
    git -C "$CHECKOUT" push -q origin --delete deploy
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"origin/deploy does not exist"* && "$output" == *"promote.sh"* ]]
}

@test "guard: refuses a checkout ahead of deploy" {
    deploy_checkout
    git -C "$CHECKOUT" commit -q --allow-empty -m unpromoted
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is $(git -C "$CHECKOUT" rev-parse HEAD) but"* ]]
}

@test "guard: refuses a checkout behind deploy, asking origin and not a stale local ref" {
    deploy_checkout
    git -C "$CHECKOUT" commit -q --allow-empty -m next
    git -C "$CHECKOUT" push -q origin HEAD:deploy
    git -C "$CHECKOUT" reset -q --hard HEAD~1
    git -C "$CHECKOUT" update-ref refs/remotes/origin/deploy HEAD
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Refusing to deploy"* ]]
}

@test "guard: refuses uncommitted changes to a tracked file" {
    deploy_checkout
    echo changed >> "$CHECKOUT/scripts/require-deploy-checkout.sh"
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"uncommitted changes"* ]]
}

@test "guard: fails closed when origin is unreachable" {
    deploy_checkout
    git -C "$CHECKOUT" remote set-url origin "$WORK/does-not-exist.git"
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"unreachable"* ]]
}

@test "guard: outside a git checkout it refuses" {
    mkdir -p "$WORK/loose/scripts"
    cp "$GUARD" "$WORK/loose/scripts/"
    run bash "$WORK/loose/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not inside a git checkout"* ]]
}

@test "guard: a repo-dir argument checks that repo instead of the script's own" {
    deploy_checkout
    other="$WORK/other"
    bash "$MAKE_CHECKOUT" "$other"
    git -C "$other" commit -q --allow-empty -m unpromoted
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh" "$other"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$other"* ]]
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh" "$WORK/not-a-repo"
    [ "$status" -eq 1 ]
}

# --- a rollback to a release tag (DEPLOY_ROLLBACK_TAG, argus#1177) --------------------
# The hub's "Roll back" card dispatches the deploy workflow at a release tag. `deploy` has moved
# on, so HEAD cannot equal it; the guard instead takes HEAD at the tag's commit when `deploy`
# already held that commit. A rollback never ships an unpromoted commit.

# released_checkout: guard copy <- one (v1.0.0) <- two (v1.1.0), with deploy at two.
released_checkout() {
    deploy_checkout
    commit_in "$CHECKOUT" "feat: one"
    git -C "$CHECKOUT" tag v1.0.0
    commit_in "$CHECKOUT" "feat: two"
    git -C "$CHECKOUT" tag v1.1.0
    git -C "$CHECKOUT" push -q origin HEAD:deploy v1.0.0 v1.1.0
}
commit_in() { git -C "$1" commit -q --allow-empty -m "$2"; }
rollback_guard() { DEPLOY_ROLLBACK_TAG="$1" run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"; }

@test "rollback guard: passes at a release tag deploy already held, though deploy has moved on" {
    released_checkout
    git -C "$CHECKOUT" checkout -q --detach v1.0.0
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    rollback_guard v1.0.0
    [ "$status" -eq 0 ]
}

@test "rollback guard: an annotated tag is read at its commit" {
    released_checkout
    git -C "$CHECKOUT" tag -a v1.0.1 -m annotated v1.0.0
    git -C "$CHECKOUT" push -q origin v1.0.1
    git -C "$CHECKOUT" checkout -q --detach v1.0.1
    rollback_guard v1.0.1
    [ "$status" -eq 0 ]
}

@test "rollback guard: refuses when HEAD is not the tag's commit" {
    released_checkout
    git -C "$CHECKOUT" checkout -q --detach v1.0.0
    rollback_guard v1.1.0
    [ "$status" -eq 1 ]
    [[ "$output" == *"HEAD is not the commit of tag v1.1.0"* ]]
}

@test "rollback guard: refuses a tag origin does not have" {
    released_checkout
    git -C "$CHECKOUT" tag v9.9.9
    git -C "$CHECKOUT" checkout -q --detach v9.9.9
    rollback_guard v9.9.9
    [ "$status" -eq 1 ]
    [[ "$output" == *"origin has no tag v9.9.9"* ]]
}

@test "rollback guard: refuses a tagged commit that deploy never held" {
    released_checkout
    commit_in "$CHECKOUT" "feat: three, never promoted"
    git -C "$CHECKOUT" tag v1.2.0
    git -C "$CHECKOUT" push -q origin v1.2.0
    rollback_guard v1.2.0
    [ "$status" -eq 1 ]
    [[ "$output" == *"was never promoted"* ]]
}

@test "rollback guard: refuses anything that is not a release tag name" {
    released_checkout
    local tag
    for tag in main deploy v1 latest "v1.0.0/../x" "v1.0.0 "; do
        rollback_guard "$tag"
        [ "$status" -eq 1 ]
        [[ "$output" == *"not a release tag"* ]]
    done
}

@test "rollback guard: passes at a rollback-<12 hex> tag deploy already held, though deploy has moved on" {
    released_checkout
    local one tag
    one="$(git -C "$CHECKOUT" rev-parse HEAD~1)"
    tag="rollback-${one:0:12}"
    git -C "$CHECKOUT" tag "$tag" "$one"
    git -C "$CHECKOUT" push -q origin "$tag"
    git -C "$CHECKOUT" checkout -q --detach "$one"
    rollback_guard "$tag"
    [ "$status" -eq 0 ]
}

@test "rollback guard: refuses a rollback tag that does not name its own commit" {
    released_checkout
    local one two tag
    one="$(git -C "$CHECKOUT" rev-parse HEAD~1)"
    two="$(git -C "$CHECKOUT" rev-parse HEAD)"
    tag="rollback-${two:0:12}"
    git -C "$CHECKOUT" tag "$tag" "$one"
    git -C "$CHECKOUT" push -q origin "$tag"
    git -C "$CHECKOUT" checkout -q --detach "$one"
    rollback_guard "$tag"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not name its own commit"* ]]
}

@test "rollback guard: refuses a rollback tag whose commit deploy never held" {
    released_checkout
    local three tag
    commit_in "$CHECKOUT" "feat: three, never promoted"
    three="$(git -C "$CHECKOUT" rev-parse HEAD)"
    tag="rollback-${three:0:12}"
    git -C "$CHECKOUT" tag "$tag" "$three"
    git -C "$CHECKOUT" push -q origin "$tag"
    rollback_guard "$tag"
    [ "$status" -eq 1 ]
    [[ "$output" == *"was never promoted"* ]]
}

@test "rollback guard: refuses a malformed rollback tag name" {
    released_checkout
    local tag
    for tag in "rollback-" "rollback-abc" "rollback-ABCDEF123456" "rollback-0123456789abc" "rollback-0123456789ab "; do
        rollback_guard "$tag"
        [ "$status" -eq 1 ]
        [[ "$output" == *"not a release tag"* ]]
    done
}

@test "rollback guard: refuses uncommitted changes to a tracked file" {
    released_checkout
    git -C "$CHECKOUT" checkout -q --detach v1.0.0
    echo changed >> "$CHECKOUT/scripts/require-deploy-checkout.sh"
    rollback_guard v1.0.0
    [ "$status" -eq 1 ]
    [[ "$output" == *"uncommitted changes"* ]]
}

@test "rollback guard: refuses when origin has no deploy branch" {
    released_checkout
    git -C "$CHECKOUT" checkout -q --detach v1.0.0
    git -C "$CHECKOUT" push -q origin --delete deploy
    rollback_guard v1.0.0
    [ "$status" -eq 1 ]
    [[ "$output" == *"origin/deploy does not exist"* ]]
}

@test "rollback guard: an empty DEPLOY_ROLLBACK_TAG still wants HEAD to be deploy itself" {
    released_checkout
    git -C "$CHECKOUT" checkout -q --detach v1.0.0
    rollback_guard ""
    [ "$status" -eq 1 ]
    [[ "$output" == *"HEAD of $CHECKOUT is"* && "$output" == *"origin/deploy is"* ]]
}

@test "rollback guard: a repo-dir argument is still held to its own deploy, not this repo's tag" {
    released_checkout
    other="$WORK/other"
    bash "$MAKE_CHECKOUT" "$other"
    git -C "$other" tag v1.0.0
    commit_in "$other" "promoted after the tag"
    git -C "$other" push -q origin v1.0.0 HEAD:deploy
    git -C "$CHECKOUT" checkout -q --detach v1.0.0
    DEPLOY_ROLLBACK_TAG=v1.0.0 run bash "$CHECKOUT/scripts/require-deploy-checkout.sh" "$other"
    [ "$status" -eq 0 ]
    commit_in "$other" "unpromoted"
    DEPLOY_ROLLBACK_TAG=v1.0.0 run bash "$CHECKOUT/scripts/require-deploy-checkout.sh" "$other"
    [ "$status" -eq 1 ]
    [[ "$output" == *"HEAD of $other"* ]]
}

# --- the per-host deploy lock ---------------------------------
# Every repo's guard takes one lock file per host before its checks and holds it, through a
# small holder process, until the guard's parent exits.

# start_owner SECONDS: a deploy that passes the guard, then keeps running. Returns once the
# guard has passed, so the lock is held.
start_owner() {
    rm -f "$WORK/owner-passed"
    bash -c 'bash "$1" && touch "$2" && sleep "$3"' _ \
        "$CHECKOUT/scripts/require-deploy-checkout.sh" "$WORK/owner-passed" "$1" > /dev/null 2>&1 &
    OWNER_PID=$!
    local deadline=$((SECONDS + 15))
    until [ -e "$WORK/owner-passed" ]; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}

stop_owner() { kill "$OWNER_PID" 2> /dev/null || true; }

lock_is_free() {
    local deadline=$((SECONDS + 10))
    until flock -n "$ARGUS_DEPLOY_LOCK_FILE" true 2> /dev/null; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.1
    done
}

@test "lock: a lone guard passes and frees the lock once its parent exits" {
    deploy_checkout
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 0 ]
    lock_is_free
}

@test "lock: a second deploy is refused with a clear error when the lock is held past the wait" {
    deploy_checkout
    start_owner 30
    ARGUS_DEPLOY_LOCK_WAIT=1 run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    stop_owner
    [ "$status" -eq 1 ]
    [[ "$output" == *"another deploy holds"* ]]
    [[ "$output" == *"pid $OWNER_PID"* ]]
    [[ "$output" == *"1s"* ]]
}

@test "lock: a second deploy waits for the holder, then goes through" {
    deploy_checkout
    start_owner 2
    local start=$SECONDS
    ARGUS_DEPLOY_LOCK_WAIT=20 run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 0 ]
    [ $((SECONDS - start)) -ge 1 ]
    [[ "$output" == *"waiting for the deploy lock"* ]]
}

@test "lock: the lock is released when the holder's parent is killed" {
    deploy_checkout
    start_owner 60
    kill "$OWNER_PID"
    ARGUS_DEPLOY_LOCK_WAIT=10 run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 0 ]
}

@test "lock: two guard calls under one parent do not wait on themselves (a deploy script calls it twice)" {
    deploy_checkout
    run timeout 20 bash -c 'bash "$1" && bash "$1" "$2"' _ \
        "$CHECKOUT/scripts/require-deploy-checkout.sh" "$CHECKOUT"
    [ "$status" -eq 0 ]
}

@test "lock: a child of the holder's parent goes straight through" {
    deploy_checkout
    printf '#!/usr/bin/env bash\nbash "$1"\n' > "$WORK/child.sh"
    ARGUS_DEPLOY_LOCK_WAIT=2 run timeout 20 bash -c 'bash "$1" && bash "$2" "$1"' _ \
        "$CHECKOUT/scripts/require-deploy-checkout.sh" "$WORK/child.sh"
    [ "$status" -eq 0 ]
}

@test "lock: a refused guard frees the lock at once" {
    deploy_checkout
    git -C "$CHECKOUT" commit -q --allow-empty -m unpromoted
    run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Refusing"* ]]
    lock_is_free
}

@test "lock: it is taken before the checks, so a stale HEAD waits instead of racing a deploy" {
    deploy_checkout
    start_owner 30
    git -C "$CHECKOUT" commit -q --allow-empty -m unpromoted
    ARGUS_DEPLOY_LOCK_WAIT=1 run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    stop_owner
    [ "$status" -eq 1 ]
    [[ "$output" == *"another deploy holds"* ]]
}

@test "lock: ARGUS_DEPLOY_LOCK=off skips the lock and says so" {
    deploy_checkout
    start_owner 30
    ARGUS_DEPLOY_LOCK=off run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    stop_owner
    [ "$status" -eq 0 ]
    [[ "$output" == *"ARGUS_DEPLOY_LOCK=off"* ]]
}

@test "lock: a non-numeric wait is refused" {
    deploy_checkout
    ARGUS_DEPLOY_LOCK_WAIT=soon run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"ARGUS_DEPLOY_LOCK_WAIT"* ]]
}

@test "lock: the holder does not keep the caller's pipe open" {
    deploy_checkout
    run timeout 10 bash -c 'bash "$1" 2>&1 | cat' _ "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 0 ]
}

# --- wiring ---------------------------------------------------------------------

# The manual paths #519 binds: every installer and deploy script under services/. A
# script that is read-only or never touches the box is listed here with its reason.
EXEMPT=()

@test "wiring: every services/*/deploy.sh and install.sh calls the guard" {
    local missing=()
    while IFS= read -r script; do
        local rel="${script#"$REPO_ROOT"/}" skip=0 entry
        for entry in "${EXEMPT[@]}"; do [[ "$entry" == "$rel" ]] && skip=1; done
        (( skip )) && continue
        grep -q 'require-deploy-checkout.sh' "$script" || missing+=("$rel")
    done < <(find "$REPO_ROOT/services" -maxdepth 2 \( -name deploy.sh -o -name 'install*.sh' \) | sort)
    [ "${#missing[@]}" -eq 0 ] || { printf 'not guarded: %s\n' "${missing[@]}" >&2; return 1; }
}

@test "wiring: the guard runs before anything else in each script" {
    local late=()
    while IFS= read -r script; do
        # The first non-comment, non-blank line after `set -euo pipefail` must be the guard call
        # (or a comment block leading into it).
        local first
        first="$(sed -n '/^set -[a-z]*o pipefail/,$p' "$script" | sed 1d | grep -v '^[[:space:]]*\(#.*\)\?$' | head -1)"
        [[ "$first" == *require-deploy-checkout.sh* ]] || late+=("${script#"$REPO_ROOT"/}: $first")
    done < <(find "$REPO_ROOT/services" -maxdepth 2 \( -name deploy.sh -o -name 'install*.sh' \) | sort)
    [ "${#late[@]}" -eq 0 ] || { printf 'guard not first: %s\n' "${late[@]}" >&2; return 1; }
}

@test "lock: a host without flock is refused with a clear error, not a false wait" {
    deploy_checkout
    local lean="$WORK/lean" tool
    mkdir -p "$lean"
    for tool in bash env dirname mkdir git id ps tr sed date mktemp mv rm sleep cat head; do
        ln -s "$(command -v "$tool")" "$lean/$tool"
    done
    PATH="$lean" run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"needs flock"* ]]
}

@test "lock: an owner file that vanishes after the readable test is no owner, not a failed deploy" {
    deploy_checkout
    mkdir -p "$(dirname "$ARGUS_DEPLOY_LOCK_FILE")" "$WORK/racesed"
    printf '%s\n%s\n%s\n' 999999 0 "stale holder" > "$ARGUS_DEPLOY_LOCK_FILE.owner"
    REAL_SED="$(command -v sed)"
    export REAL_SED
    printf '%s\n' '#!/usr/bin/env bash' 'rm -f "$ARGUS_DEPLOY_LOCK_FILE.owner"' 'exec "$REAL_SED" "$@"' > "$WORK/racesed/sed"
    chmod +x "$WORK/racesed/sed"
    PATH="$WORK/racesed:$PATH" run bash "$CHECKOUT/scripts/require-deploy-checkout.sh"
    [ "$status" -eq 0 ]
    [[ "$output" != *"can't read"* ]]
}
