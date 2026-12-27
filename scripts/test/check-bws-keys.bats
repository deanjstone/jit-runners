#!/usr/bin/env bats
# scripts/check-bws-keys.sh against a fixture services tree and a stubbed bws. On 26 Nov 2026 a rename of
# the BWS keys the jit-dispatcher reads landed with no copy of the keys, and the dispatcher stayed down for 2.5 hours.
# Run: bats scripts/test/check-bws-keys.bats

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
SCRIPT="$REPO_ROOT/scripts/check-bws-keys.sh"

setup() {
    export HOME="$BATS_TEST_TMPDIR/home"
    ROOT="$BATS_TEST_TMPDIR/repo"
    STUB_BIN="$BATS_TEST_TMPDIR/stub-bin"
    BWS_CALLS="$BATS_TEST_TMPDIR/bws.calls"
    mkdir -p "$HOME" "$STUB_BIN" "$ROOT/services/alpha" "$ROOT/services/beta" "$ROOT/services/plain"
    echo "BWS_ACCESS_TOKEN=machine-token" > "$HOME/.bws_token"
    export CHECK_BWS_ROOT="$ROOT"
    : > "$BWS_CALLS"

    cat > "$ROOT/services/alpha/.env.example" <<'EOF'
# BWS secret HOMELAB_ALPHA_TOKEN: the token
TOKEN=

# BWS secret HOMELAB_ALPHA_CERT (optional): a certificate, used only when set
#CERT=

# BWS secret HOMELAB_ALPHA_SECOND: a second required key
SECOND=
PORT=8080
EOF
    cat > "$ROOT/services/beta/.env.example" <<'EOF'
# BWS secret HOMELAB_BETA_KEY: the key
KEY=
EOF
    printf 'PORT=1\n' > "$ROOT/services/plain/.env.example"

    cat > "$STUB_BIN/bws" <<STUB
#!/usr/bin/env bash
echo "bws \$*" >> "$BWS_CALLS"
[ -n "\${BWS_ACCESS_TOKEN:-}" ] || exit 9
[ -z "\${BWS_FAIL:-}" ] || { echo "token machine-token rejected" >&2; exit 1; }
printf '%s' "\${BWS_LISTING:-[]}"
STUB
    chmod +x "$STUB_BIN/bws"
    export PATH="$STUB_BIN:$PATH"
}

listing() {
    local first=1 key
    printf '['
    for key in "$@"; do
        (( first )) || printf ','
        first=0
        printf '{"key":"%s","value":"s3cret-%s"}' "$key" "$key"
    done
    printf ']'
}

@test "passes when every required key a service declares is in BWS" {
    BWS_LISTING="$(listing HOMELAB_ALPHA_TOKEN HOMELAB_ALPHA_SECOND)" run bash "$SCRIPT" --service alpha
    [ "$status" -eq 0 ]
    [[ "$output" == *"alpha"* ]]
}

@test "names every missing required key at once, not only the first" {
    BWS_LISTING="$(listing HOMELAB_OTHER)" run bash "$SCRIPT" --service alpha
    [ "$status" -eq 1 ]
    [[ "$output" == *"HOMELAB_ALPHA_TOKEN"* ]]
    [[ "$output" == *"HOMELAB_ALPHA_SECOND"* ]]
}

@test "a missing optional key is not a failure" {
    BWS_LISTING="$(listing HOMELAB_ALPHA_TOKEN HOMELAB_ALPHA_SECOND)" run bash "$SCRIPT" --service alpha
    [ "$status" -eq 0 ]
    [[ "$output" != *"HOMELAB_ALPHA_CERT"* ]] || [[ "$output" == *"optional"* ]]
}

@test "--all checks every service's declarations and names the service that is missing a key" {
    BWS_LISTING="$(listing HOMELAB_ALPHA_TOKEN HOMELAB_ALPHA_SECOND)" run bash "$SCRIPT" --all
    [ "$status" -eq 1 ]
    [[ "$output" == *"HOMELAB_BETA_KEY"* ]]
    [[ "$output" == *"beta"* ]]
}

@test "a service that declares no BWS key passes without calling bws" {
    run bash "$SCRIPT" --service plain
    [ "$status" -eq 0 ]
    [ ! -s "$BWS_CALLS" ]
}

@test "an unknown service is a usage error" {
    run bash "$SCRIPT" --service nope
    [ "$status" -eq 2 ]
}

@test "no arguments is a usage error" {
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
}

@test "a bws failure fails the check and never prints the token" {
    BWS_FAIL=1 run bash "$SCRIPT" --service alpha
    [ "$status" -eq 1 ]
    [[ "$output" != *"machine-token"* ]]
}

@test "refuses to run without the Bitwarden token file" {
    rm "$HOME/.bws_token"
    run bash "$SCRIPT" --service alpha
    [ "$status" -eq 1 ]
    [[ "$output" == *".bws_token"* ]]
}

@test "prints key names only, never a value" {
    BWS_LISTING="$(listing HOMELAB_ALPHA_TOKEN HOMELAB_ALPHA_SECOND HOMELAB_BETA_KEY)" run bash "$SCRIPT" --all
    [ "$status" -eq 0 ]
    [[ "$output" != *"s3cret"* ]]
}

@test "reads the list from bws secret list, read-only" {
    BWS_LISTING="$(listing HOMELAB_ALPHA_TOKEN HOMELAB_ALPHA_SECOND)" run bash "$SCRIPT" --service alpha
    [ "$(cat "$BWS_CALLS")" = "bws secret list -o json" ]
}

# The tree's own declarations: a key name the jit-dispatcher reads that no .env.example declares is the rename that
# shipped on 25 Nov 2026 with no key copy. The names the code defaults to must all be declared.
@test "every BWS key name the jit-dispatcher's code defaults to is declared in its .env.example" {
    declared="$(grep -oE '^# BWS secret HOMELAB_[A-Z0-9_]+' "$REPO_ROOT/services/jit-dispatcher/.env.example" | awk '{print $4}')"
    used="$( { grep -ohE '"HOMELAB_[A-Z0-9_]+"' "$REPO_ROOT/services/jit-dispatcher/src/settings.ts" | tr -d '"'; \
               grep -ohE ':-HOMELAB_[A-Z0-9_]+' "$REPO_ROOT/services/jit-dispatcher/install.sh" | sed 's/^:-//'; } | sort -u)"
    [ -n "$used" ]
    for key in $used; do
        grep -qx "$key" <<< "$declared" || { echo "undeclared: $key"; false; }
    done
}

@test "the jit-dispatcher marks the two keys it can run without as optional" {
    grep -qE '^# BWS secret HOMELAB_JIT_DISPATCHER_TOKEN:' "$REPO_ROOT/services/jit-dispatcher/.env.example"
    grep -qE '^# BWS secret HOMELAB_JIT_DISPATCHER_TOKEN_HL \(optional\):' "$REPO_ROOT/services/jit-dispatcher/.env.example"
    grep -qE '^# BWS secret HOMELAB_JIT_DISPATCHER_APP_KEY \(optional\):' "$REPO_ROOT/services/jit-dispatcher/.env.example"
}
