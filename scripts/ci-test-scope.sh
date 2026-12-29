#!/usr/bin/env bash
# Decide which suites in .github/workflows/test.yml a change needs.
#
# Reads changed paths on stdin, one per line, and prints `<suite>=true|false` for every
# Test suite, ready to append to $GITHUB_OUTPUT. A shell suite is a step in the
# shell-suites job (GitHub-hosted), or in host-suites for the ones that test this box
#; a node suite (jit-dispatcher)
# is a group of steps of shell-suites, run on its path condition. Either way,
# a false suite never runs.
#
# An empty list means the diff could not be worked out, so everything runs. So does a
# change to the workflow or to this mapping. A path no suite reads runs nothing.
#
# A new suite needs a line in JOBS, a case below and a command in scripts/check.sh (which CI and
# `pnpm check` both run), or it never runs; scripts/test/check.bats fails when one is missing.
#
#   git diff --name-only "$base" "$head" | bash scripts/ci-test-scope.sh

set -euo pipefail

JOBS=(runner-node-guard runner-user-units runner-job-slots runner-memory runner-git-config deploy-branch jit-dispatcher jit-dispatcher-shell deploy-on-promotion)

declare -A run=()
seen=0

while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    seen=1
    case "$path" in
        .github/workflows/test.yml | scripts/ci-test-scope.sh | scripts/test/ci-test-scope.bats)
            for job in "${JOBS[@]}"; do run[$job]=1; done ;;
    esac
    case "$path" in
        # The installer test runs src/main.ts as its preflight, so source changes reach both suites.
        services/jit-dispatcher/*) run[jit-dispatcher]=1; run[jit-dispatcher-shell]=1 ;;
        services/catchup-lane/*) run[jit-dispatcher-shell]=1 ;;
        # install.sh pins the runner release refresh-template.sh downloads, and runner-env.sh writes
        # the template's .env; the jit-dispatcher shell suite copies both.
        services/gh-actions-runner/install.sh | services/gh-actions-runner/runner-env.sh)
            run[runner-user-units]=1; run[runner-job-slots]=1; run[jit-dispatcher-shell]=1 ;;
        services/gh-actions-runner/*) run[runner-user-units]=1; run[runner-job-slots]=1 ;;
        config/systemd/user/*) run[runner-user-units]=1 ;;
        scripts/runner-node-guard.sh) run[runner-node-guard]=1; run[jit-dispatcher-shell]=1 ;;
        scripts/test/runner-node-guard.bats) run[runner-node-guard]=1 ;;
        scripts/apply-runner-memory.sh | scripts/test/apply-runner-memory.bats | config/runner-memory/*)
            run[runner-memory]=1 ;;
        scripts/runner-git-config.sh | scripts/test/runner-git-config.test.sh) run[runner-git-config]=1 ;;
        scripts/promote.sh | scripts/test/deploy-branch.bats) run[deploy-branch]=1 ;;
        # The deploy-branch workflow, its path-to-service mapping, the runner script, the ssh and
        # rsync shims and their tests.
        .github/workflows/deploy.yml | .github/actionlint.yaml | scripts/deploy-plan.sh | scripts/deploy-service.sh \
            | scripts/deploy-base.sh | scripts/test/deploy-base.bats | scripts/check-deploy-concurrency.py \
            | scripts/deploy-local-shims/* | scripts/test/deploy-plan.bats | scripts/test/deploy-service.bats \
            | scripts/check-bws-keys.sh | scripts/test/check-bws-keys.bats)
            run[deploy-on-promotion]=1 ;;
        # Which workflow jobs run on a hosted runner.
        scripts/test/ci-runners.bats) run[ci-runners]=1 ;;
        # The README guard workflow and its wiring test.
        .github/workflows/readme-guard.yml | .github/workflows/lint.yml | scripts/test/readme-guard.bats) run[ci-runners]=1 ;;
        # The reload helper the unit-linking and unit-copying installers
        # source, and its test.
        scripts/systemd-user-reload.sh | scripts/test/systemd-user-reload.bats)
            run[runner-user-units]=1; run[jit-dispatcher-shell]=1 ;;
        # The guard, and the fixture every suite that runs a guarded script copies it through.
        scripts/require-deploy-checkout.sh | scripts/test-support/*)
            run[deploy-branch]=1; run[runner-user-units]=1; run[jit-dispatcher-shell]=1; run[deploy-on-promotion]=1 ;;
    esac
    # jit-dispatcher/deploy.sh runs the installer and copies these drop-ins in its bats.
    [[ "$path" == scripts/apply-runner-memory.sh || "$path" == config/runner-memory/* ]] && run[jit-dispatcher-shell]=1
    # ci-runners.bats reads where each job of these workflows runs.
    [[ "$path" == .github/workflows/deploy.yml ]] && run[ci-runners]=1
    # deploy-branch.bats checks that every deploy.sh and install*.sh calls the guard first.
    if [[ "$path" =~ ^services/[^/]+/(deploy|install[^/]*)\.sh$ ]]; then
        run[deploy-branch]=1
        # deploy-plan.sh --check: every installer is covered or manual.
        run[deploy-on-promotion]=1
    fi
done

for job in "${JOBS[@]}"; do
    if (( ! seen )) || [[ -n "${run[$job]:-}" ]]; then
        echo "$job=true"
    else
        echo "$job=false"
    fi
done
