import assert from "node:assert/strict";
import { test } from "node:test";
import { collectFinishedJobs, GitHubJobHistory, type JobHistorySource } from "../src/job-history.ts";
import type { FinishedJob } from "../src/queue-wait.ts";

const NOW = Date.parse("2026-11-09T00:00:00Z");
const SINCE = NOW - 7 * 24 * 3_600_000;

interface Call {
  path: string;
}

/** A fetch that answers from a table of path → body (or a Response), and records what was asked. */
function fakeFetch(routes: Record<string, unknown>, headers: Record<string, string> = {}) {
  const calls: Call[] = [];
  const fetcher = (async (input: string | URL | Request) => {
    const url = new URL(String(input));
    const path = url.pathname + url.search;
    calls.push({ path });
    const answer = routes[path];
    if (answer === undefined) return new Response("no route", { status: 404 });
    if (answer instanceof Response) return answer;
    return new Response(JSON.stringify(answer), { status: 200, headers: { "content-type": "application/json", "x-ratelimit-remaining": "4000", "x-ratelimit-limit": "5000", "x-ratelimit-reset": String(Math.floor(NOW / 1000) + 3600), ...headers } });
  }) as typeof fetch;
  return { fetcher, calls };
}

const run = (id: number, overrides: Record<string, unknown> = {}) => ({
  id,
  event: "push",
  head_branch: "main",
  repository: { default_branch: "main" },
  ...overrides,
});

const job = (id: number, overrides: Record<string, unknown> = {}) => ({
  id,
  status: "completed",
  runner_name: "jit-a-app-abc",
  created_at: "2026-11-08T10:00:00Z",
  started_at: "2026-11-08T10:04:00Z",
  completed_at: "2026-11-08T10:09:00Z",
  ...overrides,
});

const RUNS = "/repos/deanjstone/a-app/actions/runs?created=%3E%3D2026-11-02&per_page=100&page=1";
const JOBS = (runId: number, page = 1) => `/repos/deanjstone/a-app/actions/runs/${runId}/jobs?filter=all&per_page=100&page=${page}`;

const history = (routes: Record<string, unknown>, extra: Partial<ConstructorParameters<typeof GitHubJobHistory>[0]> = {}) => {
  const { fetcher, calls } = fakeFetch(routes);
  return { source: new GitHubJobHistory({ token: "t0ken", fetch: fetcher, now: () => NOW, ...extra }), calls };
};

test("lists the week's runs and every attempt of each run's jobs, keeping the run's event and branch", async () => {
  const { source, calls } = history({
    [RUNS]: { total_count: 1, workflow_runs: [run(10, { event: "pull_request", head_branch: "feat/x" })] },
    [JOBS(10)]: { jobs: [job(100)] },
  });
  const jobs = await source.finishedJobs("deanjstone/a-app", SINCE);
  assert.deepEqual(jobs, [
    {
      repo: "deanjstone/a-app",
      runId: 10,
      jobId: 100,
      event: "pull_request",
      headBranch: "feat/x",
      defaultBranch: "main",
      createdAt: "2026-11-08T10:00:00Z",
      startedAt: "2026-11-08T10:04:00Z",
      completedAt: "2026-11-08T10:09:00Z",
    },
  ]);
  assert.ok(calls.every((call) => !call.path.includes("t0ken")));
});

test("a job with no runner (skipped by an if:) or not completed is not counted, as in the research method", async () => {
  const { source } = history({
    [RUNS]: { total_count: 1, workflow_runs: [run(10)] },
    [JOBS(10)]: {
      jobs: [
        job(1),
        job(2, { runner_name: null, started_at: "2026-11-08T10:00:00Z", completed_at: "2026-11-08T10:00:00Z" }),
        job(3, { status: "queued", started_at: null, completed_at: null }),
        job(4, { status: "in_progress", completed_at: null }),
      ],
    },
  });
  const jobs = await source.finishedJobs("deanjstone/a-app", SINCE);
  assert.deepEqual(jobs.map((entry) => entry.jobId), [1]);
});

test("a job that started before the window is left out", async () => {
  const { source } = history({
    [RUNS]: { total_count: 1, workflow_runs: [run(10)] },
    [JOBS(10)]: { jobs: [job(1, { started_at: "2026-11-01T10:00:00Z", created_at: "2026-11-01T09:58:00Z" }), job(2)] },
  });
  assert.deepEqual((await source.finishedJobs("deanjstone/a-app", SINCE)).map((entry) => entry.jobId), [2]);
});

test("a full page of runs or jobs is followed by the next page", async () => {
  const many = Array.from({ length: 100 }, (_, index) => run(1000 + index));
  const { source, calls } = history({
    [RUNS]: { total_count: 101, workflow_runs: many },
    [RUNS.replace("&page=1", "&page=2")]: { total_count: 101, workflow_runs: [run(5000)] },
    ...Object.fromEntries(many.map((entry) => [JOBS(entry.id), { jobs: entry.id === 1000 ? Array.from({ length: 100 }, (_, index) => job(index + 1)) : [] }])),
    [JOBS(1000, 2)]: { jobs: [job(500)] },
    [JOBS(5000)]: { jobs: [job(900)] },
  });
  const jobs = await source.finishedJobs("deanjstone/a-app", SINCE);
  assert.equal(jobs.length, 102);
  assert.ok(calls.some((call) => call.path === JOBS(1000, 2)));
  assert.ok(calls.some((call) => call.path === RUNS.replace("&page=1", "&page=2")));
});

test("a failed request names the status and path but not the token", async () => {
  const { source } = history({ [RUNS]: new Response("denied t0ken", { status: 403 }) });
  await assert.rejects(source.finishedJobs("deanjstone/a-app", SINCE), (error: Error) => {
    assert.match(error.message, /HTTP 403/);
    assert.match(error.message, /deanjstone\/a-app\/actions\/runs/);
    assert.ok(!error.message.includes("t0ken"));
    return true;
  });
});

test("it stops before it spends the calls the account's other clients need when waiting is disabled", async () => {
  const { fetcher, calls } = fakeFetch(
    { [RUNS]: { total_count: 1, workflow_runs: [run(10)] }, [JOBS(10)]: { jobs: [job(1)] } },
    { "x-ratelimit-remaining": "400" },
  );
  const source = new GitHubJobHistory({ token: "t0ken", fetch: fetcher, now: () => NOW, reserveCalls: 500, maxRateLimitWaits: 0 });
  await assert.rejects(source.finishedJobs("deanjstone/a-app", SINCE), /rate limit reserve: 400 of 5000 left/);
  assert.equal(calls.length, 1);
});

test("pauses until the rate-limit window resets and resumes mid-repo without re-fetching earlier runs", async () => {
  let clock = NOW;
  const resetAtS = Math.floor(NOW / 1000) + 240;
  const calls: { path: string; at: number }[] = [];
  const sleeps: number[] = [];
  const logs: string[] = [];
  const fetcher = (async (input: string | URL | Request) => {
    const url = new URL(String(input));
    const path = url.pathname + url.search;
    calls.push({ path, at: clock });
    if (path === RUNS) {
      return new Response(JSON.stringify({ total_count: 2, workflow_runs: [run(10), run(11)] }), {
        status: 200,
        headers: {
          "content-type": "application/json",
          "x-ratelimit-remaining": "500",
          "x-ratelimit-limit": "5000",
          "x-ratelimit-reset": String(resetAtS),
        },
      });
    }
    if (path === JOBS(10)) {
      return new Response(JSON.stringify({ jobs: [job(100)] }), {
        status: 200,
        headers: {
          "content-type": "application/json",
          "x-ratelimit-remaining": "4999",
          "x-ratelimit-limit": "5000",
          "x-ratelimit-reset": String(resetAtS + 3600),
        },
      });
    }
    if (path === JOBS(11)) {
      return new Response(JSON.stringify({ jobs: [job(101)] }), {
        status: 200,
        headers: {
          "content-type": "application/json",
          "x-ratelimit-remaining": "4998",
          "x-ratelimit-limit": "5000",
          "x-ratelimit-reset": String(resetAtS + 3600),
        },
      });
    }
    return new Response("no route", { status: 404 });
  }) as typeof fetch;

  const source = new GitHubJobHistory({
    token: "t0ken",
    fetch: fetcher,
    now: () => clock,
    reserveCalls: 500,
    sleep: async (ms) => {
      sleeps.push(ms);
      clock += ms;
    },
    log: (line) => void logs.push(line),
  });
  const jobs = await source.finishedJobs("deanjstone/a-app", SINCE);
  assert.deepEqual(jobs.map((entry) => entry.jobId), [100, 101]);
  assert.deepEqual(sleeps, [245_000]);
  // Runs listing fetched once; neither run's jobs were sent before the reset.
  assert.deepEqual(calls.map((c) => c.path), [RUNS, JOBS(10), JOBS(11)]);
  assert.ok(calls[1] !== undefined && calls[1].at >= resetAtS * 1000);
  assert.ok(logs.some((line) => /rate limit reserve: 500 of 5000 left; waiting 245s/.test(line)), logs.join("\n"));
});

test("pauses and retries when GitHub refuses a request with 403 and zero remaining calls", async () => {
  let clock = NOW;
  const resetAtS = Math.floor(NOW / 1000) + 120;
  let attempts = 0;
  const sleeps: number[] = [];
  const fetcher = (async (input: string | URL | Request) => {
    const url = new URL(String(input));
    const path = url.pathname + url.search;
    if (path === RUNS) {
      attempts += 1;
      if (attempts === 1) {
        return new Response("rate limited", {
          status: 403,
          headers: { "x-ratelimit-remaining": "0", "x-ratelimit-limit": "5000", "x-ratelimit-reset": String(resetAtS) },
        });
      }
      return new Response(JSON.stringify({ total_count: 1, workflow_runs: [run(10)] }), {
        status: 200,
        headers: { "content-type": "application/json", "x-ratelimit-remaining": "4999", "x-ratelimit-limit": "5000", "x-ratelimit-reset": String(resetAtS + 3600) },
      });
    }
    if (path === JOBS(10)) {
      return new Response(JSON.stringify({ jobs: [job(1)] }), {
        status: 200,
        headers: { "content-type": "application/json", "x-ratelimit-remaining": "4998", "x-ratelimit-limit": "5000", "x-ratelimit-reset": String(resetAtS + 3600) },
      });
    }
    return new Response("no route", { status: 404 });
  }) as typeof fetch;

  const source = new GitHubJobHistory({
    token: "t0ken",
    fetch: fetcher,
    now: () => clock,
    sleep: async (ms) => {
      sleeps.push(ms);
      clock += ms;
    },
  });
  const jobs = await source.finishedJobs("deanjstone/a-app", SINCE);
  assert.deepEqual(jobs.map((entry) => entry.jobId), [1]);
  assert.deepEqual(sleeps, [125_000]);
});

test("pauses and retries when GitHub answers 429 with retry-after", async () => {
  let clock = NOW;
  let attempts = 0;
  const sleeps: number[] = [];
  const fetcher = (async (input: string | URL | Request) => {
    const url = new URL(String(input));
    const path = url.pathname + url.search;
    if (path === RUNS) {
      attempts += 1;
      if (attempts === 1) {
        return new Response("secondary limit", { status: 429, headers: { "retry-after": "30" } });
      }
      return new Response(JSON.stringify({ total_count: 0, workflow_runs: [] }), { status: 200, headers: { "content-type": "application/json" } });
    }
    return new Response("no route", { status: 404 });
  }) as typeof fetch;

  const source = new GitHubJobHistory({
    token: "t0ken",
    fetch: fetcher,
    now: () => clock,
    sleep: async (ms) => {
      sleeps.push(ms);
      clock += ms;
    },
  });
  const jobs = await source.finishedJobs("deanjstone/a-app", SINCE);
  assert.deepEqual(jobs, []);
  assert.deepEqual(sleeps, [30_000]);
});

test("fails with HeldBackError once the rate-limit wait budget is spent, without spending reserved calls", async () => {
  let clock = NOW;
  const sleeps: number[] = [];
  const calls: string[] = [];
  const fetcher = (async (input: string | URL | Request) => {
    const url = new URL(String(input));
    const path = url.pathname + url.search;
    calls.push(path);
    const resetAtS = Math.floor(clock / 1000) + 60;
    const headers = { "content-type": "application/json", "x-ratelimit-remaining": "400", "x-ratelimit-limit": "5000", "x-ratelimit-reset": String(resetAtS) };
    if (path === RUNS) return new Response(JSON.stringify({ total_count: 2, workflow_runs: [run(10), run(11)] }), { status: 200, headers });
    if (path === JOBS(10)) return new Response(JSON.stringify({ jobs: [job(1)] }), { status: 200, headers });
    return new Response("no route", { status: 404 });
  }) as typeof fetch;

  const source = new GitHubJobHistory({
    token: "t0ken",
    fetch: fetcher,
    now: () => clock,
    reserveCalls: 500,
    maxRateLimitWaits: 1,
    sleep: async (ms) => {
      sleeps.push(ms);
      clock += ms;
    },
  });
  await assert.rejects(source.finishedJobs("deanjstone/a-app", SINCE), /rate limit reserve: 400 of 5000 left/);
  assert.equal(sleeps.length, 1);
  assert.deepEqual(calls, [RUNS, JOBS(10)]);
});

test("shares a rate-limit wait budget across owner clients so total waits stay bounded", async () => {
  let clock = NOW;
  const sleeps: number[] = [];
  const budget = { used: 0, limit: 1 };
  const makeClient = (resetOffsetS: number) => {
    const { fetcher } = fakeFetch(
      { [RUNS]: { total_count: 1, workflow_runs: [run(10)] }, [JOBS(10)]: { jobs: [job(1)] } },
      { "x-ratelimit-remaining": "400", "x-ratelimit-reset": String(Math.floor(NOW / 1000) + resetOffsetS) },
    );
    return new GitHubJobHistory({
      token: "t0ken",
      fetch: fetcher,
      now: () => clock,
      reserveCalls: 500,
      waitBudget: budget,
      sleep: async (ms) => {
        sleeps.push(ms);
        clock += ms;
      },
    });
  };
  const first = makeClient(60);
  const second = makeClient(3600);
  const jobs = await first.finishedJobs("deanjstone/a-app", SINCE);
  assert.equal(jobs.length, 1);
  assert.equal(budget.used, 1);
  // Reset is still in the future for second's response, and the shared budget is already spent.
  await assert.rejects(second.finishedJobs("deanjstone/a-app", SINCE), /rate limit reserve/);
  assert.equal(sleeps.length, 1);
});

test("accepts a TokenSource and resets its rate reading when the bucket changes", async () => {
  let grant = { token: "app-token", bucket: "app" };
  let calls = 0;
  const fetcher = (async (input: string | URL | Request) => {
    const url = new URL(String(input));
    const path = url.pathname + url.search;
    calls += 1;
    if (path === RUNS) {
      grant = { token: "pat-token", bucket: "pat" };
      return new Response(JSON.stringify({ total_count: 1, workflow_runs: [run(10)] }), {
        status: 200,
        headers: { "content-type": "application/json", "x-ratelimit-remaining": "400", "x-ratelimit-limit": "5000", "x-ratelimit-reset": String(Math.floor(NOW / 1000) + 3600) },
      });
    }
    if (path === JOBS(10)) {
      return new Response(JSON.stringify({ jobs: [job(1)] }), {
        status: 200,
        headers: { "content-type": "application/json", "x-ratelimit-remaining": "4900", "x-ratelimit-limit": "5000", "x-ratelimit-reset": String(Math.floor(NOW / 1000) + 3600) },
      });
    }
    return new Response("no route", { status: 404 });
  }) as typeof fetch;

  const source = new GitHubJobHistory({ token: async () => grant, fetch: fetcher, now: () => NOW, reserveCalls: 500, maxRateLimitWaits: 0 });
  const jobs = await source.finishedJobs("deanjstone/a-app", SINCE);
  assert.equal(jobs.length, 1);
  assert.equal(calls, 2);
});

const stubJob = (repo: string): FinishedJob => ({
  repo,
  runId: 1,
  jobId: 1,
  event: "push",
  headBranch: "main",
  defaultBranch: "main",
  createdAt: "2026-11-08T10:00:00Z",
  startedAt: "2026-11-08T10:01:00Z",
  completedAt: "2026-11-08T10:02:00Z",
});

test("a repo that cannot be read is reported and the others are still collected", async () => {
  const source: JobHistorySource = {
    finishedJobs: async (repo) => {
      if (repo === "deanjstone/l-app") throw new Error("GET /repos/deanjstone/l-app/actions/runs failed: HTTP 502");
      return [stubJob(repo)];
    },
  };
  const result = await collectFinishedJobs(source, ["deanjstone/o-app", "deanjstone/l-app", "deanjstone/a-app"], SINCE);
  assert.deepEqual(result.jobs.map((entry) => entry.repo), ["deanjstone/o-app", "deanjstone/a-app"]);
  assert.deepEqual(result.failures, [{ repo: "deanjstone/l-app", reason: "GET /repos/deanjstone/l-app/actions/runs failed: HTTP 502" }]);
});

test("repos are read one at a time, so a week of jobs is not fetched in a burst", async () => {
  let inFlight = 0;
  let peak = 0;
  const source: JobHistorySource = {
    finishedJobs: async (repo) => {
      inFlight += 1;
      peak = Math.max(peak, inFlight);
      await new Promise((resolve) => setTimeout(resolve, 1));
      inFlight -= 1;
      return [stubJob(repo)];
    },
  };
  await collectFinishedJobs(source, ["a/a", "b/b", "c/c"], SINCE);
  assert.equal(peak, 1);
});
