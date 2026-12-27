#!/usr/bin/env bash
# Install the system tools CI jobs expect on homelab, so no job runs apt or
# downloads a toolchain itself (ADR-008). Idempotent; re-run after a rebuild.
#
#   apt packages            every package in ci-tools.list (sqlite3, bats, jq): the tools CI
#                           shells out to. A copy in ~/.local/bin is not enough, because a runner
#                           job shell never has that directory on its PATH.
#   PowerShell 7 + Pester   config and sys-admin run their Pester suites
#                           here instead of on windows-latest.
#                           Tests tagged `Windows` are excluded on Linux.
#
# pwsh comes from the official release tarball rather than Microsoft's apt repo,
# so there is no extra apt source to keep signed and no dpkg lock to wait on.
#
# It finishes with check-ci-tools.sh, which looks every command in ci-tools.list up with only the
# system PATH, the way a job shell does, and exits 1 if one is missing.
#
#   bash ~/repos/jit-runners/services/gh-actions-runner/provision-ci-tools.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PWSH_VERSION="${PWSH_VERSION:-7.6.6}"
PESTER_VERSION="${PESTER_VERSION:-6.2.0}"
PWSH_DIR="/opt/microsoft/powershell/${PWSH_VERSION}"

step() { echo; echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }

step "[1/4] apt packages from ci-tools.list"
missing_packages=()
while read -r package; do
  if dpkg -s "${package}" > /dev/null 2>&1; then
    ok "${package} already installed"
  else
    missing_packages+=("${package}")
  fi
done < <(bash "${HERE}/check-ci-tools.sh" --apt-packages)
if [[ ${#missing_packages[@]} -gt 0 ]]; then
  sudo apt-get install -y "${missing_packages[@]}"
  ok "installed ${missing_packages[*]}"
fi

step "[2/4] PowerShell ${PWSH_VERSION}"
if [[ -x "${PWSH_DIR}/pwsh" ]]; then
  ok "already installed at ${PWSH_DIR}"
else
  tmp="$(mktemp -d)"
  trap 'rm -rf "${tmp}"' EXIT
  curl -fsSL -o "${tmp}/pwsh.tar.gz" \
    "https://github.com/PowerShell/PowerShell/releases/download/v${PWSH_VERSION}/powershell-${PWSH_VERSION}-linux-x64.tar.gz"
  mkdir -p "${tmp}/pwsh"
  tar xzf "${tmp}/pwsh.tar.gz" -C "${tmp}/pwsh"
  chmod +x "${tmp}/pwsh/pwsh"
  sudo mkdir -p "$(dirname "${PWSH_DIR}")"
  sudo mv "${tmp}/pwsh" "${PWSH_DIR}"
  ok "installed to ${PWSH_DIR}"
fi
# /usr/local/bin is on every runner's PATH (runner-env.sh); ~/.local/bin is not.
sudo ln -sfn "${PWSH_DIR}/pwsh" /usr/local/bin/pwsh
ok "/usr/local/bin/pwsh → $(readlink /usr/local/bin/pwsh)"

step "[3/4] Pester ${PESTER_VERSION} for $(whoami)"
pwsh -NoProfile -NonInteractive -Command "
  if (Get-Module -ListAvailable Pester | Where-Object Version -eq '${PESTER_VERSION}') {
    'already installed'
  } else {
    Install-Module -Name Pester -RequiredVersion ${PESTER_VERSION} -Force -SkipPublisherCheck -Scope CurrentUser
    'installed'
  }" | sed 's/^/  ✓ Pester /'

step "[4/4] a job shell finds every tool in ci-tools.list"
bash "${HERE}/check-ci-tools.sh"
