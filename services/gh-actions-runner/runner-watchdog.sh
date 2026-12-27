#!/usr/bin/env bash
# Detect and clear a wedged GitHub Actions runner listener.
#
# A runner can stop polling for work while still reporting status=online to
# GitHub. Jobs then queue indefinitely: nothing fails, nothing turns red, and a
# PR simply never finishes CI. GitHub holds a stale session for a job the
# runner's own log records as finished, so it offers no work and the runner
# asks for none — neither side breaks the deadlock. See deanjstone/argus#403.
#
# Detection is deliberately two-sided, because neither side alone is sufficient:
#
#   GitHub's view   a run has been queued longer than QUEUED_THRESHOLD_SEC
#   the box's view  the unit's journal says the runner is NOT mid-job
#
# A genuine backlog (every runner busy on real work) trips the first and fails
# the second, so it is left alone. That guard is the whole reason this can
# restart a system service unattended: it never interrupts a running job.
#
# A second wedge looks mid-job in the journal: the listener logs "Running job",
# the job's Runner.Worker dies before it receives the job, and the listener goes
# on renewing a job nothing is running. GitHub keeps busy=true and offers no
# work. Seen once on homelab-config, stuck 2.7 hours under load
# (ADR-008). So a "Running job" line older than PHANTOM_GRACE_SEC, with no
# Runner.Worker process under that runner's directory, counts as idle.
#
# The idle verdict is a sample, and a runner can pick up a job right after it.
# On one occasion the argus runner logged "Running job" at 09:45:40 and was
# restarted at 09:45:44 on a verdict formed before it, killing the job
# So a live Runner.Worker always counts as mid-job, and the
# verdict is taken again RECHECK_SEC later, immediately before any restart.
#
# The journal says nothing while a job is being handed over. The listener logs
# "Acknowledging runner request" to _diag/Runner_*.log, fetches the job's auth
# token, and only then logs "Running job". On one occasion that fetch took 48s on
# homelab-example, and the watchdog restarted it 31s after the acknowledgement;
# it restarted homelab-2 11s after one. Both jobs died before their first step
#
# So an acknowledgement younger than ACK_GRACE_SEC with no job start after it
# counts as mid-job. GitHub's busy flag would cost a REST call per runner and
# is the very signal a wedge leaves stale, so the box's own log decides.
#
# The JIT dispatcher replaces the standing
# runners, and a dispatcher outage would stop all CI. watch_dispatcher below covers it with the same
# two-sided rule. GitHub's view: an enrolled repo has had a run queued longer than the threshold.
# The box's view: jit-dispatcher.service has failed or stopped, or is active but its heartbeat file
# (written every poll, even an idle one) has not been touched for JIT_HEARTBEAT_STALE_SEC. A queue
# with a fresh heartbeat is the dispatcher doing its job (no slot free, the disk busy), so it is left
# alone. Restarting it is safe for jobs: its runners are not killed (KillMode=process). The owner's
# pause is the drain file, which this honours; stopping the unit is not a pause.
#
# The dispatcher serves only the repos in its enrolment file, so a repo that gains a [self-hosted, homelab]
# job without being enrolled queues forever and nothing else notices: deanjstone-hl/atto's first install sat
# 409 minutes on 24 Nov 2026 and held every promotion queued behind it. watch_unenrolled below
# lists each enrolled owner's live repos with the owner's own gh login, skips the enrolled ones, and flags a
# run queued past the threshold that holds a queued job labelled homelab. It is throttled, because every
# repo costs a REST call from the shared rate pool, and it only reports: enrolling a repo is the owner's.
set -euo pipefail

QUEUED_THRESHOLD_SEC="${RUNNER_WATCHDOG_QUEUED_SEC:-600}"
# Don't restart the same unit again within this window. A wedge that returns
# immediately is a different fault, and hammering it would bury the evidence.
RESTART_COOLDOWN_SEC="${RUNNER_WATCHDOG_COOLDOWN_SEC:-1800}"
DRY_RUN="${RUNNER_WATCHDOG_DRY_RUN:-0}"
STATE_FILE="${RUNNER_WATCHDOG_STATE:-${HOME}/.cache/runner-watchdog-restarts}"
# A worker is spawned seconds after "Running job" is logged. Never call a job a
# phantom inside this window.
PHANTOM_GRACE_SEC="${RUNNER_WATCHDOG_PHANTOM_GRACE_SEC:-300}"
# Wait this long after an idle verdict, then take it again before restarting.
# Long enough for a job that just started to log its line and spawn a worker.
RECHECK_SEC="${RUNNER_WATCHDOG_RECHECK_SEC:-15}"
# An acknowledged job that has not started protects its runner for this long.
# The slowest token fetch seen was 116s. A listener still stuck after this is
# wedged in the handover itself, and gets restarted like any other wedge.
ACK_GRACE_SEC="${RUNNER_WATCHDOG_ACK_GRACE_SEC:-600}"
# Read only this much of the newest diag log. Far more than ACK_GRACE_SEC's
# worth of lines, even with the listener's retry stack traces.
DIAG_TAIL_LINES="${RUNNER_WATCHDOG_DIAG_TAIL_LINES:-5000}"
JIT_UNIT="${RUNNER_WATCHDOG_JIT_UNIT:-jit-dispatcher.service}"
JIT_ENROLMENT="${RUNNER_WATCHDOG_JIT_ENROLMENT:-${HOME}/.config/homelab-ci/jit-dispatcher.json}"
JIT_DRAIN="${RUNNER_WATCHDOG_JIT_DRAIN:-${HOME}/.config/homelab-ci/jit-dispatcher.drain}"
JIT_HEARTBEAT="${RUNNER_WATCHDOG_JIT_HEARTBEAT:-${HOME}/.cache/jit-dispatcher/heartbeat.json}"
# The dispatcher polls every 20 s by default, so this is nine missed polls.
JIT_HEARTBEAT_STALE_SEC="${RUNNER_WATCHDOG_JIT_STALE_SEC:-180}"
# The unenrolled-repo check reads every live repo of each enrolled owner, so it runs this often, not every tick.
UNENROLLED_INTERVAL_SEC="${RUNNER_WATCHDOG_UNENROLLED_INTERVAL_SEC:-1800}"
# One line per flagged run ("<epoch> <repo>#<run>"), so a run is posted to the board once; the file's mtime is the throttle.
UNENROLLED_STATE="${RUNNER_WATCHDOG_UNENROLLED_STATE:-${HOME}/.cache/runner-watchdog-unenrolled}"
UNENROLLED_FORGET_SEC="${RUNNER_WATCHDOG_UNENROLLED_FORGET_SEC:-604800}"
# The notice board, as jit-dispatcher's weekly queue-watch posts to it (QUEUE_WATCH_BOARD_* in its .env.example).
BOARD_URL="${RUNNER_WATCHDOG_BOARD_URL:-$(bash "$(dirname "${BASH_SOURCE[0]}")/../../scripts/tailnet-origin.sh")}"
BOARD_TOKEN_FILE="${RUNNER_WATCHDOG_BOARD_TOKEN_FILE:-${HOME}/.argus/notice-board/token}"
BOARD_REPO="${RUNNER_WATCHDOG_BOARD_REPO:-github.com/deanjstone/jit-runners}"

# The mtime of this file throttles the rate-limit-wait alert.
RATE_ALERT_STATE="${RUNNER_WATCHDOG_RATE_ALERT_STATE:-${HOME}/.cache/runner-watchdog-rate-alert}"
RATE_ALERT_INTERVAL_SEC="${RUNNER_WATCHDOG_RATE_ALERT_INTERVAL_SEC:-1800}"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

# ---------------------------------------------------------------------------
# Is this unit mid-job? Read the runner's own log, not GitHub's opinion of it:
# a stale busy=true is the very symptom being detected, so trusting it here
# would make the guard agree with the fault.
# ---------------------------------------------------------------------------
unit_is_idle() {
    local unit="$1" runner_dir="${2:-}" line last started
    # A worker is a job running, whatever the journal has caught up with.
    if [[ -n "$runner_dir" ]] && runner_has_worker "$runner_dir"; then
        return 1
    fi
    # So is a job the listener has taken but not yet logged (#244).
    if [[ -n "$runner_dir" ]] && runner_acknowledged_job "$unit" "$runner_dir"; then
        return 1
    fi
    line=$(journalctl -u "$unit" -n 200 --no-pager -o short-unix 2>/dev/null \
           | grep -E 'Running job: |Job .* completed with result: ' \
           | tail -1) || true
    last=$(grep -Eo 'Running job: .*|Job .* completed with result: .*' <<< "$line") || true
    # No job line in recent history means nothing has run: idle.
    [[ -z "$last" || "$last" != Running\ job:* ]] && return 0

    # Mid-job per the journal. Believe it unless the job is a phantom: old
    # enough that its worker must exist, and no worker exists (checked above).
    [[ -n "$runner_dir" ]] || return 1
    started=$(awk '{print int($1)}' <<< "$line")
    [[ "$started" =~ ^[0-9]{9,}$ ]] || return 1
    (( $(date -u +%s) - started >= PHANTOM_GRACE_SEC ))
}

# A Runner.Worker process running from this runner's own directory.
runner_has_worker() {
    pgrep -f "^${1%/}/bin[^/]*/Runner\.Worker" >/dev/null 2>&1
}

# The newest diag log ends in an acknowledgement younger than ACK_GRACE_SEC,
# with no job start or finish after it. Logs why, since nothing else will.
runner_acknowledged_job() {
    local unit="$1" diag newest="" line stamp acked age
    for diag in "${2%/}"/_diag/Runner_*.log; do
        [[ -f "$diag" ]] && newest="$diag"     # the names sort by start time
    done
    [[ -n "$newest" ]] || return 1
    line=$(tail -n "$DIAG_TAIL_LINES" "$newest" 2>/dev/null \
           | grep -E "Acknowledging runner request|Job request .* received|Running job: |completed with result: " \
           | tail -1) || true
    [[ "$line" == *"Acknowledging runner request"* ]] || return 1
    stamp=$(grep -Eo '^\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}Z' <<< "$line") || return 1
    acked=$(date -u -d "${stamp#[}" +%s 2>/dev/null) || return 1
    age=$(( $(date -u +%s) - acked ))
    (( age < ACK_GRACE_SEC )) || return 1
    log "  ${unit}: acknowledged a job ${age}s ago that has not started yet — treating as mid-job"
}

last_restart_of() {
    # No record yet is the normal case for a unit never restarted. Under
    # pipefail grep's no-match status would fail the pipeline, and set -e would
    # kill the watchdog on exactly the wedge it exists to clear.
    { grep -E "^$1 " "$STATE_FILE" 2>/dev/null || true; } | tail -1 | awk '{print $2}'
}

record_restart() {
    # Rewrite rather than append, so the file cannot grow without bound.
    local unit="$1" ts="$2" tmp
    tmp=$(mktemp)
    grep -vE "^${unit} " "$STATE_FILE" > "$tmp" 2>/dev/null || true
    printf '%s %s\n' "$unit" "$ts" >> "$tmp"
    mv "$tmp" "$STATE_FILE"
}

main() {
    mkdir -p "$(dirname "$STATE_FILE")"
    touch "$STATE_FILE"
    watch_runners
    watch_dispatcher
    watch_unenrolled
}

watch_runners() {
    local now; now=$(date -u +%s)

    # ---------------------------------------------------------------------------
    # Enumerate runners from each install's own .runner file rather than from a
    # hardcoded list — the box gains and loses registrations, and a list in this
    # script would drift silently.
    # ---------------------------------------------------------------------------
    declare -A repo_of_unit=()
    declare -A dir_of_unit=()
    repos=()

    for runner_dir in "${HOME}"/actions-runner*/; do
        [[ -f "${runner_dir}.runner" ]] || continue
        url=$(jq -r '.gitHubUrl // empty' "${runner_dir}.runner")
        agent=$(jq -r '.agentName // empty' "${runner_dir}.runner")
        [[ -n "$url" && -n "$agent" ]] || continue

        repo="${url#https://github.com/}"          # owner/repo
        unit="actions.runner.${repo//\//-}.${agent}.service"

        repo_of_unit["$unit"]="$repo"
        dir_of_unit["$unit"]="$runner_dir"
        [[ " ${repos[*]} " == *" $repo "* ]] || repos+=("$repo")
    done

    if [[ ${#repo_of_unit[@]} -eq 0 ]]; then
        log "no runner installations found under ${HOME}/actions-runner*/ — nothing to watch"
        return 0
    fi

    restarted_any=0

    for repo in "${repos[@]}"; do
        # Oldest queued run for this repo. A run stays `queued` while some of its
        # jobs are undispatched, which is exactly the partially-stalled shape.
        oldest=$(gh api "repos/${repo}/actions/runs?status=queued&per_page=30" \
                 --jq '[.workflow_runs[].created_at] | sort | .[0] // empty' 2>/dev/null) || {
            # A failed lookup must never be read as "nothing is queued" — that
            # would make an API outage silently disable the watchdog.
            log "WARN ${repo}: could not read queued runs, skipping this cycle"
            continue
        }
        [[ -n "$oldest" ]] || continue

        queued_for=$(( now - $(date -u -d "$oldest" +%s) ))
        (( queued_for >= QUEUED_THRESHOLD_SEC )) || continue

        log "${repo}: a run has been queued ${queued_for}s (threshold ${QUEUED_THRESHOLD_SEC}s)"

        for unit in "${!repo_of_unit[@]}"; do
            [[ "${repo_of_unit[$unit]}" == "$repo" ]] || continue

            if ! systemctl is-active --quiet "$unit"; then
                log "  ${unit}: not active — a dead unit is a different fault, leaving it"
                continue
            fi

            if ! unit_is_idle "$unit" "${dir_of_unit[$unit]}"; then
                log "  ${unit}: mid-job per its own journal — the queue is genuine, not a wedge"
                continue
            fi

            last=$(last_restart_of "$unit")
            if [[ -n "$last" ]] && (( now - last < RESTART_COOLDOWN_SEC )); then
                log "  ${unit}: restarted $(( now - last ))s ago, within cooldown — not touching it"
                continue
            fi

            if [[ "$DRY_RUN" == "1" ]]; then
                log "  ${unit}: WEDGED — would restart (dry run)"
                restarted_any=1
                continue
            fi

            # The verdict above may be tens of seconds old by now. Take it
            # again, so a job picked up since then is never killed (#188).
            (( RECHECK_SEC > 0 )) && sleep "$RECHECK_SEC"
            if ! unit_is_idle "$unit" "${dir_of_unit[$unit]}"; then
                log "  ${unit}: picked up a job since the idle sample — not restarting"
                continue
            fi

            log "  ${unit}: WEDGED (idle, online, work queued) — restarting"
            if sudo -n systemctl restart "$unit"; then
                record_restart "$unit" "$now"
                restarted_any=1
                log "  ${unit}: restarted"
            else
                log "  ${unit}: ERROR restart failed — check passwordless sudo for this unit"
            fi
        done
    done

    (( restarted_any )) || log "no wedged runners"

}

# Seconds since the dispatcher's heartbeat was last written; empty when there is none.
dispatcher_heartbeat_age() {
    local mtime
    mtime=$(stat -c %Y "$JIT_HEARTBEAT" 2>/dev/null) || return 0
    echo $(( $(date -u +%s) - mtime ))
}

# The oldest queued run of one repo that holds a queued job needing the homelab runner (the dispatcher's own filter:
# self-hosted and homelab labels). Prints "<id> <created_at> <name>", or nothing. Returns 2 when a run's jobs cannot be read.
# Runs come oldest first and the scan stops at the first run younger than the threshold, which cannot trip it.
oldest_homelab_run() {
    local repo="$1" now="$2" runs_json runs_tsv id created_at name jobs_json eligible cutoff
    cutoff=$(( now - QUEUED_THRESHOLD_SEC ))
    runs_json=$(gh api "repos/${repo}/actions/runs?status=queued&per_page=30" 2>/dev/null) || return 2
    runs_tsv=$(jq -r '.workflow_runs | sort_by(.created_at)[] | [.id, .created_at, .name] | @tsv' <<< "$runs_json") || return 2
    while IFS=$'\t' read -r id created_at name; do
        [[ -n "$id" ]] || continue
        (( $(date -u -d "$created_at" +%s) <= cutoff )) || return 0
        jobs_json=$(gh api "repos/${repo}/actions/runs/${id}/jobs?per_page=100" 2>/dev/null) || return 2
        eligible=$(jq -r '[.jobs[] | select(.status == "queued" and (.labels | index("self-hosted")) != null and (.labels | index("homelab")) != null)] | length' <<< "$jobs_json") || return 2
        if (( eligible > 0 )); then
            printf '%s %s %s\n' "$id" "$created_at" "$name"
            return 0
        fi
    done <<< "$runs_tsv"
    return 0
}

watch_dispatcher() {
    local now repos_json repo found run_id created_at run_name queued_for worst=0 worst_run="" state age waiting last
    now=$(date -u +%s)

    # Only a dispatcher that has been installed and enabled is the watchdog's to keep alive.
    systemctl is-enabled --quiet "$JIT_UNIT" 2>/dev/null || return 0

    if [[ -e "$JIT_DRAIN" ]]; then
        log "${JIT_UNIT}: drain file present — the owner paused it, not touching it"
        return 0
    fi

    repos_json=$(jq -r '.repos[]?.repo // empty' "$JIT_ENROLMENT" 2>/dev/null) || {
        log "WARN ${JIT_UNIT}: cannot read the enrolment ${JIT_ENROLMENT}, skipping this cycle"
        return 0
    }

    # GitHub's view: the longest any enrolled repo's oldest run that holds a queued homelab job has waited. A run with no
    # such job (a GitHub-side ghost, or one queued for other labels) is not the box's to wait on.
    while IFS= read -r repo; do
        [[ -n "$repo" ]] || continue
        found=$(oldest_homelab_run "$repo" "$now") || {
            log "WARN ${repo}: could not read queued runs or their jobs, skipping this cycle"
            continue
        }
        [[ -n "$found" ]] || continue
        read -r run_id created_at run_name <<< "$found"
        queued_for=$(( now - $(date -u -d "$created_at" +%s) ))
        if (( queued_for > worst )); then
            worst=$queued_for
            worst_run="${repo} run ${run_id} (${run_name})"
        fi
    done <<< "$repos_json"
    (( worst >= QUEUED_THRESHOLD_SEC )) || return 0

    log "${JIT_UNIT}: an enrolled repo has had a run queued ${worst}s (threshold ${QUEUED_THRESHOLD_SEC}s): ${worst_run}"

    # The box's view.
    state=$(systemctl is-active "$JIT_UNIT" 2>/dev/null || true)
    case "$state" in
        active) ;;
        failed | inactive) ;;
        *)
            log "  ${JIT_UNIT}: ${state:-unknown}, mid-transition — leaving it"
            return 0
            ;;
    esac

    if [[ "$state" == active ]]; then
        age=$(dispatcher_heartbeat_age)
        if [[ -n "$age" ]] && (( age < JIT_HEARTBEAT_STALE_SEC )); then
            waiting=$(jq -r '.waiting // empty' "$JIT_HEARTBEAT" 2>/dev/null) || waiting=""
            if [[ "$waiting" == "GitHub rate limit"* ]]; then
                alert_rate_limit_wait "$waiting" "$worst" "$now"
                return 0
            fi
            log "  ${JIT_UNIT}: alive (last poll ${age}s ago)${waiting:+, waiting: ${waiting}} — the queue is the box being full, not a wedge"
            return 0
        fi
        log "  ${JIT_UNIT}: active but its heartbeat is ${age:+${age}s old}${age:-missing} (limit ${JIT_HEARTBEAT_STALE_SEC}s)"
    else
        log "  ${JIT_UNIT}: ${state} — a dispatcher outage stops all CI (pause it with the drain file, not by stopping it)"
    fi

    last=$(last_restart_of "$JIT_UNIT")
    if [[ -n "$last" ]] && (( now - last < RESTART_COOLDOWN_SEC )); then
        log "  ${JIT_UNIT}: restarted $(( now - last ))s ago, within cooldown — not touching it"
        return 0
    fi

    if [[ "$DRY_RUN" == "1" ]]; then
        log "  ${JIT_UNIT}: WEDGED — would restart (dry run)"
        return 0
    fi

    if [[ "$state" == active ]]; then
        # The sample may be stale by now; a tick since then means it is alive after all.
        (( RECHECK_SEC > 0 )) && sleep "$RECHECK_SEC"
        age=$(dispatcher_heartbeat_age)
        if [[ -n "$age" ]] && (( age < JIT_HEARTBEAT_STALE_SEC )); then
            log "  ${JIT_UNIT}: ticked since the sample — not restarting"
            return 0
        fi
        log "  ${JIT_UNIT}: WEDGED (active, no heartbeat, work queued) — restarting"
        if sudo -n systemctl restart "$JIT_UNIT"; then
            record_restart "$JIT_UNIT" "$now"
            log "  ${JIT_UNIT}: restarted"
        else
            log "  ${JIT_UNIT}: ERROR restart failed — check passwordless sudo for this unit"
        fi
        return 0
    fi

    log "  ${JIT_UNIT}: ${state}, work queued — starting it"
    if [[ "$state" == failed ]]; then
        sudo -n systemctl reset-failed "$JIT_UNIT" || true
    fi
    if sudo -n systemctl start "$JIT_UNIT"; then
        record_restart "$JIT_UNIT" "$now"
        log "  ${JIT_UNIT}: started"
    else
        log "  ${JIT_UNIT}: ERROR start failed — check passwordless sudo for this unit"
    fi
}

# Post one warning to the notice board. A board that cannot be reached, or a missing token, leaves the flag in the
# journal alone: the caller has already logged it.
post_board_warning() {
    local body="$1" token payload
    [[ -r "$BOARD_TOKEN_FILE" ]] || { log "  no board token at ${BOARD_TOKEN_FILE}, flag stays in the journal"; return 1; }
    token=$(awk 'NF {print $1; exit}' "$BOARD_TOKEN_FILE")
    [[ -n "$token" ]] || { log "  ${BOARD_TOKEN_FILE} is blank, flag stays in the journal"; return 1; }
    payload=$(jq -cn --arg body "$body" --arg repo "$BOARD_REPO" \
        '{jsonrpc:"2.0",id:1,method:"tools/call",params:{name:"board_post",arguments:{kind:"warning",importance:"high",body:$body,repo:$repo}}}')
    # The header goes in on stdin (curl --config -), never on the command line where ps would show the token.
    if printf 'header = "authorization: Bearer %s"\n' "$token" \
        | curl -fsS --max-time 10 --config - -X POST "${BOARD_URL%/}/mcp" \
            -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' \
            --data "$payload" >/dev/null 2>&1; then
        return 0
    fi
    log "  could not post to the notice board at ${BOARD_URL}, flag stays in the journal"
    return 1
}

# The dispatcher is alive but polling nothing because GitHub's limit is held back, while a run waits. That is
# no queue of the box's making, so it is flagged, not read as "the box being full". Posted at most every RATE_ALERT_INTERVAL_SEC.
alert_rate_limit_wait() {
    local waiting="$1" queued_for="$2" now="$3" message
    message="${JIT_UNIT} is alive but not polling: ${waiting}. A run has waited ${queued_for}s for a runner, and the box is not what is holding it. A 60-call limit means GitHub treated the token as unauthenticated (a refused token), so check the dispatcher journal for HTTP 401 and restart it once the tokens work."
    log "WARN ${message}"
    [[ "$DRY_RUN" == "1" ]] && { log "  would post to the notice board (dry run)"; return 0; }
    if [[ -f "$RATE_ALERT_STATE" ]] && (( now - $(stat -c %Y "$RATE_ALERT_STATE") < RATE_ALERT_INTERVAL_SEC )); then
        return 0
    fi
    mkdir -p "$(dirname "$RATE_ALERT_STATE")"
    post_board_warning "$message" && touch "$RATE_ALERT_STATE"
    return 0
}

# Has this run been flagged already? Lines older than UNENROLLED_FORGET_SEC are dropped first, so the file stays small.
unenrolled_seen() {
    local key="$1" now="$2" tmp
    [[ -f "$UNENROLLED_STATE" ]] || return 1
    tmp=$(mktemp)
    awk -v now="$now" -v forget="$UNENROLLED_FORGET_SEC" '$1 + forget > now' "$UNENROLLED_STATE" > "$tmp" || true
    mv "$tmp" "$UNENROLLED_STATE"
    awk -v key="$key" '$2 == key {found = 1} END {exit !found}' "$UNENROLLED_STATE"
}

# The repos the dispatcher does not serve with a queued homelab job.
watch_unenrolled() {
    local now enrolled owners owner listing repo lower runs run_id created queued_for queued_homelab key message
    now=$(date -u +%s)

    systemctl is-enabled --quiet "$JIT_UNIT" 2>/dev/null || return 0
    [[ -e "$JIT_DRAIN" ]] && return 0

    enrolled=$(jq -r '.repos[]?.repo // empty | ascii_downcase' "$JIT_ENROLMENT" 2>/dev/null) || return 0
    owners=$(cut -d/ -f1 <<< "$enrolled" | sort -u)
    [[ -n "$owners" ]] || return 0

    if [[ -f "$UNENROLLED_STATE" ]] && (( UNENROLLED_INTERVAL_SEC > 0 )) \
        && (( now - $(stat -c %Y "$UNENROLLED_STATE") < UNENROLLED_INTERVAL_SEC )); then
        return 0
    fi
    mkdir -p "$(dirname "$UNENROLLED_STATE")"
    touch "$UNENROLLED_STATE"

    while IFS= read -r owner; do
        [[ -n "$owner" ]] || continue
        listing=$(gh repo list "$owner" --no-archived --limit 200 --json nameWithOwner --jq '.[].nameWithOwner' 2>/dev/null) || {
            log "WARN ${owner}: could not list repos for the unenrolled-repo check, skipping this cycle"
            continue
        }
        while IFS= read -r repo; do
            [[ -n "$repo" ]] || continue
            lower="${repo,,}"
            grep -qxF -- "$lower" <<< "$enrolled" && continue

            runs=$(gh api "repos/${repo}/actions/runs?status=queued&per_page=30" \
                   --jq '.workflow_runs | sort_by(.created_at) | .[0] // empty | "\(.id) \(.created_at)"' 2>/dev/null) || {
                log "WARN ${repo}: could not read queued runs, skipping this cycle"
                continue
            }
            [[ -n "$runs" ]] || continue
            read -r run_id created <<< "$runs"
            queued_for=$(( now - $(date -u -d "$created" +%s) ))
            (( queued_for >= QUEUED_THRESHOLD_SEC )) || continue

            queued_homelab=$(gh api "repos/${repo}/actions/runs/${run_id}/jobs?per_page=100" \
                --jq '[.jobs[] | select(.status == "queued") | select(.labels | index("homelab"))] | length' 2>/dev/null) || {
                log "WARN ${repo}: could not read the jobs of run ${run_id}, skipping this cycle"
                continue
            }
            (( queued_homelab > 0 )) || continue

            message="${repo} has a [self-hosted, homelab] job queued ${queued_for}s in run ${run_id}, but ${repo} is not in the dispatcher enrolment (${JIT_ENROLMENT}), so no runner will ever start for it and the promotion queue waits behind it. Enrol it: see docs/runbooks/jit-dispatcher.md section 4."
            log "WARN ${message}"
            key="${repo}#${run_id}"
            if unenrolled_seen "$key" "$now"; then
                continue
            fi
            if [[ "$DRY_RUN" == "1" ]]; then
                log "  would post to the notice board (dry run)"
                continue
            fi
            if post_board_warning "$message"; then
                printf '%s %s\n' "$now" "$key" >> "$UNENROLLED_STATE"
            fi
        done <<< "$listing"
    done <<< "$owners"
}

# Sourced by the test harness, which exercises the predicates above without
# letting the watchdog act. Executed directly, it runs.
#
# An `if` block, not `[[ ... ]] && main` — the && form evaluates to false when
# sourced, and `set -e` above applies to the sourcing shell too, so the test
# harness died silently at the source line before running a single assertion.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
