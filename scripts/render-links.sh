#!/usr/bin/env bash
# Print a template with its registry URLs filled in.
#
#   bash scripts/render-links.sh <template>
#
# Every {{links <links.sh arguments>}} in the template is replaced by what scripts/links.sh prints
# for those arguments, minus a trailing "/": `{{links url example-app}}` becomes the app's origin,
# `{{links tailnet example-app-tailnet}}` the tailnet service's. An .env.example holds the marker instead
# of a hostname, so install.sh writes the URL from links.json and no host literal lives in code.
# Anything links.sh rejects (an unknown id, a retired host) stops the render with its message.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
template="${1:?usage: render-links.sh <template>}"
[[ -f "$template" ]] || { echo "render-links: no such file: $template" >&2; exit 2; }

marker='\{\{links ([^}]+)\}\}'
while IFS= read -r line || [[ -n "$line" ]]; do
  while [[ "$line" =~ $marker ]]; do
    token="${BASH_REMATCH[0]}"
    read -r -a args <<< "${BASH_REMATCH[1]}"
    url="$(bash "$here/links.sh" "${args[@]}")"
    line="${line/"$token"/${url%/}}"
  done
  printf '%s\n' "$line"
done < "$template"
