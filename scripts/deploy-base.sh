#!/usr/bin/env bash
# Print the SHA .github/workflows/deploy.yml diffs from to work out what to deploy
# Errors go to stderr with a non-zero exit; stdout carries the SHA only.
#
#   push              the head SHA of the newest successful run of this workflow on `deploy`,
#                     other than the one being deployed. A run that failed leaves
#                     its services undeployed, so diffing from its tip would skip them. With no
#                     such run, github.event.before: what `deploy` moved over.
#   workflow_dispatch the replay of a promotion that ran no workflow (GitHub runs none for a
#                     push whose head commit carries the skip-CI marker). `base` is the SHA to
#                     diff from; with none, the same newest successful run as a push.
#   a rollback        a workflow_dispatch at a release tag (the hub's "Roll back" card,
#                     argus#1177), ROLLBACK_TAG=vX.Y.Z. What to redeploy is what differs between
#                     the tag and the tip of `deploy`: the services changed since that release.
#                     The base is the tag's commit; `--after` prints the tip to diff to. The tag
#                     must be a commit `deploy` already held, and not the tip itself.
#
#   bash scripts/deploy-base.sh           the SHA to diff from
#   bash scripts/deploy-base.sh --after   the SHA to diff to: AFTER, or for a rollback the tip
#                                         of `deploy`
#
# Environment:
#   EVENT_NAME           github.event_name
#   AFTER                github.sha: the tip being deployed (for a rollback, the tag's commit)
#   BEFORE               github.event.before (push)
#   INPUT_BASE           the dispatch input `base`, may be empty
#   GITHUB_REPOSITORY    owner/repo (or GH_REPO); WORKFLOW_FILE defaults to deploy.yml
#   ROLLBACK_TAG         a release tag name, set only for a dispatch at a tag; empty otherwise
#   DEPLOY_REF           where `deploy` is in this checkout (default origin/deploy)
#
# Run from a checkout with full history, as the plan job's is.
set -euo pipefail

fail() {
  echo "deploy-base: $*" >&2
  exit 1
}

event="${EVENT_NAME:-}"
after="${AFTER:-}"
repo="${GITHUB_REPOSITORY:-${GH_REPO:-}}"
workflow="${WORKFLOW_FILE:-deploy.yml}"

rollback_tag="${ROLLBACK_TAG:-}"
deploy_ref="${DEPLOY_REF:-origin/deploy}"
want_after=0
[[ "${1:-}" == --after ]] && want_after=1

[[ -n "$after" ]] || fail "AFTER (the SHA being deployed) is not set."

# A rollback: the tag's commit to the tip of deploy. Fails closed on anything else.
if [[ -n "$rollback_tag" ]]; then
  [[ "$event" == workflow_dispatch ]] \
    || fail "ROLLBACK_TAG is set but the event is '$event': only a dispatch at a release tag rolls back."
  [[ "$rollback_tag" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+|rollback-[0-9a-f]{12})$ ]] \
    || fail "ROLLBACK_TAG=$rollback_tag is not a release tag (vX.Y.Z) or a rollback tag (rollback-<12 hex>)."
  [[ -z "${INPUT_BASE:-}" ]] \
    || fail "a rollback takes no base: it diffs the release tag against the tip of deploy."
  tag_sha="$(git rev-parse --verify --quiet "refs/tags/${rollback_tag}^{commit}")" \
    || fail "this checkout has no tag $rollback_tag."
  [[ "$tag_sha" == "$after" ]] \
    || fail "$after is not the commit of tag $rollback_tag ($tag_sha): the dispatch ref and the tag disagree."
  if [[ "$rollback_tag" == rollback-* && "$tag_sha" != "${rollback_tag#rollback-}"* ]]; then
    fail "tag $rollback_tag does not name its own commit ($tag_sha)."
  fi
  tip="$(git rev-parse --verify --quiet "${deploy_ref}^{commit}")" \
    || fail "$deploy_ref is not in this checkout, so what deploy holds cannot be read. Guessing would deploy every service."
  git merge-base --is-ancestor "$tag_sha" "$tip" \
    || fail "$rollback_tag ($tag_sha) was never promoted: $deploy_ref does not hold it."
  [[ "$tag_sha" != "$tip" ]] \
    || fail "$rollback_tag is the commit $deploy_ref already sits at: nothing to roll back."
  if (( want_after )); then echo "$tip"; else echo "$tag_sha"; fi
  exit 0
fi

# Outside a rollback the commit to diff to is the one being deployed.
if (( want_after )); then
  echo "$after"
  exit 0
fi

require_ancestor() {
  local base="$1"
  git merge-base --is-ancestor "$base" "$after" \
    || fail "$base is not an ancestor of $after. A replay diffs forward along deploy's history; pass base as an earlier SHA on deploy."
}

# The head SHA of the newest successful run of this workflow on `deploy`, other than the one being
# deployed; empty when there is none. An API failure fails the script rather than guessing.
last_successful_sha() {
  [[ -n "$repo" ]] || fail "GITHUB_REPOSITORY is not set, so the last successful run cannot be looked up; rerun and pass base."
  local runs
  runs="$(gh api "repos/$repo/actions/workflows/$workflow/runs?branch=deploy&status=success&per_page=20")" \
    || fail "could not list the successful runs of $workflow; rerun and pass base."
  jq -r --arg after "$after" '
    [.workflow_runs[]
      | select(.conclusion == "success" and .head_branch == "deploy" and .head_sha != $after)]
    | (.[0].head_sha // empty)' <<< "$runs" \
    || fail "could not read the run list for $workflow; rerun and pass base."
}

case "$event" in
  push)
    before="${BEFORE:-}"
    if [[ -z "$before" || "$before" =~ ^0+$ ]]; then
      fail "the push has no before SHA (a first push to deploy). Guessing would deploy every service."
    fi
    git cat-file -e "${before}^{commit}" 2> /dev/null \
      || fail "the push's before SHA $before is not in the history of this checkout. Guessing would deploy every service."
    base="$(last_successful_sha)"
    if [[ -z "$base" ]]; then
      echo "$before"
      exit 0
    fi
    git cat-file -e "${base}^{commit}" 2> /dev/null \
      || fail "the last successful run's SHA $base is not in the history of this checkout; rerun and pass base."
    require_ancestor "$base"
    echo "$base"
    ;;

  workflow_dispatch)
    input="${INPUT_BASE:-}"
    if [[ -n "$input" ]]; then
      [[ "$input" =~ ^[0-9a-fA-F]{7,40}$ ]] || fail "base '$input' is not a commit SHA (7 to 40 hex characters)."
      base="$(git rev-parse --verify --quiet "${input}^{commit}")" \
        || fail "base $input is not in the history of this checkout."
      require_ancestor "$base"
      echo "$base"
      exit 0
    fi

    base="$(last_successful_sha)"
    [[ -n "$base" ]] \
      || fail "no earlier successful run of $workflow on deploy to start from. Rerun and pass base: the SHA that last deployed."
    git cat-file -e "${base}^{commit}" 2> /dev/null \
      || fail "the last successful run's SHA $base is not in the history of this checkout; rerun and pass base."
    require_ancestor "$base"
    echo "$base"
    ;;

  *)
    fail "unsupported event '$event'. Only push and workflow_dispatch plan a deploy."
    ;;
esac
