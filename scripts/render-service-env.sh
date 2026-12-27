#!/usr/bin/env bash
# Render a service's .env from its committed .env.example (an earlier issue, the secrets standard in
# dotfiles-old docs/instructions/secrets.md). The private values come from Bitwarden Secrets
# Manager (BWS) through dotfiles-old's shared render helper; nothing private is in the tree.
#
#   bash scripts/render-service-env.sh --example <template> --out <env> [--project <id>] [--dry-run]
#
# The template is a .env.example. A variable that is private or a secret carries a
# `# BWS secret <KEY>: <what it is>` comment above its blank `NAME=` line (the shared helper's
# format). Every other line is passed through as written: a plain default such as `PORT=3860`
# (the shared helper alone would refuse it), a comment, a blank line, and a {{links ...}} marker,
# which scripts/render-links.sh fills from links.json. So one file names every variable the
# service reads and which of them BWS supplies.
#
# It runs dotfiles-old's scripts/render-env.sh (ARGUS_CONFIG_DIR, default ~/repos/dotfiles-old;
# RENDER_ENV overrides the path) on the private variables only, then writes the whole .env: a temp
# file beside the target with mode 600, renamed into place. A missing BWS key writes nothing and
# leaves an existing .env as it was (exit 1). A key declared `(optional)` that BWS lacks is left
# blank instead. The target inside a git work tree must be gitignored.
# It prints variable names and set/unset, never a value. A template with no BWS variable needs no
# token and no network.
#
# Exit: 0 rendered (or every key set under --dry-run), 1 a key or the render failed, 2 usage.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
example="" out="" project="" dry=0

say() { echo "render-service-env: $*" >&2; }
die() { say "$*"; exit 1; }
usage() { echo "usage: $0 --example <template> --out <env> [--project <id>] [--dry-run]" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --example) [[ $# -ge 2 ]] || usage; example="$2"; shift 2 ;;
        --out) [[ $# -ge 2 ]] || usage; out="$2"; shift 2 ;;
        --project) [[ $# -ge 2 ]] || usage; project="$2"; shift 2 ;;
        --dry-run) dry=1; shift ;;
        *) usage ;;
    esac
done
[[ -n "$example" && -n "$out" ]] || usage
[[ -f "$example" ]] || die "$example does not exist"
out_dir="$(dirname -- "$out")"
out_name="$(basename -- "$out")"
[[ -d "$out_dir" ]] || die "the directory of $out does not exist"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# 1. Fill the {{links ...}} markers, so the passed-through lines hold their URLs.
bash "$here/render-links.sh" "$example" > "$work/template" || die "could not render the links markers of $example"

# 2. Split: the private variables (comment + blank NAME= line) go to the shared helper's template. A `(optional)`
#    key goes to its own template, so a key BWS does not hold leaves its line blank instead of failing the render.
: > "$work/private.example"
: > "$work/optional.example"
private_names=()
required_names=()
optional_names=()
pending=""
pending_optional=0
while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*$ ]]; then
        pending=""
    elif [[ "$line" =~ ^[[:space:]]*#[[:space:]]*BWS[[:space:]]+secret[[:space:]]+([A-Z][A-Z0-9_]*)([:[:space:]]|$) ]]; then
        pending="$line"
        pending_optional=0
        if [[ "$line" =~ BWS[[:space:]]+secret[[:space:]]+[A-Z][A-Z0-9_]*[[:space:]]+\(optional\) ]]; then
            pending_optional=1
        fi
    elif [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z][A-Z0-9_]*)= ]]; then
        if [[ -n "$pending" ]]; then
            if (( pending_optional )); then
                printf '%s\n%s=\n\n' "$pending" "${BASH_REMATCH[2]}" >> "$work/optional.example"
                optional_names+=("${BASH_REMATCH[2]}")
            else
                printf '%s\n%s=\n\n' "$pending" "${BASH_REMATCH[2]}" >> "$work/private.example"
                required_names+=("${BASH_REMATCH[2]}")
            fi
            private_names+=("${BASH_REMATCH[2]}")
        fi
        pending=""
    fi
done < "$work/template"

# 3. Render the private variables from BWS. A required key that BWS lacks fails the render; an optional one is left blank.
render_from_bws() { # <template> <rendered env>
    local args=(--example "$1" --out "$2")
    [[ -z "$project" ]] || args+=(--project "$project")
    (( ! dry )) || args+=(--dry-run)
    bash "$render" "${args[@]}"
}
if (( ${#private_names[@]} > 0 )); then
    # The config repo is being renamed dotfiles-old -> config: prefer ~/repos/dotfiles, fall back to the old path.
    if [[ -n "${RENDER_ENV:-}" ]]; then
        render="$RENDER_ENV"
    elif [[ -n "${ARGUS_CONFIG_DIR:-}" ]]; then
        render="$ARGUS_CONFIG_DIR/scripts/render-env.sh"
    else
        render="$HOME/repos/dotfiles/scripts/render-env.sh"
        [[ -f "$render" ]] || render="$HOME/repos/dotfiles-old/scripts/render-env.sh"
    fi
    [[ -f "$render" ]] || die "dotfiles-old's render-env.sh is not at $render (set ARGUS_CONFIG_DIR)"
    if (( ${#required_names[@]} > 0 )); then
        render_from_bws "$work/private.example" "$work/private.env" \
            || die "the private values could not be rendered; nothing written, any existing $out left as it was"
    fi
    if (( ${#optional_names[@]} > 0 )); then
        render_from_bws "$work/optional.example" "$work/optional.env" \
            || say "optional ${optional_names[*]} not rendered from BWS (unset or BWS unreachable): left blank"
    fi
fi
if (( dry )); then
    say "dry run: nothing written"
    exit 0
fi

# 4. Compose: the template's lines, each private variable replaced by its rendered line.
declare -A rendered=()
for rendered_file in "$work/private.env" "$work/optional.env"; do
    [[ -f "$rendered_file" ]] || continue
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^([A-Z][A-Z0-9_]*)= ]] && rendered["${BASH_REMATCH[1]}"]="$line"
    done < "$rendered_file"
done
: > "$work/composed"
printf '# Rendered by scripts/render-service-env.sh from .env.example and Bitwarden Secrets Manager. Do not edit or commit.\n' >> "$work/composed"
while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z][A-Z0-9_]*)= && -n "${rendered[${BASH_REMATCH[2]}]:-}" ]]; then
        printf '%s\n' "${rendered[${BASH_REMATCH[2]}]}" >> "$work/composed"
    else
        printf '%s\n' "$line" >> "$work/composed"
    fi
done < "$work/template"

# 5. Write it safely: gitignored, mode 600, renamed into place.
if command -v git > /dev/null && git -C "$out_dir" rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    git -C "$out_dir" check-ignore -q -- "$out_name" || die "$out is not gitignored: add it to .gitignore first (nothing written)"
fi
umask 077
tmp="$(mktemp "$out_dir/.$out_name.XXXXXX")" || die "could not create a temp file beside $out"
trap 'rm -rf "$work" "$tmp"' EXIT
chmod 600 "$tmp"
cat "$work/composed" > "$tmp" || die "could not write $out"
mv -f -- "$tmp" "$out" || die "could not move the rendered file to $out"
say "wrote $out (${#private_names[@]} private variable(s) from BWS, mode 600)"
