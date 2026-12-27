#!/usr/bin/env bash
# Refuse a machine profile that breaks the laptop rules from #287:
# no passwordless sudo, and no pull_request jobs.
# Usage: check-machine-profile.sh <profile.env>
set -euo pipefail

profile="${1:-}"
if [[ -z "$profile" || ! -r "$profile" ]]; then
  echo "check-machine-profile: profile not readable: ${profile:-<none>}" >&2
  exit 2
fi

sudo_setting=""
events_setting=""
while IFS='=' read -r key value; do
  case "$key" in
    MACHINE_SUDO) sudo_setting="$value" ;;
    MACHINE_EVENTS) events_setting="$value" ;;
  esac
done < "$profile"

if [[ "$sudo_setting" != "no" ]]; then
  echo "check-machine-profile: MACHINE_SUDO must be 'no' (got '${sudo_setting:-unset}'): sudo not allowed" >&2
  exit 1
fi

IFS=',' read -r -a event_list <<< "$events_setting"
for event in "${event_list[@]}"; do
  if [[ "$event" == "pull_request" ]]; then
    echo "check-machine-profile: MACHINE_EVENTS must not include pull_request" >&2
    exit 1
  fi
done

echo "check-machine-profile: ok"
