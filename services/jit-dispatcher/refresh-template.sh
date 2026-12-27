#!/usr/bin/env bash
# Put the GitHub Actions runner release that gh-actions-runner/install.sh pins into the JIT
# dispatcher's template directory. The dispatcher copies this
# directory for every job, so there is one install to upgrade and one set of shims to fix.
#
#   bash services/jit-dispatcher/refresh-template.sh            download, extract, configure
#   bash services/jit-dispatcher/refresh-template.sh --check    exit 1 if the template is missing or at another version
#
# The version comes from RUNNER_VERSION in install.sh, so bumping that one line moves both the
# standing runners and the template. An older runner self-updates before its first job, and every
# update re-flattens the bundled npm shims, so keep the template at the current release.
#
# A new template is built beside the old one and swapped in only once it is a runner, so a failed
# download never leaves the dispatcher without one. Copies already made for running jobs are hard
# links to the old files and are unaffected.
set -euo pipefail

# A manual install or deploy ships only what the deploy branch holds.
bash "$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/require-deploy-checkout.sh"

SERVICE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(cd "${SERVICE_DIR}/../.." && pwd -P)"
RUNNER_SERVICE_DIR="${REPO_DIR}/services/gh-actions-runner"
TEMPLATE_DIR="${JIT_TEMPLATE_DIR:-${HOME}/.local/share/jit-runner-template}"

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }
bad()  { echo "  ✗ $*" >&2; }

check_only=0
case "${1:-}" in
  "") ;;
  --check) check_only=1 ;;
  *) echo "usage: $(basename "$0") [--check]" >&2; exit 2 ;;
esac

# Only ever remove a directory that is plainly a template: never a path an env var got wrong.
[[ "$(basename "${TEMPLATE_DIR}")" == jit-runner-template* ]] || {
  bad "refusing JIT_TEMPLATE_DIR=${TEMPLATE_DIR}: its name must start with jit-runner-template"
  exit 1
}

VERSION="$(sed -n 's/^RUNNER_VERSION="\(.*\)"/\1/p' "${RUNNER_SERVICE_DIR}/install.sh")"
[[ -n "${VERSION}" ]] || { bad "no RUNNER_VERSION found in ${RUNNER_SERVICE_DIR}/install.sh"; exit 1; }
CURRENT="$(cat "${TEMPLATE_DIR}/.version" 2>/dev/null || true)"

if (( check_only )); then
  if [[ "${CURRENT}" == "${VERSION}" ]]; then
    ok "template is at ${VERSION}"
    exit 0
  fi
  bad "template is ${CURRENT:-missing}, install.sh pins ${VERSION}"
  exit 1
fi

NEW_DIR="${TEMPLATE_DIR}.new"
OLD_DIR="${TEMPLATE_DIR}.old"
trap 'rm -rf "${NEW_DIR}"' EXIT

if [[ "${CURRENT}" == "${VERSION}" ]]; then
  step "Runner template"
  ok "already at ${VERSION}: ${TEMPLATE_DIR}"
else
  step "[1/3] Downloading actions-runner v${VERSION}"
  rm -rf "${NEW_DIR}"
  mkdir -p "${NEW_DIR}"
  curl -fsSL -o "${NEW_DIR}/runner.tar.gz" \
    "https://github.com/actions/runner/releases/download/v${VERSION}/actions-runner-linux-x64-${VERSION}.tar.gz"
  tar xzf "${NEW_DIR}/runner.tar.gz" -C "${NEW_DIR}"
  rm -f "${NEW_DIR}/runner.tar.gz"
  for required in run.sh bin/Runner.Listener; do
    [[ -e "${NEW_DIR}/${required}" ]] || { bad "the download has no ${required}: not a runner release"; exit 1; }
  done
  echo "${VERSION}" > "${NEW_DIR}/.version"
  ok "extracted v${VERSION}"

  step "[2/3] Swapping it in"
  mkdir -p "$(dirname "${TEMPLATE_DIR}")"
  rm -rf "${OLD_DIR}"
  [[ ! -e "${TEMPLATE_DIR}" ]] || mv "${TEMPLATE_DIR}" "${OLD_DIR}"
  mv "${NEW_DIR}" "${TEMPLATE_DIR}"
  rm -rf "${OLD_DIR}"
  ok "${TEMPLATE_DIR} is v${VERSION}"
fi

step "[3/3] Configuring the template"
bash "${RUNNER_SERVICE_DIR}/runner-env.sh" --template "${TEMPLATE_DIR}"
# A release ships the bundled npm shims flattened; the guard restores them as symlinks.
if bash "${REPO_DIR}/scripts/runner-node-guard.sh"; then
  ok "node shims and PATH correct"
else
  bad "runner-node-guard.sh reported a problem it could not repair (see above)"
fi
