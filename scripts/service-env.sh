#!/usr/bin/env bash
# Source this from an install or deploy script:
#
#   source "$REPO_ROOT/scripts/service-env.sh"
#   service_env "$SERVICE_DIR" LAN_CIDR
#
# Makes the named variables available to the script, from the service's own .env.example. A variable
# that is already in the environment (a by-hand override) is used as is. Otherwise an existing .env of
# the service is read, and when a variable is still unset the .env is rendered from Bitwarden Secrets
# Manager (scripts/render-service-env.sh) and read again. Returns 1, naming the variable, when one is
# still unset. By hand without BWS: copy .env.example to .env, fill it, and run again.
_service_env_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_service_env_unset() {
    local name
    for name in "$@"; do
        [[ -n "${!name:-}" ]] || return 0
    done
    return 1
}

_service_env_load() {
    [[ -f "$1/.env" ]] || return 0
    set -a
    # shellcheck source=/dev/null
    source "$1/.env"
    set +a
}

service_env() {
    local dir="$1" name
    shift
    _service_env_unset "$@" || return 0
    _service_env_load "$dir"
    if _service_env_unset "$@"; then
        bash "$_service_env_dir/render-service-env.sh" --example "$dir/.env.example" --out "$dir/.env" || return 1
        _service_env_load "$dir"
    fi
    for name in "$@"; do
        [[ -n "${!name:-}" ]] || { echo "service-env: $name is still unset after rendering $dir/.env" >&2; return 1; }
    done
}
