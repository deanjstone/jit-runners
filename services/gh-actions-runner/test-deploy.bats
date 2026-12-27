#!/usr/bin/env bats
# Tests for deploy.sh: register the runner for each .env.<repo> a promotion added.
# install.sh is replaced by a stand-in that records its call and fakes what config.sh and
# svc.sh leave behind; gh, systemctl and sudo are stubs and HOME is a throwaway. Nothing here
# registers a runner, mints a real token or touches the box.
# Run: bats services/gh-actions-runner/test-deploy.bats
load ../../scripts/test-support/deploy-checkout
load ../../scripts/test-support/git-isolation

REAL_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd -P)"

setup() {
    # The suite runs inside Actions too: start from an environment that is not one.
    isolate_git_config
    unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY GH_TOKEN GITHUB_TOKEN
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    # deploy.sh refuses unless its checkout is at origin/deploy, so run a copy.
    service_in_deploy_checkout "$REAL_DIR"
    SRC_DIR="$SERVICE_COPY"
    SCRIPT="$SRC_DIR/deploy.sh"
    FAKE_HOME="$BATS_TEST_TMPDIR/home"
    export HOME="$FAKE_HOME"
    mkdir -p "$HOME"
    CALLS="$BATS_TEST_TMPDIR/calls.log"
    : > "$CALLS"
    export CALLS
    STUB_BIN="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$STUB_BIN"

    # gh api repos/<repo>/actions/runners/registration-token -X POST --jq .token
    cat > "$STUB_BIN/gh" << 'EOF'
#!/usr/bin/env bash
echo "gh $* [GH_TOKEN=${GH_TOKEN:-unset} GITHUB_TOKEN=${GITHUB_TOKEN:-unset}]" >> "$CALLS"
[[ -z "${FAKE_GH_FAIL_FOR:-}" || "$*" != *"${FAKE_GH_FAIL_FOR}"* ]] || { echo "gh: HTTP 404" >&2; exit 1; }
echo "fake-registration-token-$(echo "$2" | tr '/' '-')"
EOF
    cat > "$STUB_BIN/systemctl" << 'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
[[ -z "${FAKE_NOT_ACTIVE:-}" ]]
EOF
    chmod +x "$STUB_BIN/gh" "$STUB_BIN/systemctl"
    export PATH="$STUB_BIN:$PATH"

    # The stand-in for install.sh: records the env file and whether the token reached it, then
    # leaves what config.sh and svc.sh would (.runner in the directory, .service naming the unit).
    cat > "$SRC_DIR/install.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
envfile="${1:-.env}"
echo "install.sh $envfile token=${GH_ACTIONS_RUNNER_TOKEN:-missing} stdin=$(wc -c)" >> "$CALLS"
[[ -z "${FAKE_INSTALL_FAIL:-}" ]] || exit 9
set -a; source "$(dirname "$0")/$envfile"; set +a
mkdir -p "$GH_ACTIONS_RUNNER_DIR"
echo '{}' > "$GH_ACTIONS_RUNNER_DIR/.runner"
echo "actions.runner.fake.${GH_ACTIONS_RUNNER_NAME}.service" > "$GH_ACTIONS_RUNNER_DIR/.service"
EOF
    chmod +x "$SRC_DIR/install.sh"

    write_instance testrepo
    write_instance other
}

# write_instance NAME: a committed-style .env.NAME pointing at a runner directory in $HOME.
write_instance() {
    cat > "$SRC_DIR/.env.$1" << EOF
GH_ACTIONS_RUNNER_REPO=deanjstone/$1
GH_ACTIONS_RUNNER_LABELS=self-hosted,Linux,X64,homelab
GH_ACTIONS_RUNNER_NAME=homelab-$1
GH_ACTIONS_RUNNER_DIR=$FAKE_HOME/actions-runner-$1
EOF
}

# --- nothing to do ------------------------------------------------------------------

@test "no instance named: nothing is minted, installed or checked" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"No runner instance"* ]]
    [ ! -s "$CALLS" ]
}

# --- a new instance -----------------------------------------------------------------

@test "a new instance gets a token minted from the gh login and install.sh run with its env file" {
    run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    grep -q 'gh api repos/deanjstone/testrepo/actions/runners/registration-token -X POST --jq .token' "$CALLS"
    grep -q 'install.sh .env.testrepo token=fake-registration-token-repos-deanjstone-testrepo-actions-runners-registration-token' "$CALLS"
    [ -f "$FAKE_HOME/actions-runner-testrepo/.runner" ]
}

@test "install.sh gets no stdin" {
    run bash "$SCRIPT" .env.testrepo < <(echo secret-on-stdin)
    [ "$status" -eq 0 ]
    grep -q 'install.sh .env.testrepo .* stdin=0' "$CALLS"
}

@test "the token is never printed" {
    run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    [[ "$output" != *"fake-registration-token"* ]]
}

@test "inside Actions the token is masked before it is used" {
    GITHUB_ACTIONS=true run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    [[ "$output" == *"::add-mask::fake-registration-token"* ]]
}

@test "the box's gh login mints the token, not a GH_TOKEN or GITHUB_TOKEN the job carries" {
    GH_TOKEN=job-token GITHUB_TOKEN=job-token run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    grep -q 'gh api .*\[GH_TOKEN=unset GITHUB_TOKEN=unset\]' "$CALLS"
}

@test "the new runner's service is read back as active" {
    run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    grep -q 'systemctl is-active --quiet actions.runner.fake.homelab-testrepo.service' "$CALLS"
    [[ "$output" == *"registered"* ]]
    [[ "$output" == *"homelab-testrepo"* ]]
}

@test "a service that is not active afterwards fails the deploy" {
    FAKE_NOT_ACTIVE=1 run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 1 ]
    [[ "$output" == *"not active"* ]]
}

@test "a failing install.sh fails the deploy and skips the read-back" {
    FAKE_INSTALL_FAIL=1 run bash "$SCRIPT" .env.testrepo
    [ "$status" -ne 0 ]
    ! grep -q systemctl "$CALLS"
}

@test "the result goes into the job summary when there is one" {
    GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary.md" run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    grep -q 'homelab-testrepo' "$BATS_TEST_TMPDIR/summary.md"
    grep -qi 'registered' "$BATS_TEST_TMPDIR/summary.md"
}

# --- an instance that is already registered ------------------------------------------

@test "a registered directory is left alone: no token, no install, said in the output" {
    mkdir -p "$FAKE_HOME/actions-runner-testrepo"
    echo '{}' > "$FAKE_HOME/actions-runner-testrepo/.runner"
    run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    [[ "$output" == *"already registered"* ]]
    [[ "$output" == *"left alone"* ]]
    [ ! -s "$CALLS" ]
}

@test "a registered instance is named in the job summary as left alone" {
    mkdir -p "$FAKE_HOME/actions-runner-testrepo"
    echo '{}' > "$FAKE_HOME/actions-runner-testrepo/.runner"
    GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary.md" run bash "$SCRIPT" .env.testrepo
    grep -q 'left alone' "$BATS_TEST_TMPDIR/summary.md"
}

@test "a directory that exists but is not registered is registered" {
    mkdir -p "$FAKE_HOME/actions-runner-testrepo"
    run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 0 ]
    grep -q 'install.sh .env.testrepo' "$CALLS"
}

# --- several instances, and failures ------------------------------------------------

@test "each instance is handled in turn: one registered, one new" {
    mkdir -p "$FAKE_HOME/actions-runner-other"
    echo '{}' > "$FAKE_HOME/actions-runner-other/.runner"
    run bash "$SCRIPT" .env.other .env.testrepo
    [ "$status" -eq 0 ]
    ! grep -q 'install.sh .env.other' "$CALLS"
    grep -q 'install.sh .env.testrepo' "$CALLS"
}

@test "a token that cannot be minted fails the run but the next instance still goes" {
    FAKE_GH_FAIL_FOR=deanjstone/testrepo run bash "$SCRIPT" .env.testrepo .env.other
    [ "$status" -eq 1 ]
    [[ "$output" == *"testrepo"*"token"* ]]
    ! grep -q 'install.sh .env.testrepo' "$CALLS"
    grep -q 'install.sh .env.other' "$CALLS"
}

@test "an env file a later commit deleted is skipped with a note" {
    run bash "$SCRIPT" .env.gone
    [ "$status" -eq 0 ]
    [[ "$output" == *".env.gone"*"no longer"* ]]
    [ ! -s "$CALLS" ]
}

@test "a name that is not a plain .env.<name> is refused before anything runs" {
    for bad in .env.example .env ../x "sub/.env.x" ".env.a b" ".env."; do
        run bash "$SCRIPT" "$bad"
        [ "$status" -eq 1 ]
    done
    [ ! -s "$CALLS" ]
}

# --- the guard ----------------------------------------------------------------------

@test "a checkout that is not at deploy is refused by the guard" {
    git -C "$CHECKOUT" commit -q --allow-empty -m "unpromoted"
    run bash "$SCRIPT" .env.testrepo
    [ "$status" -eq 1 ]
    [[ "$output" == *"Refusing to deploy"* ]]
    [ ! -s "$CALLS" ]
}
