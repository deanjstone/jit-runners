#!/usr/bin/env bats
# refresh-template.sh against a throwaway fake $HOME with curl stubbed to serve a fixture tarball:
# nothing is downloaded and the box's own runner directories are never read.
# Run: bats services/jit-dispatcher/test-refresh-template.bats
load ../../scripts/test-support/deploy-checkout

REAL_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd -P)"

setup() {
    service_in_deploy_checkout "$REAL_DIR"
    cp -R "$REAL_DIR/../gh-actions-runner" "$CHECKOUT/services/gh-actions-runner"
    cp "$REAL_DIR/../../scripts/runner-node-guard.sh" "$CHECKOUT/scripts/runner-node-guard.sh"
    SCRIPT="$SERVICE_COPY/refresh-template.sh"
    export HOME="$BATS_TEST_TMPDIR/home"
    TEMPLATE="$HOME/.local/share/jit-runner-template"
    STUB_BIN="$BATS_TEST_TMPDIR/stub-bin"
    CALLS="$BATS_TEST_TMPDIR/curl.log"
    mkdir -p "$HOME" "$STUB_BIN"
    : > "$CALLS"

    VERSION="$(sed -n 's/^RUNNER_VERSION="\(.*\)"/\1/p' "$REAL_DIR/../gh-actions-runner/install.sh")"

    # A runner release as GitHub ships it: run.sh, bin/Runner.Listener and a node with npm shims.
    FIXTURE="$BATS_TEST_TMPDIR/fixture"
    mkdir -p "$FIXTURE/bin" "$FIXTURE/externals/node20/bin" "$FIXTURE/externals/node20/lib/node_modules/npm/bin"
    printf '#!/bin/sh\n' > "$FIXTURE/run.sh"
    printf 'binary' > "$FIXTURE/bin/Runner.Listener"
    printf '// cli' > "$FIXTURE/externals/node20/lib/node_modules/npm/bin/npm-cli.js"
    cp "$FIXTURE/externals/node20/lib/node_modules/npm/bin/npm-cli.js" "$FIXTURE/externals/node20/bin/npm"
    tar czf "$BATS_TEST_TMPDIR/runner.tar.gz" -C "$FIXTURE" .

    cat > "$STUB_BIN/curl" <<STUB
#!/usr/bin/env bash
echo "curl \$*" >> "$CALLS"
out=""
while [[ \$# -gt 0 ]]; do
    case "\$1" in -o) out="\$2"; shift ;; esac
    shift
done
[[ -n "\$out" ]] || exit 2
cp "$BATS_TEST_TMPDIR/runner.tar.gz" "\$out"
STUB
    chmod +x "$STUB_BIN/curl"
    export PATH="$STUB_BIN:$PATH"
}

@test "downloads the release install.sh pins, extracts it and records the version" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -n "$VERSION" ]
    grep -q "releases/download/v${VERSION}/actions-runner-linux-x64-${VERSION}.tar.gz" "$CALLS"
    [ -x "$TEMPLATE/run.sh" ] || [ -f "$TEMPLATE/run.sh" ]
    [ -f "$TEMPLATE/bin/Runner.Listener" ]
    [ "$(cat "$TEMPLATE/.version")" = "$VERSION" ]
}

@test "writes the runner .env the job hooks need, without a slot weight" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q '^ACTIONS_RUNNER_HOOK_JOB_STARTED=' "$TEMPLATE/.env"
    grep -q '^PATH=' "$TEMPLATE/.env"
    ! grep -q '^JOB_SLOT_WEIGHT=' "$TEMPLATE/.env"
}

@test "restores the npm shims the release ships flattened" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -L "$TEMPLATE/externals/node20/bin/npm" ]
}

@test "a template already at the pinned version is not downloaded again" {
    bash "$SCRIPT"
    : > "$CALLS"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already at"* ]]
    [ ! -s "$CALLS" ]
}

@test "a template at another version is replaced" {
    bash "$SCRIPT"
    echo "2.0.0" > "$TEMPLATE/.version"
    echo stale > "$TEMPLATE/stale-file"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$TEMPLATE/.version")" = "$VERSION" ]
    [ ! -e "$TEMPLATE/stale-file" ]
    [ ! -e "${TEMPLATE}.old" ]
    [ ! -e "${TEMPLATE}.new" ]
}

@test "a download that is not a runner leaves the existing template alone" {
    bash "$SCRIPT"
    echo "2.0.0" > "$TEMPLATE/.version"
    tar czf "$BATS_TEST_TMPDIR/runner.tar.gz" -C "$BATS_TEST_TMPDIR" fixture/bin/Runner.Listener
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"run.sh"* ]]
    [ "$(cat "$TEMPLATE/.version")" = "2.0.0" ]
    [ ! -e "${TEMPLATE}.new" ]
}

@test "a failed download leaves the existing template alone" {
    bash "$SCRIPT"
    echo "2.0.0" > "$TEMPLATE/.version"
    printf '#!/usr/bin/env bash\nexit 22\n' > "$STUB_BIN/curl"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [ "$(cat "$TEMPLATE/.version")" = "2.0.0" ]
}

@test "refuses a template directory that is not named like one" {
    JIT_TEMPLATE_DIR="$HOME/important" run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [[ "$output" == *"jit-runner-template"* ]]
}

@test "--check reports an out-of-date or missing template without writing" {
    run bash "$SCRIPT" --check
    [ "$status" -eq 1 ]
    [ ! -e "$TEMPLATE" ]
    bash "$SCRIPT"
    run bash "$SCRIPT" --check
    [ "$status" -eq 0 ]
}
