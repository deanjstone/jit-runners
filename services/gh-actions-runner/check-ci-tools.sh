#!/usr/bin/env bash
# Check that a runner job shell finds every tool CI relies on.
#
# A runner is a system service. Its job shells are not login shells, so they get the PATH the
# runner's .env sets (runner-env.sh) and nothing from a login shell. `sqlite3` lived only in
# ~/.local/bin until 18 Nov 2026: Bats tests that shelled out to it passed in an interactive shell
# and failed in CI. This looks each command in ci-tools.list up with that PATH and no other: the
# fnm alias bin, the system dirs and ~/.local/bin, in runner-env.sh's order (a test keeps the two
# in step). `bws` has no apt package and lives in ~/.local/bin; the job PATH carries that
# directory since an earlier issue.
#
# Read-only: it installs and changes nothing.
#
# Usage:
#   bash check-ci-tools.sh                run the check; exit 1 if a tool is missing, 2 on a bad list
#   bash check-ci-tools.sh --apt-packages print the list's apt packages, one per line
#   bash check-ci-tools.sh --print-path   print the PATH the check uses
#
# Tests only: CI_TOOLS_LIST replaces the list, CI_JOB_PATH replaces the PATH.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIST="${CI_TOOLS_LIST:-$HERE/ci-tools.list}"
JOB_PATH="${CI_JOB_PATH:-${HOME}/.local/share/fnm/aliases/default/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${HOME}/.local/bin}"

usage_error() {
  echo "ci-tools: $1" >&2
  exit 2
}

# `<command> <package>` for every non-comment line of the list.
entries() {
  [[ -f "$LIST" ]] || usage_error "no list at $LIST"
  awk '!/^[[:space:]]*(#|$)/ { print $1, ($2 == "" ? "-" : $2) }' "$LIST"
}

mode=check
case "${1:-}" in
  "") ;;
  --apt-packages) mode=apt ;;
  --print-path) echo "$JOB_PATH"; exit 0 ;;
  *) usage_error "usage: check-ci-tools.sh [--apt-packages | --print-path]" ;;
esac

list_entries="$(entries)"
[[ -n "$list_entries" ]] || usage_error "no tools in $LIST"

if [[ "$mode" == apt ]]; then
  awk '$2 != "-" { print $2 }' <<< "$list_entries"
  exit 0
fi

total=0
missing=()
while read -r tool package; do
  total=$((total + 1))
  # shellcheck disable=SC2016  # the $1 is for the inner bash
  if found="$(env -i PATH="$JOB_PATH" "$BASH" -c 'command -v -- "$1"' _ "$tool")"; then
    echo "  ✓ $tool → $found"
  else
    hint=""
    [[ "$package" == "-" ]] || hint="; apt package $package"
    echo "  ✗ $tool: not on the job PATH ($JOB_PATH)$hint"
    missing+=("$tool")
  fi
done <<< "$list_entries"

if [[ ${#missing[@]} -gt 0 ]]; then
  echo "ci-tools: ${#missing[@]} of $total tools missing: ${missing[*]}"
  exit 1
fi
echo "ci-tools: ok ($total tools)"
