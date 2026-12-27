#!/usr/bin/env bash
# Test fixture: turn <repo-dir> into a git checkout whose HEAD is what its origin's
# deploy branch holds, so a script copied into it passes scripts/require-deploy-checkout.sh.
# Tests that run a copy of an install.sh or deploy.sh in a scratch directory call this first.
#
#   make-deploy-checkout.sh <repo-dir>
#
# The origin is a bare repo beside the checkout (<repo-dir>.origin.git). The guard, the links registry and the
# systemd reload helper are committed under scripts/; files the test adds afterwards stay
# untracked, which the guard ignores.
set -euo pipefail

repo="${1:?usage: make-deploy-checkout.sh <repo-dir>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

mkdir -p "$repo/scripts"
git init -q -b main "$repo"
# Scratch fixture repo: ignore host-global git hooks (e.g. branch-guard on homelab runners).
git -C "$repo" config core.hooksPath /dev/null
cp "$here/../require-deploy-checkout.sh" "$repo/scripts/require-deploy-checkout.sh"
# The installers that link systemd user units source this.
cp "$here/../systemd-user-reload.sh" "$repo/scripts/systemd-user-reload.sh"
# The links registry sits at the repo root, where jit-dispatcher's settings and the scripts' helpers
# read it.
cp "$here/../../links.json" "$repo/links.json"
cp "$here/../links.sh" "$here/../render-links.sh" "$here/../tailnet-origin.sh" "$repo/scripts/"
# The installers that need a private value source this and render their .env from BWS.
cp "$here/../service-env.sh" "$here/../render-service-env.sh" "$repo/scripts/"
# A rendered .env is never tracked, and render-service-env.sh refuses a target that is not ignored.
printf '.env\n' > "$repo/.gitignore"
git -C "$repo" add scripts links.json .gitignore
git -C "$repo" commit -q -m "deploy guard"
git init -q --bare -b main "$repo.origin.git"
git -C "$repo" remote add origin "$repo.origin.git"
git -C "$repo" push -q origin HEAD:main HEAD:deploy
