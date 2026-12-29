# jit-runners (call sign: hermes)

Just-in-time GitHub Actions runners for a machine you run yourself. A dispatcher polls the repos it is enrolled in, registers one ephemeral runner per queued job, and removes it when the job ends. The runner units, job slots and host memory caps that keep CI from starving the rest of the machine ship with it.

## Layout

- `services/jit-dispatcher`: the dispatcher (TypeScript, Node 22.18 or later). Its `.env.example` lists every setting; the GitHub token is read from Bitwarden Secrets Manager by name and is never written to disk.
- `services/gh-actions-runner`: runner installation, user units, job slots, the watchdog and the pruner.
- `scripts/`: the deploy and check harness (`check.sh`, `deploy-service.sh`, `promote.sh`), host memory policy (`apply-runner-memory.sh`) and the scrub scan.
- `config/runner-memory`: systemd drop-ins that cap the runner slice.
- `config/machines`: one profile per machine (`laptop.env`, `homelab.env`). Each is checked by `scripts/check-machine-profile.sh`: no machine serves `pull_request` jobs, and the laptop (`MACHINE_KIND=laptop`) gets no passwordless sudo. The dispatcher does not read these files yet; they are the reviewed rules for each machine.
- `docs/runbooks`: the dispatcher runbook.

## Source

Last synced from `homelab@d53acee`. The renames and the changes left out are listed in [pull request #6](https://github.com/deanjstone/jit-runners/pull/6).

## Trust model

Read this before you enrol a repository.

- On a homelab, every job runs as the same user as the dispatcher. That user needs passwordless `sudo`, so any job step can become root and can read the machine token file. Enrol only repositories whose code you trust with the whole machine. The laptop profile (`MACHINE_KIND=laptop`) gets no sudo, so this does not apply there.
- A public repository is served only for `deploy` jobs started by `push` to `deploy`, `workflow_dispatch` or `schedule` from the repository itself. A fork pull request queued just after a runner is registered can still take it, so set the repository's fork pull request approval to require approval for all external contributors before you enrol it.
- Runner directories are hard-linked copies of one template, and jobs share one tool cache. A job can change what a later job runs.

## Requirements

- Linux with systemd user services.
- Node 22.18 or later and pnpm.
- `bats` for the shell suites.
- A Bitwarden Secrets Manager machine token, in a file you name with `JIT_BWS_TOKEN_FILE`.
- A GitHub token for the dispatcher, or a GitHub App (optional, for a separate API rate budget).

## Configure

1. Copy `.env.example` to `.env` and fill in the paths. Keep `.env` out of git.
2. For each service, copy its own `.env.example` and set the Bitwarden key names it declares.
3. Check the BWS keys before a deploy: `bash scripts/check-bws-keys.sh --all`.

## Machine profiles

Each machine has a profile in `config/machines/<name>.env` (`MACHINE_KIND`, `MACHINE_SUDO`, `MACHINE_EVENTS`, `MACHINE_RUNNER_LABEL`). Rules from deanjstone/private#287: no `pull_request` on any machine, and no sudo on the laptop.

- `bash scripts/check-machine-profile.sh config/machines/laptop.env` checks a profile from the shell.
- The dispatcher reads its profile when `JIT_MACHINE_PROFILE_FILE` is set, and refuses to start on a profile that breaks those rules. Unset: no check. Setting it on a live machine is an owner step (deanjstone/private#220).
- The laptop's deploy jobs use `docs/templates/laptop-deploy-job.yml`: runs on `[self-hosted, wsl2-deploy]`, push to `deploy` or manual dispatch only.

Dispatch does not yet filter jobs by the profile's events or labels; the profile is checked at start-up only.

## Check

- `pnpm --dir services/jit-dispatcher typecheck && pnpm --dir services/jit-dispatcher test` runs the dispatcher checks; CI runs the same on `ubuntu-latest`.
- `bash scripts/check.sh` runs the shell and host suites. Those expect a Linux host with systemd and the runner user units; run them on that host, one at a time.

## Deploy

Services run from a deploy copy at `~/repos/jit-runners`, checked out at the `deploy` branch. Each service's `install.sh` is run by hand once, and `deploy.sh` runs after that on promotion. Promotion is a fast-forward of `deploy` to a commit already on `main`.

## Licence

Apache License 2.0. See [LICENSE](LICENSE).
