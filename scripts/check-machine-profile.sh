#!/usr/bin/env bash
# Refuse a machine profile that breaks the rules from #287:
# no pull_request jobs on any machine, and no passwordless sudo on the laptop.
# MACHINE_KIND defaults to laptop (the strict rules). homelab may keep sudo
# for its dispatcher; no other kind is accepted.
# Usage: check-machine-profile.sh <profile.env>
set -euo pipefail

profile="${1:-}"
if [[ -z "$profile" || ! -r "$profile" ]]; then
  echo "check-machine-profile: profile not readable: ${profile:-<none>}" >&2
  exit 2
fi

kind_setting="laptop"
sudo_setting=""
events_setting=""
while IFS='=' read -r key value; do
  case "$key" in
    MACHINE_KIND) kind_setting="$value" ;;
    MACHINE_SUDO) sudo_setting="$value" ;;
    MACHINE_EVENTS) events_setting="$value" ;;
  esac
done < "$profile"

case "$kind_setting" in
  laptop)
    if [[ "$sudo_setting" != "no" ]]; then
      echo "check-machine-profile: MACHINE_SUDO must be 'no' on a laptop (got '${sudo_setting:-unset}'): sudo not allowed" >&2
      exit 1
    fi
    ;;
  homelab)
    if [[ "$sudo_setting" != "yes" && "$sudo_setting" != "no" ]]; then
      echo "check-machine-profile: MACHINE_SUDO must be 'yes' or 'no' (got '${sudo_setting:-unset}')" >&2
      exit 1
    fi
    ;;
  *)
    echo "check-machine-profile: MACHINE_KIND must be 'laptop' or 'homelab' (got '${kind_setting}')" >&2
    exit 1
    ;;
esac

IFS=',' read -r -a event_list <<< "$events_setting"
for event in "${event_list[@]}"; do
  if [[ "$event" == "pull_request" ]]; then
    echo "check-machine-profile: MACHINE_EVENTS must not include pull_request" >&2
    exit 1
  fi
done

echo "check-machine-profile: ok"
