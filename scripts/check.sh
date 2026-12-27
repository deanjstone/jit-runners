#!/usr/bin/env bash
# The check an agent runs before every push to main, and the command CI's suites run
# One list of suites, so a green local check and a green CI run mean the
# same thing. `pnpm check` runs it.
#
# Usage: scripts/check.sh [phase...]
#        scripts/check.sh --list [phase]
#   phases, in order: lint shell node host
#     lint   ShellCheck over the tracked shell scripts, the scrub scan for
#            private values in the tree, then type-aware oxlint (`pnpm lint`)
#     shell  the bats and shell suites that need nothing from this box
#     node   the jit-dispatcher suite (typecheck, tests)
#     host   the suites that test this box's own systemd and runner (runner-prune and the
#            job-shell tool check, runner-memory); CI runs them on the homelab runner
#   no phase: all of them. --list prints `<phase> <suite> <label>` for every suite, and
#   exits.
#
# Scope: only the suites a change needs. The changed paths are what differs from CHECK_BASE
# (default origin/main) in commits, in the working tree and in untracked files, and
# scripts/ci-test-scope.sh maps them to suites. A list that cannot be worked out (no base to
# compare with) or an empty one selects every suite. Lint runs unless every changed path is a
# Markdown file or under docs/.
#
# Knobs, set by CI and by a person who wants to match it:
#   CHECK_SCOPE   affected (default) or all
#   CHECK_BASE    the ref or SHA the change is measured against (default origin/main); CI sets
#                 the PR base, or the SHA before the push
#   CHECK_SUITES  space-separated `<phase>/<suite>` names (see --list): run exactly those and
#                 nothing else, whatever changed. Lint does not run, and no phase may be named
#                 too. CI's per-suite steps run one each.
#
# A suite that fails does not stop the others: each runs under its own name, the failures are
# listed at the end, and the exit status is 1. The last line of a passing run is
# `check: pass <short sha>`.
#
# Tests only: CHECK_DRY_RUN=1 echoes each suite's label instead of running it, and
# CHECK_DRY_RUN_FAIL=<suite> makes that suite fail in a dry run.
set -uo pipefail

builtin cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

# One full check at a time per host: two overlapping gates made
# systemd-oomd kill agent scopes. The re-exec waits for the host lock (HEAVY_LOCK_TIMEOUT,
# default 3600 s, then exit 75) and runs this script with HEAVY_LOCK_HELD=1 so it does not
# wait again. scripts/heavy-lock.sh is vendored from dotfiles-old.
# `--list` and CHECK_DRY_RUN=1 run no suite, so they do not wait for it.
if [ "${HEAVY_LOCK_HELD:-}" != 1 ] && [ "${1:-}" != --list ] && [ -z "${CHECK_DRY_RUN:-}" ]; then
  exec bash "$PWD/scripts/heavy-lock.sh" bash "$PWD/scripts/check.sh" "$@"
fi

ALL_PHASES=(lint shell node host)

# phase|suite|label|command. The suite is the name scripts/ci-test-scope.sh selects it by; a
# suite may have several commands. Each command runs from the repo root under bash.
REGISTRY=(
  'shell|jit-dispatcher-shell|jit-dispatcher-shell|bats services/jit-dispatcher/test-install.bats services/jit-dispatcher/test-deploy.bats services/jit-dispatcher/test-refresh-template.bats services/jit-dispatcher/test-trivy-refresh.bats services/jit-dispatcher/test-lease-job-slots.bats services/jit-dispatcher/test-dispatcher-watch.bats'
  'shell|runner-node-guard|runner-node-guard|bats scripts/test/runner-node-guard.bats'
  'shell|runner-user-units|runner-user-units|bats services/gh-actions-runner/test-install-user-units.bats services/gh-actions-runner/test-deploy.bats services/gh-actions-runner/test-runner-version.bats'
  'shell|runner-job-slots|runner-job-slots: job-slot and runner-env|bats services/gh-actions-runner/test-job-slot.bats services/gh-actions-runner/test-runner-env.bats services/gh-actions-runner/test-job-started.bats services/gh-actions-runner/test-runner-leftovers.bats'
  'shell|runner-job-slots|runner-job-slots: runner-watchdog|bats services/gh-actions-runner/test-runner-watchdog.bats services/gh-actions-runner/test-runner-watchdog-jit.bats services/gh-actions-runner/test-runner-watchdog-unenrolled.bats'
  'shell|runner-job-slots|runner-job-slots: ci-tools check|bats services/gh-actions-runner/test-ci-tools.bats'
  'shell|runner-git-config|runner-git-config|bash scripts/test/runner-git-config.test.sh'
  'shell|deploy-on-promotion|deploy-on-promotion|bats scripts/test/deploy-plan.bats scripts/test/deploy-service.bats scripts/test/deploy-base.bats scripts/test/check-bws-keys.bats'
  'shell|deploy-on-promotion|deploy-concurrency: every deploy-push workflow has a concurrency block or an exemption|python3 scripts/check-deploy-concurrency.py'
  'shell|deploy-branch|deploy-branch|bats scripts/test/deploy-branch.bats'
  'node|jit-dispatcher|jit-dispatcher|(cd services/jit-dispatcher && pnpm install --frozen-lockfile && pnpm typecheck && pnpm test)'
  'host|runner-job-slots|runner-job-slots: runner-prune|bats services/gh-actions-runner/test-runner-prune.bats'
  'host|runner-job-slots|runner-job-slots: ci-tools on the runner|bash services/gh-actions-runner/check-ci-tools.sh'
  'host|runner-memory|runner-memory|bats scripts/test/apply-runner-memory.bats'
)

# The service trees `pnpm lint` reads; type-aware linting needs each one's @types/node.
LINT_TREES=(. services/jit-dispatcher)

usage_error() {
  echo "check: $1" >&2
  exit 2
}

valid_phase() {
  local phase
  for phase in "${ALL_PHASES[@]}"; do
    [[ "$phase" == "$1" ]] && return 0
  done
  return 1
}

list_suites() {
  local entry phase suite label
  for entry in "${REGISTRY[@]}"; do
    IFS='|' read -r phase suite label _ <<< "$entry"
    [[ -z "${1:-}" || "$phase" == "$1" ]] && echo "$phase $suite $label"
  done
}

if [[ "${1:-}" == --list ]]; then
  if [[ -n "${2:-}" ]] && ! valid_phase "$2"; then
    usage_error "unknown phase '$2' (${ALL_PHASES[*]})"
  fi
  list_suites "${2:-}"
  exit 0
fi

scope="${CHECK_SCOPE:-affected}"
base="${CHECK_BASE:-origin/main}"
case "$scope" in
  affected | all) ;;
  *) usage_error "unknown CHECK_SCOPE '$scope' (affected or all)" ;;
esac

phases=("$@")
suites_wanted=()
if [[ -n "${CHECK_SUITES:-}" ]]; then
  [[ ${#phases[@]} -eq 0 ]] || usage_error "CHECK_SUITES and a phase argument are exclusive"
  read -r -a suites_wanted <<< "$CHECK_SUITES"
  known_pairs=$(list_suites | awk '{print $1 "/" $2}' | sort -u)
  for wanted in "${suites_wanted[@]}"; do
    grep -qxF "$wanted" <<< "$known_pairs" \
      || usage_error "unknown suite '$wanted' in CHECK_SUITES (<phase>/<suite>, see --list)"
  done
fi
if [[ ${#phases[@]} -eq 0 ]]; then
  phases=("${ALL_PHASES[@]}")
fi
for phase in "${phases[@]}"; do
  valid_phase "$phase" || usage_error "unknown phase '$phase' (${ALL_PHASES[*]})"
done

# --- scope: which suites the change needs ------------------------------------

declare -A selected=()
run_everything=0
docs_only=0

resolve_scope() {
  local changed suite_line
  if [[ ${#suites_wanted[@]} -gt 0 ]]; then
    return
  fi
  if [[ "$scope" == all ]]; then
    run_everything=1
    return
  fi
  if ! git rev-parse --quiet --verify "${base}^{commit}" > /dev/null; then
    echo "check: no $base to compare with, running every suite" >&2
    run_everything=1
    return
  fi
  local committed working untracked
  if ! committed=$(git diff --name-only "${base}...HEAD") \
    || ! working=$(git diff --name-only HEAD) \
    || ! untracked=$(git ls-files --others --exclude-standard); then
    echo "check: could not diff against $base, running every suite" >&2
    run_everything=1
    return
  fi
  changed="$committed"$'\n'"$working"$'\n'"$untracked"
  changed=$(sort -u <<< "$changed" | sed '/^$/d')
  if [[ -z "$changed" ]]; then
    echo "check: nothing changed against $base, running every suite" >&2
    run_everything=1
    return
  fi
  if ! grep -qvE '(\.md$|^docs/)' <<< "$changed"; then
    docs_only=1
  fi
  while IFS= read -r suite_line; do
    [[ "$suite_line" == *=true ]] && selected["${suite_line%=true}"]=1
  done < <(bash scripts/ci-test-scope.sh <<< "$changed")
  echo "check: changed against $base:" >&2
  sed 's/^/  /' <<< "$changed" >&2
}

resolve_scope

# --- running -----------------------------------------------------------------

failed=()

begin_group() { [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::group::$1" || echo "== $1"; }
end_group() { [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::endgroup::"; return 0; }

# run_one <suite> <label> <command>: runs one command under its own name; a failure is recorded,
# never fatal, so the suites after it still run.
run_one() {
  local suite="$1" label="$2" command="$3"
  local exit_code
  begin_group "$label"
  if [[ -n "${CHECK_DRY_RUN:-}" ]]; then
    echo "[dry run] $label"
    if [[ "${CHECK_DRY_RUN_FAIL:-}" == "$suite" ]]; then exit_code=1; else exit_code=0; fi
  else
    bash -c "$command"
    exit_code=$?
  fi
  end_group
  if [[ "$exit_code" -ne 0 ]]; then
    [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::error::$label failed"
    failed+=("$label")
  fi
}

# install_if_missing <dir>: a lint tree without node_modules is installed from its lockfile.
install_if_missing() {
  [[ -d "$1/node_modules" ]] && return 0
  (builtin cd "$1" && pnpm install --frozen-lockfile)
}

run_lint() {
  if [[ ${#suites_wanted[@]} -gt 0 ]]; then
    return
  fi
  if [[ "$run_everything" -eq 0 && "$docs_only" -eq 1 ]]; then
    echo "check: lint skipped, docs only"
    return
  fi
  if [[ -n "${CHECK_DRY_RUN:-}" ]]; then
    run_one shellcheck "shellcheck" ""
    run_one oxlint "oxlint" ""
    return
  fi
  if command -v shellcheck > /dev/null; then
    run_one shellcheck "shellcheck (warning and above)" \
      "git ls-files -z '*.sh' '*.bash' | xargs -0 shellcheck --severity=warning"
  else
    echo "check: shellcheck is not installed; CI's ShellCheck job still runs it" >&2
  fi
  if command -v gitleaks > /dev/null; then
    run_one scrub-scan "scrub-scan (private values in the tree)" "bash scripts/scrub-scan.sh"
  else
    echo "check: gitleaks is not installed; CI's Scrub scan step still runs it" >&2
  fi
  local tree
  for tree in "${LINT_TREES[@]}"; do
    install_if_missing "$tree" || failed+=("pnpm install in $tree")
  done
  run_one oxlint "oxlint (type-aware)" "pnpm lint"
}

# run_suite <suite> <label> <command>: a suite runs under the zero-test guard, so a run that
# executes no tests fails.
run_suite() {
  local suite="$1" label="$2" command="$3"
  run_one "$suite" "$label" "bash $PWD/scripts/test-nonempty.sh $(printf '%q' "$command")"
}

run_suites() {
  local phase="$1" entry entry_phase suite label command wanted wanted_here
  for entry in "${REGISTRY[@]}"; do
    IFS='|' read -r entry_phase suite label command <<< "$entry"
    [[ "$entry_phase" == "$phase" ]] || continue
    if [[ ${#suites_wanted[@]} -gt 0 ]]; then
      wanted_here=0
      for wanted in "${suites_wanted[@]}"; do
        [[ "$wanted" == "$phase/$suite" ]] && wanted_here=1
      done
      [[ "$wanted_here" -eq 1 ]] || continue
      run_suite "$suite" "$label" "$command"
    elif [[ "$run_everything" -eq 1 || -n "${selected[$suite]:-}" ]]; then
      run_suite "$suite" "$label" "$command"
    fi
  done
}

for phase in "${phases[@]}"; do
  case "$phase" in
    lint) run_lint ;;
    *) run_suites "$phase" ;;
  esac
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "check: fail ${failed[*]}"
  exit 1
fi
echo "check: pass $(git rev-parse --short HEAD)"
