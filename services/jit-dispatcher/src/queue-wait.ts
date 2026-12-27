import { classifyJob, type JobClass, type QueuedJob } from "./rank.ts";

const MIN = 60_000;

/** A job that ran on a homelab runner: what its wait and its minutes are read from. */
export interface FinishedJob extends QueuedJob {
  startedAt: string;
  completedAt: string;
}

/**
 * The owner's queue-wait targets, as p90 of `created_at` to `started_at` over a week. The classes are the
 * dispatcher's own (rank.ts), so a job is budgeted by the class it is served in.
 */
export const CLASS_TARGET_MS: Record<JobClass, number> = {
  pr: 15 * MIN,
  trunk: 15 * MIN,
  main: 30 * MIN,
  deploy: 60 * MIN,
};

/** The owner's order, which is also the dispatcher's serving order. */
const CLASS_ORDER: readonly JobClass[] = ["pr", "trunk", "main", "deploy"];

const CLASS_LABEL: Record<JobClass, string> = {
  pr: "pull_request",
  trunk: "push to main in a trunk repo",
  main: "push to main, other repos",
  deploy: "push to deploy / workflow_dispatch",
};

export interface RepoMinutes {
  repo: string;
  jobMinutes: number;
}

export interface ClassReport {
  class: JobClass;
  targetMs: number;
  /** Jobs counted: those with a readable wait. */
  jobs: number;
  /** Undefined with no jobs. */
  p90Ms: number | undefined;
  /** The p90 is above the target. No jobs is never over. */
  over: boolean;
  /** The busiest repos of the whole window, not only of this class: queue wait comes from total load. */
  topRepos: RepoMinutes[];
}

/** The `p` quantile (0..1) by linear interpolation between ranks, the method of docs/research/ci-time-per-repo.md. Undefined for no values. */
export function percentile(values: readonly number[], p: number): number | undefined {
  if (values.length === 0) return undefined;
  const sorted = [...values].sort((a, b) => a - b);
  const rank = p * (sorted.length - 1);
  const lower = Math.floor(rank);
  const upper = Math.ceil(rank);
  const low = sorted[lower] ?? 0;
  const high = sorted[upper] ?? low;
  return low + (high - low) * (rank - lower);
}

/** Ms between two ISO timestamps; undefined when either does not read. */
function span(from: string, to: string): number | undefined {
  const start = Date.parse(from);
  const end = Date.parse(to);
  return Number.isFinite(start) && Number.isFinite(end) ? end - start : undefined;
}

const TOP_REPOS = 3;

/** The p90 queue wait of every class against its target, with the week's busiest repos on each. A job with an unreadable timestamp is skipped. */
export function queueWaitReport(jobs: readonly FinishedJob[], trunkRepos: ReadonlySet<string>): ClassReport[] {
  const waits = new Map<JobClass, number[]>(CLASS_ORDER.map((name) => [name, []]));
  const minutesByRepo = new Map<string, number>();
  // classifyJob also reports starvation ageing, which means nothing for a finished job: the limits below are never reached.
  const never = { now: 0, trunkRepos, mainAgedMs: Number.POSITIVE_INFINITY, deployAgedMs: Number.POSITIVE_INFINITY };
  for (const job of jobs) {
    const wait = span(job.createdAt, job.startedAt);
    const ran = span(job.startedAt, job.completedAt);
    if (wait === undefined || ran === undefined) continue;
    waits.get(classifyJob(job, never).class)?.push(Math.max(0, wait));
    minutesByRepo.set(job.repo, (minutesByRepo.get(job.repo) ?? 0) + Math.max(0, ran) / MIN);
  }
  const topRepos = [...minutesByRepo]
    .map(([repo, jobMinutes]) => ({ repo, jobMinutes }))
    .sort((a, b) => b.jobMinutes - a.jobMinutes || a.repo.localeCompare(b.repo))
    .slice(0, TOP_REPOS);
  return CLASS_ORDER.map((name) => {
    const classWaits = waits.get(name) ?? [];
    const p90Ms = percentile(classWaits, 0.9);
    const targetMs = CLASS_TARGET_MS[name];
    return { class: name, targetMs, jobs: classWaits.length, p90Ms, over: p90Ms !== undefined && p90Ms > targetMs, topRepos };
  });
}

export interface AlertContext {
  days: number;
  /** Repos whose jobs could not be read: the figures leave them out. */
  failures: { repo: string; reason: string }[];
}

const minutes = (ms: number): string => `${Math.round((ms / MIN) * 10) / 10}`;

/** The notice-board body: first line the summary, then each missed class, then the repos to look at. */
export function formatAlert(reports: readonly ClassReport[], context: AlertContext): string {
  const missed = reports.filter((report) => report.over);
  const lines = [`CI queue wait over target: ${missed.map((report) => report.class).join(", ")} (p90 of created_at to started_at, last ${context.days} days)`, ""];
  for (const report of missed) {
    lines.push(`- **${report.class}** (${CLASS_LABEL[report.class]}): p90 ${minutes(report.p90Ms ?? 0)} min, target ${minutes(report.targetMs)} min, ${report.jobs} jobs`);
  }
  const top = missed[0]?.topRepos ?? [];
  if (top.length > 0) {
    lines.push("", `Top repos by job-minutes this week: ${top.map((entry) => `${entry.repo}: ${Math.round(entry.jobMinutes)} job-min`).join("; ")}`);
  }
  if (context.failures.length > 0) {
    lines.push("", `Figures leave out repos that were not read: ${context.failures.map((failure) => `${failure.repo} (${failure.reason})`).join("; ")}`);
  }
  lines.push("", "Nothing is skipped automatically. Method and what to do: docs/runbooks/jit-dispatcher.md, \"Weekly queue-wait check\".");
  return lines.join("\n");
}
