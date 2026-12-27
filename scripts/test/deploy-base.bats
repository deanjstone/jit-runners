#!/usr/bin/env bats
# Tests for scripts/deploy-base.sh: which SHA deploy.yml diffs from.
# A push plans from the last SHA this workflow deployed successfully on `deploy` (an earlier issue:
# a push whose previous run failed would otherwise skip that run's services), falling back to
# github.event.before when there is no such run. A workflow_dispatch replay plans from an explicit
# `base`, or from the same last successful SHA. Runs against a throwaway repo and a stubbed `gh`
# on PATH; nothing reaches GitHub.
# Run: bats scripts/test/deploy-base.bats

load ../test-support/git-isolation

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
SCRIPT="$REPO_ROOT/scripts/deploy-base.sh"

setup() {
    isolate_git_config
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    WORK="$BATS_TEST_TMPDIR"
    REPO="$WORK/repo"
    git init -q -b deploy "$REPO"
    for n in 1 2 3 4; do git -C "$REPO" commit -q --allow-empty -m "c$n"; eval "C$n=\$(git -C \"$REPO\" rev-parse HEAD)"; done
    # A side commit that is not an ancestor of C4.
    git -C "$REPO" switch -q -c side "$C2"
    git -C "$REPO" commit -q --allow-empty -m side
    SIDE="$(git -C "$REPO" rev-parse HEAD)"
    git -C "$REPO" switch -q deploy

    mkdir -p "$WORK/bin"
    cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
[[ -f "$GH_FIXTURE" ]] || { echo "gh: no fixture" >&2; exit 1; }
cat "$GH_FIXTURE"
STUB
    chmod +x "$WORK/bin/gh"
    export PATH="$WORK/bin:$PATH"
    export GH_LOG="$WORK/gh.log" GH_FIXTURE="$WORK/runs.json"
    export GITHUB_REPOSITORY=owner/homelab WORKFLOW_FILE=deploy.yml
    export AFTER="$C4"
    unset BEFORE INPUT_BASE EVENT_NAME GH_REPO
    cd "$REPO"
}

# runs_json SHA:CONCLUSION[:BRANCH] ...: newest first, as the API returns them.
runs_json() {
    local entry sha conclusion branch out=""
    for entry in "$@"; do
        IFS=: read -r sha conclusion branch <<< "$entry"
        out+="{\"head_sha\":\"$sha\",\"conclusion\":\"$conclusion\",\"head_branch\":\"${branch:-deploy}\"},"
    done
    printf '{"workflow_runs":[%s]}' "${out%,}" > "$GH_FIXTURE"
}

# --- push -----------------------------------------------------------------------

@test "push: the base is the before SHA when its run succeeded (the normal case)" {
    runs_json "$C2:success"
    EVENT_NAME=push BEFORE="$C2" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
}

@test "push: a previous run that did not succeed is skipped, so the base is the last successful deploy" {
    runs_json "$C3:failure" "$C1:success"
    EVENT_NAME=push BEFORE="$C3" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C1" ]
}

@test "push: it asks the API for this workflow's successful runs on deploy" {
    runs_json "$C2:success"
    EVENT_NAME=push BEFORE="$C2" run bash "$SCRIPT"
    grep -q 'repos/owner/homelab/actions/workflows/deploy.yml/runs?branch=deploy&status=success' "$GH_LOG"
}

@test "push: with no earlier successful run the base is the before SHA" {
    runs_json
    EVENT_NAME=push BEFORE="$C2" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
}

@test "push: an API failure fails instead of guessing a base" {
    EVENT_NAME=push BEFORE="$C2" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"could not list"* ]]
}

@test "push: an empty before fails" {
    EVENT_NAME=push BEFORE="" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"before"* ]]
}

@test "push: an all-zero before (first push) fails" {
    EVENT_NAME=push BEFORE="0000000000000000000000000000000000000000" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"before"* ]]
}

@test "push: a before that is not in the history fails" {
    EVENT_NAME=push BEFORE="1111111111111111111111111111111111111111" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not in the history"* ]]
}

# --- workflow_dispatch: explicit base -------------------------------------------------

@test "dispatch: an explicit base is used" {
    EVENT_NAME=workflow_dispatch INPUT_BASE="$C2" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
    [ ! -e "$GH_LOG" ]
}

@test "dispatch: a short SHA resolves to the full one" {
    EVENT_NAME=workflow_dispatch INPUT_BASE="${C2:0:8}" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
}

@test "dispatch: a base that is not an ancestor of the deploy tip is rejected" {
    EVENT_NAME=workflow_dispatch INPUT_BASE="$SIDE" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not an ancestor"* ]]
}

@test "dispatch: an unknown or malformed base is rejected" {
    EVENT_NAME=workflow_dispatch INPUT_BASE="1111111111111111111111111111111111111111" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    EVENT_NAME=workflow_dispatch INPUT_BASE="--all" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"hex"* ]]
}

# --- workflow_dispatch: default from the last successful run -----------------------------

@test "dispatch: with no base it takes the newest successful run on deploy" {
    runs_json "$C3:failure" "$C2:success" "$C1:success"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
}

@test "dispatch: it asks the API for this workflow's successful runs on deploy" {
    runs_json "$C2:success"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'repos/owner/homelab/actions/workflows/deploy.yml/runs?branch=deploy&status=success&per_page=20' "$GH_LOG"
}

@test "dispatch: GH_REPO is used when GITHUB_REPOSITORY is unset" {
    runs_json "$C2:success"
    unset GITHUB_REPOSITORY
    EVENT_NAME=workflow_dispatch INPUT_BASE="" GH_REPO=other/repo run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'repos/other/repo/actions' "$GH_LOG"
}

@test "dispatch: the default skips a run of the SHA being deployed" {
    runs_json "$C4:success" "$C1:success"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C1" ]
}

@test "dispatch: a successful run on another branch is not a base" {
    runs_json "$C3:success:main" "$C1:success"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C1" ]
}

@test "dispatch: no prior successful run asks the owner to pass base" {
    runs_json "$C3:failure"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"pass base"* ]]
    printf '{"workflow_runs":[]}' > "$GH_FIXTURE"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"pass base"* ]]
}

@test "dispatch: a default that is not an ancestor of the deploy tip fails" {
    runs_json "$SIDE:success"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not an ancestor"* ]]
}

@test "dispatch: an API failure fails instead of guessing a base" {
    rm -f "$GH_FIXTURE"
    EVENT_NAME=workflow_dispatch INPUT_BASE="" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"pass base"* ]]
}

# --- other ----------------------------------------------------------------------------

@test "an event it does not know fails" {
    EVENT_NAME=pull_request BEFORE="$C2" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"unsupported event"* ]]
    EVENT_NAME="" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
}

@test "AFTER must be set" {
    unset AFTER
    EVENT_NAME=push BEFORE="$C2" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"AFTER"* ]]
}

# --- a rollback: a dispatch at a release tag (argus#1177) -----------------------------
# The hub's "Roll back" card dispatches deploy.yml at a release tag. What to redeploy is what
# differs between that tag and the tip of `deploy`: the services changed since the release.
# `base` is the tag's commit, `--after` is the tip. The tag must be a commit deploy held.

# rollback TAG: the environment of a dispatch at TAG (github.sha is the tag's commit).
rollback() {
    local tag="$1"
    export EVENT_NAME=workflow_dispatch ROLLBACK_TAG="$tag" DEPLOY_REF=deploy
    AFTER="$(git -C "$REPO" rev-parse "refs/tags/${tag}^{commit}" 2> /dev/null || echo "$C4")"
    export AFTER
}

tag_history() {
    git -C "$REPO" tag v1.0.0 "$C2"
    git -C "$REPO" tag v1.1.0 "$C3"
    git -C "$REPO" tag v1.4.0 "$C4"
    git -C "$REPO" tag v9.0.0 "$SIDE"
    git -C "$REPO" tag -a v1.0.1 -m annotated "$C2"
    git -C "$REPO" tag "rollback-${C2:0:12}" "$C2"
    git -C "$REPO" tag "rollback-${C4:0:12}" "$C4"
    git -C "$REPO" tag "rollback-${SIDE:0:12}" "$SIDE"
}

@test "rollback: the base is the tag's commit and --after is the tip of deploy" {
    tag_history
    rollback v1.0.0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
    run bash "$SCRIPT" --after
    [ "$status" -eq 0 ]
    [ "$output" = "$C4" ]
}

@test "rollback: an annotated tag is read at its commit" {
    tag_history
    rollback v1.0.1
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
}

@test "rollback: it never asks the API for a base" {
    tag_history
    rollback v1.0.0
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$GH_LOG" ]
}

@test "rollback: a tag that is not a release name is refused" {
    tag_history
    local name
    for name in main deploy v1 latest "v1.0.0/../x"; do
        rollback v1.0.0
        ROLLBACK_TAG="$name" run bash "$SCRIPT"
        [ "$status" -ne 0 ]
        [[ "$output" == *"not a release tag"* ]]
    done
}

@test "rollback: the base is a rollback-<12 hex> tag's commit, and --after is the tip of deploy" {
    tag_history
    rollback "rollback-${C2:0:12}"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
    run bash "$SCRIPT" --after
    [ "$status" -eq 0 ]
    [ "$output" = "$C4" ]
}

@test "rollback: a rollback tag that does not name its own commit is refused" {
    tag_history
    git -C "$REPO" tag "rollback-${C3:0:12}" "$C4"
    rollback "rollback-${C3:0:12}"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"does not name its own commit"* ]]
}

@test "rollback: a malformed rollback tag name is refused" {
    tag_history
    local name
    for name in "rollback-" "rollback-abc" "rollback-ABCDEF123456" "rollback-0123456789abc" "rollback-0123456789ab "; do
        rollback v1.0.0
        ROLLBACK_TAG="$name" run bash "$SCRIPT"
        [ "$status" -ne 0 ]
        [[ "$output" == *"not a release tag"* ]]
    done
}

@test "rollback: a tag the checkout does not have is refused" {
    tag_history
    rollback v1.0.0
    ROLLBACK_TAG=v7.7.7 run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"no tag v7.7.7"* ]]
}

@test "rollback: a tag whose commit deploy never held is refused" {
    tag_history
    rollback v9.0.0
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"never promoted"* ]]
}

@test "rollback: a rollback tag whose commit deploy never held is refused" {
    tag_history
    rollback "rollback-${SIDE:0:12}"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"never promoted"* ]]
}

@test "rollback: the tag that deploy already sits at leaves nothing to roll back" {
    tag_history
    rollback v1.4.0
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"nothing to roll back"* ]]
}

@test "rollback: github.sha that is not the tag's commit is refused" {
    tag_history
    rollback v1.0.0
    AFTER="$C3" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"is not the commit of tag v1.0.0"* ]]
}

@test "rollback: a push event never rolls back" {
    tag_history
    rollback v1.0.0
    EVENT_NAME=push BEFORE="$C1" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"only a dispatch"* ]]
}

@test "rollback: a base input has no place in one" {
    tag_history
    rollback v1.0.0
    INPUT_BASE="$C1" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"takes no base"* ]]
}

@test "rollback: deploy missing from the checkout is refused, not guessed" {
    tag_history
    rollback v1.0.0
    DEPLOY_REF=origin/deploy run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"origin/deploy"* ]]
}

@test "--after outside a rollback is the commit being deployed" {
    EVENT_NAME=push BEFORE="$C2" run bash "$SCRIPT" --after
    [ "$status" -eq 0 ]
    [ "$output" = "$C4" ]
}

@test "an empty ROLLBACK_TAG changes nothing: a dispatch on deploy still replays" {
    EVENT_NAME=workflow_dispatch ROLLBACK_TAG="" INPUT_BASE="$C2" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$output" = "$C2" ]
}
