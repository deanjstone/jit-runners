# Self-hosted runner inventory and design

Refs #287. Read-only inventory taken 27 Dec 2026, with the design pick that follows from it.

## Inventory

| Machine | Runner | Source | Verdict |
|---|---|---|---|
| WSL2 laptop | `github-runner-wsl2-deploy@argus`, `@argus-config`, `@agent-memory`, `@memory-mcp` (4 standing, template unit enabled) | `systemctl --user list-unit-files` on the laptop | Proposed: `memory-mcp` retired (repo is due to retire); other three moved to jit-runners. |
| Homelab | `jit-dispatcher.service` (system) and one throwaway `jit-config-ba42bd.service` JIT runner | `systemctl` read on homelab, 27 Dec 2026 21:54 AEDT, posted on private#287 | Dispatcher stays (it is the per-machine dispatcher). Throwaway runner: retire with the private/220 switch. No `actions.runner*` or `github-runner*` user units. |
| Windows | no `actions.runner*` services | `Get-Service -Name 'actions.runner*'` (exit 0), posted on private#287 | Nothing to move or retire. |

Notes:
- The laptop has no `actions.runner*` user units. Its runners use the `github-runner-wsl2-deploy@<name>` template from config.
- The jit-runners README states that the dispatcher user needs passwordless sudo. The laptop must not get that (issue: must-not-change), so the laptop path is a separate, sudo-free configuration.

## Design pick

One dispatcher per machine, built from the same jit-runners code. No central dispatcher starting runners remotely.

Why:
- No machine holds a login to another.
- One machine being off does not affect jobs on the others.
- Each machine reads its own GitHub token from Bitwarden Secrets Manager by name, as the README already requires.

Trade-off: each machine repeats the dispatcher install. Adding a machine stays configuration (its own `.env`), not new code.

## Next

1. Record the design pick on [deanjstone/private#287](https://github.com/deanjstone/private/issues/287).
2. First code slice: a per-machine config that declares machine name and enrolled repos, with a test for the laptop profile that refuses `sudo` and refuses `pull_request` jobs.
3. Owner steps (not run by an agent): inventory of homelab and Windows runners, and the private/220 switch.
