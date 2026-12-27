# gh-actions-runner

Shared pieces for the runners on one machine. The dispatcher in `../jit-dispatcher` builds its throwaway runners from the release pinned in `install.sh`.

| File | What it does |
|---|---|
| `install.sh`, `uninstall.sh` | Register or remove one standing runner by hand |
| `install-user-units.sh` | Install the watchdog, pruner, node guard and git config timers |
| `job-slot.sh`, `job-started.sh`, `job-completed.sh` | A host-wide limit on jobs running at once |
| `runner-env.sh` | Write a runner's `.env`: tool path, git config and job hooks |
| `runner-watchdog.sh` | Restart a runner or dispatcher that has stopped taking work |
| `runner-prune.sh` | Remove old runner versions, stale work directories and old logs |
| `provision-ci-tools.sh`, `check-ci-tools.sh` | Install and check the tools in `ci-tools.list` |

Host memory and CPU caps are applied by `scripts/apply-runner-memory.sh`. Its drop-ins name units with the `actions.runner.deanjstone-` prefix; change it to match your own owner name.

`provision-ci-tools.sh` downloads PowerShell without a checksum. Pin one before using it where that matters.
