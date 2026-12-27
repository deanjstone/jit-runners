#!/usr/bin/env bats
# Guards the Actions runner release pinned in install.sh.
# GitHub announces a deprecation on live job annotations shortly before it stops running a
# runner version, so a stale pin is only noticed when jobs start warning. This suite fails
# once the pin is below the oldest release still supported, so the bump happens in a PR
# instead of during an outage.
# Run: bats services/gh-actions-runner/test-runner-version.bats

INSTALL="$BATS_TEST_DIRNAME/install.sh"

# Oldest runner release GitHub still runs. 2.337.0 stops on 25 December 2026 and 2.339.1 is
# the latest release. Raise this when GitHub announces the next
# deprecation, together with RUNNER_VERSION in install.sh.
MIN_SUPPORTED="2.339.1"

version_of_install() {
    sed -n 's/^RUNNER_VERSION="\(.*\)"/\1/p' "$INSTALL"
}

@test "install.sh pins a release GitHub still runs (at least $MIN_SUPPORTED)" {
    pinned="$(version_of_install)"
    [ -n "$pinned" ]
    lowest="$(printf '%s\n%s\n' "$MIN_SUPPORTED" "$pinned" | sort -V | head -n1)"
    [ "$lowest" = "$MIN_SUPPORTED" ] || {
        echo "install.sh pins actions-runner $pinned, below $MIN_SUPPORTED: GitHub no longer runs it" >&2
        return 1
    }
}

@test "install.sh defines RUNNER_VERSION once, as refresh-template.sh reads it" {
    run grep -c '^RUNNER_VERSION=' "$INSTALL"
    [ "$status" -eq 0 ]
    [ "$output" -eq 1 ]
}
