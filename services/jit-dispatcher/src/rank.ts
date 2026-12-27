export interface QueuedJob {
  repo: string;
  runId: number;
  jobId: number;
  event: string;
  headBranch: string;
  defaultBranch: string;
  /** `owner/repo` of the run's head repository: the repo itself for a push or a branch pull request, the fork for a fork's. Absent when the run names none, and on jobs read from the job history. */
  headRepo?: string;
  /** The workflow's `name:`. Absent on jobs read from the job history, which no ranking reads it for. */
  workflowName?: string;
  /** The job's `runs-on` labels. Absent on jobs read from the job history, which no ranking reads it for. */
  labels?: readonly string[];
  createdAt: string;
}

/**
 * What kind of work a job is, in the order the dispatcher serves it:
 * - `pr`: a pull request, or a push to a branch that is neither the default branch nor `deploy`. A check someone waits on.
 * - `trunk`: a push to the default branch of a trunk repo. There the push run is the check a worker waits on before it
 *   closes, so it ranks with `pr`.
 * - `main`: any other push to the default branch (and other non-PR events on it).
 * - `deploy`: a push to `deploy`, or a workflow_dispatch.
 */
export type JobClass = "pr" | "trunk" | "main" | "deploy";

export interface RankContext {
  /** Epoch ms. */
  now: number;
  /** `owner/repo`, lower-cased. Read at run time from the AFK directives' `trunk_repos`. */
  trunkRepos: ReadonlySet<string>;
  /** A `main` job queued this long goes ahead regardless of class. */
  mainAgedMs: number;
  /** A `deploy` job queued this long goes ahead regardless of class. */
  deployAgedMs: number;
}

export interface JobRank {
  class: JobClass;
  /** The starvation guard moved this job into the first class. */
  aged: boolean;
  /** A `Release` workflow job in the `deploy` class, ranked after the other deploys and not yet aged. */
  releaseLast: boolean;
}

/** The workflow that tests a promotion before it tags. Its job queues beside the deploy jobs but must not hold them back. */
const RELEASE_WORKFLOW = "Release";

/**
 * The label only deploy jobs ask for. The dispatcher adds it to the runner it mints for a deploy-class job
 * that is not the Release test, so a deploy job of a repo takes that runner and never waits behind the Release test of
 * its own promotion, which asks for no more than `self-hosted, homelab`.
 */
export const DEPLOY_LABEL = "deploy";

/**
 * The label only the Release test asks for. A runner minted for a deploy job carries `deploy`, which also
 * satisfies the test's `[self-hosted, homelab]`, so GitHub handed it the older-queued test and the deploy jobs waited out
 * the whole run. A test that asks for `[self-hosted, homelab, release-test]` cannot take a deploy runner, and the runner
 * minted for it carries only this label, so it cannot take a deploy job either.
 */
export const RELEASE_TEST_LABEL = "release-test";

const PULL_REQUEST_EVENTS = new Set(["pull_request", "pull_request_target"]);

/** Whether a job's labels carry `label`. GitHub matches labels without regard to letter case, so this does too. */
export function hasLabel(labels: readonly string[] | undefined, label: string): boolean {
  const wanted = label.toLowerCase();
  return labels?.some((candidate) => candidate.toLowerCase() === wanted) === true;
}

function asksForDeployLabel(job: QueuedJob): boolean {
  return hasLabel(job.labels, DEPLOY_LABEL);
}

function asksForReleaseTestLabel(job: QueuedJob): boolean {
  return hasLabel(job.labels, RELEASE_TEST_LABEL);
}

function jobClass(job: QueuedJob, trunkRepos: ReadonlySet<string>): JobClass {
  if (asksForDeployLabel(job)) return "deploy";
  if (PULL_REQUEST_EVENTS.has(job.event)) return "pr";
  if (job.event === "workflow_dispatch" || job.headBranch === "deploy") return "deploy";
  if (job.headBranch === job.defaultBranch) return trunkRepos.has(job.repo.toLowerCase()) ? "trunk" : "main";
  return "pr";
}

/** The job's class, and whether it has waited long enough that the starvation guard promotes it. */
export function classifyJob(job: QueuedJob, context: RankContext): JobRank {
  const kind = jobClass(job, context.trunkRepos);
  const waited = context.now - Date.parse(job.createdAt);
  const limit = kind === "main" ? context.mainAgedMs : kind === "deploy" ? context.deployAgedMs : undefined;
  const aged = limit !== undefined && Number.isFinite(waited) && waited >= limit;
  const releaseTest = job.workflowName === RELEASE_WORKFLOW || asksForReleaseTestLabel(job);
  return { class: kind, aged, releaseLast: kind === "deploy" && releaseTest && !aged };
}

/**
 * The labels a runner minted for this job gets on top of the homelab ones: every label the job asks for among `deploy` and
 * `release-test` (or it would queue for a runner nobody mints), else the deploy label for a deploy-class job that is not
 * the Release test.
 */
export function runnerLabelsFor(job: QueuedJob, context: RankContext): string[] {
  const asked = [...(asksForDeployLabel(job) ? [DEPLOY_LABEL] : []), ...(asksForReleaseTestLabel(job) ? [RELEASE_TEST_LABEL] : [])];
  if (asked.length > 0) return asked;
  const { class: kind } = classifyJob(job, context);
  return kind === "deploy" && job.workflowName !== RELEASE_WORKFLOW ? [DEPLOY_LABEL] : [];
}

/** 0 = pull requests, trunk pushes and aged jobs; 1 = other main pushes; 2 = deploys; 3 = Release tests. */
function tier(rank: JobRank): number {
  if (rank.aged) return 0;
  if (rank.releaseLast) return 3;
  switch (rank.class) {
    case "pr":
    case "trunk":
      return 0;
    case "main":
      return 1;
    case "deploy":
      return 2;
  }
}

/** An unreadable timestamp sorts after every readable one. */
function queuedAt(job: QueuedJob): number {
  const at = Date.parse(job.createdAt);
  return Number.isFinite(at) ? at : Number.MAX_SAFE_INTEGER;
}

/**
 * Queued jobs in the order they should get a runner: checks (pull requests and trunk pushes) first, then other
 * main pushes, then deploys, then the Release test of a promotion (it shares the `deploy` class but gives way to the
 * deploy jobs, which a promotion queues in the same second); oldest first within a class. A main push queued
 * `mainAgedMs`, or a deploy or Release test queued `deployAgedMs`, joins the first class so a stream of checks or
 * deploys cannot starve it.
 */
export function rankJobs(jobs: readonly QueuedJob[], context: RankContext): QueuedJob[] {
  const ranked = jobs.map((job) => ({ job, tier: tier(classifyJob(job, context)) }));
  ranked.sort(
    (a, b) =>
      a.tier - b.tier ||
      queuedAt(a.job) - queuedAt(b.job) ||
      a.job.repo.localeCompare(b.job.repo) ||
      a.job.jobId - b.job.jobId,
  );
  return ranked.map((entry) => entry.job);
}
