#!/usr/bin/env bash
# Point every self-hosted GitHub Actions runner at its own global git config.
# Run as runner (not root). Idempotent — safe to re-run; a correct machine is
# left byte-identical.
#
# actions/checkout runs `git config --global --add safe.directory <workdir>` on
# every job. ~/.gitconfig is a symlink into dotfiles-old, so without this those
# writes land in a tracked file. Each runner's .env gets
# GIT_CONFIG_GLOBAL=~/.gitconfig-runner, which includes the tracked config for
# identity and credentials, and absorbs the runner's writes instead.
#
# Each run also resets ~/.gitconfig-runner to its canonical content, pruning the
# safe.directory lines jobs have appended since. They are all redundant: the
# included config already sets `safe.directory = *`.
#
# That reset only happens when someone runs the script, and checkout appends two
# lines per job (its main step and its post step), about 1000 a day on homelab
# `--prune` bounds the file between runs: it collapses duplicate
# [safe] entries and leaves every other byte alone. A user timer runs it
# (services/gh-actions-runner/runner-git-config-prune.timer).
#
# A runner reads .env at startup, so a changed .env takes effect on the next
# restart of that runner's service (root: systemctl restart actions.runner.*).
#
# Usage:
#   bash ~/repos/jit-runners/scripts/runner-git-config.sh           # apply
#   bash ~/repos/jit-runners/scripts/runner-git-config.sh --check   # report drift, exit 1 if any
#   bash ~/repos/jit-runners/scripts/runner-git-config.sh --prune   # dedupe [safe] entries only
set -euo pipefail

RUNNER_HOME="${RUNNER_HOME:-$HOME}"
RUNNER_GITCONFIG="$RUNNER_HOME/.gitconfig-runner"
# The config repo is being renamed dotfiles-old -> config: prefer ~/repos/dotfiles, fall back to the old path.
TRACKED_GITCONFIG="${RUNNER_TRACKED_GITCONFIG:-$RUNNER_HOME/repos/dotfiles/envs/homelab/gitconfig}"
[[ -n "${RUNNER_TRACKED_GITCONFIG:-}" || -f "$TRACKED_GITCONFIG" ]] || TRACKED_GITCONFIG="$RUNNER_HOME/repos/dotfiles-old/envs/homelab/gitconfig"
ENV_LINE="GIT_CONFIG_GLOBAL=$RUNNER_GITCONFIG"

CHECK_ONLY=false
[[ "${1:-}" == "--check" ]] && CHECK_ONLY=true

# Drop repeated `directory = <path>` lines from [safe] sections of the runner config.
#
# A repeat is a line identical (whitespace-trimmed) to an earlier one in any [safe]
# section. An empty `directory =` clears git's list, so it clears the seen-set too.
# Comments, blank lines, other keys and every other section pass through verbatim; a
# [safe] section the dedupe empties loses its header. Nothing is written when there is
# nothing to drop.
#
# It follows git's own locking: git config creates <file>.lock with O_EXCL, writes
# there, then renames over the file. We do the same, so a job's `git config --add`
# either finished before we read or fails its lock and carries on (checkout catches
# that). If the lock is already held we skip this run instead of waiting.
prune_safe_directories() {
    local lock="$RUNNER_GITCONFIG.lock" dropped

    if [[ ! -f "$RUNNER_GITCONFIG" ]]; then
        echo "nothing to prune: $RUNNER_GITCONFIG does not exist"
        return 0
    fi
    if ! (set -o noclobber; : > "$lock") 2>/dev/null; then
        echo "busy: $lock is held (git is writing); skipping, the next run will retry"
        return 0
    fi
    trap 'rm -f "$lock"' EXIT

    dropped="$(awk -v out="$lock" '
        function trim(text) { sub(/^[ \t]+/, "", text); sub(/[ \t]+$/, "", text); return text }
        # A [safe] section is held back until it ends, so one the dedupe emptied can go.
        # It goes only if nothing but its entries was in it; comments stay with their header.
        function flush(   i) {
            if (!(in_safe && kept_entries == 0 && other_lines == 0 && dropped_here > 0))
                for (i = 1; i <= held; i++) print buffer[i] > out
            held = 0; kept_entries = 0; other_lines = 0; dropped_here = 0
        }
        {
            line = $0
            if (line ~ /^[ \t]*\[/) {
                flush()
                in_safe = (tolower(trim(line)) == "[safe]")
                if (in_safe) { held = 1; buffer[1] = line } else { print line > out }
                next
            }
            if (!in_safe) { print line > out; next }
            if (tolower(line) ~ /^[ \t]*directory[ \t]*=/) {
                value = line; sub(/^[^=]*=/, "", value); value = trim(value)
                if (value == "") { delete seen }
                else if (value in seen) { dropped_here++; total++; next }
                else { seen[value] = 1 }
                kept_entries++
            } else {
                other_lines++
            }
            buffer[++held] = line
        }
        END { flush(); print total + 0 }
    ' "$RUNNER_GITCONFIG")"

    if [[ "$dropped" == 0 ]]; then
        rm -f "$lock"
        trap - EXIT
        echo "nothing to prune: no duplicate safe.directory lines in $RUNNER_GITCONFIG"
        return 0
    fi

    chmod --reference="$RUNNER_GITCONFIG" "$lock"
    mv -f "$lock" "$RUNNER_GITCONFIG"
    trap - EXIT
    echo "pruned $dropped duplicate safe.directory lines from $RUNNER_GITCONFIG"
}

if [[ "${1:-}" == "--prune" ]]; then
    prune_safe_directories
    exit 0
fi

canonical_gitconfig() {
    cat <<EOF
# Runner-owned global git config. Managed by homelab scripts/runner-git-config.sh
# — re-running it resets this file, pruning the safe.directory lines that
# actions/checkout appends on every job.
[include]
	path = $TRACKED_GITCONFIG
EOF
}

drift=0

if [[ "$(cat "$RUNNER_GITCONFIG" 2>/dev/null || true)" != "$(canonical_gitconfig)" ]]; then
    drift=$((drift + 1))
    if $CHECK_ONLY; then
        echo "drift: $RUNNER_GITCONFIG is missing or not canonical"
    else
        canonical_gitconfig > "$RUNNER_GITCONFIG"
        echo "wrote $RUNNER_GITCONFIG"
    fi
fi

shopt -s nullglob
runner_dirs=("$RUNNER_HOME"/actions-runner*/)
if (( ${#runner_dirs[@]} == 0 )); then
    echo "no runner directories under $RUNNER_HOME/actions-runner*" >&2
    exit 1
fi

for runner_dir in "${runner_dirs[@]}"; do
    env_file="${runner_dir}.env"
    if [[ "$(grep '^GIT_CONFIG_GLOBAL=' "$env_file" 2>/dev/null || true)" == "$ENV_LINE" ]]; then
        continue
    fi
    drift=$((drift + 1))
    if $CHECK_ONLY; then
        echo "drift: $env_file lacks $ENV_LINE"
        continue
    fi
    other_lines="$(grep -v '^GIT_CONFIG_GLOBAL=' "$env_file" 2>/dev/null || true)"
    {
        [[ -n "$other_lines" ]] && printf '%s\n' "$other_lines"
        printf '%s\n' "$ENV_LINE"
    } > "$env_file.tmp"
    mv "$env_file.tmp" "$env_file"
    echo "set $ENV_LINE in $env_file — restart that runner's service to apply"
done

if (( drift == 0 )); then
    echo "already correct: nothing to change"
elif $CHECK_ONLY; then
    exit 1
fi
