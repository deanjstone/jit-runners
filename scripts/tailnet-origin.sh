#!/usr/bin/env bash
# Print this tailnet's origin on the default HTTPS port, e.g. for the ops hub that Tailscale Serve
# publishes on :443. The host is the registry's `tailnetHost`:
# links.json holds it once, so no script carries it. A deployment may set LINKS_TAILNET_HOST to
# override it: a bare *.ts.net name, refused otherwise. A service on its own port has a
# registry entry instead: use `scripts/links.sh tailnet <id>`.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tailnet_name='^[a-z0-9-]+(\.[a-z0-9-]+)*\.ts\.net$'
override="${LINKS_TAILNET_HOST:-}"
if [[ -n "$override" ]]; then
  [[ "$override" =~ $tailnet_name ]] || {
    echo "tailnet-origin: LINKS_TAILNET_HOST must be a bare *.ts.net name (no scheme, port or path)" >&2
    exit 1
  }
  host="$override"
else
  host="$(jq -er '.tailnetHost' "${LINKS_JSON:-$here/../links.json}")"
fi
printf 'https://%s\n' "$host"
