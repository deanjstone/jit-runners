#!/usr/bin/env bash
# Deploy one homelab service from a push to the `deploy` branch.
# Run by .github/workflows/deploy.yml on the homelab runner, one matrix job per changed service.
#
#   bash scripts/deploy-service.sh <service>          deploy it (push or replay dispatch on refs/heads/deploy only)
#   bash scripts/deploy-service.sh --check <service>  read-only preflight, any ref, changes nothing
#
# It runs the service's own script (scripts/deploy-plan.sh says which), not a copy of its steps,
# so the promotion and the by-hand break-glass path cannot drift apart. The script runs from
# the deploy copy, ~/repos/jit-runners, because the units, timers and symlinks it installs point
# into that checkout; the job's own workspace is thrown away after the run.
#
#   1. refuse any event but a push or a replay dispatch, and any ref but refs/heads/deploy
#   2. refuse a service whose first run is still to do (see deploy-plan.sh), and one that
#      needs sudo when the runner has lost passwordless sudo: nothing has run yet
#   3. take the deploy lock (one deploy at a time; the deploy copy is shared)
#   4. move the deploy copy to origin/deploy, detached, so the script's own guard (HEAD is what
#      origin reports for deploy) passes. The copy rests at deploy, not on main: scripts and
#      services run only from deploy
#   5. run <service>/<deploy.sh|install.sh> with no stdin; gh-actions-runner gets the instances
#      that changed ($DEPLOY_RUNNER_ENVS)
#   6. read the effect back from systemd or the installed files; a script's exit 0 is not the proof
#
# A rollback (argus#1177): the hub's "Roll back" card dispatches deploy.yml at a release tag, and
# the workflow sets DEPLOY_ROLLBACK_TAG=vX.Y.Z. Then step 1 takes a workflow_dispatch at exactly
# refs/tags/<that tag> and nothing else, and step 4 moves the deploy copy to the tag's commit
# instead of origin/deploy. `deploy` does not move. The script's own guard
# (scripts/require-deploy-checkout.sh, told the same tag) accepts that commit only if `deploy`
# already held it. A tag deploy redeploys only the services that differ from deploy's tip
# (scripts/deploy-base.sh --after), each from the tag's code. The copy rests at the tag until
# the next promotion's deploy moves it to origin/deploy.
#
# gh-actions-runner and jit-dispatcher run sudo (apt,
# /etc, ufw, system units) with runner's passwordless sudo, as they do by hand.
#
# jit-dispatcher restarts the dispatcher that started the runner this job is on.
# That is safe: the runner is a detached process group and the unit has KillMode=process, so
# the restart ends only the dispatcher's own process, and the new one leaves a run directory
# with a live process in it alone. Its deploy.sh restarts last, and the plan lists it last.
#
# A service script that ssh or rsyncs to the homelab host reaches this machine through
# scripts/deploy-local-shims, which answers ssh and rsync locally.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLAN="$HERE/deploy-plan.sh"
HOMELAB_REPO="${HOMELAB_REPO:-$HOME/repos/jit-runners}"
ARGUS_DIR="${ARGUS_DIR:-$HOME/repos/argus}"
LOCK_FILE="${DEPLOY_LOCK:-$HOME/.cache/homelab-deploy.lock}"
LOCK_WAIT="${DEPLOY_LOCK_WAIT:-3600}"
SHIM_DIR="${DEPLOY_SHIM_DIR:-$HERE/deploy-local-shims}"
# Prefix for the /etc paths read back, so a test can point them at a scratch tree. Empty on the box.
ROOTFS="${DEPLOY_ROOTFS:-}"

# What proves a service is deployed, one word each:
#   enabled:<unit> active:<unit>              read with systemctl --user
#   system-enabled:<unit> system-active:<unit>   read with systemctl (system scope; no sudo needed)
#   same:<repo path>=<installed path>         the installed file is the deploy copy's, byte for byte
# gh-actions-runner reads its own units back (deploy.sh knows which instances it registered).
declare -A VERIFY=(
    [gh-actions-runner]=""
    [jit-dispatcher]="system-enabled:jit-dispatcher.service system-active:jit-dispatcher.service enabled:trivy-refresh.timer enabled:lease-job-slots.timer enabled:dispatcher-watch.timer"
)

# Services that run sudo: the runner needs runner's passwordless sudo (/etc/sudoers.d/runner).
NEEDS_SUDO=" gh-actions-runner jit-dispatcher "

# Commands a service's script needs beyond the basics, checked by --check.
declare -A NEEDS=(
    [gh-actions-runner]="gh curl tar"
    [jit-dispatcher]="bws jq"
)

# The .env a deploy renders from the service's .env.example and Bitwarden Secrets Manager before it runs
# the service's script,
# so a value changed in BWS reaches the service at the next promotion. Only an installed service has one:
# a missing file means install.sh has not run, and the render does not hide that. Under $HOME.
declare -A RENDERED_ENV=(
)

# The .env a deploy.sh refuses to run without; absent means the service was never installed.
declare -A INSTALLED_MARKER=(
)

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }
fail() { echo "✗ $*" >&2; exit 1; }

needs_sudo() { [[ "$NEEDS_SUDO" == *" $1 "* ]]; }

# Why the deploy copy cannot be moved to origin/deploy, or nothing when it can. It rests detached
# at deploy (the deploy sync keeps it there); `main` is accepted too, for the copy that has not been
# moved yet. Another branch means someone is working in it. Moving off a commit is safe only when
# it is already on origin/deploy or on some pushed branch, so nothing local-only is left behind.
# Local refs only: the deploy path fetches first, --check reads what the box last fetched.
deploy_copy_problem() {
    local branch
    branch="$(git -C "$HOMELAB_REPO" branch --show-current)"
    if [[ -n "$branch" && "$branch" != main ]]; then
        echo "the deploy copy is on '${branch}', not on main and not detached at deploy. the deploy sync leaves such a checkout alone and so do I; put it back: git -C ${HOMELAB_REPO} switch --detach origin/deploy"
        return
    fi
    if [[ -n "$(git -C "$HOMELAB_REPO" status --porcelain --untracked-files=no)" ]]; then
        echo "the deploy copy has edited tracked files"
        return
    fi
    if ! git -C "$HOMELAB_REPO" merge-base --is-ancestor HEAD origin/deploy 2> /dev/null \
        && [[ -z "$(git -C "$HOMELAB_REPO" for-each-ref --contains HEAD refs/remotes)" ]]; then
        echo "${HOMELAB_REPO} is ahead of deploy: it holds commits nobody promoted or pushed"
    fi
}

# git for the deploy copies: HTTPS through the box's gh login even for the SSH remotes in
# their config, as the deploy sync does (SSH to GitHub has timed out for days while HTTPS
# worked, sys-admin#119). The runner has its own git config, so say it here, for this
# script and the guards inside the scripts it runs.
use_https_git() {
    export GIT_CONFIG_COUNT=3
    export GIT_CONFIG_KEY_0="url.https://github.com/.insteadOf" GIT_CONFIG_VALUE_0="git@github.com:"
    export GIT_CONFIG_KEY_1="credential.https://github.com.helper" GIT_CONFIG_VALUE_1=""
    export GIT_CONFIG_KEY_2="credential.https://github.com.helper" GIT_CONFIG_VALUE_2="!gh auth git-credential"
}

# The runner is a system service: no login shell, so no fnm PATH and no user systemd manager.
host_env() {
    export PATH="$HOME/.local/share/fnm/aliases/default/bin:$HOME/.local/bin:$PATH"
    local runtime_dir
    runtime_dir="/run/user/$(id -u)"
    if [[ -z "${XDG_RUNTIME_DIR:-}" && -d "$runtime_dir" ]]; then
        export XDG_RUNTIME_DIR="$runtime_dir"
    fi
    use_https_git
}

service="" check=0
case "${1:-}" in
    --check) check=1; service="${2:-}" ;;
    -*) echo "usage: deploy-service.sh [--check] <service>" >&2; exit 2 ;;
    *) service="${1:-}" ;;
esac
[[ -n "$service" ]] || { echo "usage: deploy-service.sh [--check] <service>" >&2; exit 2; }

# Set only by a dispatch at a release tag (a rollback); empty means a push or a replay on deploy.
rollback_tag="${DEPLOY_ROLLBACK_TAG:-}"

if (( ! check )); then
    if [[ -n "$rollback_tag" ]]; then
        [[ "$rollback_tag" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+|rollback-[0-9a-f]{12})$ ]] \
            || fail "Refusing to deploy: DEPLOY_ROLLBACK_TAG=${rollback_tag} is not a release tag (vX.Y.Z) or a rollback tag (rollback-<12 hex>)."
        [[ "${GITHUB_EVENT_NAME:-}" == workflow_dispatch ]] \
            || fail "Refusing to deploy: the event is '${GITHUB_EVENT_NAME:-none}'; only a dispatch at a release tag rolls back."
        [[ "${GITHUB_REF:-}" == "refs/tags/${rollback_tag}" ]] \
            || fail "Refusing to deploy: the ref is '${GITHUB_REF:-none}' but DEPLOY_ROLLBACK_TAG is ${rollback_tag}; a rollback runs at exactly refs/tags/${rollback_tag}."
    else
        # A workflow_dispatch is the owner's replay of a promotion that ran no workflow
        #; the ref check below still pins it to deploy.
        [[ "${GITHUB_EVENT_NAME:-}" == push || "${GITHUB_EVENT_NAME:-}" == workflow_dispatch ]] \
            || fail "Refusing to deploy: the event is '${GITHUB_EVENT_NAME:-none}'; only a push (or a replay dispatched on deploy) deploys."
        [[ "${GITHUB_REF:-}" == refs/heads/deploy ]] \
            || fail "Refusing to deploy: the ref is '${GITHUB_REF:-none}'; only refs/heads/deploy deploys."
    fi
fi

script_name="$(bash "$PLAN" --script "$service" 2> /dev/null)" \
    || fail "${service} is not a covered service (scripts/deploy-plan.sh); it stays a by-hand install."

host_env

if (( check )); then
    problems=0
    bad()  { echo "  ✗ $*" >&2; problems=1; }
    warn() { echo "  ! $*"; }

    step "Preflight for ${service} (read-only)"
    for tool in git flock systemctl ${NEEDS[$service]:-}; do
        if command -v "$tool" > /dev/null; then ok "$tool"; else bad "$tool is not on PATH"; fi
    done
    if systemctl --user show-environment > /dev/null 2>&1; then
        ok "the user systemd manager answers"
    else
        bad "no user systemd manager: is linger on, and is XDG_RUNTIME_DIR set?"
    fi
    if [[ -d "$HOMELAB_REPO/.git" ]]; then
        if problem="$(deploy_copy_problem)" && [[ -z "$problem" ]]; then
            branch="$(git -C "$HOMELAB_REPO" branch --show-current)"
            ok "deploy copy ${HOMELAB_REPO} is clean, ${branch:+on }${branch:-detached}"
        else
            bad "$problem"
        fi
        if git -C "$HOMELAB_REPO" ls-remote --exit-code --quiet origin refs/heads/deploy > /dev/null 2>&1; then
            ok "origin is reachable and has a deploy branch"
        else
            bad "origin has no deploy branch, or cannot be reached with the box's GitHub login"
        fi
    else
        bad "no deploy copy at ${HOMELAB_REPO}"
    fi
    if needs_sudo "$service"; then
        # `sudo -n true` changes nothing: it asks only whether a password would be wanted.
        if sudo -n true 2> /dev/null; then ok "passwordless sudo"; else bad "no passwordless sudo for $(id -un): ${service}'s installer runs sudo (/etc/sudoers.d/runner)"; fi
    fi
    if [[ "$service" == gh-actions-runner ]]; then
        if gh auth status > /dev/null 2>&1; then ok "gh is logged in (it mints the registration token)"; else bad "gh is not logged in: the registration token comes from the box's gh login"; fi
    fi
    if ! plan_note="$(bash "$PLAN" --ready "$service" 2>&1)"; then
        warn "first run still to do, so a change would be listed, not deployed: ${plan_note}"
    fi
    # Every BWS key the service's .env.example declares must exist; read-only, names only.
    if ! bws_note="$(bash "$HERE/check-bws-keys.sh" --service "$service" 2>&1)"; then
        bad "a BWS key services/${service}/.env.example declares is missing, or BWS could not be read: ${bws_note}"
    fi
    if [[ -n "${INSTALLED_MARKER[$service]:-}" && ! -f "$HOME/${INSTALLED_MARKER[$service]}" ]]; then
        warn "${service} is not installed on this box yet (no ~/${INSTALLED_MARKER[$service]}); its deploy would fail until install.sh has run"
    fi
    exit "$problems"
fi

# Nothing has run yet, so refusing here costs nothing. The deploy job asks the same question
# first and skips a service whose first run is to do;
# this is for a run that reaches here some other way.
if ! not_ready="$(bash "$PLAN" --ready "$service" 2>&1)"; then
    fail "the first run of ${service} is still to do, so the runner does not deploy it: ${not_ready}"
fi
if needs_sudo "$service" && ! sudo -n true 2> /dev/null; then
    fail "no passwordless sudo for $(id -un): ${service}'s installer runs sudo (/etc/sudoers.d/runner), and the runner cannot answer a password prompt"
fi

step "[1/4] Taking the deploy lock"
mkdir -p "$(dirname "$LOCK_FILE")"
exec 9> "$LOCK_FILE"
flock -w "$LOCK_WAIT" 9 || fail "another deploy held ${LOCK_FILE} for ${LOCK_WAIT}s"
ok "${LOCK_FILE}"

step "[2/4] Moving the deploy copy to ${rollback_tag:-deploy}"
[[ -d "$HOMELAB_REPO/.git" ]] || fail "no deploy copy at ${HOMELAB_REPO}"
git -C "$HOMELAB_REPO" fetch --quiet origin '+refs/heads/deploy:refs/remotes/origin/deploy' \
    || fail "cannot fetch origin/deploy for ${HOMELAB_REPO}"
# The copy goes to origin/deploy, or for a rollback to the release tag's commit.
target=origin/deploy
if [[ -n "$rollback_tag" ]]; then
    git -C "$HOMELAB_REPO" fetch --quiet --force origin "+refs/tags/${rollback_tag}:refs/tags/${rollback_tag}" \
        || fail "origin has no tag ${rollback_tag}, or cannot be reached"
    target="refs/tags/${rollback_tag}^{commit}"
    tag_sha="$(git -C "$HOMELAB_REPO" rev-parse --verify --quiet "$target")" \
        || fail "cannot resolve tag ${rollback_tag} in ${HOMELAB_REPO}"
    if [[ "$rollback_tag" == rollback-* && "$tag_sha" != "${rollback_tag#rollback-}"* ]]; then
        fail "tag ${rollback_tag} does not name its own commit (${tag_sha})"
    fi
fi
problem="$(deploy_copy_problem)"
[[ -z "$problem" ]] || fail "$problem"
# Detached at the target, from main or from an older deploy alike. A branch it leaves is not
# moved: main stays where it was.
git -C "$HOMELAB_REPO" switch --quiet --detach "$target" \
    || fail "cannot move ${HOMELAB_REPO} to ${rollback_tag:-origin/deploy}"
head_sha="$(git -C "$HOMELAB_REPO" rev-parse HEAD)"
[[ "$head_sha" == "$(git -C "$HOMELAB_REPO" rev-parse "$target")" ]] \
    || fail "${HOMELAB_REPO} is not at ${rollback_tag:-origin/deploy} after the move"
# The hold the deploy sync honours: after a rollback the copy rests at the tag until the
# next promotion moves deploy, so it writes "<head> <deploy tip> <tag>". A move to origin/deploy
# clears it. A write failure fails the run: a rollback the sync would silently undo is not a rollback.
hold_marker="$(git -C "$HOMELAB_REPO" rev-parse --absolute-git-dir)/rollback-hold"
if [[ -n "$rollback_tag" ]]; then
    printf '%s %s %s\n' "$head_sha" "$(git -C "$HOMELAB_REPO" rev-parse origin/deploy)" "$rollback_tag" > "$hold_marker" \
        || fail "cannot write ${hold_marker}"
    ok "deploy copy at ${head_sha:0:12}, detached: rolled back to ${rollback_tag}; deploy stays at $(git -C "$HOMELAB_REPO" rev-parse --short=12 origin/deploy); the deploy sync holds it there until the next promotion"
else
    rm -f "$hold_marker"
    ok "deploy copy at ${head_sha:0:12}, detached; this run was started by ${GITHUB_SHA:-unknown}"
fi

step "[3/4] Running services/${service}/${script_name}"
service_dir="$HOMELAB_REPO/services/${service}"
[[ -f "$service_dir/$script_name" ]] || fail "${service_dir}/${script_name} does not exist at deploy"
# Every BWS key the service's .env.example declares must exist before anything is touched, all missing ones named at
# once. A rollback to a tag from before the check has no script to run.
if [[ -f "$HOMELAB_REPO/scripts/check-bws-keys.sh" ]]; then
    bash "$HOMELAB_REPO/scripts/check-bws-keys.sh" --service "$service" \
        || fail "a BWS key services/${service}/.env.example declares is missing, or BWS could not be read (above); nothing was deployed"
    ok "the BWS keys services/${service}/.env.example declares are set"
else
    ok "no scripts/check-bws-keys.sh at this commit: the BWS key check is skipped"
fi
if [[ -n "${RENDERED_ENV[$service]:-}" && -f "$HOME/${RENDERED_ENV[$service]}" ]]; then
    bash "$HOMELAB_REPO/scripts/render-service-env.sh" --example "$service_dir/.env.example" --out "$HOME/${RENDERED_ENV[$service]}" \
        || fail "could not render \$HOME/${RENDERED_ENV[$service]} from services/${service}/.env.example and BWS; nothing was deployed"
    ok "\$HOME/${RENDERED_ENV[$service]} rendered from .env.example and BWS"
fi
args=()
# The runner instances this push changed (scripts/deploy-plan.sh runner-envs), space separated.
[[ "$service" == gh-actions-runner ]] && read -r -a args <<< "${DEPLOY_RUNNER_ENVS:-}"
export DEPLOY_LOCAL_HOST=homelab
unset HOMELAB_HOST
rc=0
if [[ "$script_name" == deploy.sh ]]; then
    (cd "$service_dir" && PATH="$SHIM_DIR:$PATH" bash "$service_dir/$script_name" "${args[@]}" < /dev/null) || rc=$?
else
    (cd "$service_dir" && bash "$service_dir/$script_name" "${args[@]}" < /dev/null) || rc=$?
fi
if (( rc != 0 )); then
    echo "✗ services/${service}/${script_name} exited ${rc}" >&2
    exit "$rc"
fi

step "[4/4] Reading the effect back"
for want in ${VERIFY[$service]}; do
    state="${want%%:*}" unit="${want#*:}"
    case "$state" in
        enabled) systemctl --user is-enabled --quiet "$unit" || fail "${unit} is not enabled after the run" ;;
        active)  systemctl --user is-active --quiet "$unit" || fail "${unit} is not active after the run" ;;
        system-enabled) systemctl is-enabled --quiet "$unit" || fail "${unit} is not enabled after the run" ;;
        system-active)  systemctl is-active --quiet "$unit" || fail "${unit} is not active after the run" ;;
        same)
            repo_path="${unit%%=*}" installed_path="${ROOTFS}${unit#*=}"
            cmp -s "$HOMELAB_REPO/$repo_path" "$installed_path" \
                || fail "${installed_path} is not ${repo_path} from the deploy copy after the run"
            ok "${installed_path} matches ${repo_path}"
            continue ;;
    esac
    ok "${unit} is ${state#system-}"
done

echo
echo "${service} deployed from ${head_sha:0:12}"
