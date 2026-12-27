#!/usr/bin/env bash
# Check that every Bitwarden Secrets Manager (BWS) key a service declares exists. On 26 Nov 2026 a
# commit renamed the BWS keys the jit-dispatcher reads and nobody copied the keys: the dispatcher crash-looped and no
# homelab job started for 2.5 hours. The installer's preflight named only the first missing key, and only at deploy.
#
#   bash scripts/check-bws-keys.sh --service <name> [--service <name> ...]
#   bash scripts/check-bws-keys.sh --all
#
# A service declares a BWS key in its services/<name>/.env.example, one comment line per key:
#
#   # BWS secret HOMELAB_<SERVICE>_<KEY>: what it is
#   # BWS secret HOMELAB_<SERVICE>_<KEY> (optional): what it is, and what happens without it
#
# (the form scripts/render-service-env.sh already reads). Every key that is not marked optional must be in BWS.
# It lists the key names with `bws secret list` (the token in ~/.bws_token, BWS_TOKEN_FILE overrides) and prints names
# only, never a value. A key present in the declaration and absent from BWS is reported with its service, all at once.
#
# Run it before approving a promotion that renames or adds a key (the owner step that copies the key goes in the same
# change as the rename), and on the box before a deploy: scripts/deploy-service.sh runs it for the service it deploys.
#
# CHECK_BWS_ROOT is the repo root (default: the parent of scripts/); the bats fixture points it at a scratch tree.
#
# Exit: 0 every required key is set, or the service declares none; 1 a key is missing or BWS could not be read;
# 2 usage.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${CHECK_BWS_ROOT:-$(cd "$HERE/.." && pwd)}"
TOKEN_FILE="${BWS_TOKEN_FILE:-$HOME/.bws_token}"

say() { echo "check-bws-keys: $*" >&2; }
usage() { echo "usage: $0 --service <name> [--service <name> ...] | --all" >&2; exit 2; }

services=()
all=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --service) [[ $# -ge 2 ]] || usage; services+=("$2"); shift 2 ;;
        --all) all=1; shift ;;
        *) usage ;;
    esac
done
if (( all )); then
    for example in "$ROOT"/services/*/.env.example; do
        [[ -f "$example" ]] || continue
        services+=("$(basename "$(dirname "$example")")")
    done
fi
(( ${#services[@]} > 0 )) || usage
for name in "${services[@]}"; do
    [[ -d "$ROOT/services/$name" ]] || { say "no service named $name under $ROOT/services"; exit 2; }
done

# "<service> <KEY> <required|optional>" for each declaration of each named service.
declarations=()
for name in "${services[@]}"; do
    example="$ROOT/services/$name/.env.example"
    [[ -f "$example" ]] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*#[[:space:]]*BWS[[:space:]]+secret[[:space:]]+([A-Z][A-Z0-9_]*)([[:space:]]+\(optional\))?([:[:space:]]|$) ]]; then
            kind=required
            [[ -n "${BASH_REMATCH[2]}" ]] && kind=optional
            declarations+=("$name ${BASH_REMATCH[1]} $kind")
        fi
    done < "$example"
done

if (( ${#declarations[@]} == 0 )); then
    echo "check-bws-keys: no BWS key declared by: ${services[*]}"
    exit 0
fi

command -v bws > /dev/null || { say "bws is not on PATH (Bitwarden Secrets Manager CLI)"; exit 1; }
command -v jq > /dev/null || { say "jq is not on PATH"; exit 1; }
[[ -f "$TOKEN_FILE" ]] || { say "$TOKEN_FILE not found (a BWS_ACCESS_TOKEN=... line)"; exit 1; }

# The token reaches bws through its environment, never its command line, and no message below quotes a bws error:
# those can echo the token.
# shellcheck source=/dev/null
if ! listing="$( (set -a; source "$TOKEN_FILE"; set +a; bws secret list -o json) 2> /dev/null)"; then
    say "bws secret list failed (is the token in $TOKEN_FILE current?)"
    exit 1
fi
present="$(jq -r '.[].key' <<< "$listing" 2> /dev/null)" || { say "bws secret list did not return JSON"; exit 1; }

missing=0
for declaration in "${declarations[@]}"; do
    read -r name key kind <<< "$declaration"
    if grep -qxF -- "$key" <<< "$present"; then
        echo "  ✓ $name: $key"
    elif [[ "$kind" == optional ]]; then
        echo "  - $name: $key (optional) is not set"
    else
        echo "  ✗ $name: $key is not in Bitwarden Secrets Manager" >&2
        missing=1
    fi
done

if (( missing )); then
    say "a key above is missing. Create it in the BWS project the host's token reads (personal-machine-secrets) before the deploy that reads it."
    exit 1
fi
echo "check-bws-keys: every required key is set"
