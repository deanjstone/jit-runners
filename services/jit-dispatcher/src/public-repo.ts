import { DEPLOY_LABEL, hasLabel, type QueuedJob } from "./rank.ts";

/**
 * Why a queued job of a public repo may not get a homelab runner, or undefined when it may.
 *
 * A self-hosted runner on a public repo runs whatever code the job's workflow holds, and a fork's pull request brings its
 * own workflow (ADR-008 decision 3). So a public repo is served only for a deploy job whose run was started by someone with
 * write access to the repo itself: it asks for the `deploy` label, its run is a `push` to `deploy`, a `workflow_dispatch` or
 * a `schedule`, and the run's head repository is the repo, not a fork. Everything else is refused, and a run whose fields
 * are missing is refused too: the check fails closed.
 */
export function publicRefusal(job: QueuedJob): string | undefined {
  if (!hasLabel(job.labels, DEPLOY_LABEL)) return `it does not ask for the ${DEPLOY_LABEL} label`;
  if (job.headRepo === undefined || job.headRepo === "") return "its run names no head repository";
  if (job.headRepo.toLowerCase() !== job.repo.toLowerCase()) return `its run comes from ${job.headRepo}, not from the repo`;
  if (job.event === "workflow_dispatch" || job.event === "schedule") return undefined;
  if (job.event === "push") return job.headBranch === DEPLOY_LABEL ? undefined : `it is a push to ${job.headBranch}, not to deploy`;
  return `its event is ${job.event}`;
}

/**
 * A public repo's queue, whole or held. GitHub gives a runner whichever queued job its labels match, and the runner minted
 * for a deploy job (`self-hosted, homelab, deploy`) also matches a job that asks only for `self-hosted, homelab`. So one
 * refused job in the queue holds every job of the repo: serving the good one could put the bad one on the runner.
 */
export function publicQueue(jobs: readonly QueuedJob[]): { jobs: QueuedJob[] } | { held: string } {
  for (const job of jobs) {
    const refusal = publicRefusal(job);
    if (refusal !== undefined) return { held: `job ${job.jobId} (run ${job.runId}, ${job.event} on ${job.headBranch}): ${refusal}` };
  }
  return { jobs: [...jobs] };
}
