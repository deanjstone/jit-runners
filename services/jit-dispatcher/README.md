# jit-dispatcher

A system service that polls the enrolled repositories for jobs queued for `runs-on: [self-hosted, homelab]` and starts one throwaway just-in-time runner per job.

## How it decides

1. Reap: clean up runners that have exited or sat idle too long.
2. Poll: read queued jobs for each enrolled repository, using ETags so unchanged answers cost no rate limit.
3. Rank: pull request checks first, then default-branch pushes, then deploys. A job that has waited long enough moves up. A repository takes one slot while others are waiting.
4. Gate: start only if a job slot is free and disk pressure, memory pressure and free memory are within limits.

## Public repositories

Only `deploy` jobs from the repository itself are served (`src/public-repo.ts`). See the trust model in the [README](../../README.md#trust-model).

## Settings

Every setting is listed with its default in [`.env.example`](.env.example); the source of truth is `src/settings.ts`. Enrolment and operation are in the [runbook](../../docs/runbooks/jit-dispatcher.md).

## Optional integrations

The defaults include hooks for tools that are not part of this repository: a state service that names "trunk" repositories and holds leases, a notice board, and a push webhook. Each one logs and carries on when it is absent.

## Checks

```bash
pnpm install --frozen-lockfile
pnpm typecheck
pnpm test
```
