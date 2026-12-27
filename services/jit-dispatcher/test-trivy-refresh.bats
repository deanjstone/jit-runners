#!/usr/bin/env bats
# trivy-refresh.sh against a throwaway fake $HOME, with trivy and curl stubbed: nothing is downloaded
# and the box's own tool cache is never read.
# Run: bats services/jit-dispatcher/test-trivy-refresh.bats

REAL_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd -P)"

setup() {
    SCRIPT="$REAL_DIR/trivy-refresh.sh"
    export HOME="$BATS_TEST_TMPDIR/home"
    export JIT_TOOL_CACHE_DIR="$BATS_TEST_TMPDIR/tool-cache"
    export TRIVY_BIN_DIR="$BATS_TEST_TMPDIR/trivy-bin"
    export TRIVY_VERSION="9.9.9"
    export TRIVY_RETRY_SLEEP_SEC=0
    export TRIVY_MIN_FREE_MB=1
    STUB_BIN="$BATS_TEST_TMPDIR/stub-bin"
    CALLS="$BATS_TEST_TMPDIR/calls.log"
    ROOT="$JIT_TOOL_CACHE_DIR/trivy"
    GENERATIONS="$JIT_TOOL_CACHE_DIR/trivy.generations"
    mkdir -p "$HOME" "$STUB_BIN" "$TRIVY_BIN_DIR" "$JIT_TOOL_CACHE_DIR"
    : > "$CALLS"
    export PATH="$STUB_BIN:$PATH"
    export STUB_FAILS_LEFT="$BATS_TEST_TMPDIR/fails-left"
    echo 0 > "$STUB_FAILS_LEFT"

    # The trivy that is already installed at the right version. `image --download-db-only --cache-dir D`
    # writes D/db/trivy.db and D/db/metadata.json, as the real one does. STUB_FAILS_LEFT makes the first
    # N downloads fail; STUB_NO_DB makes one exit 0 with nothing written.
    cat > "$TRIVY_BIN_DIR/trivy" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == --version ]]; then echo "Version: \${STUB_VERSION:-9.9.9}"; exit 0; fi
echo "trivy \$*" >> "$CALLS"
cache=""
while [[ \$# -gt 0 ]]; do case "\$1" in --cache-dir) cache="\$2"; shift ;; esac; shift; done
left=\$(cat "$STUB_FAILS_LEFT")
if (( left > 0 )); then
    echo \$(( left - 1 )) > "$STUB_FAILS_LEFT"
    mkdir -p "\$cache/db"; echo partial > "\$cache/db/trivy.db"
    echo "FATAL failed to download vulnerability DB" >&2
    exit 1
fi
[[ -n "\${STUB_NO_DB:-}" ]] && exit 0
mkdir -p "\$cache/db"
echo "database" > "\$cache/db/trivy.db"
echo "{\"Version\":2,\"DownloadedAt\":\"\$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z)\"}" > "\$cache/db/metadata.json"
STUB
    chmod +x "$TRIVY_BIN_DIR/trivy"
}

generation_count() { find "$GENERATIONS" -mindepth 1 -maxdepth 1 | wc -l; }

# bats does not fail a test on `! command`, so say it with a function that returns 1.
refute_called() {
    if grep -q -- "$1" "$CALLS"; then
        echo "unexpected call: $1" >&2
        return 1
    fi
}

# A generation as an earlier run left it, downloaded $2 hours ago, and the symlink jobs read pointing at it.
seed_generation() {
    local name="$1" hours_ago="$2"
    mkdir -p "$GENERATIONS/$name/db"
    echo "old database" > "$GENERATIONS/$name/db/trivy.db"
    echo "{\"Version\":2,\"DownloadedAt\":\"$(date -u -d "$hours_ago hours ago" +%Y-%m-%dT%H:%M:%S.000000000Z)\"}" > "$GENERATIONS/$name/db/metadata.json"
    touch -d "$hours_ago hours ago" "$GENERATIONS/$name/db/metadata.json"
    ln -sfn "$GENERATIONS/$name" "$ROOT"
}

@test "a cold cache gets a database, and the cache directory jobs use points at it" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -L "$ROOT" ]
    [ -s "$ROOT/db/trivy.db" ]
    [ -s "$ROOT/db/metadata.json" ]
    [ "$(dirname "$(readlink "$ROOT")")" = "$GENERATIONS" ]
    grep -q -- 'image --download-db-only' "$CALLS"
}

@test "downloads into a directory of its own, never into the one jobs read" {
    seed_generation 20260101T000000Z 20
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c -- '--cache-dir' "$CALLS")" -eq 1 ]
    refute_called "--cache-dir $GENERATIONS/20260101T000000Z"
    [ "$(cat "$GENERATIONS/20260101T000000Z/db/trivy.db")" = "old database" ]
}

@test "a database younger than the maximum age is left alone" {
    seed_generation 20260101T000000Z 2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"fresh"* ]]
    refute_called 'download-db-only'
    [ "$(basename "$(readlink "$ROOT")")" = "20260101T000000Z" ]
}

@test "a stale database is replaced, and the previous one is kept for jobs still reading it" {
    seed_generation 20260101T000000Z 20
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(basename "$(readlink "$ROOT")")" != "20260101T000000Z" ]
    [ -d "$GENERATIONS/20260101T000000Z" ]
    [ "$(generation_count)" -eq 2 ]
}

@test "only the current and the previous generation are kept" {
    seed_generation 20260101T000000Z 60
    seed_generation 20260102T000000Z 40
    seed_generation 20260103T000000Z 20
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(generation_count)" -eq 2 ]
    [ ! -e "$GENERATIONS/20260101T000000Z" ]
    [ ! -e "$GENERATIONS/20260102T000000Z" ]
    [ -d "$GENERATIONS/20260103T000000Z" ]
}

@test "a directory in the generations folder that is not a generation is never removed" {
    seed_generation 20260101T000000Z 20
    mkdir -p "$GENERATIONS/keep-me"
    echo precious > "$GENERATIONS/keep-me/file"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$GENERATIONS/keep-me/file")" = "precious" ]
}

@test "a download that fails is retried, and the next attempt can succeed" {
    echo 2 > "$STUB_FAILS_LEFT"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(grep -c 'download-db-only' "$CALLS")" -eq 3 ]
    [ -s "$ROOT/db/trivy.db" ]
    [ "$(cat "$ROOT/db/trivy.db")" = "database" ]
}

@test "when every attempt fails it exits 1, leaves the working database in place and removes the partial download" {
    seed_generation 20260101T000000Z 20
    echo 99 > "$STUB_FAILS_LEFT"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"failed"* ]]
    [ "$(basename "$(readlink "$ROOT")")" = "20260101T000000Z" ]
    [ "$(generation_count)" -eq 1 ]
}

@test "a download that exits 0 but writes no database is a failure" {
    seed_generation 20260101T000000Z 20
    STUB_NO_DB=1 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ "$(basename "$(readlink "$ROOT")")" = "20260101T000000Z" ]
    [ "$(generation_count)" -eq 1 ]
}

@test "refuses to start a download the disk cannot hold (the 1.6 GB database filled it twice on 6 Nov)" {
    seed_generation 20260101T000000Z 20
    TRIVY_MIN_FREE_MB=999999999 run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"free"* ]]
    refute_called 'download-db-only'
}

@test "a second refresh while one is running exits 0 and downloads nothing" {
    exec 9> "$JIT_TOOL_CACHE_DIR/.trivy-refresh.lock"
    flock -n 9
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already running"* ]]
    refute_called 'download-db-only'
}

@test "an installed Trivy at the pinned version is not downloaded again" {
    printf '#!/usr/bin/env bash\necho "curl $*" >> "%s"\nexit 1\n' "$CALLS" > "$STUB_BIN/curl"
    chmod +x "$STUB_BIN/curl"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    refute_called '^curl'
}

@test "a missing or different Trivy is fetched, checked against the pinned checksum and installed" {
    rm "$TRIVY_BIN_DIR/trivy"
    fixture="$BATS_TEST_TMPDIR/release"
    mkdir -p "$fixture"
    cat > "$fixture/trivy" <<STUB
#!/usr/bin/env bash
if [[ "\$1" == --version ]]; then echo "Version: 9.9.9"; exit 0; fi
cache=""
while [[ \$# -gt 0 ]]; do case "\$1" in --cache-dir) cache="\$2"; shift ;; esac; shift; done
mkdir -p "\$cache/db"; echo database > "\$cache/db/trivy.db"
echo "{\"Version\":2,\"DownloadedAt\":\"\$(date -u +%Y-%m-%dT%H:%M:%S.000000000Z)\"}" > "\$cache/db/metadata.json"
STUB
    chmod +x "$fixture/trivy"
    tar czf "$BATS_TEST_TMPDIR/release.tar.gz" -C "$fixture" trivy
    cat > "$STUB_BIN/curl" <<STUB
#!/usr/bin/env bash
echo "curl \$*" >> "$CALLS"
out=""
while [[ \$# -gt 0 ]]; do case "\$1" in -o) out="\$2"; shift ;; esac; shift; done
cp "$BATS_TEST_TMPDIR/release.tar.gz" "\$out"
STUB
    chmod +x "$STUB_BIN/curl"
    TRIVY_SHA256="$(sha256sum "$BATS_TEST_TMPDIR/release.tar.gz" | cut -d' ' -f1)" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -x "$TRIVY_BIN_DIR/trivy" ]
    grep -q 'releases/download/v9.9.9/trivy_9.9.9_Linux-64bit.tar.gz' "$CALLS"
    [ -s "$ROOT/db/trivy.db" ]
}

@test "a Trivy download that does not match the pinned checksum is refused and not installed" {
    rm "$TRIVY_BIN_DIR/trivy"
    echo "not a tarball" > "$BATS_TEST_TMPDIR/release.tar.gz"
    cat > "$STUB_BIN/curl" <<STUB
#!/usr/bin/env bash
out=""
while [[ \$# -gt 0 ]]; do case "\$1" in -o) out="\$2"; shift ;; esac; shift; done
cp "$BATS_TEST_TMPDIR/release.tar.gz" "\$out"
STUB
    chmod +x "$STUB_BIN/curl"
    TRIVY_SHA256="0000000000000000000000000000000000000000000000000000000000000000" run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"checksum"* ]]
    [ ! -e "$TRIVY_BIN_DIR/trivy" ]
    [ ! -e "$ROOT" ]
}

@test "a cache directory that is a real directory is reported, not clobbered" {
    mkdir -p "$ROOT/db"
    echo mine > "$ROOT/db/trivy.db"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$ROOT"* ]]
    [ "$(cat "$ROOT/db/trivy.db")" = "mine" ]
}
