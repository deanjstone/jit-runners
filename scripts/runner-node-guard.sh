#!/usr/bin/env bash
# Keep every self-hosted GitHub Actions runner's Node toolchain usable.
# Run as runner (not root). Idempotent — safe to re-run; a correct machine is
# left byte-identical.
#
# Two failures this guards against, both silent until CI goes red:
#
# 1. Flattened npm shims. Node ships bin/npm, bin/npx and bin/corepack as
#    symlinks into lib/node_modules/. A runner upgrade re-extracts
#    externals.<version>/node*/ with those shims as regular-file copies, so
#    npm's `require('../lib/cli.js')` resolves against bin/.. and dies with
#    `Cannot find module '../lib/cli.js'`. Each flattened shim is restored as
#    the symlink Node intended; the copy is kept beside it as <tool>.flattened.bak.
#
# 2. A runner without the fnm PATH. A runner is a system service and never
#    sources a login shell, so `claude`, `node` and `pnpm` are missing unless
#    its .env sets PATH. Each .env must carry the fnm *default alias* bin path —
#    the stable one, never a versioned node-versions/vX.Y.Z path.
#
# A runner reads .env at startup, so a changed .env takes effect on the next
# restart of that runner's service (root: systemctl restart actions.runner.*).
# This script never restarts anything. Shim repairs take effect immediately.
#
# Usage:
#   bash ~/repos/jit-runners/scripts/runner-node-guard.sh           # repair
#   bash ~/repos/jit-runners/scripts/runner-node-guard.sh --check   # report drift, exit 1 if any
set -euo pipefail

RUNNER_HOME="${RUNNER_HOME:-$HOME}"
ALIAS_BIN="$RUNNER_HOME/.local/share/fnm/aliases/default/bin"
# The PATH a systemd service gets, which is what a runner has without this.
BASE_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin"

CHECK_ONLY=false
[[ "${1:-}" == "--check" ]] && CHECK_ONLY=true

declare -A SHIM_TARGET=(
    [npm]=../lib/node_modules/npm/bin/npm-cli.js
    [npx]=../lib/node_modules/npm/bin/npx-cli.js
    [corepack]=../lib/node_modules/corepack/dist/corepack.js
)

drift=0
unrepairable=0

check_shim() {
    local bin="$1" tool="$2" shim target
    shim="$bin/$tool"
    target="${SHIM_TARGET[$tool]}"

    [[ -L "$shim" && "$(readlink "$shim")" == "$target" ]] && return 0

    if [[ ! -e "$bin/$target" ]]; then
        # Nothing to point at. Absent shim and absent package (corepack is
        # gone from Node 25) is simply a node without that tool.
        [[ -e "$shim" || -L "$shim" ]] || return 0
        unrepairable=$((unrepairable + 1))
        echo "cannot repair: $shim — its target $target does not exist"
        return 0
    fi

    drift=$((drift + 1))
    if $CHECK_ONLY; then
        if [[ -L "$shim" ]]; then
            echo "drift: $shim -> $(readlink "$shim"), expected -> $target"
        elif [[ -e "$shim" ]]; then
            echo "drift: $shim is a flattened copy, not a symlink"
        else
            echo "drift: $shim is missing"
        fi
        return 0
    fi

    if [[ -f "$shim" && ! -L "$shim" ]]; then
        mv -f "$shim" "$shim.flattened.bak"
    fi
    ln -sfn "$target" "$shim"
    echo "restored $shim -> $target"
}

check_env() {
    local env_file="$1" path_line other_lines new_path
    path_line="$(grep '^PATH=' "$env_file" 2>/dev/null | tail -1 || true)"

    if [[ ":${path_line#PATH=}:" == *":$ALIAS_BIN:"* ]]; then
        return 0
    fi

    drift=$((drift + 1))
    if $CHECK_ONLY; then
        echo "drift: $env_file PATH lacks $ALIAS_BIN"
        return 0
    fi

    if [[ -n "$path_line" ]]; then
        new_path="$ALIAS_BIN:${path_line#PATH=}"
    else
        new_path="$ALIAS_BIN:$BASE_PATH"
    fi
    other_lines="$(grep -v '^PATH=' "$env_file" 2>/dev/null || true)"
    {
        [[ -n "$other_lines" ]] && printf '%s\n' "$other_lines"
        printf 'PATH=%s\n' "$new_path"
    } > "$env_file.tmp"
    mv "$env_file.tmp" "$env_file"
    echo "set PATH with $ALIAS_BIN in $env_file — restart that runner's service to apply"
}

shopt -s nullglob
runner_dirs=("$RUNNER_HOME"/actions-runner*/)
# The JIT dispatcher's template (services/jit-dispatcher): every job's runner is a copy of it.
jit_template="${JIT_TEMPLATE_DIR:-$RUNNER_HOME/.local/share/jit-runner-template}"
[[ -d "$jit_template" ]] && runner_dirs+=("${jit_template%/}/")
if (( ${#runner_dirs[@]} == 0 )); then
    echo "no runner directories under $RUNNER_HOME/actions-runner*" >&2
    exit 1
fi

for runner_dir in "${runner_dirs[@]}"; do
    # externals/ is the live copy; externals.<version>/ are what upgrades
    # extract, and what externals/ is refreshed from.
    for bin in "${runner_dir}"externals*/node*/bin; do
        for tool in npm npx corepack; do
            check_shim "${bin%/}" "$tool"
        done
    done
    check_env "${runner_dir}.env"
done

if (( drift == 0 && unrepairable == 0 )); then
    echo "already correct: nothing to change"
fi
if (( unrepairable > 0 )) || { $CHECK_ONLY && (( drift > 0 )); }; then
    exit 1
fi
