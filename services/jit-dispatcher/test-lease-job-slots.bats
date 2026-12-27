#!/usr/bin/env bats
# lease-job-slots.sh against a throwaway fake $HOME and a fixture loop-state db: the box's own loop-state
# db and job-slots file are never touched.
# Run: bats services/jit-dispatcher/test-lease-job-slots.bats

REAL_DIR="$(cd "$BATS_TEST_DIRNAME" && pwd -P)"

setup() {
    command -v sqlite3 > /dev/null || skip "sqlite3 needed"
    SCRIPT="$REAL_DIR/lease-job-slots.sh"
    export HOME="$BATS_TEST_TMPDIR/home"
    export JOB_SLOTS_FILE="$BATS_TEST_TMPDIR/config/job-slots"
    export LOOP_STATE_DB="$BATS_TEST_TMPDIR/loop.db"
    STUB_BIN="$BATS_TEST_TMPDIR/stub-bin"
    mkdir -p "$HOME" "$STUB_BIN" "$(dirname "$JOB_SLOTS_FILE")"
    export PATH="$STUB_BIN:$PATH"
}

# loop-state's leases table as schema version 14 has it (apps/loop-state-mcp/src/store.ts).
make_db() {
    sqlite3 "$LOOP_STATE_DB" <<'SQL'
CREATE TABLE leases (
    role      TEXT PRIMARY KEY CHECK (role IN ('afk', 'direction')),
    thread_id TEXT NOT NULL,
    moved_at  INTEGER NOT NULL
  , primary_thread_id TEXT, primary_host TEXT CHECK (primary_host IN ('wsl2', 'homelab')));
SQL
}

# lease <role> <holder> <primary thread> <primary host>: a primary host of "-" is NULL, a primary thread of
# "-" is NULL.
lease() {
    local role="$1" holder="$2" primary="$3" host="$4"
    [[ "$primary" == "-" ]] && primary="NULL" || primary="'$primary'"
    [[ "$host" == "-" ]] && host="NULL" || host="'$host'"
    sqlite3 "$LOOP_STATE_DB" "INSERT INTO leases (role, thread_id, moved_at, primary_thread_id, primary_host) VALUES ('$role', '$holder', 1, $primary, $host);"
}

# Both leases held by the WSL2 primary, the way the owner runs the loops.
wsl2_holds_both() {
    make_db
    lease direction wsl-thread wsl-thread wsl2
    lease afk wsl-thread wsl-thread wsl2
}

slots() { tr -dc '0-9' < "$JOB_SLOTS_FILE"; }

@test "both leases held by their WSL2 primary: 2 slots" {
    wsl2_holds_both
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 2 ]
}

@test "two different WSL2 threads, one per role: 2 slots" {
    make_db
    lease direction wsl-direction wsl-direction wsl2
    lease afk wsl-afk wsl-afk wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 2 ]
}

@test "the direction lease failed over to the homelab: 1 slot" {
    echo 2 > "$JOB_SLOTS_FILE"
    make_db
    lease direction homelab-thread wsl-thread wsl2
    lease afk wsl-thread wsl-thread wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "the afk lease failed over to the homelab: 1 slot" {
    echo 2 > "$JOB_SLOTS_FILE"
    make_db
    lease direction wsl-thread wsl-thread wsl2
    lease afk homelab-thread wsl-thread wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "both leases failed over to the homelab: 1 slot" {
    echo 2 > "$JOB_SLOTS_FILE"
    make_db
    lease direction homelab-thread wsl-thread wsl2
    lease afk homelab-thread wsl-thread wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "the homelab thread is the primary of both leases (today's state): 1 slot" {
    echo 2 > "$JOB_SLOTS_FILE"
    make_db
    lease direction homelab-thread homelab-thread homelab
    lease afk homelab-thread homelab-thread homelab
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "one lease primary on the homelab, the other on WSL2: 1 slot" {
    make_db
    lease direction wsl-thread wsl-thread wsl2
    lease afk homelab-thread homelab-thread homelab
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "a lease whose primary host was never recorded is not known to be WSL2: 1 slot" {
    make_db
    lease direction wsl-thread wsl-thread -
    lease afk wsl-thread wsl-thread wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "a lease with no primary thread recorded: 1 slot" {
    make_db
    lease direction wsl-thread - wsl2
    lease afk wsl-thread wsl-thread wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "the afk lease missing: 1 slot, and it says which" {
    echo 2 > "$JOB_SLOTS_FILE"
    make_db
    lease direction wsl-thread wsl-thread wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
    [[ "$output" == *"afk"* ]]
}

@test "the direction lease missing: 1 slot" {
    echo 2 > "$JOB_SLOTS_FILE"
    make_db
    lease afk wsl-thread wsl-thread wsl2
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "no leases at all: 1 slot" {
    echo 2 > "$JOB_SLOTS_FILE"
    make_db
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "a db that does not exist writes 1, over a 2 that was there, and says why" {
    echo 2 > "$JOB_SLOTS_FILE"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
    [[ "$output" == *"could not read the leases"* ]]
    [ ! -e "$LOOP_STATE_DB" ]
}

@test "a file that is not a database writes 1" {
    echo 2 > "$JOB_SLOTS_FILE"
    echo "this is not sqlite" > "$LOOP_STATE_DB"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "a db without the leases table, or without the primary columns, writes 1" {
    echo 2 > "$JOB_SLOTS_FILE"
    sqlite3 "$LOOP_STATE_DB" "CREATE TABLE slots (issue TEXT);"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
    rm -f "$LOOP_STATE_DB"
    sqlite3 "$LOOP_STATE_DB" "CREATE TABLE leases (role TEXT PRIMARY KEY, thread_id TEXT NOT NULL, moved_at INTEGER NOT NULL); INSERT INTO leases VALUES ('afk','t',1),('direction','t',1);"
    echo 2 > "$JOB_SLOTS_FILE"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "sqlite3 missing writes 1" {
    echo 2 > "$JOB_SLOTS_FILE"
    wsl2_holds_both
    SQLITE3_BIN="$BATS_TEST_TMPDIR/no-such-sqlite3" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "a sqlite3 that hangs is cut off and counts as an error" {
    echo 2 > "$JOB_SLOTS_FILE"
    wsl2_holds_both
    cat > "$STUB_BIN/sqlite3" <<'STUB'
#!/usr/bin/env bash
sleep 30
STUB
    chmod +x "$STUB_BIN/sqlite3"
    LEASE_READ_TIMEOUT_SEC=1 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 1 ]
}

@test "the leases are read read-only: the db is opened with -readonly and is byte-for-byte unchanged" {
    wsl2_holds_both
    cat > "$STUB_BIN/sqlite3" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$BATS_TEST_TMPDIR/sqlite3.args"
exec "$(command -v sqlite3)" "\$@"
STUB
    chmod +x "$STUB_BIN/sqlite3"
    before="$(sha256sum < "$LOOP_STATE_DB")"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 2 ]
    grep -q -- '-readonly' "$BATS_TEST_TMPDIR/sqlite3.args"
    if grep -Eiq 'insert|update|delete|drop|alter|create' "$BATS_TEST_TMPDIR/sqlite3.args"; then false; fi
    [ "$(sha256sum < "$LOOP_STATE_DB")" = "$before" ]
}

@test "the loop-state tools are never called: no network client is run" {
    wsl2_holds_both
    for tool in curl wget nc; do
        printf '#!/usr/bin/env bash\necho "%s called" >> "%s/called"\nexit 1\n' "$tool" "$BATS_TEST_TMPDIR" > "$STUB_BIN/$tool"
        chmod +x "$STUB_BIN/$tool"
    done
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/called" ]
}

@test "a missing job-slots file is created, and so is its directory" {
    rm -rf "$(dirname "$JOB_SLOTS_FILE")"
    wsl2_holds_both
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 2 ]
}

@test "the file holds the number and a newline, which job-slot.sh and the dispatcher both read" {
    wsl2_holds_both
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(cat "$JOB_SLOTS_FILE")" = 2 ]
    [ "$(wc -c < "$JOB_SLOTS_FILE")" -eq 2 ]
}

@test "an unchanged value writes nothing: the file is not replaced and the output says so" {
    wsl2_holds_both
    echo 2 > "$JOB_SLOTS_FILE"
    inode_before=$(stat -c %i "$JOB_SLOTS_FILE")
    touch -d '2026-01-01 00:00:00' "$JOB_SLOTS_FILE"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(stat -c %i "$JOB_SLOTS_FILE")" = "$inode_before" ]
    [ "$(stat -c %Y "$JOB_SLOTS_FILE")" = "$(date -d '2026-01-01 00:00:00' +%s)" ]
    [[ "$output" != *"->"* ]]
}

@test "a file that holds the right number in another shape is not rewritten" {
    make_db
    lease direction homelab-thread homelab-thread homelab
    lease afk homelab-thread homelab-thread homelab
    printf '1' > "$JOB_SLOTS_FILE"
    touch -d '2026-01-01 00:00:00' "$JOB_SLOTS_FILE"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(stat -c %Y "$JOB_SLOTS_FILE")" = "$(date -d '2026-01-01 00:00:00' +%s)" ]
}

@test "a change is logged with the old and new value and the reason" {
    echo 1 > "$JOB_SLOTS_FILE"
    wsl2_holds_both
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 -> 2"* ]]
    [[ "$output" == *"WSL2"* ]]
    sqlite3 "$LOOP_STATE_DB" "UPDATE leases SET thread_id = 'homelab-thread' WHERE role = 'afk';"
    run bash "$SCRIPT"
    [[ "$output" == *"2 -> 1"* ]]
    [[ "$output" == *"afk"* ]]
}

@test "the write is atomic: a temp file in the same directory, renamed over the target, none left behind" {
    wsl2_holds_both
    # Records the file the rename starts from.
    cat > "$STUB_BIN/mv" <<STUB
#!/usr/bin/env bash
echo "mv \$*" >> "$BATS_TEST_TMPDIR/mv.log"
exec /usr/bin/mv "\$@"
STUB
    chmod +x "$STUB_BIN/mv"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "$(dirname "$JOB_SLOTS_FILE")/" "$BATS_TEST_TMPDIR/mv.log"
    grep -q -- "$JOB_SLOTS_FILE\$" "$BATS_TEST_TMPDIR/mv.log"
    [ "$(find "$(dirname "$JOB_SLOTS_FILE")" -type f | wc -l)" -eq 1 ]
}

@test "a failed write leaves the old value in place and fails the run" {
    [ "$(id -u)" -eq 0 ] && skip "root writes into a read-only directory"
    echo 1 > "$JOB_SLOTS_FILE"
    wsl2_holds_both
    chmod 500 "$(dirname "$JOB_SLOTS_FILE")"
    run bash "$SCRIPT"
    chmod 700 "$(dirname "$JOB_SLOTS_FILE")"
    [ "$status" -ne 0 ]
    [ "$(slots)" = 1 ]
}

@test "the slot counts can be set in the environment" {
    wsl2_holds_both
    JOB_SLOTS_WSL2_LEASES=3 JOB_SLOTS_OTHERWISE=1 run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(slots)" = 3 ]
}

@test "a slot count that is not a positive integer is refused before anything is written" {
    echo 2 > "$JOB_SLOTS_FILE"
    wsl2_holds_both
    JOB_SLOTS_WSL2_LEASES=lots run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [ "$(slots)" = 2 ]
}
