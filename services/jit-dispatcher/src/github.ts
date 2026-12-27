import type { TokenSource } from "./app-token.ts";
import { DEPLOY_LABEL, RELEASE_TEST_LABEL, type QueuedJob } from "./rank.ts";

/**
 * A call the client did not send because the shared rate limit is held back (the reserve, or a refusal GitHub just gave). It is
 * a wait, not a fault: nothing about the token or the enrolment is wrong.
 */
export class HeldBackError extends Error {}

/** Whether `error`, or the error it wraps, is a held-back call. */
export function isHeldBack(error: unknown): boolean {
  for (let current = error, depth = 0; current instanceof Error && depth < 5; current = current.cause, depth += 1) {
    if (current instanceof HeldBackError) return true;
  }
  return false;
}

/** What a private repo's job must ask for to be ours: `runs-on: [self-hosted, homelab]`. */
export const REQUIRED_LABELS = ["self-hosted", "homelab"];
/** A just-in-time runner's labels. The default labels are listed so a job's `Linux`/`X64` still matches. */
const RUNNER_LABELS = ["self-hosted", "homelab", "Linux", "X64"];
/**
 * GitHub gives a runner any queued job whose `runs-on` labels are all on the runner, so a job asking for `self-hosted`
 * alone is takeable by it (#615). The labels a minted runner may carry are the base set and the two extras
 * `runnerLabelsFor` adds. Such a job is listed, and the public gate decides whether it may run. GitHub matches labels
 * without regard to letter case, so the comparison ignores case too (#619).
 */
function takeableByRunner(labels: readonly unknown[]): boolean {
  const runnerCarries = [...RUNNER_LABELS, DEPLOY_LABEL, RELEASE_TEST_LABEL].map((label) => label.toLowerCase());
  return labels.length > 0 && labels.every((label) => typeof label === "string" && runnerCarries.includes(label.toLowerCase()));
}
/** Run statuses that can hold a queued job. A run held by a concurrency group stays `pending` after the group frees and its job is queued. */
const ACTIVE_RUN_STATUSES = ["queued", "in_progress", "pending"];
/** The default runner group, which is the only one a personal account has. */
const DEFAULT_RUNNER_GROUP_ID = 1;

/** The shared limit's headroom, said as the dispatcher acts on it: plenty (`ok`), under a fifth (`low`: poll slowly), or down to the reserve. */
export type RateState = "ok" | "low" | "reserve";

/** What the newest answer from GitHub said about the token's REST limit. */
export interface RateStatus {
  state: RateState;
  /** In the reserve, whether the deploy lane may still poll: more than the lane's floor is left. Absent: it may not. */
  laneOpen?: boolean;
  remaining: number;
  limit: number;
  /** When the window ends and the limit is full again, epoch ms. */
  resetAtMs: number;
  /** Requests this client has sent that GitHub billed (a 304 is free), over its life. */
  billed: number;
}

/**
 * The last calls of a window are never spent on polling: the limit is shared with every other client of the account,
 * and a dispatcher that takes the last of it blinds them all.
 */
export const RATE_RESERVE_CALLS = 500;
/** Below this share of the limit, polling slows down. */
export const RATE_LOW_FRACTION = 0.2;
/**
 * The deploy lane's floor: deploy-job checks may spend the reserve down to this many calls. The reserve keeps
 * the account's other clients alive; a promotion the owner approved is one of the few things worth some of it, and most
 * lane reads are 304s that cost nothing.
 */
export const DEPLOY_FLOOR_CALLS = 100;

export interface GitHubClientOptions {
  /** A fixed token, or a source asked before every request (a GitHub App's, with the PAT as fallback). */
  token: string | TokenSource;
  fetch?: typeof fetch;
  baseUrl?: string;
  now?: () => number;
  /** A cached answer older than this is fetched whole again, so a stale ETag cannot hide a job for long. */
  revalidateMs?: number;
  /** Where a warning goes. Each kind is said once per repo. */
  log?: (line: string) => void;
  /** The unfiltered run listing is only a safety net for the status-filtered ones: it is read at most this often per repo. Default 5 min; 0 reads it every poll. */
  unfilteredMs?: number;
  /** Polling GETs are refused once this few calls are left in the window. Default {@link RATE_RESERVE_CALLS}. */
  reserveCalls?: number;
  /** `low` below this share of the limit. Default {@link RATE_LOW_FRACTION}. */
  lowFraction?: number;
  /** Deploy-lane polls are refused once this few calls are left. Default {@link DEPLOY_FLOOR_CALLS}. */
  deployFloorCalls?: number;
}

export interface MintedRunner {
  runnerId: number;
  encodedJitConfig: string;
}

interface CachedResponse {
  etag: string;
  body: unknown;
  /** When the body was last fetched whole (a 304 does not renew it). */
  fetchedAt: number;
}

interface RunSummary {
  id: number;
  event: string;
  headBranch: string;
  defaultBranch: string;
  /** The run's `head_repository.full_name`. Empty when the run names none. */
  headRepo: string;
  /** The workflow's `name:`, as GitHub names it on the run. Empty when the run carries none. */
  workflowName: string;
  /** The pull requests the run belongs to, as GitHub names them on the run. Empty when it names none. */
  pullRequests: number[];
}

/** The branch a promotion pushes to. A run on it, or a `workflow_dispatch` run, is where a deploy-class job comes from. */
const DEPLOY_BRANCH = "deploy";
/** How many runs one deploy-lane listing reads. A promotion queues a handful. */
const LANE_PAGE_SIZE = 20;

/** Where a call is allowed to go. `lane` calls are deploy-job checks: they may use the reserve, down to the lane's floor. */
export interface CallOptions {
  lane?: boolean;
}

/** A full page of open pull requests may be only part of the list, so it is not used to drop a run. */
const PULLS_PAGE_SIZE = 100;
const PULL_REQUEST_EVENTS = ["pull_request", "pull_request_target"];

/** The slice of the GitHub REST API the dispatcher needs. Polls send ETags, so a 304 costs no rate limit. */
export class GitHubClient {
  readonly #token: TokenSource;
  #bucket: string | undefined;
  readonly #fetch: typeof fetch;
  readonly #baseUrl: string;
  readonly #now: () => number;
  readonly #revalidateMs: number;
  readonly #log: (line: string) => void;
  readonly #unfilteredMs: number;
  readonly #reserveCalls: number;
  readonly #lowFraction: number;
  readonly #deployFloorCalls: number;
  readonly #warned = new Set<string>();
  /** The newest reading of the limit, the lowest balance seen in its window. */
  #rate: { remaining: number; limit: number; resetAtMs: number } | undefined;
  #billed = 0;
  /** When each repo's unfiltered listing was last read, and the runs only it showed. */
  readonly #unfilteredReadAt = new Map<string, number>();
  readonly #unfilteredOnly = new Map<string, Map<number, RunSummary>>();
  /** Epoch ms until which GitHub has said it will refuse this token: the rate limit is spent, or a secondary limit asked for a pause. */
  #limitedUntil = 0;
  readonly #cache = new Map<string, CachedResponse>();
  /** Cache keys of each repo's per-run job lists, to drop the lists of runs that have left. */
  readonly #jobKeysByRepo = new Map<string, Map<number, string>>();

  constructor(options: GitHubClientOptions) {
    const { token } = options;
    this.#token = typeof token === "string" ? async () => ({ token, bucket: "static" }) : token;
    this.#fetch = options.fetch ?? fetch;
    this.#baseUrl = options.baseUrl ?? "https://api.github.com";
    this.#now = options.now ?? Date.now;
    this.#revalidateMs = options.revalidateMs ?? 300_000;
    this.#log = options.log ?? (() => {});
    this.#unfilteredMs = options.unfilteredMs ?? 300_000;
    this.#reserveCalls = options.reserveCalls ?? RATE_RESERVE_CALLS;
    this.#lowFraction = options.lowFraction ?? RATE_LOW_FRACTION;
    this.#deployFloorCalls = options.deployFloorCalls ?? DEPLOY_FLOOR_CALLS;
  }

  /** What the last answer said about the limit; undefined before the first answer and once its window has reset. */
  rateStatus(): RateStatus | undefined {
    const rate = this.#rate;
    if (rate === undefined || this.#now() >= rate.resetAtMs) return undefined;
    const state: RateState = rate.remaining <= this.#reserveCalls ? "reserve" : rate.remaining < this.#lowFraction * rate.limit ? "low" : "ok";
    return { state, laneOpen: rate.remaining > this.#deployFloorCalls, remaining: rate.remaining, limit: rate.limit, resetAtMs: rate.resetAtMs, billed: this.#billed };
  }

  async isPrivate(repo: string, options: CallOptions = {}): Promise<boolean> {
    const body = await this.#request("GET", `/repos/${repo}`, undefined, [], options.lane === true);
    return isRecord(body) && body["private"] === true;
  }

  /**
   * Jobs waiting for a `[self-hosted, homelab]` runner, from runs that are queued, in progress or pending.
   *
   * The status-filtered listings alone are not trusted: GitHub has returned them empty while a run was
   * queued. The unfiltered recent listing is read too and filtered here. A run held by a
   * concurrency group is `pending`, so it has its own listing, which a busy repo's 100-run window cannot push out
   *. All four carry ETags, so a poll with nothing new costs four 304s. The unfiltered listing changes
   * whenever any run in the repo moves, so it is read at most every `unfilteredMs` and the runs only it showed are kept
   * between reads.
   */
  async queuedJobs(repo: string, options: CallOptions = {}): Promise<QueuedJob[]> {
    const lane = options.lane === true;
    const runs = new Map<number, RunSummary>();
    for (const status of ACTIVE_RUN_STATUSES) {
      this.#collectRuns(runs, await this.#conditionalGet(`/repos/${repo}/actions/runs?status=${status}&per_page=100`, lane), false);
    }
    await this.#addUnfilteredRuns(repo, runs, lane);
    await this.#dropClosedPullRequestRuns(repo, runs, lane);

    const jobKeys = this.#jobKeysByRepo.get(repo) ?? new Map<number, string>();
    this.#jobKeysByRepo.set(repo, jobKeys);
    for (const [runId, key] of jobKeys) {
      if (!runs.has(runId)) {
        this.#cache.delete(key);
        jobKeys.delete(runId);
      }
    }

    return this.#queuedJobsOf(repo, runs, jobKeys, lane);
  }

  /**
   * The deploy-class jobs waiting for a runner, and only those: the runs on the `deploy` branch (queued, or pending in a
   * concurrency group) and the queued `workflow_dispatch` runs, which is where a promotion's Deploy and Release runs and
   * a rollback come from. Three small listings and their jobs, all revalidated with the ETag already held, so with
   * nothing new a poll is a handful of 304s that cost no rate limit. This is the one poll the reserve lets through, down
   * to the lane's floor; it is never used for a public repo, whose whole queue must be read.
   */
  async queuedDeployJobs(repo: string): Promise<QueuedJob[]> {
    const runs = new Map<number, RunSummary>();
    for (const listing of [`status=queued&branch=${DEPLOY_BRANCH}`, `status=pending&branch=${DEPLOY_BRANCH}`, "status=queued&event=workflow_dispatch"]) {
      this.#collectRuns(runs, await this.#conditionalGet(`/repos/${repo}/actions/runs?${listing}&per_page=${LANE_PAGE_SIZE}`, true), false);
    }
    const jobKeys = this.#jobKeysByRepo.get(repo) ?? new Map<number, string>();
    this.#jobKeysByRepo.set(repo, jobKeys);
    return this.#queuedJobsOf(repo, runs, jobKeys, true);
  }

  /** The queued `[self-hosted, homelab]` jobs of these runs, read from each run's job list. */
  async #queuedJobsOf(repo: string, runs: Map<number, RunSummary>, jobKeys: Map<number, string>, lane: boolean): Promise<QueuedJob[]> {
    const queued: QueuedJob[] = [];
    for (const run of runs.values()) {
      const path = `/repos/${repo}/actions/runs/${run.id}/jobs?filter=latest&per_page=100`;
      jobKeys.set(run.id, path);
      const body = await this.#conditionalGet(path, lane);
      for (const job of recordList(body, "jobs")) {
        const jobId = numberField(job, "id");
        const labels = Array.isArray(job["labels"]) ? job["labels"] : [];
        if (jobId === undefined || job["status"] !== "queued") continue;
        if (!takeableByRunner(labels)) continue;
        const entry: QueuedJob = {
          repo,
          runId: run.id,
          jobId,
          event: run.event,
          headBranch: run.headBranch,
          defaultBranch: run.defaultBranch,
          workflowName: run.workflowName,
          labels: labels.filter((label): label is string => typeof label === "string"),
          createdAt: stringField(job, "created_at"),
        };
        if (run.headRepo !== "") entry.headRepo = run.headRepo;
        queued.push(entry);
      }
    }
    return queued;
  }

  /** Adds the runs of a listing. `activeOnly` skips runs that are not queued, in progress or pending (the unfiltered listing). */
  #collectRuns(runs: Map<number, RunSummary>, body: unknown, activeOnly: boolean): Map<number, RunSummary> {
    const added = new Map<number, RunSummary>();
    for (const run of recordList(body, "workflow_runs")) {
      const id = numberField(run, "id");
      if (id === undefined || runs.has(id)) continue;
      if (activeOnly && !ACTIVE_RUN_STATUSES.includes(stringField(run, "status"))) continue;
      const repository = run["repository"];
      const summary: RunSummary = {
        id,
        event: stringField(run, "event"),
        headBranch: stringField(run, "head_branch"),
        defaultBranch: isRecord(repository) ? stringField(repository, "default_branch") : "",
        headRepo: isRecord(run["head_repository"]) ? stringField(run["head_repository"], "full_name") : "",
        workflowName: stringField(run, "name"),
        pullRequests: recordList(run, "pull_requests").flatMap((pull) => numberField(pull, "number") ?? []),
      };
      runs.set(id, summary);
      added.set(id, summary);
    }
    return added;
  }

  /** The unfiltered listing's active runs that the filtered ones lacked: read when due, else the ones the last read found. */
  async #addUnfilteredRuns(repo: string, runs: Map<number, RunSummary>, lane: boolean): Promise<void> {
    const readAt = this.#unfilteredReadAt.get(repo);
    if (readAt === undefined || this.#now() - readAt >= this.#unfilteredMs) {
      const body = await this.#conditionalGet(`/repos/${repo}/actions/runs?per_page=100`, lane);
      this.#unfilteredOnly.set(repo, this.#collectRuns(runs, body, true));
      this.#unfilteredReadAt.set(repo, this.#now());
      return;
    }
    for (const [id, summary] of this.#unfilteredOnly.get(repo) ?? []) {
      if (!runs.has(id)) runs.set(id, summary);
    }
  }

  /**
   * A pull request run whose pull requests have all closed is not worth a runner: nobody waits on its check, and GitHub
   * leaves its jobs queued. A run that names no pull request is kept, as is every run when the open list
   * cannot be read (the token may lack Pull requests: read) or fills a page. One cheap call, a 304 when nothing changed.
   */
  async #dropClosedPullRequestRuns(repo: string, runs: Map<number, RunSummary>, lane: boolean): Promise<void> {
    const candidates = [...runs.values()].filter((run) => PULL_REQUEST_EVENTS.includes(run.event) && run.pullRequests.length > 0);
    if (candidates.length === 0) return;
    let open: Set<number>;
    try {
      const body = await this.#conditionalGet(`/repos/${repo}/pulls?state=open&per_page=${PULLS_PAGE_SIZE}`, lane);
      const list = Array.isArray(body) ? body.filter(isRecord) : [];
      if (list.length >= PULLS_PAGE_SIZE) return;
      open = new Set(list.flatMap((pull) => numberField(pull, "number") ?? []));
    } catch (error) {
      if (!this.#warned.has(repo)) {
        this.#warned.add(repo);
        const reason = error instanceof Error ? error.message : String(error);
        this.#log(`warning: ${repo}: cannot list open pull requests (${reason}), so runs of closed pull requests are not dropped. The token needs Pull requests: read on this repo`);
      }
      return;
    }
    for (const run of candidates) {
      if (!run.pullRequests.some((number) => open.has(number))) runs.delete(run.id);
    }
  }

  async mintJitConfig(repo: string, name: string, extraLabels: readonly string[] = []): Promise<MintedRunner> {
    const body = await this.#request("POST", `/repos/${repo}/actions/runners/generate-jitconfig`, {
      name,
      runner_group_id: DEFAULT_RUNNER_GROUP_ID,
      labels: [...RUNNER_LABELS, ...extraLabels],
      work_folder: "_work",
    });
    const runner = isRecord(body) ? body["runner"] : undefined;
    const runnerId = isRecord(runner) ? numberField(runner, "id") : undefined;
    const encoded = isRecord(body) ? body["encoded_jit_config"] : undefined;
    if (runnerId === undefined || typeof encoded !== "string" || encoded === "") {
      throw new Error(`generate-jitconfig for ${repo} returned no runner id or config`);
    }
    return { runnerId, encodedJitConfig: encoded };
  }

  /** Removes a runner registration. One that is already gone (a JIT runner is deleted after its job) is fine. */
  async deleteRunner(repo: string, runnerId: number): Promise<void> {
    await this.#request("DELETE", `/repos/${repo}/actions/runners/${runnerId}`, undefined, [404]);
  }

  /** A lane read revalidates whatever it holds, however old: a 304 costs nothing, and a full read in the reserve costs one of the few calls left. */
  async #conditionalGet(path: string, lane = false): Promise<unknown> {
    const known = this.#cache.get(path);
    const cached = known !== undefined && (lane || this.#now() - known.fetchedAt < this.#revalidateMs) ? known : undefined;
    const response = await this.#send("GET", path, undefined, cached === undefined ? {} : { "if-none-match": cached.etag }, lane);
    if (response.status === 304) {
      if (cached === undefined) throw new Error(`GET ${path}: 304 with nothing cached`);
      return cached.body;
    }
    const body = await this.#expect(response, "GET", path, []);
    const etag = response.headers.get("etag");
    if (etag !== null) this.#cache.set(path, { etag, body, fetchedAt: this.#now() });
    else this.#cache.delete(path);
    return body;
  }

  async #request(method: string, path: string, payload?: unknown, tolerate: number[] = [], lane = false): Promise<unknown> {
    return this.#expect(await this.#send(method, path, payload, {}, lane), method, path, tolerate);
  }

  async #send(method: string, path: string, payload: unknown, extra: Record<string, string>, lane = false): Promise<Response> {
    const grant = await this.#token();
    // A different token has a different rate limit: what the last one said no longer applies.
    if (this.#bucket !== undefined && this.#bucket !== grant.bucket) this.#rate = undefined;
    this.#bucket = grant.bucket;
    const headers: Record<string, string> = {
      authorization: `Bearer ${grant.token}`,
      accept: "application/vnd.github+json",
      "x-github-api-version": "2022-11-28",
      "user-agent": "homelab-jit-dispatcher",
      ...extra,
    };
    const init: RequestInit = { method, headers };
    if (payload !== undefined) {
      headers["content-type"] = "application/json";
      init.body = JSON.stringify(payload);
    }
    // While GitHub is refusing the token for its rate limit, a request only adds to the pile. The account's 5000 an hour
    // are shared with every other client of the owner, and a spent limit answers 403 on every repo.
    if (this.#now() < this.#limitedUntil) {
      throw new HeldBackError(`${method} ${path} not sent: ${this.#limitText()}`);
    }
    // The last calls of the window belong to everyone else. A runner still gets minted and a registration deleted:
    // those are a handful an hour and a leaked registration is worse than the call.
    const status = method === "GET" ? this.rateStatus() : undefined;
    if (status?.state === "reserve" && !(lane && status.laneOpen === true)) {
      throw new HeldBackError(`${method} ${path} not sent: rate limit reserve: ${status.remaining} of ${status.limit} left, kept for the account's other clients until ${new Date(status.resetAtMs).toISOString()}${lane ? ` (the deploy lane's floor of ${this.#deployFloorCalls} is reached too)` : ""}`);
    }
    const response = await this.#fetch(`${this.#baseUrl}${path}`, init);
    this.#noteRate(response);
    this.#noteRateLimit(response);
    return response;
  }

  /**
   * Reads the limit off any answer. Within a window the balance only falls, so a late answer from a call sent earlier cannot raise it.
   * A 401 is the exception: GitHub answers a refused token with the unauthenticated bucket's headers (60 an hour), which say
   * nothing about the token's own limit. Taken as the token's, they put every poll in the reserve until the hour ended, with
   * the box idle and deploys queued for 33 minutes. The refusal itself still surfaces as the call's error.
   */
  #noteRate(response: Response): void {
    if (response.status !== 304) this.#billed += 1;
    if (response.status === 401) return;
    const remaining = Number(response.headers.get("x-ratelimit-remaining") ?? Number.NaN);
    const limit = Number(response.headers.get("x-ratelimit-limit") ?? this.#rate?.limit ?? Number.NaN);
    const reset = Number(response.headers.get("x-ratelimit-reset") ?? Number.NaN);
    if (!Number.isFinite(remaining) || !Number.isFinite(limit) || !Number.isFinite(reset) || limit <= 0 || reset <= 0) return;
    const resetAtMs = reset * 1000;
    const known = this.#rate;
    if (known !== undefined && resetAtMs < known.resetAtMs) return;
    const sameWindow = known !== undefined && known.resetAtMs === resetAtMs;
    this.#rate = { remaining: sameWindow ? Math.min(known.remaining, remaining) : remaining, limit, resetAtMs };
  }

  /** Remembers a rate-limit refusal: a 403 or 429 with no requests left (until the reset time) or a Retry-After (secondary limit). */
  #noteRateLimit(response: Response): void {
    if (response.status !== 403 && response.status !== 429) return;
    const reset = Number(response.headers.get("x-ratelimit-reset"));
    if (response.headers.get("x-ratelimit-remaining") === "0" && Number.isFinite(reset) && reset > 0) {
      this.#limitedUntil = reset * 1000;
      return;
    }
    const retryAfter = Number(response.headers.get("retry-after"));
    if (Number.isFinite(retryAfter) && retryAfter > 0) this.#limitedUntil = this.#now() + retryAfter * 1000;
  }

  #limitText(): string {
    return `rate limit: GitHub is refusing this token until ${new Date(this.#limitedUntil).toISOString()}`;
  }

  /** The response body, or an error that names the status and path. The body is not quoted: it may echo a credential. */
  async #expect(response: Response, method: string, path: string, tolerate: number[]): Promise<unknown> {
    if (tolerate.includes(response.status)) return undefined;
    if (!response.ok) {
      const limited = this.#now() < this.#limitedUntil && (response.status === 403 || response.status === 429);
      throw new Error(`${method} ${path} failed: HTTP ${response.status}${limited ? ` (${this.#limitText()})` : ""}`);
    }
    const text = await response.text();
    return text === "" ? undefined : (JSON.parse(text) as unknown);
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function recordList(body: unknown, key: string): Record<string, unknown>[] {
  const list = isRecord(body) ? body[key] : undefined;
  return Array.isArray(list) ? list.filter(isRecord) : [];
}

function numberField(record: Record<string, unknown>, key: string): number | undefined {
  const value = record[key];
  return typeof value === "number" ? value : undefined;
}

function stringField(record: Record<string, unknown>, key: string): string {
  const value = record[key];
  return typeof value === "string" ? value : "";
}
