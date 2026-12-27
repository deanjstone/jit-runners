#!/usr/bin/env bash
# Keep one Trivy binary and one Trivy vulnerability database on this box, for every CI job to read
# Run every six hours by trivy-refresh.timer; safe to run by hand.
#
# Why. aquasecurity/trivy-action sets TRIVY_CACHE_DIR from its `cache-dir` input on its own step, so
# nothing the dispatcher puts in a runner's .env can move it, and the default is inside the job's
# throwaway workspace. Every audit job therefore downloaded the database again: 132 MB over the wire,
# 1.6 GB of trivy.db written to the disk, 65 s on this HDD. On 6 Nov that write hit "no space left on
# device" twice (a wiki repo's PR), and the log blamed mirror.gcr.io.
#
# What jobs read.
#   <tool cache>/trivy                 a symlink to the newest generation. A workflow passes this as
#                                      trivy-action's `cache-dir`, with TRIVY_SKIP_DB_UPDATE=true.
#   <tool cache>/trivy.generations/    one directory per download, named by UTC time. The two newest stay:
#                                      a job that began on the older one is still reading it.
#   ~/.local/bin/trivy-bin/trivy       the binary, where aquasecurity/setup-trivy puts it. A job that
#                                      sets skip-setup-trivy puts that directory on its PATH and does
#                                      not pull 42 MB from the Actions cache.
#
# The database is never written in place. trivy.db is memory-mapped by every scan reading it, so a
# download over the top of it would corrupt them. Each refresh downloads into a new generation and
# repoints the symlink with one rename, and a failed download leaves the working one as it was.
#
#   bash services/jit-dispatcher/trivy-refresh.sh
#
# Settings (environment, all optional):
#   JIT_TOOL_CACHE_DIR          the dispatcher's shared tool cache (default ~/.cache/jit-dispatcher/tool-cache)
#   TRIVY_BIN_DIR               where the binary lives (default ~/.local/bin/trivy-bin)
#   TRIVY_VERSION, TRIVY_SHA256 the release to install and its Linux-64bit tarball's checksum. Bump both,
#                               and `version:` in each workflow's trivy-action step, together.
#   TRIVY_MAX_AGE_HOURS         download again when the database is older (default 12)
#   TRIVY_MIN_FREE_MB           refuse to download with less free (default 4096: two 1.6 GB generations)
#   TRIVY_DOWNLOAD_ATTEMPTS     tries per refresh (default 3), TRIVY_RETRY_SLEEP_SEC apart (default 30)
set -euo pipefail

TOOL_CACHE="${JIT_TOOL_CACHE_DIR:-${HOME}/.cache/jit-dispatcher/tool-cache}"
ROOT="${TOOL_CACHE}/trivy"
GENERATIONS="${TOOL_CACHE}/trivy.generations"
BIN_DIR="${TRIVY_BIN_DIR:-${HOME}/.local/bin/trivy-bin}"
PINNED_VERSION="0.70.0"
PINNED_SHA256="8b4376d5d6befe5c24d503f10ff136d9e0c49f9127a4279fd110b727929a5aa9"
VERSION="${TRIVY_VERSION:-${PINNED_VERSION}}"
MAX_AGE_HOURS="${TRIVY_MAX_AGE_HOURS:-12}"
MIN_FREE_MB="${TRIVY_MIN_FREE_MB:-4096}"
ATTEMPTS="${TRIVY_DOWNLOAD_ATTEMPTS:-3}"
RETRY_SLEEP_SEC="${TRIVY_RETRY_SLEEP_SEC:-30}"
GENERATION_NAME='^[0-9]{8}T[0-9]{6}Z$'

say()  { echo "trivy-refresh: $*"; }
fail() { echo "trivy-refresh: $*" >&2; exit 1; }

mkdir -p "${TOOL_CACHE}" "${GENERATIONS}"

exec 9> "${TOOL_CACHE}/.trivy-refresh.lock"
if ! flock -n 9; then
  say "another refresh is already running: nothing to do"
  exit 0
fi

if [[ -e "${ROOT}" && ! -L "${ROOT}" ]]; then
  fail "${ROOT} is a real directory, not the symlink jobs follow. Something wrote its own cache there; move it aside and run again"
fi

# --- the binary -------------------------------------------------------------------------------------
installed_version="$("${BIN_DIR}/trivy" --version 2> /dev/null | sed -n 's/^Version: *//p' | head -n 1 || true)"
if [[ "${installed_version}" == "${VERSION}" ]]; then
  say "trivy ${VERSION} is installed at ${BIN_DIR}/trivy"
else
  sha256="${TRIVY_SHA256:-}"
  if [[ -z "${sha256}" && "${VERSION}" == "${PINNED_VERSION}" ]]; then sha256="${PINNED_SHA256}"; fi
  [[ -n "${sha256}" ]] || fail "no checksum for trivy ${VERSION}: set TRIVY_SHA256 to the Linux-64bit tarball's sha256"
  work="$(mktemp -d "${TOOL_CACHE}/.trivy-download.XXXXXX")"
  trap 'rm -rf -- "${work}"' EXIT
  say "installing trivy ${VERSION} (found: ${installed_version:-none})"
  curl -fsSL --retry 3 -o "${work}/trivy.tar.gz" "https://github.com/aquasecurity/trivy/releases/download/v${VERSION}/trivy_${VERSION}_Linux-64bit.tar.gz"
  actual="$(sha256sum "${work}/trivy.tar.gz" | cut -d' ' -f1)"
  [[ "${actual}" == "${sha256}" ]] || fail "trivy ${VERSION}: checksum ${actual} is not the pinned ${sha256}; not installed"
  tar xzf "${work}/trivy.tar.gz" -C "${work}" trivy
  mkdir -p "${BIN_DIR}"
  install -m 0755 "${work}/trivy" "${BIN_DIR}/trivy.new"
  mv -f "${BIN_DIR}/trivy.new" "${BIN_DIR}/trivy"
  say "installed ${BIN_DIR}/trivy"
fi

# --- the database -----------------------------------------------------------------------------------
db_age_hours() {
  local downloaded_at downloaded_epoch
  downloaded_at="$(sed -n 's/.*"DownloadedAt": *"\([^"]*\)".*/\1/p' "${ROOT}/db/metadata.json" 2> /dev/null | head -n 1 || true)"
  [[ -n "${downloaded_at}" ]] || return 1
  downloaded_epoch="$(date -d "${downloaded_at}" +%s 2> /dev/null)" || return 1
  echo $(( ($(date +%s) - downloaded_epoch) / 3600 ))
}

if age="$(db_age_hours)" && (( age < MAX_AGE_HOURS )); then
  say "the database is fresh (${age} h old, refreshed after ${MAX_AGE_HOURS} h): nothing to download"
  exit 0
fi

free_mb="$(df -Pm "${TOOL_CACHE}" | awk 'NR == 2 { print $4 }')"
if (( free_mb < MIN_FREE_MB )); then
  fail "only ${free_mb} MB free on the tool cache's disk, and a download needs ${MIN_FREE_MB} MB: not starting. The database alone is 1.6 GB"
fi

generation="${GENERATIONS}/$(date -u +%Y%m%dT%H%M%SZ)"
[[ "$(dirname "${generation}")" == "${GENERATIONS}" ]]
trap 'rm -rf -- "${generation}" "${work:-}"' EXIT

downloaded=0
for (( attempt = 1; attempt <= ATTEMPTS; attempt++ )); do
  rm -rf -- "${generation}"
  mkdir -p "${generation}"
  say "downloading the database into ${generation} (attempt ${attempt} of ${ATTEMPTS})"
  if "${BIN_DIR}/trivy" image --download-db-only --quiet --cache-dir "${generation}" \
    && [[ -s "${generation}/db/trivy.db" && -s "${generation}/db/metadata.json" ]]; then
    downloaded=1
    break
  fi
  say "attempt ${attempt} failed"
  (( attempt < ATTEMPTS )) && sleep "${RETRY_SLEEP_SEC}"
done
(( downloaded )) || fail "the database download failed ${ATTEMPTS} times; the previous database, if any, is unchanged"

# One rename moves the cache directory jobs follow. The old generation stays for jobs still reading it.
ln -sfn "${generation}" "${ROOT}.next"
mv -T "${ROOT}.next" "${ROOT}"
trap 'rm -rf -- "${work:-}"' EXIT
say "now serving ${generation} ($(du -sm "${generation}" | cut -f1) MB)"

kept=0
while IFS= read -r name; do
  [[ "${name}" =~ ${GENERATION_NAME} ]] || continue
  kept=$(( kept + 1 ))
  (( kept <= 2 )) && continue
  rm -rf -- "${GENERATIONS:?}/${name}"
  say "removed the old generation ${name}"
done < <(find "${GENERATIONS}" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort -r)
