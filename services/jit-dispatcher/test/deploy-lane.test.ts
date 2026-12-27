import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { Dispatcher, type RunnerHandle } from "../src/dispatcher.ts";
import { GitHubClient } from "../src/github.ts";
import { runLoop } from "../src/loop.ts";
import { pollPacer } from "../src/pacing.ts";

/**
 * an earlier issue, on 24 Nov 2026: the dispatcher's token fell into the 500-call reserve and a deploy job the owner had just
 * approved waited 18 minutes with no runner. Here the reserve is held artificially (400 left, the window an hour long) while
 * a deploy run is queued, with the real client, dispatcher, loop and pacer. Only the network, the clock and the runner host
 * are stubbed. Acceptance: the deploy job gets a runner within a minute, and the lane stays above its floor.
 */

const START_MS = 1_800_000_000_000;
const RESET_S = START_MS / 1000 + 3600;
const REPOS = Array.from({ length: 18 }, (_, index) => `deanjstone/repo-${index}`);
const DEPLOY_REPO = "deanjstone/repo-3";

interface Sim {
  clock: { ms: number };
  remaining: number;
  billed: number;
  /** When the deploy job is queued (epoch ms). */
  queuedAt: number;
  started: { repo: string; at: number }[];
  logs: string[];
  sent: string[];
}

async function simulate(options: { startRemaining: number; queueAfterMs: number; seconds: number }): Promise<Sim> {
  const sim: Sim = { clock: { ms: START_MS }, remaining: options.startRemaining, billed: 0, queuedAt: START_MS + options.queueAfterMs, started: [], logs: [], sent: [] };
  const rate = () => ({ "x-ratelimit-limit": "5000", "x-ratelimit-remaining": String(sim.remaining), "x-ratelimit-reset": String(RESET_S) });
  const seen = new Map<string, string>();
  const deployQueued = () => sim.clock.ms >= sim.queuedAt && sim.started.length === 0;

  const body = (repo: string, path: string): unknown => {
    if (path === `/repos/${repo}`) return { private: true };
    if (path.includes("branch=deploy") && path.includes("status=queued")) {
      return { workflow_runs: repo === DEPLOY_REPO && deployQueued() ? [{ id: 9, status: "queued", name: "Deploy", event: "push", head_branch: "deploy", repository: { default_branch: "main" } }] : [] };
    }
    if (path.includes("/actions/runs?")) return { workflow_runs: [] };
    if (path.includes("/runs/9/jobs")) return { jobs: [{ id: 90, status: "queued", labels: ["self-hosted", "homelab", "deploy"], created_at: new Date(sim.queuedAt).toISOString() }] };
    throw new Error(`unexpected request ${path}`);
  };
  const fetchImpl: typeof fetch = async (input, init) => {
    const path = String(input).replace("https://api.github.test", "");
    const repo = /^\/repos\/([^/]+\/[^/?]+)/.exec(path)?.[1] ?? "";
    if ((init?.method ?? "GET") === "POST") {
      sim.billed += 1;
      sim.remaining -= 1;
      return new Response(JSON.stringify({ runner: { id: 5 }, encoded_jit_config: "cfg" }), { status: 201, headers: rate() });
    }
    sim.sent.push(path);
    const json = JSON.stringify(body(repo, path));
    const etag = `"${json.length}:${json}"`;
    const headers = (init?.headers ?? {}) as Record<string, string>;
    if (headers["if-none-match"] === etag && seen.get(path) === etag) return new Response(null, { status: 304, headers: rate() });
    seen.set(path, etag);
    sim.billed += 1;
    sim.remaining -= 1;
    return new Response(json, { status: 200, headers: { ...rate(), etag } });
  };

  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => sim.clock.ms });
  const dispatcher = new Dispatcher({
    repos: async () => REPOS.map((repo) => ({ repo, weight: 1 })),
    github,
    launch: async ({ name, repo }) => {
      sim.started.push({ repo, at: sim.clock.ms });
      return { name, repo, weight: 1, runnerId: 5, exited: new Promise<void>(() => {}), poll: async () => ({ exited: false, jobStarted: true }), stop: () => {}, cleanup: async () => {} } satisfies RunnerHandle;
    },
    capacity: async () => 2,
    heldSlots: async () => 0,
    ioFullAvg10: async () => 0,
    memoryPressure: async () => ({ someAvg60: 0, fullAvg60: 0 }),
    memAvailableMb: async () => 4000,
    isDraining: async () => false,
    now: () => sim.clock.ms,
    newName: (repo) => `jit-${repo}`,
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
  const directory = await mkdtemp(join(tmpdir(), "jit-lane-"));
  try {
    await runLoop({
      tick: () => dispatcher.tick(),
      heartbeatFile: join(directory, "heartbeat.json"),
      intervalMs: pacer,
      sleep: async (ms) => {
        sim.clock.ms += ms;
      },
      shouldStop: () => sim.clock.ms >= START_MS + options.seconds * 1000,
      log: () => {},
      now: () => new Date(sim.clock.ms),
    });
  } finally {
    await rm(directory, { recursive: true });
  }
  return sim;
}

test("with the reserve held, a deploy job queued by an Approve gets a runner within a minute", async (t) => {
  const sim = await simulate({ startRemaining: 400, queueAfterMs: 125_000, seconds: 600 });
  const first = sim.started[0];
  t.diagnostic(`reserve held at 400: runner for ${first?.repo} started ${first === undefined ? "never" : Math.round((first.at - sim.queuedAt) / 1000)} s after the job queued; ${sim.billed} billed calls, ${sim.remaining} left`);
  assert.ok(first !== undefined, sim.logs.join("\n"));
  assert.equal(first.repo, DEPLOY_REPO);
  assert.ok(first.at - sim.queuedAt <= 60_000, `${first.at - sim.queuedAt} ms after it queued`);
  assert.ok(sim.remaining >= 100, `the lane left ${sim.remaining}, under its floor`);
  assert.equal(sim.sent.filter((path) => path.includes("status=in_progress")).length, 0, "no full queue was read");
  assert.equal(sim.logs.filter((line) => /rate limit reserve: \d+ of 5000 left/.test(line)).length, 1, sim.logs.join("\n"));
});

test("with the reserve held and a quiet queue, the lane's ten minutes cost a handful of calls", async (t) => {
  const sim = await simulate({ startRemaining: 400, queueAfterMs: 86_400_000, seconds: 600 });
  t.diagnostic(`quiet reserve: ${sim.billed} billed calls in 10 min, ${sim.remaining} left`);
  assert.equal(sim.started.length, 0);
  assert.ok(400 - sim.remaining <= 18 * 5, `${400 - sim.remaining} calls`);
});

test("below the lane's floor nothing is polled, even a deploy job", async () => {
  const sim = await simulate({ startRemaining: 90, queueAfterMs: 0, seconds: 300 });
  assert.equal(sim.started.length, 0);
  // Before the first answer the client knows nothing of the limit, so the first four polls (one per lane of the pass) go out; every later pass is refused.
  assert.ok(sim.sent.length <= 4, `${sim.sent.length} requests sent`);
  assert.ok(sim.remaining >= 86, `${sim.remaining} left`);
});
