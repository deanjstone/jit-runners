#!/usr/bin/env bash
# Promote a commit on main to production by fast-forwarding the deploy branch
# Pushing deploy is what the homelab deploy copy follows, and what
# every manual path in this repo is bound to.
#
#   scripts/promote.sh <sha|ref>            push <sha> to deploy, fast-forward only
#   scripts/promote.sh --dry-run <sha|ref>  show what would ship and the push, change nothing
#
# Rules it enforces:
#   - the target must already be on origin/main (any main SHA, not only a release tag)
#   - the target's commit message must not carry the skip-CI marker: GitHub runs no workflow
#     for a push whose head commit carries it, so nothing would deploy.
#     It refuses and names the nearest earlier commit that can be promoted
#   - deploy only moves forward: rollback is `git revert` on main, then a new promotion
#   - it runs from the owner's own credentials, never in GitHub Actions: a push made
#     with GITHUB_TOKEN does not trigger other workflows, so nothing would deploy
#
# Run it from a T3 approval-required thread or a terminal: the deploy gate asks for
# live approval there and denies it in every other permission mode (#548).
set -euo pipefail

REMOTE="${PROMOTE_REMOTE:-origin}"
dry_run=false

usage() {
  echo "usage: $0 [--dry-run] <sha|ref on $REMOTE/main>" >&2
  exit 2
}

[[ "${1:-}" == "--dry-run" ]] && { dry_run=true; shift; }
[[ $# -eq 1 ]] || usage
target_ref="$1"

if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  echo "promote: refusing to run in GitHub Actions. A push made with GITHUB_TOKEN" >&2
  echo "triggers no other workflow, so deploy would move and nothing would deploy." >&2
  echo "Run it locally, from an approval-required thread or a terminal." >&2
  exit 1
fi

git fetch --quiet "$REMOTE" main
# deploy is absent until the first promotion.
git fetch --quiet "$REMOTE" "+refs/heads/deploy:refs/remotes/$REMOTE/deploy" 2> /dev/null || true

# A bare branch name means the remote's copy of it, so `promote main` ships origin/main.
if git rev-parse --quiet --verify "refs/remotes/$REMOTE/$target_ref^{commit}" > /dev/null; then
  target_ref="$REMOTE/$target_ref"
fi
if ! sha="$(git rev-parse --quiet --verify "$target_ref^{commit}")"; then
  echo "promote: unknown commit '$1'" >&2
  exit 1
fi

if ! git merge-base --is-ancestor "$sha" "$REMOTE/main"; then
  echo "promote: $sha is not on $REMOTE/main. Merge it to main first." >&2
  exit 1
fi

# Move the current deploy tip up here: the marker check needs it to tell whether a safe
# ancestor is actually ahead of deploy.
current=""
if git rev-parse --quiet --verify "refs/remotes/$REMOTE/deploy" > /dev/null; then
  current="$(git rev-parse "refs/remotes/$REMOTE/deploy")"
fi

# GitHub runs no workflow for a push whose head commit carries the skip-CI marker (the
# release bot appends it to its version commit on main), so promoting such a commit deploys
# nothing, and the next promotion plans from the wrong base. Refuse it
# rather than ship a different SHA: the deploy gate approves the literal command, so the
# SHA must be the one the owner sees. Suggest the nearest first-parent ancestor without it.
# The pattern covers GitHub's five bracketed spellings and the skip-checks trailer.
carries_skip_ci_marker() {
  local message
  message="$(git log -1 --format=%B "$1")"
  grep -Eiq '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]' <<< "$message" \
    || grep -Eiq '^skip-checks:[[:space:]]*true' <<< "$message"
}

if [[ "$current" == "$sha" ]]; then
  echo "promote: deploy is already at $sha. Nothing to do."
  exit 0
fi

if carries_skip_ci_marker "$sha"; then
  echo "promote: $sha carries the skip-CI marker in its commit message." >&2
  echo "GitHub runs no workflow for a push whose head commit carries it, so promoting this" >&2
  echo "commit would deploy nothing, and the next promotion would plan from the wrong base." >&2
  safe=""
  while IFS= read -r candidate; do
    [[ "$candidate" == "$sha" ]] && continue
    # Stop at the deploy tip: anything at or behind it is already deployed.
    if [[ -n "$current" ]] && git merge-base --is-ancestor "$candidate" "$current"; then
      break
    fi
    if ! carries_skip_ci_marker "$candidate"; then
      safe="$candidate"
      break
    fi
  done < <(git rev-list --first-parent "$sha")
  if [[ -n "$safe" ]]; then
    echo "The nearest commit ahead of deploy without the marker is $safe. Promote that instead:" >&2
    echo "  scripts/promote.sh $safe" >&2
  else
    echo "There is no deployable commit ahead of deploy: everything between deploy and $sha" >&2
    echo "carries the marker. Wait for a change to land on main, then promote that." >&2
  fi
  exit 1
fi

if [[ -n "$current" ]] && ! git merge-base --is-ancestor "$current" "$sha"; then
  echo "promote: $sha is not a fast-forward of deploy ($current)." >&2
  echo "deploy never moves backwards. To roll back, revert on main and promote the revert:" >&2
  echo "  git revert <bad-sha>   # on a branch, then PR and merge to main" >&2
  echo "  scripts/promote.sh <the revert's SHA on main>" >&2
  exit 1
fi

if [[ -z "$current" ]]; then
  echo "promote: creating deploy at $sha (first promotion)."
else
  echo "promote: deploy $current -> $sha. Shipping:"
  git log --oneline "$current..$sha"
fi

push=(git push "$REMOTE" "$sha:refs/heads/deploy")
if $dry_run; then
  echo "dry run, would run: ${push[*]}"
  exit 0
fi
"${push[@]}"
echo "promote: done. The homelab deploy copy picks it up within 15 minutes once it is installed."
