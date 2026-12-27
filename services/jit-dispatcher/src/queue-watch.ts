import type { BoardMessage } from "./board-post.ts";
import { collectFinishedJobs, type JobHistorySource } from "./job-history.ts";
import { formatAlert, queueWaitReport } from "./queue-wait.ts";

const DAY_MS = 24 * 3_600_000;

export interface QueueWatchDeps {
  /** The repos with a homelab runner: the dispatcher's enrolment. */
  repos: readonly string[];
  /** `owner/repo`, lower-cased: loop-state's `trunk_repos`. */
  trunkRepos: () => Promise<ReadonlySet<string>>;
  source: JobHistorySource;
  post: (message: BoardMessage) => Promise<void>;
  now: () => number;
  days: number;
  dryRun: boolean;
  log: (line: string) => void;
}

export interface QueueWatchResult {
  /** False when some repo could not be read: the figures are then partial and the unit should fail. */
  ok: boolean;
  alerted: boolean;
}

/**
 * The weekly check: p90 queue wait per class over the window against the owner's targets, one board
 * warning when any class misses. A throw (no repos, trunk list unreadable, board unreachable) fails the run. A repo
 * that cannot be read does not stop the others: it is named in the alert and `ok` is false. Nothing here skips a job.
 */
export async function runQueueWatch(deps: QueueWatchDeps): Promise<QueueWatchResult> {
  if (deps.repos.length === 0) throw new Error("no enrolled repos: nothing to measure (is the dispatcher's enrolment file empty?)");
  const trunkRepos = await deps.trunkRepos();
  const sinceMs = deps.now() - deps.days * DAY_MS;
  const { jobs, failures } = await collectFinishedJobs(deps.source, deps.repos, sinceMs);
  for (const failure of failures) deps.log(`could not read ${failure.repo}: ${failure.reason}`);
  if (failures.length === deps.repos.length) {
    deps.log("no repo could be read: no figures, no alert");
    return { ok: false, alerted: false };
  }

  const reports = queueWaitReport(jobs, trunkRepos);
  deps.log(`${jobs.length} jobs from ${deps.repos.length - failures.length} of ${deps.repos.length} repos over ${deps.days} days; ${trunkRepos.size} trunk repos`);
  for (const report of reports) {
    const figure = report.p90Ms === undefined ? "no jobs" : `p90 ${Math.round((report.p90Ms / 60_000) * 10) / 10} min over ${report.jobs} jobs`;
    deps.log(`${report.class}: ${figure}, target ${report.targetMs / 60_000} min${report.over ? ": OVER" : ""}`);
  }

  if (reports.some((report) => report.over)) {
    const message: BoardMessage = { kind: "warning", importance: "high", body: formatAlert(reports, { days: deps.days, failures }) };
    if (deps.dryRun) deps.log(`[dry-run] would post to the notice board:\n${message.body}`);
    else {
      await deps.post(message);
      deps.log("posted the alert to the notice board");
    }
    return { ok: failures.length === 0, alerted: !deps.dryRun };
  }
  return { ok: failures.length === 0, alerted: false };
}
