# Bats helper (load it with `load ../test-support/git-isolation`, or `../../` from a
# service directory): run a suite's throwaway repos against the environment's own git
# settings only, never the host's global git config.
#
#   isolate_git_config
#
# Why: this box and the homelab runner set a global `core.hooksPath` to `~/.argus/hooks/git`,
# the commit guard. It exempts a run only when `GITHUB_ACTIONS=true` and refuses
# any commit on `main`, `master` or `deploy`, so a suite that unsets `GITHUB_ACTIONS` and
# commits on `main` in a fixture repo fails on the runner, and every fixture suite fails on a
# dev box where `GITHUB_ACTIONS` is unset. `GIT_CONFIG_NOSYSTEM=1` does not
# cover it: the hooks path comes from the global config, not the system one.
#
# It also makes a fixture deterministic: a bare `git init` no longer picks up the host's
# `init.defaultBranch`, and no host alias, diff driver or pull setting leaks in. A suite that
# needs a branch name gives it at `git init -b`.
#
# The fixture commits need an identity, and the global config is what carried one, so the
# helper sets a throwaway author and committer as well.
isolate_git_config() {
    export GIT_CONFIG_NOSYSTEM=1
    export GIT_CONFIG_GLOBAL=/dev/null
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
}
