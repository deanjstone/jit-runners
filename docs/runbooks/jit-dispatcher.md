# Runbook: the JIT-runner dispatcher

Read the trust model in the [README](../../README.md#trust-model) first. Run these on the machine that will run the jobs, from the deploy copy at `~/repos/jit-runners`.

## 1. Token

Create a fine-grained GitHub token for the repositories you will enrol, with **Administration: read and write** (to register runners) and **Actions: read**. Store it in Bitwarden Secrets Manager under the key named in `services/jit-dispatcher/.env.example`, and put a `BWS_ACCESS_TOKEN=...` line in `~/.bws_token` (mode 600).

## 2. Install

```bash
bash services/jit-dispatcher/install.sh
```

The installer starts with no repositories enrolled, so the dispatcher idles.

## 3. Check

```bash
systemctl status jit-dispatcher.service
journalctl -u jit-dispatcher.service -n 50
```

## 4. Enrol a repository

Edit `~/.config/homelab-ci/jit-dispatcher.json`:

```json
{ "repos": [{ "repo": "owner/name", "weight": 1 }] }
```

The file is read on every poll. `weight` is how many job slots one of its jobs takes. In the repository's workflow use `runs-on: [self-hosted, homelab]`; `homelab` is the runner label this code serves.

For a public repository, set fork pull request approval to all external contributors first, and use `runs-on: [self-hosted, homelab, deploy]` only on `push` to `deploy`, `workflow_dispatch` or `schedule`.

## Pause and roll back

- Pause: `touch ~/.config/homelab-ci/jit-dispatcher.drain`. Remove the file to resume. Running jobs finish.
- Stop: remove the repository from the enrolment file, then give its workflow a hosted `runs-on`.
