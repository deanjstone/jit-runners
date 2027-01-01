import assert from "node:assert/strict";
import { beforeEach, test } from "node:test";
import { Dispatcher, type DispatcherDeps, type RunnerHandle, type RunnerState } from "../src/dispatcher.ts";
import type { RateStatus } from "../src/github.ts";
import type { QueuedJob } from "../src/rank.ts";

const queued = (overrides: Partial<QueuedJob>): QueuedJob => ({
  repo: "deanjstone/a-app",
  runId: 1,
  jobId: 1,
  event: "pull_request",
  headBranch: "feat/x",
  defaultBranch: "main",
  labels: ["self-hosted", "homelab"],
  createdAt: "2026-11-03T10:00:00Z",
  ...overrides,
});

class FakeRunner implements RunnerHandle {
  state: RunnerState = { exited: false, jobStarted: false };
  stopped = false;
  cleaned = false;
  readonly name: string;
  readonly repo: string;
  readonly weight: number;
  readonly deploySlot: boolean;
  deployRunner = false;
  readonly runnerId: number;
  readonly exited: Promise<void>;
  #markExited: () => void = () => {};
  constructor(name: string, repo: string, weight: number, runnerId: number, deploySlot = false) {
    this.name = name;
    this.repo = repo;
    this.weight = weight;
    this.deploySlot = deploySlot;
    this.runnerId = runnerId;
    this.exited = new Promise<void>((resolve) => {
      this.#markExited = resolve;
    });
  }
  /** The process ends: what the real handle's `exit` event does. */
  exit(jobStarted: boolean): void {
    this.state = { exited: true, jobStarted };
    this.#markExited();
  }
  async poll(): Promise<RunnerState> {
    return this.state;
  }
  stop(): void {
    this.stopped = true;
    this.state = { ...this.state, exited: true };
    this.#markExited();
  }
  async cleanup(): Promise<void> {
    this.cleaned = true;
  }
}

interface World {
  jobs: Record<string, QueuedJob[]>;
  failing: Set<string>;
  privateRepos: Record<string, boolean>;
  capacity: number;
  held: number;
  deploySlots: number;
  heldDeploy: number;
  io: number | undefined;
  memory: { someAvg60: number; fullAvg60: number } | undefined;
  memAvailableMb: number | undefined;
  draining: boolean;
  /** The process has been told to stop (SIGTERM): start nothing, whatever a poll in flight finds. */
  stopping: boolean;
  heldFails: boolean;
  now: number;
  launched: FakeRunner[];
  minted: string[];
  /** The extra labels each mint asked for, in mint order. */
  mintedLabels: (readonly string[])[];
  deleted: { repo: string; runnerId: number }[];
  launchFails: boolean;
  logs: string[];
  polled: string[];
  /** Awaited inside every queuedJobs call, to hold polls open. */
  beforePoll: ((repo: string) => Promise<void>) | undefined;
  /** Runs inside every mintJitConfig call, once the registration exists. */
  onMint: (() => void) | undefined;
  /** The trunk repos, lower-cased (the AFK directives' trunk_repos). */
  trunkRepos: Set<string>;
  /** What the client says about the GitHub rate limit. Undefined: nothing observed yet. */
  rate: RateStatus | undefined;
  /** The deploy-only polls the lane made, as `repo`; and the repos whose whole queue was read in lane mode. */
  deployPolled: string[];
  lanePolled: string[];
}

let world: World;

function build(weights: Record<string, number> = {}): Dispatcher {
  const deps: DispatcherDeps = {
    repos: async () => Object.keys(world.jobs).map((repo) => ({ repo, weight: weights[repo] ?? 1 })),
    github: {
      rateStatus: () => world.rate,
      isPrivate: async (repo) => world.privateRepos[repo] ?? true,
      queuedDeployJobs: async (repo) => {
        world.deployPolled.push(repo);
        return (world.jobs[repo] ?? []).filter((job) => job.headBranch === "deploy" || job.event === "workflow_dispatch");
      },
      queuedJobs: async (repo, options) => {
        if (options?.lane === true) world.lanePolled.push(repo);
        world.polled.push(repo);
        await world.beforePoll?.(repo);
        if (world.failing.has(repo)) throw new Error(`GET ${repo} failed: HTTP 500`);
        return world.jobs[repo] ?? [];
      },
      mintJitConfig: async (repo, name, extraLabels = []) => {
        world.minted.push(`${repo}:${name}`);
        world.mintedLabels.push(extraLabels);
        world.onMint?.();
        return { runnerId: 100 + world.minted.length, encodedJitConfig: "CFG" };
      },
      deleteRunner: async (repo, runnerId) => {
        world.deleted.push({ repo, runnerId });
      },
    },
    launch: async ({ name, repo, weight, runnerId, deploySlot, deployRunner }) => {
      if (world.launchFails) throw new Error("run.sh missing");
      const runner = new FakeRunner(name, repo, weight, runnerId, deploySlot === true);
      runner.deployRunner = deployRunner === true;
      world.launched.push(runner);
      return runner;
    },
    capacity: async () => world.capacity,
    heldSlots: async () => {
      if (world.heldFails) throw new Error("job-slot.sh held failed");
      return world.held;
    },
    deploySlots: world.deploySlots,
    heldDeploySlots: async () => world.heldDeploy,
    ioFullAvg10: async () => world.io,
    memoryPressure: async () => world.memory,
    memAvailableMb: async () => world.memAvailableMb,
    isDraining: async () => world.draining,
    isStopping: () => world.stopping,
    now: () => world.now,
    newName: (repo) => `jit-${repo.split("/")[1]}-${world.minted.length + 1}`,
    log: (line) => world.logs.push(line),
    ioFullMax: 40,
    memoryPressureMax: 20,
    memAvailableMinMb: 2500,
    idleTimeoutMs: 600_000,
    staleQueueMs: 600_000,
    trunkRepos: async () => world.trunkRepos,
    mainAgedMs: 30 * 60_000,
    deployAgedMs: 60 * 60_000,
  };
  return new Dispatcher(deps);
}

beforeEach(() => {
  world = {
    jobs: {},
    failing: new Set(),
    privateRepos: {},
    capacity: 2,
    held: 0,
    deploySlots: 1,
    heldDeploy: 0,
    io: 0,
    memory: { someAvg60: 1, fullAvg60: 0 },
    memAvailableMb: 4000,
    draining: false,
    stopping: false,
    heldFails: false,
    now: 1_000_000,
    launched: [],
    minted: [],
    mintedLabels: [],
    deleted: [],
    launchFails: false,
    logs: [],
    polled: [],
    beforePoll: undefined,
    onMint: undefined,
    trunkRepos: new Set(),
    rate: undefined,
    deployPolled: [],
    lanePolled: [],
  };
});

test("starts a runner for the highest-priority job across repos", async () => {
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 1, event: "push", headBranch: "main", createdAt: "2026-11-03T09:00:00Z" })],
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 2 })],
  };
  const summary = await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/l-app:jit-l-app-1"]);
  assert.equal(summary.started.length, 1);
  assert.equal(summary.queued, 2);
});

test("passes the repo's slot weight to the runner it starts", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app" })] };
  await build({ "deanjstone/l-app": 2 }).tick();
  assert.equal(world.launched[0]?.weight, 2);
});

test("starts nothing while every slot is held", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.held = 2;
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.match(summary.waiting ?? "", /no free slot/);
});

test("starts nothing while the disk is saturated", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.io = 70;
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.match(summary.waiting ?? "", /I\/O pressure/);
});

test("a heavy top job that does not fit is not overtaken by a lighter, lower-priority one", async () => {
  world.jobs = {
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 1 })],
    "deanjstone/a-app": [queued({ repo: "deanjstone/a-app", jobId: 2, event: "push", headBranch: "main" })],
  };
  world.held = 1;
  await build({ "deanjstone/l-app": 2 }).tick();
  assert.deepEqual(world.minted, []);
});

test("starts at most one runner per tick, so a burst cannot outrun the pressure reading", async () => {
  world.jobs = {
    "deanjstone/a-app": [queued({ jobId: 1 }), queued({ jobId: 2 })],
  };
  await build().tick();
  assert.equal(world.minted.length, 1);
});

test("a runner that has not yet taken its job covers that job on the next tick", async () => {
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 1 })] };
  const dispatcher = build();
  await dispatcher.tick();
  await dispatcher.tick();
  assert.equal(world.minted.length, 1);
});

test("a second queued job in the same repo gets a second runner", async () => {
  world.capacity = 3;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 1 }), queued({ jobId: 2, createdAt: "2026-11-03T10:01:00Z" })] };
  const dispatcher = build();
  await dispatcher.tick();
  await dispatcher.tick();
  assert.equal(world.minted.length, 2);
});

test("slots of runners already started count against the free slots", async () => {
  world.capacity = 2;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 1 }), queued({ jobId: 2, createdAt: "2026-11-03T10:01:00Z" })] };
  const dispatcher = build({ "deanjstone/a-app": 2 });
  await dispatcher.tick();
  await dispatcher.tick();
  assert.equal(world.minted.length, 1);
});

test("a runner that exits after running its job is cleaned up and its registration left to GitHub", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  runner.state = { exited: true, jobStarted: true };
  world.jobs = { "deanjstone/a-app": [] };
  const summary = await dispatcher.tick();
  assert.equal(runner.cleaned, true);
  assert.deepEqual(world.deleted, []);
  assert.equal(summary.active, 0);
});

test("a runner that exits without ever getting a job has its registration deleted", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  runner.state = { exited: true, jobStarted: false };
  await dispatcher.tick();
  assert.deepEqual(world.deleted, [{ repo: "deanjstone/a-app", runnerId: runner.runnerId }]);
  assert.equal(runner.cleaned, true);
});

test("a runner idle past the timeout is stopped", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  world.now += 600_001;
  world.jobs = { "deanjstone/a-app": [] };
  await dispatcher.tick();
  assert.equal(runner.stopped, true);
  assert.deepEqual(world.deleted, [{ repo: "deanjstone/a-app", runnerId: runner.runnerId }]);
});

test("a runner that took its job is never stopped for idling", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  runner.state = { exited: false, jobStarted: true };
  world.now += 3 * 3_600_000;
  world.jobs = { "deanjstone/a-app": [] };
  await dispatcher.tick();
  assert.equal(runner.stopped, false);
});

test("a launch that fails after the JIT config was minted deletes the registration", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.launchFails = true;
  const summary = await build().tick();
  assert.equal(world.deleted.length, 1);
  assert.match(summary.errors.join("\n"), /run\.sh missing/);
  assert.equal(summary.active, 0);
});

test("while draining it starts nothing but still reaps finished runners", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  runner.state = { exited: true, jobStarted: true };
  world.draining = true;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 9 })] };
  const summary = await dispatcher.tick();
  assert.equal(summary.state, "draining");
  assert.equal(world.minted.length, 1);
  assert.equal(runner.cleaned, true);
  assert.deepEqual(world.polled, ["deanjstone/a-app"]);
});

test("a SIGTERM during a poll starts no runner, and no registration is minted for it", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.beforePoll = async () => {
    world.stopping = true;
  };
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.equal(world.launched.length, 0);
  assert.deepEqual(summary.started, []);
  assert.equal(summary.state, "draining");
});

test("a SIGTERM while the registration is being minted deletes it and launches nothing", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.onMint = () => {
    world.stopping = true;
  };
  const dispatcher = build();
  const summary = await dispatcher.tick();
  assert.equal(world.launched.length, 0);
  assert.equal(world.deleted.length, 1);
  assert.deepEqual(summary.started, []);
  assert.equal(dispatcher.activeCount, 0);
});

test("once stopping it polls nothing at all, but still reaps finished runners", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  runner.state = { exited: true, jobStarted: true };
  world.stopping = true;
  const summary = await dispatcher.tick();
  assert.equal(summary.state, "draining");
  assert.equal(runner.cleaned, true);
  assert.deepEqual(world.polled, ["deanjstone/a-app"]);
  assert.equal(world.minted.length, 1);
});

const publicDeploy = (overrides: Partial<QueuedJob> = {}): QueuedJob =>
  queued({
    repo: "deanjstone/o-app",
    event: "push",
    headBranch: "deploy",
    headRepo: "deanjstone/o-app",
    labels: ["self-hosted", "homelab", "deploy"],
    ...overrides,
  });

test("a public repo's push-to-deploy job gets a runner with the deploy label", async () => {
  world.jobs = { "deanjstone/o-app": [publicDeploy()] };
  world.privateRepos = { "deanjstone/o-app": false };
  const summary = await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/o-app:jit-o-app-1"]);
  assert.deepEqual(world.mintedLabels, [["deploy"]]);
  assert.deepEqual(summary.errors, []);
});

test("a public repo's workflow_dispatch and schedule jobs are served", async () => {
  world.privateRepos = { "deanjstone/o-app": false };
  for (const event of ["workflow_dispatch", "schedule"]) {
    world.minted = [];
    world.jobs = { "deanjstone/o-app": [publicDeploy({ event, headBranch: "main" })] };
    await build().tick();
    assert.equal(world.minted.length, 1, event);
  }
});

test("a public repo's pull_request job gets no runner, and the dispatcher says why", async () => {
  world.jobs = { "deanjstone/o-app": [publicDeploy({ event: "pull_request", headBranch: "feat/x", runId: 40, jobId: 41 })] };
  world.privateRepos = { "deanjstone/o-app": false };
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.deepEqual(summary.errors, []);
  assert.match(world.logs.join("\n"), /warning: deanjstone\/o-app is public and not served: job 41 \(run 40, pull_request on feat\/x\)/);
});

test("a public repo's fork pull request gets no runner", async () => {
  world.jobs = { "deanjstone/o-app": [publicDeploy({ event: "pull_request", headBranch: "main", headRepo: "someone/o-app" })] };
  world.privateRepos = { "deanjstone/o-app": false };
  await build().tick();
  assert.deepEqual(world.minted, []);
});

test("a fork's push event is refused even when it names the deploy branch", async () => {
  world.jobs = { "deanjstone/o-app": [publicDeploy({ headRepo: "someone/o-app" })] };
  world.privateRepos = { "deanjstone/o-app": false };
  await build().tick();
  assert.deepEqual(world.minted, []);
});

test("a public repo with a fork job queued beside a deploy job gets no runner: the runner minted for one could take the other", async () => {
  world.jobs = { "deanjstone/o-app": [publicDeploy({ jobId: 1 }), publicDeploy({ jobId: 2, event: "pull_request", headBranch: "feat/x", headRepo: "someone/o-app", labels: ["self-hosted", "homelab"] })] };
  world.privateRepos = { "deanjstone/o-app": false };
  await build().tick();
  assert.deepEqual(world.minted, []);
});

test("a held public repo does not stop a private repo's job from starting", async () => {
  world.jobs = {
    "deanjstone/o-app": [publicDeploy({ event: "pull_request" })],
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app" })],
  };
  world.privateRepos = { "deanjstone/o-app": false };
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/l-app:jit-l-app-1"]);
});

test("a repo that goes public while enrolled is read as public again within the visibility interval", async () => {
  world.jobs = { "deanjstone/o-app": [publicDeploy({ event: "pull_request", headBranch: "feat/x", headRepo: "deanjstone/o-app" })] };
  world.privateRepos = { "deanjstone/o-app": true };
  const dispatcher = build();
  await dispatcher.tick();
  assert.equal(world.minted.length, 1, "served while private");
  world.privateRepos = { "deanjstone/o-app": false };
  world.launched[0]?.exit(false);
  world.jobs = { "deanjstone/o-app": [publicDeploy({ event: "pull_request", headBranch: "feat/y", jobId: 2, headRepo: "deanjstone/o-app" })] };
  world.now += 16 * 60_000;
  await dispatcher.tick();
  assert.equal(world.minted.length, 1, "refused once public");
});

test("a private repo's pull request is served as before", async () => {
  world.jobs = { "deanjstone/a-app": [queued({ event: "pull_request" })] };
  await build().tick();
  assert.equal(world.minted.length, 1);
});

test("one repo failing to poll does not stop the others", async () => {
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app" })],
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app" })],
  };
  world.failing.add("deanjstone/o-app");
  const summary = await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/l-app:jit-l-app-1"]);
  assert.match(summary.errors.join("\n"), /deanjstone\/o-app/);
});

test("a failing slot reading starts nothing and is reported, not read as an empty box", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.heldFails = true;
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.match(summary.errors.join("\n"), /job-slot\.sh held failed/);
});

test("logs what it started, never a JIT config", async () => {
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 41 })] };
  await build().tick();
  const log = world.logs.join("\n");
  assert.match(log, /jit-a-app-1/);
  assert.match(log, /job 41/);
  assert.doesNotMatch(log, /CFG/);
});

test("an enrolment with no repos idles", async () => {
  const summary = await build().tick();
  assert.equal(summary.queued, 0);
  assert.equal(summary.state, "idle");
});

test("starts nothing while memory pressure is at the limit, logging the reading", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.memory = { someAvg60: 20, fullAvg60: 6 };
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.match(summary.waiting ?? "", /memory pressure 20 is at or above 20/);
  assert.equal(world.logs.length, 1);
  assert.match(world.logs[0] ?? "", /deferring.*memory pressure 20.*full avg60 6/);
});

test("the queued job starts once memory pressure drops", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.memory = { someAvg60: 45, fullAvg60: 30 };
  const dispatcher = build();
  await dispatcher.tick();
  assert.deepEqual(world.minted, []);
  world.memory = { someAvg60: 3, fullAvg60: 0 };
  const summary = await dispatcher.tick();
  assert.equal(summary.started.length, 1);
  assert.equal(world.minted.length, 1);
});

test("starts nothing while MemAvailable is under the floor", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.memAvailableMb = 1800;
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.match(summary.waiting ?? "", /MemAvailable 1800 MB is under the 2500 MB floor/);
  assert.match(world.logs[0] ?? "", /MemAvailable 1800 MB/);
});

test("a memory deferral is logged once per interval, not every tick", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.memory = { someAvg60: 50, fullAvg60: 40 };
  const dispatcher = build();
  await dispatcher.tick();
  world.now += 20_000;
  await dispatcher.tick();
  world.now += 20_000;
  await dispatcher.tick();
  assert.equal(world.logs.length, 1);
  world.now += 5 * 60_000;
  await dispatcher.tick();
  assert.equal(world.logs.length, 2);
});

test("an unreadable memory PSI falls back to the I/O gate and says so, once", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.memory = undefined;
  const dispatcher = build();
  const first = await dispatcher.tick();
  assert.equal(first.started.length, 1);
  assert.equal(world.logs.filter((line) => /memory pressure.*unreadable.*I\/O/.test(line)).length, 1);
  world.now += 20_000;
  await dispatcher.tick();
  assert.equal(world.logs.filter((line) => /unreadable/.test(line)).length, 1);
});

test("an unreadable memory PSI still defers on I/O pressure", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.memory = undefined;
  world.io = 70;
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.match(summary.waiting ?? "", /I\/O pressure 70/);
});

test("an unreadable meminfo does not block a start and is logged", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  world.memAvailableMb = undefined;
  const summary = await build().tick();
  assert.equal(summary.started.length, 1);
  assert.ok(world.logs.some((line) => /MemAvailable.*unreadable/.test(line)));
});

// an earlier issue: a "Bats tests" job queued while a same-repo runner was still running sat queued for 21 minutes.
const STALE_NOW = Date.parse("2026-11-04T07:10:00Z");
const STALE_CREATED = "2026-11-04T06:53:51Z";

test("a job queued while a same-repo runner is running gets a runner once that one exits", async () => {
  world.capacity = 1;
  world.now = Date.parse("2026-11-04T06:54:00Z");
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 1, event: "push", headBranch: "main" })] };
  const dispatcher = build();
  await dispatcher.tick();
  const first = world.launched[0];
  assert.ok(first);
  first.state = { exited: false, jobStarted: true };
  world.held = 1;
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 2, createdAt: "2026-11-04T06:53:51Z" })] };
  world.now += 20_000;
  const waiting = await dispatcher.tick();
  assert.equal(waiting.started.length, 0);
  assert.match(waiting.waiting ?? "", /no free slot/);
  first.state = { exited: true, jobStarted: true };
  world.held = 0;
  world.now += 20_000;
  const summary = await dispatcher.tick();
  assert.equal(summary.started.length, 1);
  assert.equal(world.minted.length, 2);
});

test("a job queued over the stale limit is not covered by a runner that has idled as long", async () => {
  world.capacity = 2;
  world.now = Date.parse("2026-11-04T06:54:00Z");
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 1, createdAt: STALE_CREATED })] };
  const dispatcher = build();
  await dispatcher.tick();
  assert.equal(world.minted.length, 1);
  world.now = STALE_NOW;
  const summary = await dispatcher.tick();
  assert.equal(summary.started.length, 1);
  assert.equal(world.minted.length, 2);
});

test("a runner still inside the stale limit keeps covering its job", async () => {
  world.capacity = 2;
  world.now = Date.parse("2026-11-04T07:05:00Z");
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 1, createdAt: STALE_CREATED })] };
  const dispatcher = build();
  await dispatcher.tick();
  world.now = STALE_NOW;
  await dispatcher.tick();
  assert.equal(world.minted.length, 1);
});

test("a job queued over the stale limit logs a warning and is started despite I/O pressure", async () => {
  world.now = STALE_NOW;
  world.io = 70;
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 126436267838, createdAt: STALE_CREATED })] };
  const summary = await build().tick();
  assert.equal(summary.started.length, 1);
  const warning = world.logs.find((line) => /stale/.test(line));
  assert.match(warning ?? "", /warning/);
  assert.match(warning ?? "", /deanjstone\/t-app job 126436267838/);
  assert.match(warning ?? "", /queued 16 min/);
});

test("a stale job still waits for a free slot and for memory, and says why", async () => {
  world.now = STALE_NOW;
  world.held = 2;
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 5, createdAt: STALE_CREATED })] };
  const dispatcher = build();
  const blocked = await dispatcher.tick();
  assert.equal(blocked.started.length, 0);
  assert.match(world.logs.find((line) => /stale/.test(line)) ?? "", /no free slot/);
  world.held = 0;
  world.memory = { someAvg60: 45, fullAvg60: 30 };
  const memory = await dispatcher.tick();
  assert.equal(memory.started.length, 0);
});

test("the stale warning for one job is logged once per interval, not every tick", async () => {
  world.now = STALE_NOW;
  world.held = 2;
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 5, createdAt: STALE_CREATED })] };
  const dispatcher = build();
  await dispatcher.tick();
  world.now += 20_000;
  await dispatcher.tick();
  assert.equal(world.logs.filter((line) => /stale/.test(line)).length, 1);
  world.now += 5 * 60_000;
  await dispatcher.tick();
  assert.equal(world.logs.filter((line) => /stale/.test(line)).length, 2);
});

test("the tick summary counts stale jobs", async () => {
  world.now = STALE_NOW;
  world.held = 2;
  world.jobs = { "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 5, createdAt: STALE_CREATED }), queued({ repo: "deanjstone/t-app", jobId: 6, createdAt: "2026-11-04T07:09:00Z" })] };
  const summary = await build().tick();
  assert.equal(summary.stale, 1);
});

test("a runner that took a different queued job than the one it was minted for does not leave its own job double-covered", async () => {
  // GitHub gives a waiting runner any queued job its labels match, not the one the dispatcher had in mind.
  // The still-queued job gets exactly one more runner, and each runner runs exactly one job: mints equal jobs run.
  world.capacity = 1;
  const first = queued({ jobId: 1, createdAt: "2026-11-03T10:00:00Z" });
  const second = queued({ jobId: 2, createdAt: "2026-11-03T10:01:00Z" });
  world.jobs = { "deanjstone/a-app": [first, second] };
  const dispatcher = build();
  await dispatcher.tick();
  assert.equal(world.minted.length, 1);
  const runner = world.launched[0];
  assert.ok(runner);
  world.jobs = { "deanjstone/a-app": [first] };
  runner.exit(true);
  await dispatcher.tick();
  assert.equal(world.minted.length, 2);
  await dispatcher.tick();
  assert.equal(world.minted.length, 2);
  assert.equal(world.deleted.length, 0);
});

test("the start log says the job is the head of the queue, since the runner may take another", async () => {
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 41 })] };
  await build().tick();
  assert.match(world.logs.join("\n"), /started jit-a-app-1 for deanjstone\/a-app \(queue head: job 41/);
});

test("the start log names the job's class", async () => {
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 41 })] };
  await build().tick();
  assert.match(world.logs.join("\n"), /started jit-a-app-1 for deanjstone\/a-app \(queue head: job 41, run 1, pull_request on feat\/x, weight 1, class=pr\)/);
});

test("the start log marks a job the starvation guard moved ahead", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = { "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 8, event: "push", headBranch: "deploy", createdAt: "2026-11-06T03:50:00Z" })] };
  await build().tick();
  assert.match(world.logs.join("\n"), /queue head: job 8, run 1, push on deploy, weight 1, class=deploy,aged,label=deploy\)/);
});

test("a Release test queued before a deploy job of the same promotion starts after it, and the start line says why", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/t-app": [
      queued({ repo: "deanjstone/t-app", jobId: 1, event: "push", headBranch: "deploy", workflowName: "Release", createdAt: "2026-11-06T04:59:00Z" }),
      queued({ repo: "deanjstone/t-app", jobId: 2, event: "push", headBranch: "deploy", workflowName: "Deploy", createdAt: "2026-11-06T04:59:01Z" }),
    ],
  };
  await build().tick();
  assert.match(world.logs.join("\n"), /queue head: job 2, run 1, push on deploy, weight 1, class=deploy,label=deploy\)/);
  assert.doesNotMatch(world.logs.join("\n"), /job 1,/);
});

test("the start line names a Release test that went first because nothing else was queued", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 3, event: "push", headBranch: "deploy", workflowName: "Release", createdAt: "2026-11-06T04:59:00Z" })],
  };
  await build().tick();
  assert.match(world.logs.join("\n"), /queue head: job 3, run 1, push on deploy, weight 1, class=deploy,release=after-deploys\)/);
});

test("a Release test that waited 60 minutes starts first and is logged as aged, not as ranked last", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/o-app": [
      queued({ repo: "deanjstone/o-app", jobId: 3, event: "push", headBranch: "deploy", workflowName: "Release", createdAt: "2026-11-06T03:50:00Z" }),
      queued({ repo: "deanjstone/o-app", jobId: 4, event: "push", headBranch: "deploy", workflowName: "Deploy", createdAt: "2026-11-06T04:59:00Z" }),
    ],
  };
  await build().tick();
  assert.match(world.logs.join("\n"), /queue head: job 3, run 1, push on deploy, weight 1, class=deploy,aged\)/);
});

test("a deploy burst does not hold back a later PR check", async () => {
  world.now = Date.parse("2026-11-06T01:05:00Z");
  world.jobs = {
    "deanjstone/o-app": Array.from({ length: 10 }, (_, index) =>
      queued({ repo: "deanjstone/o-app", jobId: 100 + index, event: "push", headBranch: "deploy", createdAt: "2026-11-06T00:52:00Z" }),
    ),
    "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 7, createdAt: "2026-11-06T01:04:00Z" })],
  };
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/t-app:jit-t-app-1"]);
  assert.match(world.logs.join("\n"), /queue head: job 7, .*class=pr\)/);
});

test("a deploy job queued over an hour goes ahead of a newer PR check", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 1, event: "push", headBranch: "deploy", createdAt: "2026-11-06T03:55:00Z" })],
    "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 2, createdAt: "2026-11-06T04:58:00Z" })],
  };
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/o-app:jit-o-app-1"]);
});

test("a main push queued over 30 minutes goes ahead of a newer PR check; a younger one does not", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 1, event: "push", headBranch: "main", createdAt: "2026-11-06T04:29:00Z" })],
    "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 2, createdAt: "2026-11-06T04:58:00Z" })],
  };
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/o-app:jit-o-app-1"]);

  world.minted = [];
  world.logs = [];
  world.launched = [];
  world.jobs["deanjstone/o-app"] = [queued({ repo: "deanjstone/o-app", jobId: 1, event: "push", headBranch: "main", createdAt: "2026-11-06T04:31:00Z" })];
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/t-app:jit-t-app-1"]);
});

test("a push to main in a trunk repo ranks with PR checks, ahead of another repo's main push", async () => {
  world.trunkRepos = new Set(["deanjstone/n-app"]);
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 1, event: "push", headBranch: "main", createdAt: "2026-11-06T04:50:00Z" })],
    "deanjstone/n-app": [queued({ repo: "deanjstone/n-app", jobId: 2, event: "push", headBranch: "main", createdAt: "2026-11-06T04:58:00Z" })],
  };
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/n-app:jit-n-app-1"]);
  assert.match(world.logs.join("\n"), /queue head: job 2, .*class=trunk\)/);
});

test("the same push in a repo that is not a trunk repo is an ordinary main push", async () => {
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 1, event: "push", headBranch: "main", createdAt: "2026-11-06T04:50:00Z" })],
    "deanjstone/n-app": [queued({ repo: "deanjstone/n-app", jobId: 2, event: "push", headBranch: "main", createdAt: "2026-11-06T04:58:00Z" })],
  };
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/o-app:jit-o-app-1"]);
  assert.match(world.logs.join("\n"), /queue head: job 1, .*class=main\)/);
});

test("nextExit resolves when a running runner's process ends", async () => {
  world.jobs = { "deanjstone/a-app": [queued({})] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  let woke = false;
  const waiting = dispatcher.nextExit().then(() => {
    woke = true;
  });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(woke, false);
  runner.exit(true);
  await waiting;
  assert.equal(woke, true);
});

test("nextExit never resolves while no runner is active", async () => {
  const dispatcher = build();
  const outcome = await Promise.race([
    dispatcher.nextExit().then(() => "woke"),
    new Promise<string>((resolve) => setTimeout(() => resolve("quiet"), 30)),
  ]);
  assert.equal(outcome, "quiet");
});

test("the enrolled repos are polled in parallel, a few at a time", async () => {
  const repos = ["a", "b", "c", "d", "e", "f"].map((name) => `deanjstone/${name}`);
  world.jobs = Object.fromEntries(repos.map((repo) => [repo, [queued({ repo, jobId: repos.indexOf(repo) + 1 })]]));
  let inFlight = 0;
  let peak = 0;
  world.beforePoll = async () => {
    inFlight += 1;
    peak = Math.max(peak, inFlight);
    await new Promise((resolve) => setTimeout(resolve, 15));
    inFlight -= 1;
  };
  const summary = await build().tick();
  assert.equal(summary.queued, 6);
  assert.ok(peak > 1, `polled one repo at a time (peak ${peak})`);
  assert.ok(peak <= 4, `polled ${peak} repos at once`);
});

test("polling in parallel keeps the ranking and reports a failing repo", async () => {
  world.jobs = {
    "deanjstone/slow": [queued({ repo: "deanjstone/slow", jobId: 1, createdAt: "2026-11-03T09:00:00Z" })],
    "deanjstone/fast": [queued({ repo: "deanjstone/fast", jobId: 2, createdAt: "2026-11-03T10:00:00Z" })],
    "deanjstone/broken": [],
  };
  world.failing.add("deanjstone/broken");
  world.beforePoll = async (repo) => {
    if (repo === "deanjstone/slow") await new Promise((resolve) => setTimeout(resolve, 30));
  };
  const summary = await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/slow:jit-slow-1"]);
  assert.match(summary.errors.join("\n"), /deanjstone\/broken/);
});

test("the stale warning for a full slot names the runner holding it and what it is doing", async () => {
  // 4 Nov: a runner ran a 20 minute Build for another job in the repo, so the queue head sat "stale" with no
  // slot free. The warning read as a leaked slot; it must say which runner holds it and that it is working.
  world.capacity = 1;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 1, createdAt: new Date(world.now).toISOString() })] };
  const dispatcher = build();
  await dispatcher.tick();
  const runner = world.launched[0];
  assert.ok(runner);
  runner.state = { exited: false, jobStarted: true };
  world.now += 21 * 60_000;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 2, createdAt: new Date(world.now - 21 * 60_000).toISOString() })] };
  await dispatcher.tick();
  const warning = world.logs.find((line) => /stale queue/.test(line)) ?? "";
  assert.match(warning, /no free slot/);
  assert.match(warning, /held by jit-a-app-1 \(running a job for 21 min\)/);
});

test("the stale warning says when no runner of this dispatcher holds the slot, so a leak is visible", async () => {
  world.capacity = 1;
  world.held = 1;
  world.now = STALE_NOW;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 5, createdAt: STALE_CREATED })] };
  await build().tick();
  const warning = world.logs.find((line) => /stale queue/.test(line)) ?? "";
  assert.match(warning, /no free slot/);
  assert.match(warning, /held 1 by a process this dispatcher did not start/);
});

test("a runner idle past the limit is named as waiting for a job, not as running one", async () => {
  world.capacity = 1;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 1, createdAt: new Date(world.now).toISOString() })] };
  const dispatcher = build();
  await dispatcher.tick();
  world.now += 11 * 60_000;
  world.jobs = { "deanjstone/a-app": [queued({ jobId: 2, createdAt: new Date(world.now - 11 * 60_000).toISOString() })] };
  await dispatcher.tick();
  const warning = world.logs.find((line) => /stale queue/.test(line)) ?? "";
  assert.match(warning, /held by jit-a-app-1 \(waiting for a job for 11 min\)/);
});

// --- a queue head its runners never take -------------------------------------

/** One tick, then the runner it started exits with the whole queue still queued. */
async function startAndLoseRunner(dispatcher: Dispatcher, jobStarted: boolean): Promise<string[]> {
  const before = world.launched.length;
  const summary = await dispatcher.tick();
  world.launched[before]?.exit(jobStarted);
  world.now += 60_000;
  return summary.started;
}

test("a queue head whose runners exit without the queue moving three times is skipped, and the next job starts", async () => {
  world.jobs = {
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 10, runId: 7 })],
    "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 20, event: "push", headBranch: "main", createdAt: "2026-11-03T10:30:00Z" })],
  };
  const dispatcher = build({ "deanjstone/l-app": 2 });
  for (let attempt = 0; attempt < 3; attempt += 1) {
    assert.deepEqual(world.minted.length, attempt, "one runner per attempt so far");
    await startAndLoseRunner(dispatcher, false);
  }
  assert.ok(world.minted.every((entry) => entry.startsWith("deanjstone/l-app:")));
  const summary = await dispatcher.tick();
  assert.equal(world.minted.length, 4);
  assert.match(world.minted[3] ?? "", /^deanjstone\/t-app:/);
  assert.equal(summary.started.length, 1);
  assert.ok(world.logs.some((line) => /l-app job 10 \(run 7\)/.test(line) && /backing off/.test(line)), world.logs.join("\n"));
});

test("a deploy push is not blocked by a weight-2 pull request job that can't be served", async () => {
  world.jobs = {
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 10, createdAt: "2026-11-03T10:00:00Z" })],
    "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 30, event: "push", headBranch: "deploy", createdAt: "2026-11-03T10:30:00Z" })],
  };
  const dispatcher = build({ "deanjstone/l-app": 2 });
  for (let attempt = 0; attempt < 3; attempt += 1) await startAndLoseRunner(dispatcher, true);
  await dispatcher.tick();
  assert.match(world.minted[3] ?? "", /^deanjstone\/t-app:/);
});

test("the runner counts whether or not it logged a job: what matters is that nothing left the queue", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 10 })] };
  const dispatcher = build();
  for (let attempt = 0; attempt < 3; attempt += 1) await startAndLoseRunner(dispatcher, true);
  await dispatcher.tick();
  assert.equal(world.minted.length, 3, "nothing else is queued, so nothing more starts while the head is backed off");
});

test("a runner that exits after a queued job left the queue is not counted against the head", async () => {
  world.jobs = {
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 10 }), queued({ repo: "deanjstone/l-app", jobId: 11 })],
  };
  const dispatcher = build();
  for (let attempt = 0; attempt < 5; attempt += 1) {
    await dispatcher.tick();
    // The runner took the second job, which is no longer queued; the head stays queued behind it.
    world.jobs["deanjstone/l-app"] = [queued({ repo: "deanjstone/l-app", jobId: 10 }), queued({ repo: "deanjstone/l-app", jobId: 11 + attempt + 1 })];
    world.launched.at(-1)?.exit(true);
    world.now += 60_000;
  }
  assert.equal(world.minted.length, 5, "the head is still served each time");
  assert.ok(!world.logs.some((line) => /backing off/.test(line)));
});

test("two failed attempts are not enough, and a start that moves the queue resets the count", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 10 }), queued({ repo: "deanjstone/l-app", jobId: 11 })] };
  const dispatcher = build();
  await startAndLoseRunner(dispatcher, false);
  await startAndLoseRunner(dispatcher, false);
  world.jobs["deanjstone/l-app"] = [queued({ repo: "deanjstone/l-app", jobId: 10 })];
  await startAndLoseRunner(dispatcher, true);
  await startAndLoseRunner(dispatcher, false);
  await startAndLoseRunner(dispatcher, false);
  assert.ok(!world.logs.some((line) => /backing off/.test(line)), world.logs.join("\n"));
  assert.equal(world.minted.length, 5);
});

test("a backed-off job is tried again after the cooldown", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 10 })] };
  const dispatcher = build();
  for (let attempt = 0; attempt < 3; attempt += 1) await startAndLoseRunner(dispatcher, false);
  await dispatcher.tick();
  assert.equal(world.minted.length, 3);
  world.now += 31 * 60_000;
  await dispatcher.tick();
  assert.equal(world.minted.length, 4);
});

test("a failed poll leaves the exit unjudged until the repo is read again", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 10 })] };
  const dispatcher = build();
  await startAndLoseRunner(dispatcher, false);
  world.failing.add("deanjstone/l-app");
  await dispatcher.tick();
  world.failing.delete("deanjstone/l-app");
  await startAndLoseRunner(dispatcher, false);
  await startAndLoseRunner(dispatcher, false);
  await dispatcher.tick();
  assert.equal(world.minted.length, 3, "three exits judged: backed off after the third");
  assert.ok(world.logs.some((line) => /backing off/.test(line)));
});

// --- the rate-limit reserve ---------------------------------------------------

test("in the rate-limit reserve it polls no repo and says why in the tick summary", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app" })] };
  world.rate = { state: "reserve", remaining: 480, limit: 5000, resetAtMs: world.now + 600_000, billed: 0 };
  const summary = await build().tick();
  assert.deepEqual(world.polled, []);
  assert.deepEqual(world.minted, []);
  assert.deepEqual(summary.errors, []);
  assert.match(summary.waiting ?? "", /reserve/);
});

test("a low budget still polls: the slower pace is the loop's job, not the tick's", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app" })] };
  world.rate = { state: "low", remaining: 900, limit: 5000, resetAtMs: world.now + 600_000, billed: 0 };
  const summary = await build().tick();
  assert.deepEqual(world.polled, ["deanjstone/l-app"]);
  assert.equal(summary.started.length, 1);
});

test("in the reserve, runners already running are still reaped", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app" })] };
  const dispatcher = build();
  await dispatcher.tick();
  world.rate = { state: "reserve", remaining: 480, limit: 5000, resetAtMs: world.now + 600_000, billed: 0 };
  world.launched[0]?.exit(true);
  const summary = await dispatcher.tick();
  assert.equal(summary.active, 0);
  assert.equal(world.launched[0]?.cleaned, true);
});

// --- the deploy lane: in the reserve only deploy jobs are polled, and they still get a runner ---

const deployJob = (repo: string, overrides: Partial<QueuedJob> = {}): QueuedJob =>
  queued({ repo, event: "push", headBranch: "deploy", workflowName: "Deploy", labels: ["self-hosted", "homelab", "deploy"], ...overrides });
const inReserve = (remaining: number, laneOpen: boolean): RateStatus => ({ state: "reserve", remaining, limit: 5000, resetAtMs: world.now + 600_000, billed: 0, laneOpen });

test("in the reserve an open lane starts a runner for a deploy job, polling deploy runs only", async () => {
  world.jobs = {
    "deanjstone/m-app": [deployJob("deanjstone/m-app", { jobId: 5 }), queued({ repo: "deanjstone/m-app", jobId: 6 })],
    "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 7 })],
  };
  world.rate = inReserve(400, true);
  const summary = await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/m-app:jit-m-app-1"]);
  assert.deepEqual(world.mintedLabels, [["deploy"]]);
  assert.deepEqual(world.polled, [], "no full queue was read");
  assert.deepEqual(world.deployPolled.sort(), ["deanjstone/l-app", "deanjstone/m-app"]);
  assert.deepEqual(summary.errors, []);
  assert.equal(summary.queued, 1);
  assert.match(world.logs.join("\n"), /started jit-m-app-1 for deanjstone\/m-app \(queue head: job 5, .*class=deploy/);
});

test("in the reserve with the lane open, a repo with no deploy job starts nothing", async () => {
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app" })] };
  world.rate = inReserve(400, true);
  const summary = await build().tick();
  assert.deepEqual(world.minted, []);
  assert.equal(summary.queued, 0);
});

test("in the reserve with the lane shut (at its floor) it polls nothing and says so", async () => {
  world.jobs = { "deanjstone/m-app": [deployJob("deanjstone/m-app")] };
  world.rate = inReserve(90, false);
  const summary = await build().tick();
  assert.deepEqual(world.deployPolled, []);
  assert.deepEqual(world.minted, []);
  assert.match(summary.waiting ?? "", /reserve/);
});

test("in the reserve a public repo's whole queue is still read, so a refused job holds it", async () => {
  world.privateRepos = { "deanjstone/m-app": false };
  world.jobs = {
    "deanjstone/m-app": [
      deployJob("deanjstone/m-app", { jobId: 5, headRepo: "deanjstone/m-app" }),
      queued({ repo: "deanjstone/m-app", jobId: 6, event: "pull_request", headRepo: "stranger/mail", labels: ["self-hosted", "homelab"] }),
    ],
  };
  world.rate = inReserve(400, true);
  await build().tick();
  assert.deepEqual(world.lanePolled, ["deanjstone/m-app"]);
  assert.deepEqual(world.deployPolled, []);
  assert.deepEqual(world.minted, [], "the held queue starts nothing");
  assert.match(world.logs.join("\n"), /deanjstone\/m-app is public and not served/);
});

test("in the reserve a public repo's clean deploy queue is served", async () => {
  world.privateRepos = { "deanjstone/m-app": false };
  world.jobs = { "deanjstone/m-app": [deployJob("deanjstone/m-app", { jobId: 5, headRepo: "deanjstone/m-app" })] };
  world.rate = inReserve(400, true);
  await build().tick();
  assert.deepEqual(world.minted, ["deanjstone/m-app:jit-m-app-1"]);
});

test("a lane pass leaves the exit bookkeeping alone: its short queue is not the repo's queue", async () => {
  world.jobs = { "deanjstone/m-app": [queued({ repo: "deanjstone/m-app", jobId: 1 }), queued({ repo: "deanjstone/m-app", jobId: 2, createdAt: "2026-11-03T10:00:01Z" })] };
  const dispatcher = build();
  await dispatcher.tick();
  world.launched[0]?.exit(false);
  world.rate = inReserve(400, true);
  await dispatcher.tick();
  world.rate = undefined;
  await dispatcher.tick();
  assert.ok(!world.logs.some((line) => /backing off/.test(line)));
});

// --- fair share: one running job per repo while another repo waits -------------

const REPO_A = "deanjstone/o-app";
const BUDGET = "deanjstone/l-app";

test("fair share: a burst from repo A does not hold the second slot while repo B waits", async () => {
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 }), queued({ repo: REPO_A, jobId: 2, createdAt: "2026-11-03T10:00:01Z" }), queued({ repo: REPO_A, jobId: 3, createdAt: "2026-11-03T10:00:02Z" })],
  };
  const dispatcher = build();
  await dispatcher.tick();
  assert.deepEqual(world.launched.map((runner) => runner.repo), [REPO_A]);
  world.jobs[BUDGET] = [queued({ repo: BUDGET, jobId: 9, createdAt: "2026-11-03T10:05:00Z" })];
  await dispatcher.tick();
  assert.deepEqual(world.launched.map((runner) => runner.repo), [REPO_A, BUDGET], "B takes the second slot ahead of A's older jobs");
  assert.match(world.logs.join("\n"), /started jit-l-app-2 for deanjstone\/l-app \(queue head: job 9, .*class=pr,fairshare=skip deanjstone\/o-app\)/);
});

test("fair share: repo A alone uses every free slot", async () => {
  world.jobs = { [REPO_A]: [queued({ repo: REPO_A, jobId: 1 }), queued({ repo: REPO_A, jobId: 2, createdAt: "2026-11-03T10:00:01Z" })] };
  const dispatcher = build();
  await dispatcher.tick();
  await dispatcher.tick();
  assert.deepEqual(world.launched.map((runner) => runner.repo), [REPO_A, REPO_A]);
  assert.doesNotMatch(world.logs.join("\n"), /fairshare/);
});

test("fair share: repo A takes the second slot once B has nothing queued", async () => {
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 }), queued({ repo: REPO_A, jobId: 2, createdAt: "2026-11-03T10:00:01Z" })],
    [BUDGET]: [],
  };
  const dispatcher = build();
  await dispatcher.tick();
  await dispatcher.tick();
  assert.equal(world.launched.length, 2);
});

test("fair share: no repo starts a second job while another waits, however many repos run", async () => {
  world.capacity = 3;
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 }), queued({ repo: REPO_A, jobId: 2, createdAt: "2026-11-03T10:00:01Z" })],
    [BUDGET]: [queued({ repo: BUDGET, jobId: 5, createdAt: "2026-11-03T10:00:02Z" }), queued({ repo: BUDGET, jobId: 6, createdAt: "2026-11-03T10:00:03Z" })],
    "deanjstone/a-app": [queued({ repo: "deanjstone/a-app", jobId: 7, createdAt: "2026-11-03T10:00:04Z" })],
  };
  const dispatcher = build();
  await dispatcher.tick();
  await dispatcher.tick();
  await dispatcher.tick();
  assert.deepEqual(world.launched.map((runner) => runner.repo), [REPO_A, BUDGET, "deanjstone/a-app"]);
});

test("fair share applies first, then class order picks within the eligible set", async () => {
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 })],
  };
  const dispatcher = build();
  await dispatcher.tick();
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 }), queued({ repo: REPO_A, jobId: 2, createdAt: "2026-11-03T10:00:01Z" })],
    [BUDGET]: [queued({ repo: BUDGET, jobId: 5, event: "push", headBranch: "deploy", createdAt: "2026-11-03T10:00:02Z" })],
  };
  await dispatcher.tick();
  assert.equal(world.launched[1]?.repo, BUDGET, "A's pull request ranks first but A already runs a job and B waits");
  assert.match(world.logs.join("\n"), /class=deploy,label=deploy,fairshare=skip deanjstone\/o-app\)/);
});

test("fair share: a weight-2 job starts only when both slots are free, and is its repo's one job", async () => {
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 })],
  };
  const dispatcher = build({ [BUDGET]: 2 });
  await dispatcher.tick();
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 }), queued({ repo: REPO_A, jobId: 2, createdAt: "2026-11-03T10:00:01Z" })],
    [BUDGET]: [queued({ repo: BUDGET, jobId: 5, createdAt: "2026-11-03T10:00:02Z" })],
  };
  await dispatcher.tick();
  assert.equal(world.launched.length, 1, "A's second job is skipped for fair share and B's weight-2 job waits for both slots");
  world.launched[0]?.exit(true);
  world.jobs[REPO_A] = [];
  await dispatcher.tick();
  assert.deepEqual(world.launched.map((runner) => [runner.repo, runner.weight]), [[REPO_A, 1], [BUDGET, 2]]);
});

test("fair share: a running weight-2 job is its repo's one job, so its repo's next job yields to another repo", async () => {
  world.capacity = 3;
  world.jobs = { [BUDGET]: [queued({ repo: BUDGET, jobId: 1 })] };
  const dispatcher = build({ [BUDGET]: 2 });
  await dispatcher.tick();
  world.jobs = {
    [BUDGET]: [queued({ repo: BUDGET, jobId: 1 }), queued({ repo: BUDGET, jobId: 2, createdAt: "2026-11-03T10:00:01Z" })],
    [REPO_A]: [queued({ repo: REPO_A, jobId: 5, createdAt: "2026-11-03T10:00:02Z" })],
  };
  await dispatcher.tick();
  assert.deepEqual(world.launched.map((runner) => [runner.repo, runner.weight]), [[BUDGET, 2], [REPO_A, 1]]);
});

test("fair share: once B's only job has a runner of its own, B no longer holds A back", async () => {
  world.capacity = 3;
  world.jobs = {
    [REPO_A]: [queued({ repo: REPO_A, jobId: 1 }), queued({ repo: REPO_A, jobId: 2, createdAt: "2026-11-03T10:00:01Z" })],
    [BUDGET]: [queued({ repo: BUDGET, jobId: 5, createdAt: "2026-11-03T10:00:02Z" })],
  };
  const dispatcher = build();
  await dispatcher.tick();
  await dispatcher.tick();
  await dispatcher.tick();
  assert.deepEqual(world.launched.map((runner) => runner.repo), [REPO_A, BUDGET, REPO_A]);
});

test("a runner minted for a deploy job that is not the Release test carries the deploy label, and the start line says so", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/t-app": [queued({ repo: "deanjstone/t-app", jobId: 2, event: "push", headBranch: "deploy", workflowName: "Deploy", createdAt: "2026-11-06T04:59:01Z" })],
  };
  await build().tick();
  assert.deepEqual(world.mintedLabels, [["deploy"]]);
  assert.match(world.logs.join("\n"), /class=deploy,label=deploy\)/);
});

test("a runner minted for the Release test, a CI job or a PR check carries no extra label", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 3, event: "push", headBranch: "deploy", workflowName: "Release", createdAt: "2026-11-06T04:59:00Z" })],
  };
  await build().tick();
  world.jobs = { "deanjstone/l-app": [queued({ repo: "deanjstone/l-app", jobId: 4, workflowName: "CI", createdAt: "2026-11-06T04:59:00Z" })] };
  await build().tick();
  assert.deepEqual(world.mintedLabels, [[], []]);
  assert.doesNotMatch(world.logs.join("\n"), /label=/);
});

test("a Release test that asks for the deploy label still gets a runner with it", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/o-app": [
      queued({ repo: "deanjstone/o-app", jobId: 3, event: "push", headBranch: "deploy", workflowName: "Release", labels: ["self-hosted", "homelab", "deploy"], createdAt: "2026-11-06T04:59:00Z" }),
    ],
  };
  await build().tick();
  assert.deepEqual(world.mintedLabels, [["deploy"]]);
});

test("a Release test that asks for the release-test label gets a runner with only that label, and the start line says so", async () => {
  world.now = Date.parse("2026-11-06T05:00:00Z");
  world.jobs = {
    "deanjstone/o-app": [
      queued({ repo: "deanjstone/o-app", jobId: 3, event: "push", headBranch: "deploy", workflowName: "Release", labels: ["self-hosted", "homelab", "release-test"], createdAt: "2026-11-06T04:59:00Z" }),
    ],
  };
  await build().tick();
  assert.deepEqual(world.mintedLabels, [["release-test"]]);
  assert.match(world.logs.join("\n"), /class=deploy,release=after-deploys,label=release-test/);
});

// --- dedicated deploy slot: a job waiting on heavy-lock.sh never blocks a deploy ---

test("both regular slots held (one on heavy-lock.sh) makes a queued deploy-labelled job wait for the box ceiling", async () => {
  world.capacity = 2;
  world.jobs = {
    "deanjstone/a-app": [queued({ repo: "deanjstone/a-app", jobId: 1, createdAt: "2026-12-05T07:24:00Z" })],
    "deanjstone/m-app-2": [queued({ repo: "deanjstone/m-app-2", jobId: 2, createdAt: "2026-12-05T07:22:00Z" })],
  };
  const dispatcher = build();
  await dispatcher.tick();
  await dispatcher.tick();
  assert.equal(world.launched.length, 2);
  world.launched[0]!.state = { exited: false, jobStarted: true };
  world.launched[1]!.state = { exited: false, jobStarted: true };
  world.held = 2;

  // Both regular slots are now held (one waiting on heavy-lock.sh). A PR check and an atto deploy job are queued.
  world.jobs = {
    "deanjstone/a-app": [],
    "deanjstone/m-app-2": [],
    "deanjstone/o-app": [queued({ repo: "deanjstone/o-app", jobId: 3, createdAt: "2026-12-05T07:25:00Z" })],
    "deanjstone/p-app": [deployJob("deanjstone/p-app", { jobId: 4, workflowName: "Install on homelab", createdAt: "2026-12-05T07:26:00Z" })],
  };
  // Two runners already occupy the box ceiling of two, so the deploy waits behind them.
  const summary = await dispatcher.tick();
  assert.equal(summary.started.length, 0);
  assert.equal(world.launched.length, 2);
  assert.match(summary.waiting ?? "", /no free slot \(0 of 2 free/);
});

test("a second deploy job waits while the deploy slot is held, while a regular job still uses a free regular slot", async () => {
  world.capacity = 2;
  world.jobs = {
    "deanjstone/p-app": [deployJob("deanjstone/p-app", { jobId: 1, createdAt: "2026-12-05T07:00:00Z" })],
    "deanjstone/l-app": [deployJob("deanjstone/l-app", { jobId: 2, createdAt: "2026-12-05T07:01:00Z" })],
  };
  const dispatcher = build();
  await dispatcher.tick();
  assert.equal(world.launched[0]?.repo, "deanjstone/p-app");
  assert.equal(world.launched[0]?.deploySlot, true);
  world.launched[0]!.state = { exited: false, jobStarted: true };
  world.heldDeploy = 1;
  world.jobs["deanjstone/p-app"] = [];

  // Second deploy job waits on the deploy slot.
  const second = await dispatcher.tick();
  assert.equal(second.started.length, 0);
  assert.equal(second.waiting, "no free deploy slot (0 of 1 free, job needs 1)");

  // Even with an aged deploy job at the head of the queue, a PR job still starts in a free regular slot.
  world.now = Date.parse("2026-12-05T09:00:00Z");
  world.jobs["deanjstone/a-app"] = [queued({ repo: "deanjstone/a-app", jobId: 3, createdAt: "2026-12-05T08:59:00Z" })];
  const third = await dispatcher.tick();
  assert.equal(third.started.length, 1);
  assert.equal(world.launched[1]?.repo, "deanjstone/a-app");
  assert.equal(world.launched[1]?.deploySlot, false);
});

test("a Release test without the deploy label does not use the deploy slot when regular slots are full", async () => {
  world.capacity = 2;
  world.held = 2;
  world.jobs = {
    "deanjstone/o-app": [
      queued({ repo: "deanjstone/o-app", jobId: 1, event: "push", headBranch: "deploy", workflowName: "Release", labels: ["self-hosted", "homelab", "release-test"] }),
    ],
  };
  const summary = await build().tick();
  assert.equal(summary.started.length, 0);
  assert.match(summary.waiting ?? "", /no free slot \(0 of 2 free/);
});

test("memory and I/O gates still hold back a deploy-slot job when the box is under pressure", async () => {
  world.capacity = 2;
  world.held = 1;
  world.memory = { someAvg60: 25, fullAvg60: 5 };
  world.jobs = {
    "deanjstone/p-app": [deployJob("deanjstone/p-app", { jobId: 1 })],
  };
  const summary = await build().tick();
  assert.equal(summary.started.length, 0);
  assert.match(summary.waiting ?? "", /memory pressure 25/);
});

test("a running deploy-slot runner takes a box slot, so a second regular job waits at the ceiling", async () => {
  world.capacity = 2;
  world.jobs = {
    "deanjstone/p-app": [deployJob("deanjstone/p-app", { jobId: 1 })],
  };
  const dispatcher = build();
  await dispatcher.tick();
  assert.equal(world.launched[0]?.deploySlot, true);
  world.launched[0]!.state = { exited: false, jobStarted: true };
  world.heldDeploy = 1;
  world.jobs = {
    "deanjstone/p-app": [],
    "deanjstone/a-app": [queued({ repo: "deanjstone/a-app", jobId: 2 })],
    "deanjstone/m-app-2": [queued({ repo: "deanjstone/m-app-2", jobId: 3 })],
  };
  await dispatcher.tick();
  const second = await dispatcher.tick();
  assert.equal(world.launched.length, 2);
  assert.equal(world.launched[1]?.deploySlot, false);
  assert.match(second.waiting ?? "", /box at 2 of 2 runners/);
});

test("deploySlots=0 disables the dedicated deploy slot so deploy jobs share regular slots", async () => {
  world.capacity = 2;
  world.held = 2;
  world.deploySlots = 0;
  world.jobs = {
    "deanjstone/p-app": [deployJob("deanjstone/p-app", { jobId: 1 })],
  };
  const summary = await build().tick();
  assert.equal(summary.started.length, 0);
  assert.match(summary.waiting ?? "", /no free slot \(0 of 2 free/);
});

test("a deploy-label runner is marked to be left out of systemd-oomd candidates; a release-test runner and a plain CI runner are not", async () => {
  world.jobs = {
    "deanjstone/p-app": [deployJob("deanjstone/p-app", { jobId: 1, createdAt: "2026-12-05T07:00:00Z" })],
  };
  await build().tick();
  assert.equal(world.launched[0]?.deployRunner, true);

  world.launched.length = 0;
  world.mintedLabels.length = 0;
  world.jobs = {
    "deanjstone/a-app": [queued({ repo: "deanjstone/a-app", jobId: 2, event: "push", headBranch: "deploy", workflowName: "Release", labels: ["self-hosted", "homelab", "release-test"], createdAt: "2026-12-05T07:00:00Z" })],
  };
  await build().tick();
  assert.equal(world.launched[0]?.deployRunner, false);
  assert.deepEqual(world.mintedLabels[0], ["release-test"]);
});

test("a private repo's job whose labels differ only in letter case is served", async () => {
  world.jobs = { "deanjstone/a-app": [queued({ labels: ["Self-Hosted", "Homelab"] })] };
  await build().tick();
  assert.equal(world.minted.length, 1);
});

test("a public deploy job whose labels differ only in letter case is served", async () => {
  world.jobs = { "deanjstone/o-app": [publicDeploy({ labels: ["Self-Hosted", "Homelab", "Deploy"] })] };
  world.privateRepos = { "deanjstone/o-app": false };
  await build().tick();
  assert.equal(world.minted.length, 1);
});
