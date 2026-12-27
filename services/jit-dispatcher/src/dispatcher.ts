import type { EnrolledRepo } from "./config.ts";
import { decideStart, type MemoryPressure, type StartDecision } from "./capacity.ts";
import { type CallOptions, type MintedRunner, REQUIRED_LABELS, type RateStatus } from "./github.ts";
import { publicQueue } from "./public-repo.ts";
import { classifyJob, DEPLOY_LABEL, hasLabel, rankJobs, RELEASE_TEST_LABEL, runnerLabelsFor, type QueuedJob, type RankContext } from "./rank.ts";

export interface RunnerState {
  exited: boolean;
  /** The runner has logged "Running job": it holds its job and will exit when that ends. */
  jobStarted: boolean;
}

/** One started ephemeral runner. */
export interface RunnerHandle {
  readonly name: string;
  readonly repo: string;
  readonly weight: number;
  readonly runnerId: number;
  /** Settles when the runner's process ends, so the dispatcher can hand its slot to the next job at once. */
  readonly exited: Promise<void>;
  poll(): Promise<RunnerState>;
  /** Asks the runner to exit. It does not wait. */
  stop(): void;
  /** Removes the runner's working directory. */
  cleanup(): Promise<void>;
}

export interface LaunchRequest {
  name: string;
  repo: string;
  weight: number;
  /** True when the runner uses the dedicated deploy slot pool rather than regular job slots. */
  deploySlot?: boolean;
  /** True when the runner carries the `deploy` label, so systemd-oomd avoids its unit. Set whether or not the deploy slot pool is on. */
  deployRunner?: boolean;
  runnerId: number;
  encodedJitConfig: string;
}

export interface DispatcherDeps {
  /** The enrolled repos, read on every tick. */
  repos(): Promise<EnrolledRepo[]>;
  github: {
    /** The GitHub client's reading of its REST limit. In the reserve nothing is polled. */
    rateStatus?(): RateStatus | undefined;
    isPrivate(repo: string, options?: CallOptions): Promise<boolean>;
    queuedJobs(repo: string, options?: CallOptions): Promise<QueuedJob[]>;
    /**
     * Only the deploy-class jobs. In the reserve this is the one poll that is still sent, so a promotion the owner approved
     * is not left without a runner until the window resets. Absent: the reserve polls nothing.
     */
    queuedDeployJobs?(repo: string): Promise<QueuedJob[]>;
    /** `extraLabels` go on the runner after the homelab ones. */
    mintJitConfig(repo: string, name: string, extraLabels?: readonly string[]): Promise<MintedRunner>;
    deleteRunner(repo: string, runnerId: number): Promise<void>;
  };
  launch(request: LaunchRequest): Promise<RunnerHandle>;
  capacity(): Promise<number>;
  heldSlots(): Promise<number>;
  /** Dedicated slots reserved for `deploy`-labelled jobs only, on top of regular `capacity`. Default 1; 0 disables. */
  deploySlots?: number;
  /** Deploy-only slots held right now. Default 0. */
  heldDeploySlots?(): Promise<number>;
  ioFullAvg10(): Promise<number | undefined>;
  /** Undefined when /proc/pressure/memory cannot be read. */
  memoryPressure(): Promise<MemoryPressure | undefined>;
  /** Undefined when /proc/meminfo cannot be read. */
  memAvailableMb(): Promise<number | undefined>;
  /** True while the drain file exists: stop starting runners, let the running ones finish. */
  isDraining(): Promise<boolean>;
  /**
   * True once the process has been told to stop (SIGTERM): start nothing more, however far into a tick it is. Systemd
   * starts the next instance while this one is still finishing its tick, so a start after the signal is a second
   * dispatcher serving the same queue. Default: never.
   */
  isStopping?(): boolean;
  now(): number;
  newName(repo: string): string;
  log(line: string): void;
  ioFullMax: number;
  /** Mint nothing while memory `some avg60` is at or above this percentage. */
  memoryPressureMax: number;
  /** Mint nothing while MemAvailable is under this many MB. */
  memAvailableMinMb: number;
  /** A runner that has not taken a job within this long is stopped. */
  idleTimeoutMs: number;
  /** A job queued this long is stale: warned about, never treated as covered, and started despite I/O pressure. */
  staleQueueMs: number;
  /** Repos (`owner/repo`, lower-cased) whose push to the default branch ranks with pull requests. Read on every tick. */
  trunkRepos(): Promise<ReadonlySet<string>>;
  /** A main push queued this long goes ahead of every class. */
  mainAgedMs: number;
  /** A deploy job queued this long goes ahead of every class. */
  deployAgedMs: number;
  /** Runners started for one queue head that exit with nothing leaving the repo's queue, before the head is backed off. Default 3. */
  unservedLimit?: number;
  /** How long a backed-off queue head is left alone. Default 30 min. */
  backoffMs?: number;
  /** How long a repo's private/public reading is kept before it is read again. Default 15 min. */
  visibilityMs?: number;
}

export interface TickSummary {
  /** `starting` is the beat written before the first tick, while start-up housekeeping runs. */
  state: "starting" | "idle" | "running" | "draining" | "error";
  active: number;
  queued: number;
  started: string[];
  errors: string[];
  /** Why the top-priority job was not started this tick, when it was not. */
  waiting?: string;
  /** Jobs that have been queued longer than the stale limit and have no runner coming. */
  stale?: number;
}

interface ActiveRunner {
  handle: RunnerHandle;
  startedAt: number;
  jobStarted: boolean;
  registrationDeleted: boolean;
  /** True when this runner holds a dedicated deploy slot rather than a regular job slot. */
  deploySlot: boolean;
  /** The queue head this runner was started for, `repo#jobId`. */
  headKey: string;
  /** The repo's queued job ids when it started. */
  queuedIds: ReadonlySet<number>;
}

/** A runner that has exited and whose head job has not been checked against a fresh read of the repo's queue yet. */
interface ExitedRunner {
  repo: string;
  headKey: string;
  queuedIds: ReadonlySet<number>;
  runnerName: string;
}

const DEFAULT_UNSERVED_LIMIT = 3;
const DEFAULT_BACKOFF_MS = 30 * 60_000;
/** How long a repo's private/public reading is kept. One call per enrolled repo per interval. */
const DEFAULT_VISIBILITY_MS = 15 * 60_000;
/** Dedicated slots reserved for `deploy`-labelled jobs so a job waiting on heavy-lock.sh cannot stall a deploy. */
const DEFAULT_DEPLOY_SLOTS = 1;

/** At most this many runners start per tick, so a burst cannot outrun the I/O pressure reading. */
const STARTS_PER_TICK = 1;

/** A deferral, an unreadable file or a stale-job warning is logged at most this often per kind (per job for a stale job). */
const MEMORY_LOG_INTERVAL_MS = 5 * 60_000;

/** Enrolled repos polled at once. Most polls are 304s, so the pass is bound by latency, not by rate limit. */
const REPO_POLL_CONCURRENCY = 4;

export class Dispatcher {
  readonly #deps: DispatcherDeps;
  readonly #lastLogged = new Map<string, number>();
  readonly #active: ActiveRunner[] = [];
  /** Each repo's last reading of `private`, and when it was read. */
  readonly #visibility = new Map<string, { isPrivate: boolean; at: number }>();
  /** The queued job ids of each repo at its last successful poll. */
  readonly #repoQueues = new Map<string, ReadonlySet<number>>();
  readonly #exitedUnchecked: ExitedRunner[] = [];
  /** Runners started for a queue head after which the repo's queue had not moved, by `repo#jobId`. */
  readonly #unserved = new Map<string, number>();
  /** Queue heads left alone until the epoch ms, by `repo#jobId`. */
  readonly #backedOff = new Map<string, number>();
  /** The run each queue head belongs to, for the back-off line. */
  readonly #headRuns = new Map<string, number>();

  constructor(deps: DispatcherDeps) {
    this.#deps = deps;
  }

  get activeCount(): number {
    return this.#active.length;
  }

  /**
   * Settles when any runner now running has exited. Never settles while none runs. The loop races it against
   * its sleep, so a finished job's slot is handed on without waiting out the poll interval.
   */
  nextExit(): Promise<void> {
    if (this.#active.length === 0) return new Promise<void>(() => {});
    return Promise.race(this.#active.map((entry) => entry.handle.exited));
  }

  /** One pass: reap finished runners, poll the enrolled repos, and start a runner if the box has room. */
  async tick(): Promise<TickSummary> {
    const errors: string[] = [];
    await this.#reap(errors);

    const summary: TickSummary = { state: "idle", active: 0, queued: 0, started: [], errors };
    const finish = (): TickSummary => {
      summary.active = this.#active.length;
      if (summary.state !== "draining") summary.state = this.#active.length > 0 ? "running" : "idle";
      return summary;
    };

    if (this.#isStopping() || await this.#isDraining(errors)) {
      summary.state = "draining";
      return finish();
    }

    const rate = this.#deps.github.rateStatus?.();
    // In the reserve only the deploy lane polls, while it has calls above its floor.
    const lane = rate?.state === "reserve" && rate.laneOpen === true && this.#deps.github.queuedDeployJobs !== undefined;
    if (rate?.state === "reserve" && !lane) {
      // The client would refuse every poll anyway; saying so once in the summary beats an error per repo per pass.
      summary.waiting = `GitHub rate limit reserve: ${rate.remaining} of ${rate.limit} left, polling resumes at ${new Date(rate.resetAtMs).toISOString()}`;
      return finish();
    }

    const repos = await this.#deps.repos();
    const rank = await this.#rankContext(errors);
    const candidates = await this.#candidates(repos, rank, errors, lane);
    summary.queued = candidates.total;
    // A lane pass saw the deploy jobs only: its queues say nothing about whether a runner that exited served the repo.
    if (!lane) this.#settleExits(candidates.polled);
    const ranked = candidates.ranked.filter((job) => !this.#isBackedOff(job));
    if (ranked.length === 0) return finish();
    const staleJobs = ranked.filter((job) => this.#isStale(job));
    if (staleJobs.length > 0) summary.stale = staleJobs.length;

    const deploySlots = this.#deps.deploySlots ?? DEFAULT_DEPLOY_SLOTS;
    let capacity: number;
    let held: number;
    let heldDeploy: number;
    let io: number | undefined;
    let memory: MemoryPressure | undefined;
    let memAvailableMb: number | undefined;
    try {
      capacity = await this.#deps.capacity();
      held = await this.#deps.heldSlots();
      heldDeploy = deploySlots > 0 && this.#deps.heldDeploySlots !== undefined ? await this.#deps.heldDeploySlots() : 0;
      io = await this.#deps.ioFullAvg10();
      memory = await this.#deps.memoryPressure();
      memAvailableMb = await this.#deps.memAvailableMb();
    } catch (error) {
      errors.push(describe(error));
      return finish();
    }

    if (memory === undefined) {
      this.#logLimited("memory-pressure-unreadable", "memory pressure (/proc/pressure/memory) is unreadable: gating on I/O pressure and slots only");
    }
    if (memAvailableMb === undefined) {
      this.#logLimited("mem-available-unreadable", "MemAvailable (/proc/meminfo) is unreadable: not gating on free memory");
    }

    // Fair share: a repo with a running job starts no second one while another repo has a job queued.
    // It applies before the class order: the order only picks within the jobs this leaves eligible.
    const runningRepos = new Set(this.#active.map((entry) => entry.handle.repo));
    const runningDeployRepos = new Set(this.#active.filter((entry) => entry.deploySlot).map((entry) => entry.handle.repo));
    const queuedRepos = new Set(ranked.map((job) => job.repo));
    const queuedDeployRepos = new Set(ranked.filter((job) => this.#usesDeploySlot(job, rank, deploySlots)).map((job) => job.repo));
    const skippedRepos: string[] = [];
    let regularSlotsBlocked = false;
    let deploySlotsBlocked = false;

    for (const job of ranked) {
      if (summary.started.length >= STARTS_PER_TICK) break;
      if (this.#isStopping()) break;
      const usesDeploySlot = this.#usesDeploySlot(job, rank, deploySlots);
      if (usesDeploySlot && deploySlotsBlocked) continue;
      if (!usesDeploySlot && regularSlotsBlocked) continue;
      const busyRepos = usesDeploySlot ? runningDeployRepos : runningRepos;
      const waitingRepos = usesDeploySlot ? queuedDeployRepos : queuedRepos;
      if (busyRepos.has(job.repo) && [...waitingRepos].some((repo) => repo !== job.repo)) {
        if (!skippedRepos.includes(job.repo)) skippedRepos.push(job.repo);
        continue;
      }
      const weight = repos.find((entry) => entry.repo === job.repo)?.weight ?? 1;
      const ownWeight = this.#active
        .filter((entry) => !entry.deploySlot)
        .reduce((sum, entry) => sum + Math.min(entry.handle.weight, capacity), 0);
      const ownDeploy = this.#active.filter((entry) => entry.deploySlot).length;
      const stale = this.#isStale(job);
      const decision = decideStart({
        capacity: usesDeploySlot ? deploySlots : capacity,
        held: usesDeploySlot ? heldDeploy : held,
        ownWeight: usesDeploySlot ? ownDeploy : ownWeight,
        weight: usesDeploySlot ? 1 : weight,
        pool: usesDeploySlot ? "deploy" : "regular",
        // One ceiling for the box: deploy runners count against the regular capacity, not beside it.
        box: {
          taken: Math.max(held, ownWeight) + Math.max(heldDeploy, ownDeploy),
          ceiling: capacity,
        },
        // Disk pressure is a throttle, not a safety limit: a job that has waited this long gets past it.
        // Slots and memory still apply.
        ioFullAvg10: stale ? undefined : io,
        ioFullMax: this.#deps.ioFullMax,
        memory,
        memoryPressureMax: this.#deps.memoryPressureMax,
        memAvailableMb,
        memAvailableMinMb: this.#deps.memAvailableMinMb,
      });
      if (stale) {
        this.#logLimited(`stale-${job.repo}-${job.jobId}`, `warning: stale queue: ${job.repo} job ${job.jobId} (run ${job.runId}) has been queued ${this.#queuedMinutes(job)} min with no runner on it: ${decision.start ? "starting one now" : this.#explain(decision, usesDeploySlot ? heldDeploy : held, usesDeploySlot)}`);
      }
      if (!decision.start) {
        summary.waiting ??= decision.reason;
        if (decision.gate === "slots") {
          // Strict priority within each slot pool: a lighter, lower-priority regular job never overtakes a blocked
          // regular job, while a deploy-labelled job can still use its own dedicated deploy slot.
          if (usesDeploySlot) deploySlotsBlocked = true;
          else regularSlotsBlocked = true;
          if (regularSlotsBlocked && (deploySlots === 0 || deploySlotsBlocked)) break;
          continue;
        }
        if (decision.gate === "memory-pressure" || decision.gate === "mem-available") {
          this.#logLimited(decision.gate, `deferring ${job.repo} job ${job.jobId}: ${decision.reason}`);
        }
        break;
      }
      const name = await this.#start(job, weight, usesDeploySlot, rank, skippedRepos, errors);
      if (name !== undefined) {
        summary.started.push(name);
        summary.waiting = undefined;
      }
    }
    if (this.#isStopping()) summary.state = "draining";
    return finish();
  }

  #isStopping(): boolean {
    return this.#deps.isStopping?.() === true;
  }

  async #rankContext(errors: string[]): Promise<RankContext> {
    let trunkRepos: ReadonlySet<string> = new Set();
    try {
      trunkRepos = await this.#deps.trunkRepos();
    } catch (error) {
      // Ranking by event class alone is a fine fallback: an unreadable list must not stop CI.
      errors.push(`trunk repos: ${describe(error)}`);
    }
    return { now: this.#deps.now(), trunkRepos, mainAgedMs: this.#deps.mainAgedMs, deployAgedMs: this.#deps.deployAgedMs };
  }

  #logLimited(kind: string, line: string): void {
    const now = this.#deps.now();
    const last = this.#lastLogged.get(kind);
    if (last !== undefined && now - last < MEMORY_LOG_INTERVAL_MS) return;
    this.#lastLogged.set(kind, now);
    this.#deps.log(line);
  }

  #usesDeploySlot(job: QueuedJob, rank: RankContext, deploySlots: number): boolean {
    if (deploySlots <= 0) return false;
    const labels = runnerLabelsFor(job, rank);
    return labels.includes(DEPLOY_LABEL) && !labels.includes(RELEASE_TEST_LABEL);
  }

  /**
   * Why a stale job is not started. A full slot is named after its holders: a runner busy with another job
   * of the repo looks the same as a leaked slot in the bare reason.
   */
  #explain(decision: Extract<StartDecision, { start: false }>, held: number, deploySlot: boolean): string {
    if (decision.gate !== "slots") return decision.reason;
    const active = this.#active.filter((entry) => entry.deploySlot === deploySlot);
    if (active.length === 0) {
      return held > 0 ? `${decision.reason}; held ${held} by a process this dispatcher did not start` : decision.reason;
    }
    const now = this.#deps.now();
    const holders = active.map((entry) => {
      const minutes = Math.floor((now - entry.startedAt) / 60_000);
      return `${entry.handle.name} (${entry.jobStarted ? "running a job" : "waiting for a job"} for ${minutes} min)`;
    });
    return `${decision.reason}; held by ${holders.join(", ")}`;
  }

  #queuedMinutes(job: QueuedJob): number {
    return Math.floor((this.#deps.now() - Date.parse(job.createdAt)) / 60_000);
  }

  #isStale(job: QueuedJob): boolean {
    const queuedSince = Date.parse(job.createdAt);
    return Number.isFinite(queuedSince) && this.#deps.now() - queuedSince >= this.#deps.staleQueueMs;
  }

  async #isDraining(errors: string[]): Promise<boolean> {
    try {
      return await this.#deps.isDraining();
    } catch (error) {
      errors.push(`drain check: ${describe(error)}`);
      return false;
    }
  }

  async #reap(errors: string[]): Promise<void> {
    for (const entry of [...this.#active]) {
      try {
        const state = await entry.handle.poll();
        entry.jobStarted = entry.jobStarted || state.jobStarted;
        if (state.exited) {
          if (!entry.jobStarted) await this.#deleteRegistration(entry, errors);
          await entry.handle.cleanup();
          this.#active.splice(this.#active.indexOf(entry), 1);
          this.#exitedUnchecked.push({ repo: entry.handle.repo, headKey: entry.headKey, queuedIds: entry.queuedIds, runnerName: entry.handle.name });
          this.#deps.log(`${entry.handle.name} for ${entry.handle.repo} exited${entry.jobStarted ? "" : " without a job"}`);
        } else if (!entry.jobStarted && this.#deps.now() - entry.startedAt > this.#deps.idleTimeoutMs) {
          this.#deps.log(`${entry.handle.name} got no job in ${Math.round(this.#deps.idleTimeoutMs / 1000)}s: stopping it`);
          entry.handle.stop();
          await this.#deleteRegistration(entry, errors);
        }
      } catch (error) {
        errors.push(`${entry.handle.name}: ${describe(error)}`);
      }
    }
  }

  /**
   * Judges each runner that has exited since the last tick against a fresh read of its repo's queue. A runner after which
   * none of the jobs queued when it started has left the queue served nothing, whatever it logged: GitHub may have
   * given it a job and put it back. The same head failing `unservedLimit` times is left alone for `backoffMs`, so the
   * other repos' jobs get the slots. A repo that was not read this tick is judged on a later one.
   */
  #settleExits(polled: ReadonlySet<string>): void {
    const limit = this.#deps.unservedLimit ?? DEFAULT_UNSERVED_LIMIT;
    const pending: ExitedRunner[] = [];
    for (const exited of this.#exitedUnchecked) {
      const current = polled.has(exited.repo) ? this.#repoQueues.get(exited.repo) : undefined;
      if (current === undefined) {
        pending.push(exited);
        continue;
      }
      const servedSomething = [...exited.queuedIds].some((id) => !current.has(id));
      if (servedSomething || exited.queuedIds.size === 0) {
        this.#unserved.delete(exited.headKey);
        this.#headRuns.delete(exited.headKey);
        continue;
      }
      const count = (this.#unserved.get(exited.headKey) ?? 0) + 1;
      this.#unserved.set(exited.headKey, count);
      if (count >= limit) {
        const backoffMs = this.#deps.backoffMs ?? DEFAULT_BACKOFF_MS;
        this.#backedOff.set(exited.headKey, this.#deps.now() + backoffMs);
        this.#unserved.delete(exited.headKey);
        const run = this.#headRuns.get(exited.headKey);
        this.#deps.log(`warning: backing off ${exited.headKey.replace("#", " job ")}${run === undefined ? "" : ` (run ${run})`}: ${count} runners (last ${exited.runnerName}) exited and nothing left the queue; leaving it for ${Math.round(backoffMs / 60_000)} min so other jobs run`);
      }
    }
    this.#exitedUnchecked.length = 0;
    this.#exitedUnchecked.push(...pending);
  }

  #isBackedOff(job: QueuedJob): boolean {
    const key = headKeyOf(job);
    const until = this.#backedOff.get(key);
    if (until === undefined) return false;
    if (this.#deps.now() >= until) {
      this.#backedOff.delete(key);
      this.#headRuns.delete(key);
      return false;
    }
    return true;
  }

  async #deleteRegistration(entry: ActiveRunner, errors: string[]): Promise<void> {
    if (entry.registrationDeleted) return;
    entry.registrationDeleted = true;
    try {
      await this.#deps.github.deleteRunner(entry.handle.repo, entry.handle.runnerId);
    } catch (error) {
      errors.push(`delete runner ${entry.handle.name}: ${describe(error)}`);
    }
  }

  /** Queued jobs, best first, minus the ones a runner already started and still waiting for a job will take. */
  async #candidates(repos: EnrolledRepo[], rank: RankContext, errors: string[], lane: boolean): Promise<{ ranked: QueuedJob[]; total: number; polled: ReadonlySet<string> }> {
    const call: CallOptions = lane ? { lane: true } : {};
    const results = await mapWithLimit<EnrolledRepo, RepoPoll>(repos, REPO_POLL_CONCURRENCY, async ({ repo }) => {
      try {
        const isPrivate = await this.#isPrivate(repo, call);
        // A private repo's deploy jobs are all the lane needs. A public repo's whole queue is still read: one job that may
        // not run here holds the repo, and a deploy-only list would hide it.
        const jobs = lane && isPrivate ? await this.#deps.github.queuedDeployJobs?.(repo) ?? [] : await this.#deps.github.queuedJobs(repo, call);
        if (isPrivate) return { repo, jobs: rankJobs(jobs.filter((job) => REQUIRED_LABELS.every((label) => hasLabel(job.labels, label))), rank) };
        const served = publicQueue(jobs);
        if ("held" in served) return { repo, held: served.held };
        return { repo, jobs: rankJobs(served.jobs, rank) };
      } catch (error) {
        return { repo, error: `${repo}: ${describe(error)}` };
      }
    });
    const ranked: QueuedJob[] = [];
    const polled = new Set<string>();
    let total = 0;
    for (const result of results) {
      if (result.held !== undefined) {
        this.#logLimited(`public-${result.repo}`, `warning: ${result.repo} is public and not served: ${result.held}. A runner minted now could take it`);
        continue;
      }
      if (result.jobs === undefined) {
        errors.push(result.error ?? `${result.repo}: not polled`);
        continue;
      }
      polled.add(result.repo);
      if (!lane) this.#repoQueues.set(result.repo, new Set(result.jobs.map((job) => job.jobId)));
      total += result.jobs.length;
      // A runner that has waited as long as the stale limit without taking a job is not serving anything:
      // it must not hide the queue behind it.
      const now = this.#deps.now();
      const pending = this.#active.filter(
        (entry) => entry.handle.repo === result.repo && !entry.jobStarted && now - entry.startedAt < this.#deps.staleQueueMs,
      ).length;
      ranked.push(...result.jobs.slice(pending));
    }
    return { ranked: rankJobs(ranked, rank), total, polled };
  }

  /**
   * Whether the repo is private, read again every `visibilityMs`: a repo that goes public while enrolled must stop getting
   * runners for pull requests within that time, not at the next restart. A public repo is served for deploy
   * jobs only (ADR-008 decision 3).
   */
  async #isPrivate(repo: string, call: CallOptions): Promise<boolean> {
    const now = this.#deps.now();
    const known = this.#visibility.get(repo);
    if (known !== undefined && now - known.at < (this.#deps.visibilityMs ?? DEFAULT_VISIBILITY_MS)) return known.isPrivate;
    const isPrivate = await this.#deps.github.isPrivate(repo, call);
    this.#visibility.set(repo, { isPrivate, at: now });
    return isPrivate;
  }

  async #start(job: QueuedJob, weight: number, deploySlot: boolean, rank: RankContext, skippedRepos: readonly string[], errors: string[]): Promise<string | undefined> {
    const name = this.#deps.newName(job.repo);
    const extraLabels = runnerLabelsFor(job, rank);
    let minted: MintedRunner;
    try {
      minted = await this.#deps.github.mintJitConfig(job.repo, name, extraLabels);
    } catch (error) {
      errors.push(`mint for ${job.repo}: ${describe(error)}`);
      return undefined;
    }
    // The signal can land while the registration is being minted: it is deleted, not launched.
    if (this.#isStopping()) {
      try {
        await this.#deps.github.deleteRunner(job.repo, minted.runnerId);
      } catch (error) {
        errors.push(`delete runner ${name}: ${describe(error)}`);
      }
      return undefined;
    }
    try {
      const handle = await this.#deps.launch({
        name,
        repo: job.repo,
        weight,
        deploySlot,
        deployRunner: extraLabels.includes(DEPLOY_LABEL),
        runnerId: minted.runnerId,
        encodedJitConfig: minted.encodedJitConfig,
      });
      const headKey = headKeyOf(job);
      this.#headRuns.set(headKey, job.runId);
      this.#active.push({
        handle,
        startedAt: this.#deps.now(),
        jobStarted: false,
        registrationDeleted: false,
        deploySlot,
        headKey,
        queuedIds: new Set(this.#repoQueues.get(job.repo) ?? []),
      });
      // GitHub gives the runner whichever queued job its labels match, not necessarily this one: the job named is the head of the queue.
      const { class: jobClass, aged, releaseLast } = classifyJob(job, rank);
      this.#deps.log(`started ${name} for ${job.repo} (queue head: job ${job.jobId}, run ${job.runId}, ${job.event} on ${job.headBranch}, weight ${weight}, class=${jobClass}${aged ? ",aged" : ""}${releaseLast ? ",release=after-deploys" : ""}${extraLabels.length > 0 ? `,label=${extraLabels.join("+")}` : ""}${skippedRepos.length > 0 ? `,fairshare=skip ${skippedRepos.join(",")}` : ""})`);
      return name;
    } catch (error) {
      errors.push(`launch ${name}: ${describe(error)}`);
      try {
        await this.#deps.github.deleteRunner(job.repo, minted.runnerId);
      } catch (deleteError) {
        errors.push(`delete runner ${name}: ${describe(deleteError)}`);
      }
      return undefined;
    }
  }
}

interface RepoPoll {
  repo: string;
  jobs?: QueuedJob[];
  error?: string;
  /** A public repo whose queue holds a job that may not run here: nothing of the repo is served this tick. */
  held?: string;
}

/** Runs `work` over `items` with at most `limit` in flight. Results keep the order of `items`. */
async function mapWithLimit<T, R>(items: readonly T[], limit: number, work: (item: T) => Promise<R>): Promise<R[]> {
  const results = new Array<R>(items.length);
  let next = 0;
  const lane = async (): Promise<void> => {
    while (next < items.length) {
      const index = next;
      next += 1;
      results[index] = await work(items[index] as T);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, lane));
  return results;
}

function headKeyOf(job: QueuedJob): string {
  return `${job.repo}#${job.jobId}`;
}

function describe(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
