import { isHeldBack } from "./github.ts";
import { publicQueue } from "./public-repo.ts";
import type { QueuedJob } from "./rank.ts";

export interface PollGitHub {
  isPrivate(repo: string): Promise<boolean>;
  queuedJobs(repo: string): Promise<QueuedJob[]>;
}

/**
 * The `--poll-only` read of every enrolled repo. Every token an enrolled repo needs is used here, so one that is missing,
 * expired or short of permissions fails the check by name before systemd is touched.
 *
 * A public repo is read as the dispatcher serves it: one `public: deploy-only` line, then
 * its queue only when every job in it is a deploy job the dispatcher would run, else a warning naming the job that holds it.
 * It never stops the repos after it from being checked.
 *
 * A poll the client held back for the shared rate limit (the reserve) proves the token and enrolment parse, since the token is
 * fetched before the check: it is noted as a warning and the repo is skipped, not failed.
 */
export async function pollEnrolled(options: { repos: readonly string[]; github: PollGitHub; note: (line: string) => void }): Promise<QueuedJob[]> {
  const queued: QueuedJob[] = [];
  for (const repo of options.repos) {
    let isPrivate: boolean;
    let jobs: QueuedJob[];
    try {
      isPrivate = await options.github.isPrivate(repo);
      jobs = await options.github.queuedJobs(repo);
    } catch (error) {
      // A call held back by the rate limit never reached GitHub: the token was fetched and the enrolment parsed, so the deploy goes on.
      if (!isHeldBack(error)) throw error;
      options.note(`warning: ${repo}: poll held back by the rate-limit reserve, not a failure: ${(error as Error).message}`);
      continue;
    }
    if (isPrivate) {
      queued.push(...jobs);
      continue;
    }
    options.note(`${repo}: public: deploy-only`);
    const served = publicQueue(jobs);
    if ("held" in served) options.note(`warning: ${repo} is public and not served: ${served.held}`);
    else queued.push(...served.jobs);
  }
  return queued;
}
