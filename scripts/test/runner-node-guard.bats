#!/usr/bin/env bats
# Tests for scripts/runner-node-guard.sh against a throwaway fake $HOME that
# mimics ~/actions-runner*/externals*/node{20,24}/{bin,lib/node_modules/...}.
# Run: bats scripts/test/runner-node-guard.bats

SCRIPT="$BATS_TEST_DIRNAME/../runner-node-guard.sh"

# A node install as Node ships it: bin/ shims are symlinks into lib/node_modules.
make_node() {
    local node="$1"
    mkdir -p "$node/bin" "$node/lib/node_modules/npm/bin" "$node/lib/node_modules/npm/lib" \
        "$node/lib/node_modules/corepack/dist"
    printf '#!/bin/sh\n' > "$node/bin/node"
    printf '#!/usr/bin/env node\nrequire("../lib/cli.js")(process)\n' > "$node/lib/node_modules/npm/bin/npm-cli.js"
    printf '#!/usr/bin/env node\n// npx\n' > "$node/lib/node_modules/npm/bin/npx-cli.js"
    printf '#!/usr/bin/env node\n// corepack\n' > "$node/lib/node_modules/corepack/dist/corepack.js"
    ln -s ../lib/node_modules/npm/bin/npm-cli.js "$node/bin/npm"
    ln -s ../lib/node_modules/npm/bin/npx-cli.js "$node/bin/npx"
    ln -s ../lib/node_modules/corepack/dist/corepack.js "$node/bin/corepack"
}

# What a runner upgrade leaves behind: each shim a regular-file copy of its target.
flatten_node() {
    local node="$1" tool target
    for tool in npm npx corepack; do
        target="$(readlink -f "$node/bin/$tool")"
        rm "$node/bin/$tool"
        cp "$target" "$node/bin/$tool"
    done
}

make_runner() {
    local dir="$HOME_DIR/$1" version
    mkdir -p "$dir"
    for version in externals externals.2.337.0; do
        make_node "$dir/$version/node20"
        make_node "$dir/$version/node24"
    done
    printf 'LANG=en_GB.UTF-8\nPATH=%s:/usr/bin:/bin\n' "$ALIAS_BIN" > "$dir/.env"
}

run_guard() {
    RUNNER_HOME="$HOME_DIR" run bash "$SCRIPT" "$@"
}

snapshot() {
    (cd "$HOME_DIR" && find . \( -type l -printf '%p -> %l\n' \) -o \( -type f -printf '%p %s\n' \) | sort
     cat "$HOME_DIR"/actions-runner*/.env)
}

setup() {
    HOME_DIR="$(mktemp -d)"
    ALIAS_BIN="$HOME_DIR/.local/share/fnm/aliases/default/bin"
    make_runner actions-runner
    make_runner actions-runner-2
}

teardown() {
    rm -rf "$HOME_DIR"
}

@test "a correct machine passes --check and the repair leaves it untouched" {
    before="$(snapshot)"
    run_guard --check
    [ "$status" -eq 0 ]
    run_guard
    [ "$status" -eq 0 ]
    [[ "$output" == *"already correct"* ]]
    [ "$(snapshot)" == "$before" ]
}

@test "flattened shims are restored as symlinks into lib/node_modules" {
    flatten_node "$HOME_DIR/actions-runner/externals.2.337.0/node24"
    run_guard
    [ "$status" -eq 0 ]
    bin="$HOME_DIR/actions-runner/externals.2.337.0/node24/bin"
    [ -L "$bin/npm" ] && [ "$(readlink "$bin/npm")" == "../lib/node_modules/npm/bin/npm-cli.js" ]
    [ -L "$bin/npx" ] && [ "$(readlink "$bin/npx")" == "../lib/node_modules/npm/bin/npx-cli.js" ]
    [ -L "$bin/corepack" ] && [ "$(readlink "$bin/corepack")" == "../lib/node_modules/corepack/dist/corepack.js" ]
    [ -f "$bin/npm.flattened.bak" ]
    run_guard --check
    [ "$status" -eq 0 ]
}

@test "the unversioned externals/ directory is covered too" {
    flatten_node "$HOME_DIR/actions-runner-2/externals/node20"
    run_guard
    [ -L "$HOME_DIR/actions-runner-2/externals/node20/bin/npm" ]
}

@test "--check reports drift, exits non-zero, and changes nothing" {
    flatten_node "$HOME_DIR/actions-runner/externals/node24"
    printf 'LANG=en_GB.UTF-8\n' > "$HOME_DIR/actions-runner-2/.env"
    before="$(snapshot)"
    run_guard --check
    [ "$status" -ne 0 ]
    [[ "$output" == *"actions-runner/externals/node24/bin/npm"* ]]
    [[ "$output" == *"actions-runner-2/.env"* ]]
    [ "$(snapshot)" == "$before" ]
}

@test "a symlink pointing at the wrong target is corrected" {
    bin="$HOME_DIR/actions-runner/externals/node24/bin"
    ln -sfn ../lib/cli.js "$bin/npm"
    run_guard --check
    [ "$status" -ne 0 ]
    run_guard
    [ "$(readlink "$bin/npm")" == "../lib/node_modules/npm/bin/npm-cli.js" ]
}

@test "a node without corepack (Node 25+) is not drift" {
    node="$HOME_DIR/actions-runner/externals/node24"
    rm -rf "$node/lib/node_modules/corepack" "$node/bin/corepack"
    run_guard --check
    [ "$status" -eq 0 ]
}

@test "a flattened shim whose target is missing is reported, not replaced with a dangling link" {
    node="$HOME_DIR/actions-runner/externals/node24"
    flatten_node "$node"
    rm -rf "$node/lib/node_modules/npm"
    run_guard
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot repair"* ]]
    [ -f "$node/bin/npm" ] && [ ! -L "$node/bin/npm" ]
}

@test "a new runner directory is discovered automatically" {
    make_runner actions-runner-new
    flatten_node "$HOME_DIR/actions-runner-new/externals/node24"
    printf 'LANG=en_GB.UTF-8\n' > "$HOME_DIR/actions-runner-new/.env"
    run_guard --check
    [ "$status" -ne 0 ]
    [[ "$output" == *"actions-runner-new"* ]]
    run_guard
    [ -L "$HOME_DIR/actions-runner-new/externals/node24/bin/npm" ]
    grep -q "^PATH=$ALIAS_BIN:" "$HOME_DIR/actions-runner-new/.env"
}

@test ".env without PATH gets the fnm default-alias PATH line, once" {
    env="$HOME_DIR/actions-runner-2/.env"
    printf 'LANG=en_GB.UTF-8\nGIT_CONFIG_GLOBAL=/x\n' > "$env"
    run_guard
    [ "$status" -eq 0 ]
    [[ "$output" == *"restart"* ]]
    run_guard
    [ "$(grep -c '^PATH=' "$env")" -eq 1 ]
    [ "$(grep -o "$ALIAS_BIN" "$env" | wc -l)" -eq 1 ]
    grep -q '^LANG=en_GB.UTF-8$' "$env"
    grep -q '^GIT_CONFIG_GLOBAL=/x$' "$env"
    grep -q ':/usr/bin:' "$env"
    run_guard --check
    [ "$status" -eq 0 ]
}

@test "an existing PATH without the alias gets it prepended, keeping the rest" {
    env="$HOME_DIR/actions-runner-2/.env"
    printf 'PATH=/opt/tool/bin:/usr/bin\nLANG=en_GB.UTF-8\n' > "$env"
    run_guard
    [ "$(grep '^PATH=' "$env")" == "PATH=$ALIAS_BIN:/opt/tool/bin:/usr/bin" ]
    grep -q '^LANG=en_GB.UTF-8$' "$env"
}

@test "a missing .env is created with the PATH line" {
    rm "$HOME_DIR/actions-runner-2/.env"
    run_guard
    grep -q "^PATH=$ALIAS_BIN:" "$HOME_DIR/actions-runner-2/.env"
}

@test "no runner directories is an error" {
    rm -rf "$HOME_DIR"/actions-runner*
    run_guard --check
    [ "$status" -ne 0 ]
}

# The JIT dispatcher copies ~/.local/share/jit-runner-template for every job (services/jit-dispatcher),
# so a flattened shim there would break pnpm in every job and no actions-runner* glob would see it.
@test "also repairs the JIT runner template's flattened shims" {
    template="$HOME_DIR/.local/share/jit-runner-template"
    make_node "$template/externals/node20"
    printf 'PATH=%s:/usr/bin:/bin\n' "$ALIAS_BIN" > "$template/.env"
    flatten_node "$template/externals/node20"
    run_guard
    [ "$status" -eq 0 ]
    [ -L "$template/externals/node20/bin/npm" ]
}

@test "--check reports drift in the JIT runner template" {
    template="$HOME_DIR/.local/share/jit-runner-template"
    make_node "$template/externals/node20"
    printf 'PATH=%s:/usr/bin:/bin\n' "$ALIAS_BIN" > "$template/.env"
    flatten_node "$template/externals/node20"
    run_guard --check
    [ "$status" -eq 1 ]
    [[ "$output" == *"jit-runner-template"* ]]
}

@test "a box whose only runner install is the JIT template is not 'no runner directories'" {
    rm -rf "$HOME_DIR"/actions-runner*
    template="$HOME_DIR/.local/share/jit-runner-template"
    make_node "$template/externals/node20"
    printf 'PATH=%s:/usr/bin:/bin\n' "$ALIAS_BIN" > "$template/.env"
    run_guard
    [ "$status" -eq 0 ]
}
