#!/usr/bin/env bats
# scripts/systemd-user-reload.sh against a stubbed systemctl.
# A linked unit changes content on a pull with its link already correct, so the installers
# cannot tell a changed unit from the NeedDaemonReload flag systemd keeps for it.
# Run: bats scripts/test/systemd-user-reload.bats

HELPER="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)/systemd-user-reload.sh"

setup() {
    STUB_BIN="$BATS_TEST_TMPDIR/stub-bin"
    CALLS="$BATS_TEST_TMPDIR/calls.log"
    STALE="$BATS_TEST_TMPDIR/stale"
    mkdir -p "$STUB_BIN"
    touch "$CALLS" "$STALE" "$BATS_TEST_TMPDIR/active"
    cat > "$STUB_BIN/systemctl" <<STUB
#!/usr/bin/env bash
echo "systemctl \$*" >> "$CALLS"
[[ "\$1" == --user ]] || { echo "stub: system scope called" >&2; exit 99; }
shift
verb="\$1"; shift
case "\$verb" in
    show) if grep -qx "\${@: -1}" "$STALE"; then echo yes; else echo no; fi ;;
    is-active) grep -qx "\${@: -1}" "$BATS_TEST_TMPDIR/active" ;;
    *) exit 0 ;;
esac
STUB
    chmod +x "$STUB_BIN/systemctl"
    export PATH="$STUB_BIN:$PATH"
}

@test "stale_user_units lists only the units systemd says need a reload" {
    printf 'b.timer\nc.service\n' > "$STALE"
    run bash -c 'source "$1"; stale_user_units a.service b.timer c.service' _ "$HELPER"
    [ "$status" -eq 0 ]
    [ "$output" = $'b.timer\nc.service' ]
}

@test "stale_user_units asks about the NeedDaemonReload property of the user manager" {
    run bash -c 'source "$1"; stale_user_units a.service' _ "$HELPER"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user show -p NeedDaemonReload --value a.service' "$CALLS"
}

@test "reload_user_units reloads when a unit is stale, even with every link unchanged" {
    echo a.timer > "$STALE"
    run bash -c 'source "$1"; reload_user_units 0 a.service a.timer' _ "$HELPER"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
}

@test "reload_user_units reloads when a link was rewritten, with nothing stale" {
    run bash -c 'source "$1"; reload_user_units 1 a.service a.timer' _ "$HELPER"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user daemon-reload' "$CALLS"
}

@test "reload_user_units does nothing, and returns 1, when nothing changed" {
    run bash -c 'source "$1"; reload_user_units 0 a.service a.timer' _ "$HELPER"
    [ "$status" -eq 1 ]
    ! grep -q 'daemon-reload' "$CALLS"
}

@test "unit_is_stale is true for a unit reload_user_units found stale, and false for the rest" {
    echo a.timer > "$STALE"
    run bash -c 'source "$1"; reload_user_units 0 a.service a.timer; unit_is_stale a.timer && ! unit_is_stale a.service' _ "$HELPER"
    [ "$status" -eq 0 ]
}

@test "unit_is_stale is false before any reload_user_units call" {
    run bash -c 'source "$1"; ! unit_is_stale a.timer' _ "$HELPER"
    [ "$status" -eq 0 ]
}

@test "the helper works under set -euo pipefail with nothing stale" {
    run bash -c 'set -euo pipefail; source "$1"; reload_user_units 0 a.service || true; unit_is_stale a.timer || true' _ "$HELPER"
    [ "$status" -eq 0 ]
}

# The installers that copy their units: a cp always bumps the mtime, so a copy is
# made only when the content differs, and only a timer whose own file changed is restarted.

@test "copy_user_unit copies a unit that is not installed yet and records it" {
    mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    echo 'OnCalendar=daily' > "$BATS_TEST_TMPDIR/src/a.timer"
    run bash -c 'source "$1"; copy_user_unit "$2/a.timer" "$3"; unit_was_copied a.timer' _ "$HELPER" "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    [ "$status" -eq 0 ]
    cmp "$BATS_TEST_TMPDIR/src/a.timer" "$BATS_TEST_TMPDIR/dest/a.timer"
}

@test "copy_user_unit overwrites a unit whose content changed and records it" {
    mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    echo 'OnCalendar=daily' > "$BATS_TEST_TMPDIR/dest/a.timer"
    echo 'OnCalendar=hourly' > "$BATS_TEST_TMPDIR/src/a.timer"
    run bash -c 'source "$1"; copy_user_unit "$2/a.timer" "$3"; unit_was_copied a.timer' _ "$HELPER" "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    [ "$status" -eq 0 ]
    cmp "$BATS_TEST_TMPDIR/src/a.timer" "$BATS_TEST_TMPDIR/dest/a.timer"
}

@test "copy_user_unit leaves an identical unit alone: same file, no record" {
    mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    echo 'OnCalendar=daily' > "$BATS_TEST_TMPDIR/src/a.timer"
    cp -p "$BATS_TEST_TMPDIR/src/a.timer" "$BATS_TEST_TMPDIR/dest/a.timer"
    touch -d '2020-06-15 12:00' "$BATS_TEST_TMPDIR/dest/a.timer"
    run bash -c 'source "$1"; copy_user_unit "$2/a.timer" "$3"; ! unit_was_copied a.timer' _ "$HELPER" "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    [ "$status" -eq 0 ]
    [ "$(date -u -r "$BATS_TEST_TMPDIR/dest/a.timer" +%Y)" = 2020 ]
}

@test "copy_user_unit returns 0 for an identical unit, so set -e callers survive" {
    mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    echo x > "$BATS_TEST_TMPDIR/src/a.timer"
    cp "$BATS_TEST_TMPDIR/src/a.timer" "$BATS_TEST_TMPDIR/dest/"
    run bash -c 'set -euo pipefail; source "$1"; copy_user_unit "$2/a.timer" "$3"; echo survived' _ "$HELPER" "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    [ "$status" -eq 0 ]
    [ "$output" = survived ]
}

@test "restart_copied_timer restarts a running timer whose file was copied" {
    echo a.timer > "$BATS_TEST_TMPDIR/active"
    mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    echo new > "$BATS_TEST_TMPDIR/src/a.timer"
    run bash -c 'source "$1"; copy_user_unit "$2/a.timer" "$3"; restart_copied_timer a.timer' _ "$HELPER" "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    [ "$status" -eq 0 ]
    grep -qx 'systemctl --user restart a.timer' "$CALLS"
}

@test "restart_copied_timer leaves a stopped timer stopped: a restart would start it" {
    mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    echo new > "$BATS_TEST_TMPDIR/src/a.timer"
    run bash -c 'source "$1"; copy_user_unit "$2/a.timer" "$3"; restart_copied_timer a.timer' _ "$HELPER" "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    [ "$status" -eq 1 ]
    ! grep -q 'restart' "$CALLS"
}

@test "restart_copied_timer leaves a running timer whose file was not copied" {
    echo a.timer > "$BATS_TEST_TMPDIR/active"
    run bash -c 'source "$1"; restart_copied_timer a.timer' _ "$HELPER"
    [ "$status" -eq 1 ]
    ! grep -q 'restart' "$CALLS"
}

@test "a copied service restarts no timer" {
    printf 'a.timer\n' > "$BATS_TEST_TMPDIR/active"
    mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    echo new > "$BATS_TEST_TMPDIR/src/a.service"
    run bash -c 'source "$1"; copy_user_unit "$2/a.service" "$3"; restart_copied_timer a.timer' _ "$HELPER" "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/dest"
    [ "$status" -eq 1 ]
    ! grep -q 'restart' "$CALLS"
}
