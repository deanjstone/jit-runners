import type { TokenSource } from "./app-token.ts";
import { HeldBackError, RATE_RESERVE_CALLS } from "./github.ts";
import type { FinishedJob } from "./queue-wait.ts";

/** The finished jobs of a repo that started at or after `sinceMs`. */
export interface JobHistorySource {
  finishedJobs(repo: string, sinceMs: number): Promise<FinishedJob[]>;
}

/** Shared counter of rate-limit waits across owner clients so one run stays bounded even across multiple tokens. */
export interface RateWaitBudget {
  used: number;
  limit: number;
}

export interface JobHistoryOptions {
  /** A fixed token, or a source asked before every request (a GitHub App's, with the PAT as fallback). */
  token: string | TokenSource;
  fetch?: typeof fetch;
  baseUrl?: string;
  now?: () => number;
  sleep?: (ms: number) => Promise<void>;
  log?: (line: string) => void;
  /** Stop once this few calls are left in the window: they belong to the account's other clients. Default {@link RATE_RESERVE_CALLS}. */
  reserveCalls?: number;
  /** Maximum rate-limit resets to pause through before failing with HeldBackError. Default {@link DEFAULT_MAX_RATE_LIMIT_WAITS}. */
  maxRateLimitWaits?: number;
  /** Shared wait budget across owner clients; overrides `maxRateLimitWaits` when passed. */
  waitBudget?: RateWaitBudget;
  /** Safety margin after `x-ratelimit-reset` so clock skew does not fire before GitHub resets the window. Default 5 s. */
  resetBufferMs?: number;
}

const PAGE_SIZE = 100;
export const DEFAULT_MAX_RATE_LIMIT_WAITS = 2;
const DEFAULT_RESET_BUFFER_MS = 5_000;

/**
 * A week of one repo's runs and jobs, read with plain GETs. A job counts the way the research method counts it
 * (docs/research/ci-time-per-repo.md): every attempt (`filter=all`), completed, with a `runner_name`, so a job skipped by
 * an `if:` is out, and started inside the window. The wait it is measured on is `created_at` to `started_at`.
 *
 * When the token reaches the rate-limit reserve (or GitHub answers 403/429 with a reset or Retry-After), this pauses
 * in-place until the window resets and resumes from the exact page/run, rather than discarding earlier repos and
 * re-fetching them on a systemd restart.
 */
export class GitHubJobHistory implements JobHistorySource {
  readonly #token: TokenSource;
  readonly #fetch: typeof fetch;
  readonly #baseUrl: string;
  readonly #now: () => number;
  readonly #sleep: (ms: number) => Promise<void>;
  readonly #log: (line: string) => void;
  readonly #reserveCalls: number;
  readonly #waitBudget: RateWaitBudget;
  readonly #resetBufferMs: number;
  #bucket: string | undefined;
  #rate: { remaining: number; limit: number; resetAtMs: number } | undefined;

  constructor(options: JobHistoryOptions) {
    const { token } = options;
    this.#token = typeof token === "string" ? async () => ({ token, bucket: "static" }) : token;
    this.#fetch = options.fetch ?? fetch;
    this.#baseUrl = options.baseUrl ?? "https://api.github.com";
    this.#now = options.now ?? Date.now;
    this.#sleep = options.sleep ?? ((ms) => new Promise((resolve) => setTimeout(resolve, ms)));
    this.#log = options.log ?? (() => {});
    this.#reserveCalls = options.reserveCalls ?? RATE_RESERVE_CALLS;
    this.#waitBudget = options.waitBudget ?? { used: 0, limit: options.maxRateLimitWaits ?? DEFAULT_MAX_RATE_LIMIT_WAITS };
    this.#resetBufferMs = options.resetBufferMs ?? DEFAULT_RESET_BUFFER_MS;
  }

  async finishedJobs(repo: string, sinceMs: number): Promise<FinishedJob[]> {
    const day = new Date(sinceMs).toISOString().slice(0, 10);
    const found: FinishedJob[] = [];
    for (let page = 1; ; page += 1) {
      const body = await this.#get(`/repos/${repo}/actions/runs?created=${encodeURIComponent(`>=${day}`)}&per_page=${PAGE_SIZE}&page=${page}`);
      const runs = recordList(body, "workflow_runs");
      for (const run of runs) {
        const runId = run["id"];
        if (typeof runId !== "number") continue;
        const repository = run["repository"];
        const context = {
          repo,
          runId,
          event: stringField(run, "event"),
          headBranch: stringField(run, "head_branch"),
          defaultBranch: isRecord(repository) ? stringField(repository, "default_branch") : "",
        };
        found.push(...(await this.#jobsOf(context, sinceMs)));
      }
      if (runs.length < PAGE_SIZE) return found;
    }
  }

  async #jobsOf(run: { repo: string; runId: number; event: string; headBranch: string; defaultBranch: string }, sinceMs: number): Promise<FinishedJob[]> {
    const jobs: FinishedJob[] = [];
    for (let page = 1; ; page += 1) {
      const body = await this.#get(`/repos/${run.repo}/actions/runs/${run.runId}/jobs?filter=all&per_page=${PAGE_SIZE}&page=${page}`);
      const list = recordList(body, "jobs");
      for (const job of list) {
        const jobId = job["id"];
        const startedAt = stringField(job, "started_at");
        if (typeof jobId !== "number" || job["status"] !== "completed" || stringField(job, "runner_name") === "") continue;
        const completedAt = stringField(job, "completed_at");
        if (startedAt === "" || completedAt === "" || !(Date.parse(startedAt) >= sinceMs)) continue;
        jobs.push({ ...run, jobId, createdAt: stringField(job, "created_at"), startedAt, completedAt });
      }
      if (list.length < PAGE_SIZE) return jobs;
    }
  }

  async #get(path: string): Promise<unknown> {
    for (;;) {
      const grant = await this.#token();
      if (this.#bucket !== undefined && this.#bucket !== grant.bucket) this.#rate = undefined;
      this.#bucket = grant.bucket;

      const rate = this.#rate;
      if (rate !== undefined && this.#now() < rate.resetAtMs && rate.remaining <= this.#reserveCalls) {
        if (this.#waitBudget.used < this.#waitBudget.limit) {
          const waitMs = Math.max(0, rate.resetAtMs - this.#now()) + this.#resetBufferMs;
          this.#waitBudget.used += 1;
          this.#log(`rate limit reserve: ${rate.remaining} of ${rate.limit} left; waiting ${Math.ceil(waitMs / 1000)}s until ${new Date(this.#now() + waitMs).toISOString()} (wait ${this.#waitBudget.used}/${this.#waitBudget.limit})`);
          await this.#sleep(waitMs);
          this.#rate = undefined;
          continue;
        }
        throw new HeldBackError(`GET ${path} not sent: rate limit reserve: ${rate.remaining} of ${rate.limit} left, kept for the account's other clients until ${new Date(rate.resetAtMs).toISOString()}`);
      }

      const response = await this.#fetch(`${this.#baseUrl}${path}`, {
        headers: {
          authorization: `Bearer ${grant.token}`,
          accept: "application/vnd.github+json",
          "x-github-api-version": "2022-11-28",
          "user-agent": "homelab-queue-watch",
        },
      });
      this.#noteRate(response);

      const retryWaitMs = this.#rateLimitRetryWaitMs(response);
      if (retryWaitMs !== undefined && this.#waitBudget.used < this.#waitBudget.limit) {
        this.#waitBudget.used += 1;
        this.#log(`rate limited (HTTP ${response.status}); waiting ${Math.ceil(retryWaitMs / 1000)}s until ${new Date(this.#now() + retryWaitMs).toISOString()} (wait ${this.#waitBudget.used}/${this.#waitBudget.limit})`);
        await this.#sleep(retryWaitMs);
        this.#rate = undefined;
        continue;
      }

      // The body is not quoted: an error page can echo a credential.
      if (!response.ok) throw new Error(`GET ${path} failed: HTTP ${response.status}`);
      return (await response.json()) as unknown;
    }
  }

  #rateLimitRetryWaitMs(response: Response): number | undefined {
    if (response.status !== 403 && response.status !== 429) return undefined;
    const reset = Number(response.headers.get("x-ratelimit-reset") ?? Number.NaN);
    if (response.headers.get("x-ratelimit-remaining") === "0" && Number.isFinite(reset) && reset > 0) {
      return Math.max(0, reset * 1000 - this.#now()) + this.#resetBufferMs;
    }
    const retryAfter = Number(response.headers.get("retry-after") ?? Number.NaN);
    if (Number.isFinite(retryAfter) && retryAfter > 0) return retryAfter * 1000;
    return undefined;
  }

  #noteRate(response: Response): void {
    if (response.status === 401) return;
    const remaining = Number(response.headers.get("x-ratelimit-remaining") ?? Number.NaN);
    const limit = Number(response.headers.get("x-ratelimit-limit") ?? Number.NaN);
    const reset = Number(response.headers.get("x-ratelimit-reset") ?? Number.NaN);
    if (Number.isFinite(remaining) && Number.isFinite(limit) && Number.isFinite(reset) && limit > 0 && reset > 0) {
      this.#rate = { remaining, limit, resetAtMs: reset * 1000 };
    }
  }
}

export interface CollectedJobs {
  jobs: FinishedJob[];
  /** Repos that could not be read, with why. Their jobs are missing from `jobs`. */
  failures: { repo: string; reason: string }[];
}

/** Reads the repos one after another, so a week of jobs is not asked for in a burst. A repo that fails is recorded and the rest are still read. */
export async function collectFinishedJobs(source: JobHistorySource, repos: readonly string[], sinceMs: number): Promise<CollectedJobs> {
  const result: CollectedJobs = { jobs: [], failures: [] };
  for (const repo of repos) {
    try {
      result.jobs.push(...(await source.finishedJobs(repo, sinceMs)));
    } catch (error) {
      result.failures.push({ repo, reason: error instanceof Error ? error.message : String(error) });
    }
  }
  return result;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function recordList(body: unknown, key: string): Record<string, unknown>[] {
  const list = isRecord(body) ? body[key] : undefined;
  return Array.isArray(list) ? list.filter(isRecord) : [];
}

function stringField(record: Record<string, unknown>, key: string): string {
  const value = record[key];
  return typeof value === "string" ? value : "";
}
