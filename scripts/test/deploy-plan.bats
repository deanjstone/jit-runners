#!/usr/bin/env bats
# Tests for scripts/deploy-plan.sh: which services a push to `deploy` deploys, which it
# only reports, and the --check that keeps the registry in step with services/.
# Everything reads path lists on stdin or a throwaway services/ tree; nothing touches the box.
# Run: bats scripts/test/deploy-plan.bats

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
PLAN="$REPO_ROOT/scripts/deploy-plan.sh"

# Every test starts on a box where jit-dispatcher has had its first run: the state the plan reads
# is a throwaway $HOME and systemd directory and a stubbed sudo.
setup() {
    T="$BATS_TEST_TMPDIR"
    export DEPLOY_PLAN_HOME="$T/home"
    export DEPLOY_PLAN_SYSTEMD_DIR="$T/systemd"
    mkdir -p "$DEPLOY_PLAN_SYSTEMD_DIR" "$DEPLOY_PLAN_HOME/.config/homelab-ci"
    touch "$DEPLOY_PLAN_SYSTEMD_DIR/jit-dispatcher.service" "$DEPLOY_PLAN_HOME/.config/homelab-ci/jit-dispatcher.json"
    BIN="$T/bin"
    mkdir -p "$BIN"
    cat > "$BIN/sudo" << 'EOF'
#!/usr/bin/env bash
[[ -z "${FAKE_NO_SUDO:-}" ]] || exit 1
[[ "${1:-}" == -n ]] && shift
exec "$@"
EOF
    chmod +x "$BIN/sudo"
    export PATH="$BIN:$PATH"
}

# plan PATH...: feed the paths to deploy-plan.sh, one per line.
plan() { printf '%s\n' "$@" | bash "$PLAN"; }
output_of() { sed -n "s/^$1=//p" <<< "$output"; }

@test "a changed file under a covered service selects that service" {
    run plan services/jit-dispatcher/src/dispatcher.ts
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '["jit-dispatcher"]' ]
    [ "$(output_of has-services)" = true ]
    [ "$(output_of manual)" = '[]' ]
}

@test "several services come out once each, in registry order: jit-dispatcher last" {
    run plan services/jit-dispatcher/src/dispatcher.ts services/gh-actions-runner/.env.alpha \
        services/jit-dispatcher/jit-dispatcher.service
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '["gh-actions-runner","jit-dispatcher"]' ]
    [ "$(output_of manual)" = '[]' ]
}

@test "every covered service is selectable" {
    run plan services/jit-dispatcher/x
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '["jit-dispatcher"]' ]
    run plan services/gh-actions-runner/.env.alpha
    [ "$(output_of services)" = '["gh-actions-runner"]' ]
}

@test "docs, tests and fixtures alone deploy nothing" {
    run plan services/jit-dispatcher/README.md services/jit-dispatcher/test-deploy.bats \
        services/gh-actions-runner/fixtures/x.env docs/runbooks/jit-dispatcher.md
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '[]' ]
    [ "$(output_of has-services)" = false ]
    [ "$(output_of manual)" = '[]' ]
}

@test "a doc next to a real change does not hide the change" {
    run plan services/jit-dispatcher/README.md services/jit-dispatcher/jit-dispatcher.service
    [ "$(output_of services)" = '["jit-dispatcher"]' ]
}

@test "paths outside services/ deploy nothing, the workflow and its scripts included" {
    run plan .github/workflows/deploy.yml scripts/deploy-plan.sh scripts/deploy-service.sh \
        scripts/require-deploy-checkout.sh scripts/promote.sh
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '[]' ]
    [ "$(output_of manual)" = '[]' ]
}

@test "a service with a first run to do is planned with the rest: the box decides later" {
    rm "$DEPLOY_PLAN_SYSTEMD_DIR/jit-dispatcher.service"
    run plan services/jit-dispatcher/install.sh services/gh-actions-runner/.env.alpha
    [ "$(output_of services)" = '["gh-actions-runner","jit-dispatcher"]' ]
    [ "$(output_of manual)" = '[]' ]
}

# --- the first run (jit-dispatcher) ----------------------------------------------
# The Plan job runs on a GitHub-hosted runner, which has none of the box's files, so
# the plan never reads the first-run state. The deploy job on homelab asks --ready for each
# service before it runs anything.

@test "the plan reads no box state: jit-dispatcher is planned with no enrolment on the machine" {
    rm "$DEPLOY_PLAN_HOME/.config/homelab-ci/jit-dispatcher.json"
    run plan services/jit-dispatcher/install.sh
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '["jit-dispatcher"]' ]
    [ "$(output_of has-services)" = true ]
    [ "$(output_of manual)" = '[]' ]
}

@test "the plan reads no box state: a hosted runner has no home, no unit directory and no sudo" {
    export DEPLOY_PLAN_HOME="$BATS_TEST_TMPDIR/empty-home" DEPLOY_PLAN_SYSTEMD_DIR="$BATS_TEST_TMPDIR/empty-systemd"
    mkdir -p "$DEPLOY_PLAN_HOME" "$DEPLOY_PLAN_SYSTEMD_DIR"
    FAKE_NO_SUDO=1 run plan services/jit-dispatcher/src/main.ts
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '["jit-dispatcher"]' ]
    [ "$(output_of manual)" = '[]' ]
}

@test "the plan names nothing as waiting: --report is empty without the box's state too" {
    rm "$DEPLOY_PLAN_SYSTEMD_DIR/jit-dispatcher.service"
    run bash -c "printf '%s\n' services/jit-dispatcher/install.sh | bash '$PLAN' --report"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "--ready: a service with no first-run gate is always ready" {
    FAKE_NO_SUDO=1 run bash "$PLAN" --ready gh-actions-runner
    [ "$status" -eq 0 ]
}

@test "--ready: a gated service is refused with the command to run by hand" {
    rm "$DEPLOY_PLAN_HOME/.config/homelab-ci/jit-dispatcher.json"
    run bash "$PLAN" --ready jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"installs and enrols"* ]]
    [[ "$output" == *"~/repos/jit-runners/services/jit-dispatcher/install.sh"* ]]
}

@test "--ready: an unknown service is refused" {
    run bash "$PLAN" --ready nonsense
    [ "$status" -eq 1 ]
}

# --- gh-actions-runner: a new .env.<repo> registers that runner ------------------------

@test "a changed .env.<repo> selects gh-actions-runner and names the instance" {
    run plan services/gh-actions-runner/.env.alpha
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '["gh-actions-runner"]' ]
    [ "$(output_of runner-envs)" = '[".env.alpha"]' ]
}

@test "several instances are listed once each, in the order they changed" {
    run plan services/gh-actions-runner/.env.alpha services/gh-actions-runner/.env.beta \
        services/gh-actions-runner/.env.alpha
    [ "$(output_of runner-envs)" = '[".env.alpha",".env.beta"]' ]
}

@test "runner scripts, units, the example env and docs register nothing" {
    run plan services/gh-actions-runner/install.sh services/gh-actions-runner/job-slot.sh \
        services/gh-actions-runner/runner-watchdog.service services/gh-actions-runner/.env.example \
        services/gh-actions-runner/README.md services/gh-actions-runner/test-job-slot.bats
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '[]' ]
    [ "$(output_of runner-envs)" = '[]' ]
    [ "$(output_of manual)" = '[]' ]
}

@test "a file name that is not a plain .env.<name> is not an instance" {
    run plan "services/gh-actions-runner/.env.a b" services/gh-actions-runner/.env. \
        "services/gh-actions-runner/.env.x;y" services/gh-actions-runner/sub/.env.deep
    [ "$(output_of services)" = '[]' ]
    [ "$(output_of runner-envs)" = '[]' ]
}

@test "runner-envs is empty when no runner instance changed" {
    run plan services/jit-dispatcher/x
    [ "$(output_of runner-envs)" = '[]' ]
}

@test "a services/ directory the registry does not know deploys nothing" {
    run plan services/other-app/Caddyfile services/other-app/deploy.sh.d/extra services/other-app/config.xml
    [ "$status" -eq 0 ]
    [ "$(output_of services)" = '[]' ]
    [ "$(output_of manual)" = '[]' ]
}

@test "an empty path list fails closed" {
    run bash "$PLAN" < /dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"no changed paths"* ]]
}

@test "--report is empty when nothing is held" {
    run bash -c "printf '%s\n' services/jit-dispatcher/x services/gh-actions-runner/.env.alpha | bash '$PLAN' --report"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# --- jit-dispatcher: deployed on promotion once the owner has installed it ---

@test "the runner memory drop-ins and their installer select jit-dispatcher, whose deploy applies them" {
    for file in config/runner-memory/homelab-ci-.slice.d-oomd.conf config/runner-memory/homelab-ci.slice \
        scripts/apply-runner-memory.sh; do
        run plan "$file"
        [ "$status" -eq 0 ]
        [ "$(output_of services)" = '["jit-dispatcher"]' ]
    done
}

@test "jit-dispatcher's deploy.sh, install.sh and unit each select it" {
    for file in deploy.sh install.sh jit-dispatcher.service refresh-template.sh package.json src/main.ts; do
        run plan "services/jit-dispatcher/$file"
        [ "$(output_of services)" = '["jit-dispatcher"]' ]
    done
}

@test "jit-dispatcher docs and tests alone deploy and report nothing" {
    run plan services/jit-dispatcher/README.md services/jit-dispatcher/test-install.bats \
        services/jit-dispatcher/test-deploy.bats services/jit-dispatcher/test/dispatcher.test.ts
    [ "$(output_of services)" = '[]' ]
    [ "$(output_of manual)" = '[]' ]
}

@test "jit-dispatcher is planned before the owner has installed it: --ready holds it on the box" {
    rm "$DEPLOY_PLAN_SYSTEMD_DIR/jit-dispatcher.service"
    run plan services/jit-dispatcher/src/dispatcher.ts
    [ "$(output_of services)" = '["jit-dispatcher"]' ]
    [ "$(output_of has-services)" = true ]
    [ "$(output_of manual)" = '[]' ]
}

@test "jit-dispatcher is planned while its enrolment file is missing" {
    rm "$DEPLOY_PLAN_HOME/.config/homelab-ci/jit-dispatcher.json"
    run plan services/jit-dispatcher/src/dispatcher.ts
    [ "$(output_of services)" = '["jit-dispatcher"]' ]
}

@test "--ready: jit-dispatcher is ready once installed, refused before" {
    run bash "$PLAN" --ready jit-dispatcher
    [ "$status" -eq 0 ]
    rm "$DEPLOY_PLAN_SYSTEMD_DIR/jit-dispatcher.service"
    run bash "$PLAN" --ready jit-dispatcher
    [ "$status" -eq 1 ]
    [[ "$output" == *"install.sh"* ]]
}

# --- --check ------------------------------------------------------------------------

@test "--check passes on this repo: every installer is covered or manual" {
    run bash "$PLAN" --check
    [ "$status" -eq 0 ]
}

@test "--check fails for a service with an installer nobody classified" {
    tree="$BATS_TEST_TMPDIR/tree"
    cp -r "$REPO_ROOT/services" "$tree"
    mkdir "$tree/brand-new"
    echo '#!/usr/bin/env bash' > "$tree/brand-new/install.sh"
    DEPLOY_PLAN_SERVICES_DIR="$tree" run bash "$PLAN" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"brand-new"* ]]
}

@test "--check fails when a covered service lost its script" {
    tree="$BATS_TEST_TMPDIR/tree"
    cp -r "$REPO_ROOT/services" "$tree"
    rm "$tree/jit-dispatcher/deploy.sh"
    DEPLOY_PLAN_SERVICES_DIR="$tree" run bash "$PLAN" --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"jit-dispatcher"* ]]
}

@test "--script prints the script a covered service runs" {
    run bash "$PLAN" --script gh-actions-runner
    [ "$status" -eq 0 ]
    [ "$output" = deploy.sh ]
}

@test "--script prints deploy.sh for jit-dispatcher" {
    run bash "$PLAN" --script jit-dispatcher
    [ "$status" -eq 0 ]
    [ "$output" = deploy.sh ]
}

@test "--script refuses an unknown service" {
    run bash "$PLAN" --script nonsense
    [ "$status" -eq 1 ]
}

@test "--list prints every covered service, one per line, in registry order" {
    run bash "$PLAN" --list
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = gh-actions-runner ]
    [ "${lines[1]}" = jit-dispatcher ]
    [ "${#lines[@]}" -eq 2 ]
}

