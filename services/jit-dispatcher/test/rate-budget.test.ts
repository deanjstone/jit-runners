import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Dispatcher } from "../src/dispatcher.ts";
import { GitHubClient, type GitHubClientOptions } from "../src/github.ts";
import { runLoop } from "../src/loop.ts";
import { pollPacer } from "../src/pacing.ts";

/**
 * A simulated hour of the dispatcher against a stubbed GitHub that bills calls the way the real one does
 *: 5000 an hour shared with every other client of the account, a 304 free, a 200 one call. Real
 * client, real dispatcher, real loop and pacer; only the network, the clock and the runner host are stubbed.
 */

const HOUR_MS = 3_600_000;
const START_MS = 1_800_000_000_000;
const LIMIT = 5000;
const REPOS = 20;
const ACTIVE_RUNS_PER_BUSY_REPO = 5;

const repoName = (index: number) => `deanjstone/repo-${index}`;

interface Sim {
  clock: { ms: number };
  /** Calls GitHub billed to the dispatcher, with when and what. */
  billed: { at: number; remainingAfter: number; path: string }[];
  forbidden: number;
  notModified: number;
  logs: string[];
  pool: { remaining: number; resetAtMs: number };
  /** The lowest the shared balance got in the first window. */
  minRemaining: number;
  ticks: { at: number }[];
}

interface Scenario {
  seconds: number;
  /** How many of the 20 repos have a queue and runs moving all the time. */
  busyRepos: number;
  /** The other clients of the account: calls they spend a minute. */
  othersPerMinute: number;
  /** Poll interval when no pacer is wanted (the pre-#443 behaviour). */
  fixedIntervalMs?: number;
  client?: Partial<GitHubClientOptions>;
}

async function simulate(scenario: Scenario): Promise<Sim> {
  const sim: Sim = {
    clock: { ms: START_MS },
    billed: [],
    forbidden: 0,
    notModified: 0,
    logs: [],
    pool: { remaining: LIMIT, resetAtMs: START_MS + HOUR_MS },
    minRemaining: LIMIT,
    ticks: [],
  };
  const versions = new Map<string, number>();
  let world = 0;
  const run = (id: number, status: string) => ({ id, status, event: "push", head_branch: "main", created_at: "2026-11-03T10:00:00Z", repository: { default_branch: "main" } });
  const job = (id: number, status: string) => ({ id, status, labels: ["self-hosted", "homelab"], created_at: "2026-11-03T10:00:05Z" });

  const answer = (repo: string, path: string): { json: unknown; moves: boolean } => {
    const busy = Number(repo.split("-")[1]) < scenario.busyRepos;
    const active = Array.from({ length: ACTIVE_RUNS_PER_BUSY_REPO }, (_, index) => run(2 + index, "in_progress"));
    if (path === `/repos/${repo}`) return { json: { private: true }, moves: false };
    // The deploy lane's listings: no repo here has a deploy run, so they never move.
    if (path.includes("branch=deploy") || path.includes("event=workflow_dispatch")) return { json: { workflow_runs: [] }, moves: false };
    if (path.includes("status=queued")) return { json: { workflow_runs: busy ? [run(1, "queued")] : [] }, moves: busy };
    if (path.includes("status=in_progress")) return { json: { workflow_runs: busy ? active : [] }, moves: busy };
    if (path.includes("status=pending")) return { json: { workflow_runs: [] }, moves: false };
    if (path.endsWith("/actions/runs?per_page=100")) return { json: { workflow_runs: busy ? [run(1, "queued"), ...active] : [] }, moves: busy };
    const jobs = /\/runs\/(\d+)\/jobs/.exec(path);
    if (jobs !== null) return { json: { jobs: [job(Number(jobs[1]) * 10, jobs[1] === "1" ? "queued" : "in_progress")] }, moves: true };
    throw new Error(`unexpected request ${path}`);
  };

  const rollWindow = () => {
    while (sim.clock.ms >= sim.pool.resetAtMs) {
      sim.pool.remaining = LIMIT;
      sim.pool.resetAtMs += HOUR_MS;
    }
  };
  const fetchImpl: typeof fetch = async (input, init) => {
    rollWindow();
    const path = String(input).replace("https://api.github.test", "");
    const repo = /^\/repos\/([^/]+\/[^/?]+)/.exec(path)?.[1] ?? "";
    const { json, moves } = answer(repo, path);
    const etag = `"${path}:${moves ? world : 0}"`;
    const headers = (init?.headers ?? {}) as Record<string, string>;
    const rate = () => ({ "x-ratelimit-limit": String(LIMIT), "x-ratelimit-remaining": String(sim.pool.remaining), "x-ratelimit-reset": String(sim.pool.resetAtMs / 1000) });
    if (headers["if-none-match"] === etag && versions.get(path) !== undefined) {
      sim.notModified += 1;
      return new Response(null, { status: 304, headers: rate() });
    }
    if (sim.pool.remaining <= 0) {
      sim.forbidden += 1;
      return new Response("{}", { status: 403, headers: rate() });
    }
    sim.pool.remaining -= 1;
    if (sim.clock.ms < START_MS + HOUR_MS) sim.minRemaining = Math.min(sim.minRemaining, sim.pool.remaining);
    sim.billed.push({ at: sim.clock.ms, remainingAfter: sim.pool.remaining, path });
    versions.set(path, world);
    return new Response(JSON.stringify(json), { status: 200, headers: { ...rate(), etag } });
  };

  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => sim.clock.ms, ...scenario.client });
  const dispatcher = new Dispatcher({
    repos: async () => Array.from({ length: REPOS }, (_, index) => ({ repo: repoName(index), weight: 1 })),
    github,
    launch: async () => {
      throw new Error("the simulation starts no runner");
    },
    capacity: async () => 0,
    heldSlots: async () => 0,
    ioFullAvg10: async () => 0,
    memoryPressure: async () => ({ someAvg60: 0, fullAvg60: 0 }),
    memAvailableMb: async () => 4000,
    isDraining: async () => false,
    now: () => sim.clock.ms,
    newName: (repo) => repo,
    log: (line) => sim.logs.push(line),
    ioFullMax: 40,
    memoryPressureMax: 20,
    memAvailableMinMb: 2500,
    idleTimeoutMs: 600_000,
    staleQueueMs: 600_000,
    trunkRepos: async () => new Set(),
    mainAgedMs: 1_800_000,
    deployAgedMs: 3_600_000,
  });
  const pacer = pollPacer({ status: () => github.rateStatus(), normalMs: 15_000, slowMs: 60_000, laneMs: 30_000, log: (line) => sim.logs.push(line), now: () => sim.clock.ms });
  const end = START_MS + scenario.seconds * 1000;
  const directory = await mkdtemp(join(tmpdir(), "jit-sim-"));
  try {
    await runLoop({
      tick: async () => {
        sim.ticks.push({ at: sim.clock.ms });
        return dispatcher.tick();
      },
      heartbeatFile: join(directory, "heartbeat.json"),
      intervalMs: () => scenario.fixedIntervalMs ?? pacer(),
      sleep: async (ms) => {
        const before = sim.clock.ms;
        sim.clock.ms += ms;
        world += 1;
        rollWindow();
        const minutes = (sim.clock.ms - before) / 60_000;
        sim.pool.remaining = Math.max(0, sim.pool.remaining - Math.round(scenario.othersPerMinute * minutes));
      },
      shouldStop: () => sim.clock.ms >= end,
      log: () => {},
      now: () => new Date(sim.clock.ms),
    });
  } finally {
    await rm(directory, { recursive: true });
  }
  return sim;
}

test("an idle hour at the defaults costs about a fifth of the limit", async (t) => {
  const sim = await simulate({ seconds: 3600, busyRepos: 0, othersPerMinute: 0, client: { revalidateMs: 300_000, unfilteredMs: 300_000 } });
  // Idle repos: three filtered listings and the unfiltered one, fetched whole every 5 min, plus a privacy read each every 15 min.
  // 20 repos x (3 filtered + 1 unfiltered listing) x 12 refreshes, plus 20 x 5 privacy reads. Lower JIT_FULL_POLL_SEC's cost by raising it.
  t.diagnostic(`idle hour: ${sim.billed.length} billed calls`);
  assert.ok(sim.billed.length <= 1200, `${sim.billed.length} calls`);
  assert.deepEqual(sim.logs.filter((line) => /rate limit/.test(line)), []);
});

test("the pre-#443 behaviour (5 s polls, no budget) spends the whole limit and goes blind", async (t) => {
  const sim = await simulate({
    seconds: 3600,
    busyRepos: 6,
    othersPerMinute: 0,
    fixedIntervalMs: 5000,
    client: { reserveCalls: -1, lowFraction: 0, unfilteredMs: 0 },
  });
  t.diagnostic(`5 s polls, busy hour: the limit hit 0 after ${sim.billed.findIndex((call) => call.remainingAfter === 0) + 1} billed calls, at ${Math.round((sim.billed.find((call) => call.remainingAfter === 0)?.at ?? 0) - START_MS) / 60_000} min`);
  assert.equal(sim.minRemaining, 0, "the shared limit is spent inside the hour");
});

test("a busy hour never spends the last 500 on anything but deploy checks, slows once, and stays awake to the reset", async (t) => {
  const sim = await simulate({ seconds: 3600 + 600, busyRepos: 6, othersPerMinute: 20 });
  const inWindow = sim.ticks.filter((tick) => tick.at < START_MS + HOUR_MS);
  t.diagnostic(`busy hour: ${sim.billed.filter((call) => call.at < START_MS + HOUR_MS).length} billed calls, ${inWindow.length} passes, lowest balance ${sim.minRemaining}`);

  const firstWindow = sim.billed.filter((call) => call.at < START_MS + HOUR_MS);
  const floor = Math.min(...firstWindow.map((call) => call.remainingAfter));
  // A pass sends up to 4 repos at once and the other clients draw between passes, so the reserve is 500 less that slack.
  // Under it only the deploy lane polls: its listings, their jobs and a repo's visibility, down to its floor of 100.
  const intoReserve = firstWindow.filter((call) => call.remainingAfter < 500 - 60);
  const laneOnly = (path: string) => path.includes("branch=deploy") || path.includes("event=workflow_dispatch") || /\/jobs\?/.test(path) || /^\/repos\/[^/]+\/[^/?]+$/.test(path);
  assert.deepEqual(intoReserve.filter((call) => !laneOnly(call.path)).map((call) => call.path), [], "only the deploy lane spent the reserve");
  assert.ok(floor >= 100 - 60, `lowest balance after a dispatcher call: ${floor}`);
  assert.equal(sim.forbidden, 0, "GitHub never refused a call");
  assert.ok(firstWindow.length <= LIMIT - 500, `${firstWindow.length} billed calls in the window`);

  assert.equal(sim.logs.filter((line) => /rate limit low/.test(line)).length, 1, sim.logs.join("\n"));

  // Not blind: the last quarter of the window still has polling passes, and they are spaced out, not stopped.
  const lastQuarter = sim.ticks.filter((tick) => tick.at >= START_MS + 0.75 * HOUR_MS && tick.at < START_MS + HOUR_MS);
  assert.ok(lastQuarter.length >= 2, `${lastQuarter.length} passes in the last quarter`);
  const gaps = lastQuarter.slice(1).map((tick, index) => tick.at - (lastQuarter[index]?.at ?? 0));
  // Low: the slow interval holds. In the reserve the deploy lane polls at its own, 30 s.
  assert.ok(gaps.every((gap) => gap >= 30_000), "no pass comes faster than the lane's interval once the budget is low");
  assert.ok(gaps.some((gap) => gap >= 60_000), "the slow interval holds before the reserve");

  // After the reset the normal pace is back, said once.
  assert.equal(sim.logs.filter((line) => /back to 15s/.test(line)).length, 1);
  const afterReset = sim.ticks.filter((tick) => tick.at >= START_MS + HOUR_MS + 60_000);
  assert.ok(afterReset.length > 0);
});
