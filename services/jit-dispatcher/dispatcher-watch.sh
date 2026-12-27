#!/usr/bin/env bash
# Alert within minutes when the JIT-runner dispatcher is down. On 26 Nov 2026 from 17:18 AEDT
# jit-dispatcher.service crash-looped into the systemd start limit on a renamed BWS key and every job that needed a
# homelab runner stayed queued for about 2.5 hours: nothing alerted, and the owner found it by hand.
#
# dispatcher-watch.timer runs this every 5 minutes. A dispatcher is down when either:
#   - its unit is not `active` (failed, inactive, or activating/auto-restart in a crash loop), and still is on a
#     second look DISPATCHER_WATCH_RECHECK_SEC later (30 s), which lets a deploy's restart finish; or
#   - it is `active` but its heartbeat file (~/.cache/jit-dispatcher/heartbeat.json) has not been written for
#     10 minutes or does not exist: the process is up and no longer polling. It beats every poll, 15 s apart.
#
# A push goes out when the problem first appears, again every 6 hours while it lasts, and one "recovered" push when
# it clears. The push is the repo's one channel, brrr (as the other alerts do): the "failure" class, `time-sensitive`
# (a dead dispatcher stops every homelab CI and deploy job), never `critical`. It carries the last journal lines of
# the unit, which name a missing BWS key (never its value).
#
# State: DISPATCHER_WATCH_STATE holds "<problem 0|1> <epoch of the last push>". It is written only after a push is
# delivered, so a failed push is retried on the next run.
#
# Usage: dispatcher-watch.sh [--dry-run]    (prints the push, sends nothing, keeps no state)
#
# The DISPATCHER_WATCH_* variables exist for the bats fixture (services/jit-dispatcher/test-dispatcher-watch.bats).
set -uo pipefail
export LC_ALL=C

DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

UNIT="${DISPATCHER_WATCH_UNIT:-jit-dispatcher.service}"
HEARTBEAT="${DISPATCHER_WATCH_HEARTBEAT:-$HOME/.cache/jit-dispatcher/heartbeat.json}"
STATE_FILE="${DISPATCHER_WATCH_STATE:-$HOME/.argus/dispatcher-watch-state}"
ENV_FILE="${DISPATCHER_WATCH_ENV_FILE:-$HOME/.argus/brrr-webhook-secret.env}"
BRRR_URL="${DISPATCHER_WATCH_BRRR_URL:-https://api.brrr.now/v1/send}"
BRRR_THREAD_ID="dispatcher-watch"
NOW="${DISPATCHER_WATCH_NOW:-$(date +%s)}"
REPEAT_SECONDS="${DISPATCHER_WATCH_REPEAT_SECONDS:-21600}"
STALE_SECONDS="${DISPATCHER_WATCH_STALE_SEC:-600}"
RECHECK_SEC="${DISPATCHER_WATCH_RECHECK_SEC:-30}"

log() { echo "dispatcher-watch: $*" >&2; }

# Sets unit_active, unit_sub and unit_restarts from one `systemctl show`.
read_unit() {
  local line
  unit_active="unknown" unit_sub="unknown" unit_restarts="0"
  while IFS= read -r line; do
    case "$line" in
      ActiveState=*) unit_active="${line#ActiveState=}" ;;
      SubState=*) unit_sub="${line#SubState=}" ;;
      NRestarts=*) unit_restarts="${line#NRestarts=}" ;;
    esac
  done < <(systemctl show -p ActiveState -p SubState -p NRestarts "$UNIT" 2>/dev/null)
}

# Prints why the dispatcher is down, or nothing when it is up.
problem() {
  read_unit
  if [[ "$unit_active" != "active" ]]; then
    ((RECHECK_SEC > 0)) && sleep "$RECHECK_SEC"
    read_unit
  fi
  if [[ "$unit_active" != "active" ]]; then
    printf '%s is %s (%s), restarted %s times.' "$UNIT" "$unit_active" "$unit_sub" "$unit_restarts"
    return 0
  fi
  local mtime age
  if [[ ! -e "$HEARTBEAT" ]]; then
    printf '%s is active but not polling: no heartbeat file at %s.' "$UNIT" "$HEARTBEAT"
    return 0
  fi
  mtime="$(stat -c %Y "$HEARTBEAT" 2>/dev/null || echo 0)"
  age=$((NOW - mtime))
  if ((age > STALE_SECONDS)); then
    printf '%s is active but not polling: the last heartbeat was %s minutes ago.' "$UNIT" "$((age / 60))"
  fi
}

journal_tail() {
  command -v journalctl >/dev/null 2>&1 || return 0
  journalctl -u "$UNIT" -n 5 --no-pager -o cat 2>/dev/null | cut -c1-200
}

# send_brrr <message> <time-sensitive|passive>; returns non-zero if the push was not delivered.
send_brrr() {
  local msg="$1" level="$2" title="Homelab CI dispatcher down"
  local filter="failure" sound="warm_soft_error"
  if [[ "$level" == "passive" ]]; then
    filter="done"; sound="bubbly_success_ding"; title="Homelab CI dispatcher recovered"
  fi
  if "$DRY_RUN"; then
    echo "[dry-run] would send ($level): $msg"
    return 0
  fi
  if [[ ! -f "$ENV_FILE" ]]; then
    log "no brrr env file at $ENV_FILE, would have sent: $msg"
    return 0
  fi
  local secret payload
  secret="$(grep -E '^BRRR_WEBHOOK_SECRET=' "$ENV_FILE" | head -1 | cut -d= -f2-)"
  if [[ -z "$secret" ]]; then
    log "missing BRRR_WEBHOOK_SECRET in $ENV_FILE, no alert sent: $msg"
    return 0
  fi
  # The key must be interruption_level: brrr ignores unknown fields, so a misnamed key silently falls back to its default.
  payload="$(python3 -c 'import json,sys; print(json.dumps({"title": sys.argv[1], "message": sys.argv[2], "thread_id": sys.argv[3], "interruption_level": sys.argv[4], "filter_criteria": sys.argv[5], "sound": sys.argv[6]}))' \
    "$title" "$msg" "$BRRR_THREAD_ID" "$level" "$filter" "$sound")" || return 1
  if ! curl -sS --fail --max-time 10 -X POST "$BRRR_URL" \
    -H "Authorization: Bearer ${secret}" \
    -H "Content-Type: application/json" \
    -d "$payload" >/dev/null; then
    log "brrr send failed"
    return 1
  fi
}

read_state() {
  last_problem=0
  last_sent=0
  [[ -r "$STATE_FILE" ]] || return 0
  read -r last_problem last_sent <"$STATE_FILE" || true
  [[ "$last_problem" =~ ^[01]$ ]] || last_problem=0
  [[ "$last_sent" =~ ^[0-9]+$ ]] || last_sent=0
}

write_state() {
  "$DRY_RUN" && return 0
  mkdir -p "$(dirname "$STATE_FILE")" || return 1
  printf '%s %s\n' "$1" "$2" >"$STATE_FILE"
}

main() {
  local why tail_lines message last_problem last_sent
  why="$(problem)"
  read_state

  if [[ -z "$why" ]]; then
    if ((last_problem == 1)); then
      send_brrr "$UNIT is active and polling again." passive || return 1
      write_state 0 "$NOW"
    fi
    return 0
  fi

  if ((last_problem == 1 && NOW - last_sent < REPEAT_SECONDS)); then
    return 0
  fi
  message="$why Every homelab CI and deploy job is queued until it is back."
  tail_lines="$(journal_tail)"
  if [[ -n "$tail_lines" ]]; then
    message+=$'\n'"Last journal lines:"$'\n'"$tail_lines"
  fi
  send_brrr "$message" "time-sensitive" || return 1
  write_state 1 "$NOW"
}

main "$@"
