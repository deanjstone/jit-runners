#!/usr/bin/env bash
# Runs one test command and fails when it executed zero tests. `node --test`
# with no matching files exits 0 and prints `tests 0`, and an empty or mis-globbed suite
# would then pass silently. This keeps the command's own exit status and adds the count check.
#
# Usage: scripts/test-nonempty.sh '<command string>'
#   The command runs under bash -c, the same way scripts/check.sh runs a suite.
set -uo pipefail

if [[ $# -ne 1 ]]; then
  echo "test-nonempty: usage: $0 '<command string>'" >&2
  exit 2
fi

output_file=$(mktemp)
trap 'rm -f "$output_file"' EXIT

bash -c "$1" 2>&1 | tee "$output_file"
command_status=${PIPESTATUS[0]}

# Strip colour codes, then look for a zero count: node's `tests 0` (spec `ℹ tests 0` or TAP
# `# tests 0`) or a TAP plan of `1..0`.
plain=$(sed 's/\x1b\[[0-9;]*m//g' "$output_file")
if grep -qE '(^|[[:space:]#ℹ])tests 0[[:space:]]*$' <<< "$plain" \
  || grep -qE '^1\.\.0[[:space:]]*$' <<< "$plain"; then
  echo "test-nonempty: the run reported zero tests, so it fails: an empty or mis-globbed suite" >&2
  echo "test-nonempty: command: $1" >&2
  exit 1
fi

exit "$command_status"
