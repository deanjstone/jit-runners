#!/usr/bin/env bash
# Tests for scripts/runner-git-config.sh against a throwaway fake $HOME.
# Run: bash scripts/test/runner-git-config.test.sh
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/runner-git-config.sh"
FAILURES=0

fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }
pass() { echo "ok:   $1"; }

make_home() {
    local home
    home="$(mktemp -d)"
    mkdir -p "$home/actions-runner" "$home/actions-runner-2" "$home/repos/dotfiles-old/envs/homelab"
    touch "$home/repos/dotfiles-old/envs/homelab/gitconfig"
    printf 'LANG=en_GB.UTF-8\n' > "$home/actions-runner/.env"
    printf 'LANG=en_GB.UTF-8\nGIT_CONFIG_GLOBAL=/somewhere/else\n' > "$home/actions-runner-2/.env"
    echo "$home"
}

home="$(make_home)"
trap 'rm -rf "$home"' EXIT

if RUNNER_HOME="$home" bash "$SCRIPT" --check >/dev/null; then
    fail "--check exits 0 on a drifted machine"
else
    pass "--check exits non-zero on a drifted machine"
fi
[[ ! -e "$home/.gitconfig-runner" ]] && pass "--check writes nothing" || fail "--check wrote .gitconfig-runner"

RUNNER_HOME="$home" bash "$SCRIPT" >/dev/null

for runner in actions-runner actions-runner-2; do
    count="$(grep -c "^GIT_CONFIG_GLOBAL=$home/.gitconfig-runner$" "$home/$runner/.env" || true)"
    [[ "$count" == 1 ]] && pass "$runner/.env points at the runner config" || fail "$runner/.env has $count correct lines"
    grep -q '^LANG=en_GB.UTF-8$' "$home/$runner/.env" && pass "$runner/.env keeps other vars" || fail "$runner/.env lost LANG"
done
grep -q '/somewhere/else' "$home/actions-runner-2/.env" && fail "stale GIT_CONFIG_GLOBAL value left behind" || pass "stale GIT_CONFIG_GLOBAL value replaced"

grep -q "path = $home/repos/dotfiles-old/envs/homelab/gitconfig" "$home/.gitconfig-runner" \
    && pass ".gitconfig-runner includes the tracked config" || fail ".gitconfig-runner missing include"

# The config repo is being renamed dotfiles-old -> config: the tracked gitconfig is
# read from ~/repos/dotfiles when it exists there, else from ~/repos/dotfiles-old.
renamed_home="$(make_home)"
mv "$renamed_home/repos/dotfiles-old" "$renamed_home/repos/dotfiles"
RUNNER_HOME="$renamed_home" bash "$SCRIPT" >/dev/null
grep -q "path = $renamed_home/repos/dotfiles/envs/homelab/gitconfig" "$renamed_home/.gitconfig-runner" \
    && pass ".gitconfig-runner includes the tracked config from ~/repos/dotfiles" || fail ".gitconfig-runner missing the ~/repos/dotfiles include"
rm -rf "$renamed_home"

# Simulate CI jobs appending safe.directory lines, then re-run: they are pruned.
printf '[safe]\n\tdirectory = /x\n\tdirectory = /x\n' >> "$home/.gitconfig-runner"
RUNNER_HOME="$home" bash "$SCRIPT" >/dev/null
grep -q 'directory = /x' "$home/.gitconfig-runner" && fail "accumulated safe.directory lines survive" || pass "accumulated safe.directory lines pruned"

# Idempotence: a correct machine is left byte-identical and --check passes.
before="$(cat "$home/.gitconfig-runner" "$home"/actions-runner*/.env | sha256sum)"
output="$(RUNNER_HOME="$home" bash "$SCRIPT")"
after="$(cat "$home/.gitconfig-runner" "$home"/actions-runner*/.env | sha256sum)"
[[ "$before" == "$after" ]] && pass "re-run changes nothing" || fail "re-run changed files"
[[ "$output" == *"already correct"* ]] && pass "re-run reports no changes" || fail "re-run output: $output"
RUNNER_HOME="$home" bash "$SCRIPT" --check >/dev/null && pass "--check exits 0 when correct" || fail "--check fails on a correct machine"

# A new runner directory is picked up on the next run.
mkdir -p "$home/actions-runner-new"
printf 'LANG=en_GB.UTF-8\n' > "$home/actions-runner-new/.env"
RUNNER_HOME="$home" bash "$SCRIPT" >/dev/null
grep -q '^GIT_CONFIG_GLOBAL=' "$home/actions-runner-new/.env" && pass "new runner directory covered" || fail "new runner directory missed"

# --prune: collapse the safe.directory lines every checkout appends,
# leaving the rest of the file alone. Runs on a timer, so it has to be idempotent
# and cope with a missing file and with git holding the config lock.
prune_home="$(make_home)"
trap 'rm -rf "$home" "$prune_home"' EXIT
prune_cfg="$prune_home/.gitconfig-runner"

prune() { RUNNER_HOME="$prune_home" bash "$SCRIPT" --prune; }

if output="$(prune)"; then
    [[ ! -e "$prune_cfg" ]] && pass "--prune on a missing file creates nothing" || fail "--prune created $prune_cfg"
    pass "--prune on a missing file exits 0"
else
    fail "--prune on a missing file exits non-zero: $output"
fi

printf '%s\n' \
    '# managed' \
    '[include]' \
    '	path = /tracked/gitconfig' \
    '[safe]' \
    '	directory = /a' \
    '	directory = /a' \
    '	directory = /b' \
    '	directory = /a' \
    '[core]' \
    '	editor = nano' \
    '	editor = nano' \
    '[safe]' \
    '	directory = /b' \
    '	directory = /c' \
    '	directory = /c' \
    '[user]' \
    '	name = Test User' > "$prune_cfg"
chmod 640 "$prune_cfg"

expected="$(printf '%s\n' \
    '# managed' \
    '[include]' \
    '	path = /tracked/gitconfig' \
    '[safe]' \
    '	directory = /a' \
    '	directory = /b' \
    '[core]' \
    '	editor = nano' \
    '	editor = nano' \
    '[safe]' \
    '	directory = /c' \
    '[user]' \
    '	name = Test User')"
prune >/dev/null
[[ "$(cat "$prune_cfg")" == "$expected" ]] \
    && pass "--prune collapses duplicate safe.directory lines and nothing else" \
    || { fail "--prune output differs"; diff <(echo "$expected") "$prune_cfg" || true; }
[[ "$(stat -c %a "$prune_cfg")" == 640 ]] && pass "--prune keeps the file mode" || fail "--prune changed the mode to $(stat -c %a "$prune_cfg")"
[[ ! -e "$prune_cfg.lock" ]] && pass "--prune leaves no lock file" || fail "--prune left $prune_cfg.lock"

before="$(sha256sum < "$prune_cfg")"
touch -d '2020-01-01' "$prune_cfg"
output="$(prune)"
[[ "$(sha256sum < "$prune_cfg")" == "$before" ]] && pass "second --prune leaves the bytes identical" || fail "second --prune changed the file"
[[ "$(stat -c %Y "$prune_cfg")" == "$(date -d 2020-01-01 +%s)" ]] && pass "second --prune does not rewrite the file" || fail "second --prune rewrote the file"
[[ "$output" == *"nothing to prune"* ]] && pass "second --prune reports nothing to prune" || fail "second --prune output: $output"

# git's own empty value clears the list, so the lines after it are not duplicates.
printf '[safe]\n\tdirectory = /a\n\tdirectory =\n\tdirectory = /a\n\tdirectory = /a\n' > "$prune_cfg"
prune >/dev/null
[[ "$(cat "$prune_cfg")" == "$(printf '[safe]\n\tdirectory = /a\n\tdirectory =\n\tdirectory = /a')" ]] \
    && pass "--prune respects an empty directory value that clears the list" || fail "--prune dropped lines across a list reset"

# A section left with no entries goes, and one with comments keeps them.
printf '[safe]\n\tdirectory = /a\n[safe]\n\tdirectory = /a\n[safe]\n\t# note\n\tdirectory = /a\n[user]\n\tname = x\n' > "$prune_cfg"
prune >/dev/null
[[ "$(cat "$prune_cfg")" == "$(printf '[safe]\n\tdirectory = /a\n[safe]\n\t# note\n[user]\n\tname = x')" ]] \
    && pass "--prune drops a safe section it emptied and keeps its comments" || { fail "--prune emptied-section handling"; cat "$prune_cfg"; }

# A real run on checkout-sized growth: thousands of lines down to the unique few.
{
    printf '[include]\n\tpath = /tracked/gitconfig\n[safe]\n'
    for i in $(seq 1 2000); do printf '\tdirectory = /w/%s\n' $((i % 4)); done
} > "$prune_cfg"
prune >/dev/null
[[ "$(wc -l < "$prune_cfg")" == 7 ]] && pass "--prune bounds 2000 appended lines to 4" || fail "--prune left $(wc -l < "$prune_cfg") lines"

# git holds <file>.lock while it writes; --prune must not touch the file then.
printf '[safe]\n\tdirectory = /a\n\tdirectory = /a\n' > "$prune_cfg"
: > "$prune_cfg.lock"
before="$(sha256sum < "$prune_cfg")"
output="$(prune)" && pass "--prune exits 0 while git holds the lock" || fail "--prune failed while git holds the lock"
[[ "$(sha256sum < "$prune_cfg")" == "$before" ]] && pass "--prune leaves the file alone while git holds the lock" || fail "--prune wrote through git's lock"
[[ -e "$prune_cfg.lock" ]] && pass "--prune does not remove a lock it does not own" || fail "--prune removed git's lock"
[[ "$output" == *busy* ]] && pass "--prune says it was busy" || fail "--prune busy output: $output"
rm -f "$prune_cfg.lock"

# Real git agrees: the pruned file still lists each directory once, and a
# checkout-style --add still works afterwards.
if command -v git >/dev/null; then
    printf '[safe]\n\tdirectory = /a\n\tdirectory = /a\n\tdirectory = /b\n' > "$prune_cfg"
    prune >/dev/null
    count="$(GIT_CONFIG_GLOBAL="$prune_cfg" git config --global --get-all safe.directory | wc -l)"
    [[ "$count" == 2 ]] && pass "git reads the pruned file: 2 directories" || fail "git reads $count directories"
    GIT_CONFIG_GLOBAL="$prune_cfg" git config --global --add safe.directory /c
    [[ "$(GIT_CONFIG_GLOBAL="$prune_cfg" git config --global --get-all safe.directory | wc -l)" == 3 ]] \
        && pass "git can still append after a prune" || fail "git append after prune"
fi

# --prune touches no .env and needs no runner directories.
[[ ! -e "$prune_home/actions-runner/.env.tmp" ]] && [[ "$(cat "$prune_home/actions-runner/.env")" == "LANG=en_GB.UTF-8" ]] \
    && pass "--prune leaves runner .env files alone" || fail "--prune touched a runner .env"

if (( FAILURES > 0 )); then
    echo "$FAILURES failure(s)"
    exit 1
fi
echo "all passed"
