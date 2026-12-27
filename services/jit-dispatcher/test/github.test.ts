import assert from "node:assert/strict";
import { test } from "node:test";
import { GitHubClient } from "../src/github.ts";

interface Recorded {
  method: string;
  url: string;
  headers: Record<string, string>;
  body: string | undefined;
}

interface Reply {
  status: number;
  etag?: string;
  json?: unknown;
  headers?: Record<string, string>;
}

/** A fetch that answers from a table keyed by "METHOD path?query" and records what it was asked. */
function fakeGitHub(replies: Record<string, Reply | (() => Reply)>) {
  const requests: Recorded[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const method = init?.method ?? "GET";
    const headers = Object.fromEntries(Object.entries((init?.headers ?? {}) as Record<string, string>));
    requests.push({ method, url, headers, body: typeof init?.body === "string" ? init.body : undefined });
    const key = `${method} ${url.replace("https://api.github.test", "")}`;
    const entry = replies[key];
    if (entry === undefined) throw new Error(`unexpected request: ${key}`);
    const reply = typeof entry === "function" ? entry() : entry;
    if (reply.status === 304) {
      assert.ok(headers["if-none-match"], `${key} got a 304 without sending If-None-Match`);
    }
    const replyHeaders: Record<string, string> = { ...reply.headers };
    if (reply.etag !== undefined) replyHeaders["etag"] = reply.etag;
    return new Response(reply.status === 304 || reply.status === 204 ? null : JSON.stringify(reply.json ?? {}), {
      status: reply.status,
      headers: replyHeaders,
    });
  };
  return { fetchImpl, requests };
}

const RUNS_QUEUED = "GET /repos/deanjstone/a-app/actions/runs?status=queued&per_page=100";
const RUNS_ACTIVE = "GET /repos/deanjstone/a-app/actions/runs?status=in_progress&per_page=100";
const RUNS_PENDING = "GET /repos/deanjstone/a-app/actions/runs?status=pending&per_page=100";
const RUNS_RECENT = "GET /repos/deanjstone/a-app/actions/runs?per_page=100";
const JOBS_7 = "GET /repos/deanjstone/a-app/actions/runs/7/jobs?filter=latest&per_page=100";

const run = (id: number, status = "queued") => ({
  id,
  status,
  name: "Deploy",
  event: "push",
  head_branch: "main",
  created_at: "2026-11-03T10:00:00Z",
  repository: { default_branch: "main" },
});

const client = (fetchImpl: typeof fetch) =>
  new GitHubClient({ token: "ghp_secret-token", fetch: fetchImpl, baseUrl: "https://api.github.test" });

test("a queued job whose labels are a subset of the runner's is listed, so the public gate sees it (#615)", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, etag: '"q1"', json: { workflow_runs: [run(7)] } },
    [RUNS_ACTIVE]: { status: 200, etag: '"a1"', json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, etag: '"r1"', json: { workflow_runs: [] } },
    [JOBS_7]: {
      status: 200,
      etag: '"j1"',
      json: {
        jobs: [
          { id: 72, status: "queued", labels: ["ubuntu-latest"], created_at: "2026-11-03T10:00:05Z" },
          { id: 73, status: "queued", labels: ["self-hosted"], created_at: "2026-11-03T10:00:05Z" },
        ],
      },
    },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => job.jobId), [73]);
});

test("lists queued homelab jobs from queued and in-progress runs", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, etag: '"q1"', json: { workflow_runs: [run(7)] } },
    [RUNS_ACTIVE]: { status: 200, etag: '"a1"', json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, etag: '"r1"', json: { workflow_runs: [] } },
    [JOBS_7]: {
      status: 200,
      etag: '"j1"',
      json: {
        jobs: [
          { id: 70, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-03T10:00:05Z" },
          { id: 71, status: "in_progress", labels: ["self-hosted", "homelab"], created_at: "2026-11-03T10:00:05Z" },
          { id: 72, status: "queued", labels: ["ubuntu-latest"], created_at: "2026-11-03T10:00:05Z" },
        ],
      },
    },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs, [
    {
      repo: "deanjstone/a-app",
      runId: 7,
      jobId: 70,
      event: "push",
      headBranch: "main",
      defaultBranch: "main",
      workflowName: "Deploy",
      labels: ["self-hosted", "homelab"],
      createdAt: "2026-11-03T10:00:05Z",
    },
  ]);
});

test("a job carries the head repository of its run, and none when the run names none", async () => {
  const withHead = { ...run(7), head_repository: { full_name: "someone/alpha", fork: true } };
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [withHead] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [] } },
    [JOBS_7]: { status: 200, json: { jobs: [{ id: 70, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-03T10:00:05Z" }] } },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.equal(jobs[0]?.headRepo, "someone/alpha");
});

test("a run in both lists is fetched once", async () => {
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [run(7)] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [run(7)] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [run(7)] } },
    [JOBS_7]: { status: 200, json: { jobs: [] } },
  });
  await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.equal(requests.filter((request) => request.url.includes("/runs/7/jobs")).length, 1);
});

// an earlier issue: GitHub's status-filtered run listing can omit a run that is queued, so the dispatcher never saw its job.
test("finds a queued run that the status-filtered listings omit", async () => {
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: {
      status: 200,
      json: { workflow_runs: [run(7, "queued"), run(8, "completed"), run(9, "waiting")] },
    },
    [JOBS_7]: {
      status: 200,
      json: { jobs: [{ id: 70, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-05T06:50:00Z" }] },
    },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => [job.runId, job.jobId]), [[7, 70]]);
  assert.equal(requests.filter((request) => request.url.includes("/runs/8/")).length, 0);
  assert.equal(requests.filter((request) => request.url.includes("/runs/9/")).length, 0);
});

// an earlier issue: a run held by a concurrency group stays `pending` after the group frees and its job is queued.
// GitHub's status=pending listing returns it; the unfiltered listing carries it too, but a busy repo can push it out of the window.
test("finds a pending run whose job is queued, from the status=pending listing", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [run(7, "pending")] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [] } },
    [JOBS_7]: {
      status: 200,
      json: { jobs: [{ id: 70, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-09T02:34:19Z" }] },
    },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => [job.runId, job.jobId]), [[7, 70]]);
});

test("a pending run found only by the unfiltered listing is served too", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [run(7, "pending")] } },
    [JOBS_7]: {
      status: 200,
      json: { jobs: [{ id: 70, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-09T02:34:19Z" }] },
    },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => [job.runId, job.jobId]), [[7, 70]]);
});

test("a run found by the unfiltered listing and a filtered one is fetched once", async () => {
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [run(7)] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [run(7)] } },
    [JOBS_7]: { status: 200, json: { jobs: [] } },
  });
  await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.equal(requests.filter((request) => request.url.includes("/runs/7/jobs")).length, 1);
});

test("authenticates every request with the token and pins the API version", async () => {
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [] } },
  });
  await client(fetchImpl).queuedJobs("deanjstone/a-app");
  for (const request of requests) {
    assert.equal(request.headers["authorization"], "Bearer ghp_secret-token");
    assert.equal(request.headers["x-github-api-version"], "2022-11-28");
  }
});

test("the second poll sends If-None-Match and a 304 answers from the cache", async () => {
  let jobsStatus = 200;
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: () => (jobsStatus === 200
      ? { status: 200, etag: '"q1"', json: { workflow_runs: [run(7)] } }
      : { status: 304 }),
    [RUNS_ACTIVE]: () => (jobsStatus === 200
      ? { status: 200, etag: '"a1"', json: { workflow_runs: [] } }
      : { status: 304 }),
    [RUNS_PENDING]: () => (jobsStatus === 200
      ? { status: 200, etag: '"p1"', json: { workflow_runs: [] } }
      : { status: 304 }),
    [RUNS_RECENT]: () => (jobsStatus === 200
      ? { status: 200, etag: '"r1"', json: { workflow_runs: [] } }
      : { status: 304 }),
    [JOBS_7]: () => (jobsStatus === 200
      ? {
          status: 200,
          etag: '"j1"',
          json: { jobs: [{ id: 70, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-03T10:00:05Z" }] },
        }
      : { status: 304 }),
  });
  const github = client(fetchImpl);
  const first = await github.queuedJobs("deanjstone/a-app");
  jobsStatus = 304;
  const second = await github.queuedJobs("deanjstone/a-app");
  assert.deepEqual(second, first);
  const conditional = requests.slice(5).map((request) => request.headers["if-none-match"]);
  // The unfiltered listing is not read again inside its cadence, so no r1.
  assert.deepEqual(conditional.sort(), ['"a1"', '"j1"', '"p1"', '"q1"']);
});

test("a run that leaves the lists drops its cached jobs", async () => {
  let runs: unknown[] = [run(7)];
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: () => ({ status: 200, json: { workflow_runs: runs } }),
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [] } },
    [JOBS_7]: { status: 200, etag: '"j1"', json: { jobs: [] } },
  });
  const github = client(fetchImpl);
  await github.queuedJobs("deanjstone/a-app");
  runs = [];
  await github.queuedJobs("deanjstone/a-app");
  runs = [run(7)];
  await github.queuedJobs("deanjstone/a-app");
  const jobRequests = requests.filter((request) => request.url.includes("/runs/7/jobs"));
  assert.equal(jobRequests.length, 2);
  assert.equal(jobRequests[1]?.headers["if-none-match"], undefined);
});

test("an API error names the status and path but never the token", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 401, json: { message: "Bad credentials" } },
  });
  await assert.rejects(client(fetchImpl).queuedJobs("deanjstone/a-app"), (error: Error) => {
    assert.match(error.message, /401/);
    assert.match(error.message, /actions\/runs/);
    assert.doesNotMatch(error.message, /ghp_secret-token/);
    return true;
  });
});

test("mints a JIT config for the repo with the homelab labels", async () => {
  const { fetchImpl, requests } = fakeGitHub({
    "POST /repos/deanjstone/a-app/actions/runners/generate-jitconfig": {
      status: 201,
      json: { runner: { id: 21 }, encoded_jit_config: "BASE64CONFIG" },
    },
  });
  const minted = await client(fetchImpl).mintJitConfig("deanjstone/a-app", "jit-a-app-1");
  assert.deepEqual(minted, { runnerId: 21, encodedJitConfig: "BASE64CONFIG" });
  assert.deepEqual(JSON.parse(requests[0]?.body ?? "{}"), {
    name: "jit-a-app-1",
    runner_group_id: 1,
    labels: ["self-hosted", "homelab", "Linux", "X64"],
    work_folder: "_work",
  });
});

test("a runner minted for a deploy job carries the extra label after the homelab labels", async () => {
  const { fetchImpl, requests } = fakeGitHub({
    "POST /repos/deanjstone/a-app/actions/runners/generate-jitconfig": {
      status: 201,
      json: { runner: { id: 22 }, encoded_jit_config: "BASE64CONFIG" },
    },
  });
  await client(fetchImpl).mintJitConfig("deanjstone/a-app", "jit-a-app-2", ["deploy"]);
  assert.deepEqual(JSON.parse(requests[0]?.body ?? "{}").labels, ["self-hosted", "homelab", "Linux", "X64", "deploy"]);
});

test("a queued job's own labels are kept, so a job that asks for the deploy label can be told apart", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: [run(7)] } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [] } },
    [JOBS_7]: { status: 200, json: { jobs: [{ id: 70, status: "queued", labels: ["self-hosted", "homelab", "deploy"], created_at: "2026-11-03T10:00:05Z" }] } },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs[0]?.labels, ["self-hosted", "homelab", "deploy"]);
});

test("deleting a runner that is already gone is not an error", async () => {
  const { fetchImpl } = fakeGitHub({
    "DELETE /repos/deanjstone/a-app/actions/runners/21": { status: 404, json: { message: "Not Found" } },
  });
  await client(fetchImpl).deleteRunner("deanjstone/a-app", 21);
});

test("deleting a runner surfaces any other failure", async () => {
  const { fetchImpl } = fakeGitHub({
    "DELETE /repos/deanjstone/a-app/actions/runners/21": { status: 403, json: {} },
  });
  await assert.rejects(client(fetchImpl).deleteRunner("deanjstone/a-app", 21), /403/);
});

test("reports whether a repo is private", async () => {
  const { fetchImpl } = fakeGitHub({
    "GET /repos/deanjstone/a-app": { status: 200, json: { private: true } },
    "GET /repos/deanjstone/frontend": { status: 200, json: { private: false } },
  });
  const github = client(fetchImpl);
  assert.equal(await github.isPrivate("deanjstone/a-app"), true);
  assert.equal(await github.isPrivate("deanjstone/frontend"), false);
});

// an earlier issue: a 304 is only as good as the server's ETag. A cached answer is re-fetched whole after a while.
test("a cached answer older than the revalidation window is fetched again without If-None-Match", async () => {
  let clock = 0;
  let jobsNow = { status: 200, etag: '"j1"', json: { jobs: [] as unknown[] } };
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: () => (clock === 299_000 ? { status: 304 } : { status: 200, etag: '"q1"', json: { workflow_runs: [run(7)] } }),
    [RUNS_ACTIVE]: () => (clock === 299_000 ? { status: 304 } : { status: 200, etag: '"a1"', json: { workflow_runs: [] } }),
    [RUNS_PENDING]: () => (clock === 299_000 ? { status: 304 } : { status: 200, etag: '"p1"', json: { workflow_runs: [] } }),
    [RUNS_RECENT]: () => (clock === 299_000 ? { status: 304 } : { status: 200, etag: '"r1"', json: { workflow_runs: [] } }),
    [JOBS_7]: () => jobsNow,
  });
  const github = new GitHubClient({
    token: "ghp_secret-token",
    fetch: fetchImpl,
    baseUrl: "https://api.github.test",
    now: () => clock,
    revalidateMs: 300_000,
  });
  await github.queuedJobs("deanjstone/a-app");
  clock = 299_000;
  jobsNow = { status: 304 } as never;
  await github.queuedJobs("deanjstone/a-app");
  assert.ok(requests.slice(5).every((request) => request.headers["if-none-match"] !== undefined));

  clock = 301_000;
  jobsNow = {
    status: 200,
    etag: '"j2"',
    json: { jobs: [{ id: 80, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-04T06:53:51Z" }] },
  };
  const before = requests.length;
  const jobs = await github.queuedJobs("deanjstone/a-app");
  const refetched = requests.slice(before);
  assert.equal(refetched.length, 5);
  assert.ok(refetched.every((request) => request.headers["if-none-match"] === undefined));
  assert.deepEqual(jobs.map((job) => job.jobId), [80]);
});

// --- runs of a closed pull request ------------------------------------------

const PULLS_OPEN = "GET /repos/deanjstone/a-app/pulls?state=open&per_page=100";
const JOBS_8 = "GET /repos/deanjstone/a-app/actions/runs/8/jobs?filter=latest&per_page=100";
const prRun = (id: number, pullRequests: number[]) => ({
  ...run(id),
  event: "pull_request",
  head_branch: "dependabot/npm_and_yarn/x",
  pull_requests: pullRequests.map((number) => ({ number })),
});
const queuedJob = (id: number) => ({ id, status: "queued", labels: ["self-hosted", "homelab"], created_at: "2026-11-03T10:00:05Z" });

function prWorld(runs: unknown[], pulls: Reply | undefined, extra: Record<string, Reply | (() => Reply)> = {}) {
  const replies: Record<string, Reply | (() => Reply)> = {
    [RUNS_QUEUED]: { status: 200, json: { workflow_runs: runs } },
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [] } },
    [JOBS_7]: { status: 200, json: { jobs: [queuedJob(70)] } },
    [JOBS_8]: { status: 200, json: { jobs: [queuedJob(80)] } },
  };
  if (pulls !== undefined) replies[PULLS_OPEN] = pulls;
  return fakeGitHub({ ...replies, ...extra });
}

test("a pull request run whose PR is no longer open is dropped, and its jobs are never listed", async () => {
  const { fetchImpl, requests } = prWorld([prRun(7, [334]), prRun(8, [340])], { status: 200, json: [{ number: 340 }] });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => job.runId), [8]);
  assert.equal(requests.filter((request) => request.url.includes("/runs/7/jobs")).length, 0);
});

test("a pull request run is kept while any of its pull requests is open", async () => {
  const { fetchImpl } = prWorld([prRun(7, [334, 335])], { status: 200, json: [{ number: 335 }] });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => job.runId), [7]);
});

test("a pull request run that names no pull request is kept: there is nothing to check it against", async () => {
  const { fetchImpl } = prWorld([prRun(7, [])], { status: 200, json: [] });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => job.runId), [7]);
});

test("pull requests are not listed when no queued run is a pull request run", async () => {
  const { fetchImpl, requests } = prWorld([run(7)], undefined);
  await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.equal(requests.filter((request) => request.url.includes("/pulls")).length, 0);
});

test("the open pull request list is polled with an ETag, so a poll with nothing new costs a 304", async () => {
  let calls = 0;
  const pulls = (): Reply => {
    calls += 1;
    return calls === 1 ? { status: 200, etag: '"p1"', json: [{ number: 334 }] } : { status: 304 };
  };
  const { fetchImpl, requests } = prWorld([prRun(7, [334])], undefined, { [PULLS_OPEN]: pulls });
  const github = client(fetchImpl);
  await github.queuedJobs("deanjstone/a-app");
  const jobs = await github.queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => job.runId), [7]);
  const sent = requests.filter((request) => request.url.includes("/pulls"));
  assert.equal(sent[1]?.headers["if-none-match"], '"p1"');
});

test("a token that cannot list pull requests keeps every run and says so once, instead of failing the poll", async () => {
  const logs: string[] = [];
  const { fetchImpl } = prWorld([prRun(7, [334])], { status: 403 });
  const github = new GitHubClient({ token: "ghp_secret-token", fetch: fetchImpl, baseUrl: "https://api.github.test", log: (line) => logs.push(line) });
  const first = await github.queuedJobs("deanjstone/a-app");
  const second = await github.queuedJobs("deanjstone/a-app");
  assert.deepEqual(first.map((job) => job.runId), [7]);
  assert.deepEqual(second.map((job) => job.runId), [7]);
  assert.equal(logs.length, 1);
  assert.match(logs[0] ?? "", /deanjstone\/a-app/);
  assert.match(logs[0] ?? "", /Pull requests: read/);
  assert.ok(!logs[0]?.includes("ghp_secret-token"));
});

test("a full page of open pull requests is not trusted to be the whole list", async () => {
  const full = Array.from({ length: 100 }, (_, index) => ({ number: 1000 + index }));
  const { fetchImpl } = prWorld([prRun(7, [334])], { status: 200, json: full });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => job.runId), [7]);
});

// --- a 403 that is the rate limit, not a missing permission ------------------

test("a 403 with no requests left says it is the rate limit and when it resets", async () => {
  const resetAt = 1_800_000_000;
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 403, headers: { "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(resetAt) } },
  });
  const github = new GitHubClient({ token: "ghp_secret-token", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => (resetAt - 600) * 1000 });
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), (error: Error) => {
    assert.match(error.message, /HTTP 403/);
    assert.match(error.message, /rate limit/);
    assert.ok(error.message.includes(new Date(resetAt * 1000).toISOString()), error.message);
    return true;
  });
});

test("while the rate limit holds, no request is sent; once it resets, polling resumes", async () => {
  const resetAt = 1_800_000_000;
  let now = (resetAt - 600) * 1000;
  let limited = true;
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: () => (limited ? { status: 403, headers: { "x-ratelimit-remaining": "0", "x-ratelimit-reset": String(resetAt) } } : { status: 200, json: { workflow_runs: [] } }),
    [RUNS_ACTIVE]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, json: { workflow_runs: [] } },
  });
  const github = new GitHubClient({ token: "ghp_secret-token", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => now });
  await assert.rejects(github.queuedJobs("deanjstone/a-app"));
  const sentAfterFirst = requests.length;
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), /rate limit/);
  assert.equal(requests.length, sentAfterFirst, "nothing is sent while the limit holds");
  now = (resetAt + 1) * 1000;
  limited = false;
  assert.deepEqual(await github.queuedJobs("deanjstone/a-app"), []);
  assert.ok(requests.length > sentAfterFirst);
});

test("a secondary-limit 403 with Retry-After pauses for that long", async () => {
  let now = 1_800_000_000_000;
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: { status: 403, headers: { "retry-after": "60" } },
  });
  const github = new GitHubClient({ token: "ghp_secret-token", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => now });
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), /rate limit/);
  const sent = requests.length;
  now += 30_000;
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), /rate limit/);
  assert.equal(requests.length, sent);
});

test("a 403 without rate-limit headers stays a plain permission error and does not pause polling", async () => {
  const { fetchImpl, requests } = fakeGitHub({
    [RUNS_QUEUED]: { status: 403 },
  });
  const github = client(fetchImpl);
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), (error: Error) => {
    assert.match(error.message, /HTTP 403\b/);
    assert.ok(!/rate limit/.test(error.message));
    return true;
  });
  const sent = requests.length;
  await assert.rejects(github.queuedJobs("deanjstone/a-app"));
  assert.ok(requests.length > sent);
});

// --- read the budget before it is spent ---------------------------------------

const RESET = 1_800_003_600;
const budgetHeaders = (remaining: number, limit = 5000) => ({
  "x-ratelimit-limit": String(limit),
  "x-ratelimit-remaining": String(remaining),
  "x-ratelimit-reset": String(RESET),
});
const NOW_IN_WINDOW = (RESET - 1800) * 1000;

/** A client that has read one answer carrying the given budget, so `rateStatus` has something to report. */
async function clientAfterPoll(remaining: number, now: () => number = () => NOW_IN_WINDOW) {
  const { fetchImpl, requests } = fakeGitHub({
    "GET /repos/deanjstone/a-app": { status: 200, headers: budgetHeaders(remaining), json: { private: true } },
    [RUNS_QUEUED]: { status: 200, headers: budgetHeaders(remaining), json: { workflow_runs: [] } },
    [RUNS_ACTIVE]: { status: 200, headers: budgetHeaders(remaining), json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, headers: budgetHeaders(remaining), json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, headers: budgetHeaders(remaining), json: { workflow_runs: [] } },
    "POST /repos/deanjstone/a-app/actions/runners/generate-jitconfig": {
      status: 201,
      headers: budgetHeaders(remaining - 1),
      json: { runner: { id: 5 }, encoded_jit_config: "cfg" },
    },
    "DELETE /repos/deanjstone/a-app/actions/runners/5": { status: 204, headers: budgetHeaders(remaining - 2) },
  });
  const github = new GitHubClient({ token: "ghp_secret-token", fetch: fetchImpl, baseUrl: "https://api.github.test", now });
  await github.isPrivate("deanjstone/a-app");
  return { github, requests };
}

test("the rate status is unknown before any answer, and ok with plenty left", async () => {
  const { fetchImpl } = fakeGitHub({});
  assert.equal(client(fetchImpl).rateStatus(), undefined);
  const { github } = await clientAfterPoll(4000);
  assert.deepEqual(github.rateStatus(), { state: "ok", laneOpen: true, remaining: 4000, limit: 5000, resetAtMs: RESET * 1000, billed: 1 });
});

test("under 20% of the limit is low; at 500 or fewer it is the reserve", async () => {
  assert.equal((await clientAfterPoll(1001)).github.rateStatus()?.state, "ok");
  assert.equal((await clientAfterPoll(999)).github.rateStatus()?.state, "low");
  assert.equal((await clientAfterPoll(501)).github.rateStatus()?.state, "low");
  assert.equal((await clientAfterPoll(500)).github.rateStatus()?.state, "reserve");
});

test("the status follows the newest answer, a 304 included", async () => {
  let remaining = 4000;
  const listing = (etag: string) => () => ({ status: remaining === 4000 ? 200 : 304, etag, headers: budgetHeaders(remaining), json: { workflow_runs: [] } });
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: listing('"q"'),
    [RUNS_ACTIVE]: listing('"a"'),
    [RUNS_PENDING]: listing('"p"'),
    [RUNS_RECENT]: listing('"r"'),
  });
  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => NOW_IN_WINDOW });
  await github.queuedJobs("deanjstone/a-app");
  assert.equal(github.rateStatus()?.state, "ok");
  remaining = 900;
  await github.queuedJobs("deanjstone/a-app");
  assert.equal(github.rateStatus()?.remaining, 900);
  assert.equal(github.rateStatus()?.state, "low");
});

test("the reading is dropped once its window has reset", async () => {
  let now = NOW_IN_WINDOW;
  const { github } = await clientAfterPoll(300, () => now);
  assert.equal(github.rateStatus()?.state, "reserve");
  now = (RESET + 1) * 1000;
  assert.equal(github.rateStatus(), undefined);
});

test("in the reserve, no poll is sent and the error says whom the last calls are kept for", async () => {
  const { github, requests } = await clientAfterPoll(400);
  const sent = requests.length;
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), (error: Error) => {
    assert.match(error.message, /not sent/);
    assert.match(error.message, /reserve/);
    assert.match(error.message, /400 of 5000/);
    assert.ok(error.message.includes(new Date(RESET * 1000).toISOString()), error.message);
    return true;
  });
  await assert.rejects(github.isPrivate("deanjstone/a-app"), /reserve/);
  assert.equal(requests.length, sent, "nothing is sent while the reserve holds");
});

test("in the reserve, a runner can still be minted and its registration deleted", async () => {
  const { github, requests } = await clientAfterPoll(400);
  const minted = await github.mintJitConfig("deanjstone/a-app", "jit-x");
  assert.equal(minted.runnerId, 5);
  await github.deleteRunner("deanjstone/a-app", 5);
  assert.deepEqual(requests.slice(-2).map((request) => request.method), ["POST", "DELETE"]);
});

test("polling resumes once the reserve's window has reset", async () => {
  let now = NOW_IN_WINDOW;
  const { github, requests } = await clientAfterPoll(400, () => now);
  const sent = requests.length;
  now = (RESET + 1) * 1000;
  await github.queuedJobs("deanjstone/a-app");
  assert.ok(requests.length > sent);
});

// --- cheaper polls: the unfiltered listing is a safety net, not a per-poll read -----

function cadenceWorld(clock: { now: number }, unfilteredMs: number) {
  const replies = {
    [RUNS_QUEUED]: { status: 200, etag: '"q"', json: { workflow_runs: [] } },
    [RUNS_ACTIVE]: { status: 200, etag: '"a"', json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, etag: '"p"', json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, etag: '"r"', json: { workflow_runs: [run(7, "queued")] } },
    [JOBS_7]: { status: 200, etag: '"j"', json: { jobs: [queuedJob(70)] } },
  } satisfies Record<string, Reply>;
  const { fetchImpl, requests } = fakeGitHub(
    Object.fromEntries(Object.entries(replies).map(([key, reply]) => [key, () => ({ ...reply })])),
  );
  // A 304 for anything already sent, so a repeat is cheap and the test counts requests, not bytes.
  const seen = new Set<string>();
  const conditional: typeof fetch = async (input, init) => {
    const key = `${init?.method ?? "GET"} ${String(input).replace("https://api.github.test", "")}`;
    const headers = (init?.headers ?? {}) as Record<string, string>;
    if (seen.has(key) && headers["if-none-match"] !== undefined) {
      requests.push({ method: init?.method ?? "GET", url: String(input), headers, body: undefined });
      return new Response(null, { status: 304 });
    }
    seen.add(key);
    return fetchImpl(input, init);
  };
  const github = new GitHubClient({
    token: "t",
    fetch: conditional,
    baseUrl: "https://api.github.test",
    now: () => clock.now,
    revalidateMs: 300_000,
    unfilteredMs,
  });
  return { github, requests };
}

const unfilteredReads = (requests: Recorded[]) => requests.filter((request) => request.url.endsWith("/actions/runs?per_page=100")).length;

test("the unfiltered listing is read on the first poll and then only once per cadence", async () => {
  const clock = { now: 0 };
  const { github, requests } = cadenceWorld(clock, 300_000);
  await github.queuedJobs("deanjstone/a-app");
  assert.equal(unfilteredReads(requests), 1);
  for (let poll = 1; poll <= 10; poll += 1) {
    clock.now = poll * 15_000;
    await github.queuedJobs("deanjstone/a-app");
  }
  assert.equal(unfilteredReads(requests), 1, "ten polls inside the cadence read it no more");
  clock.now = 300_000;
  await github.queuedJobs("deanjstone/a-app");
  assert.equal(unfilteredReads(requests), 2);
});

test("a run only the unfiltered listing showed stays served between its reads", async () => {
  const clock = { now: 0 };
  const { github } = cadenceWorld(clock, 300_000);
  assert.deepEqual((await github.queuedJobs("deanjstone/a-app")).map((job) => job.jobId), [70]);
  clock.now = 60_000;
  assert.deepEqual((await github.queuedJobs("deanjstone/a-app")).map((job) => job.jobId), [70]);
});

test("the cadence is kept per repo", async () => {
  const clock = { now: 0 };
  const replies: Record<string, Reply> = {};
  const fetchImpl: typeof fetch = async (input) => {
    const url = String(input);
    replies[url] = { status: 200 };
    return new Response(JSON.stringify(url.includes("/jobs") ? { jobs: [] } : { workflow_runs: [] }), { status: 200 });
  };
  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => clock.now, unfilteredMs: 300_000 });
  await github.queuedJobs("deanjstone/a");
  clock.now = 100_000;
  await github.queuedJobs("deanjstone/b");
  assert.ok(Object.keys(replies).some((url) => url.includes("/deanjstone/b/actions/runs?per_page=100")), "repo b is read on its own first poll");
});

// --- a token that can change: a GitHub App's, with the PAT as fallback -----------

test("a token source is asked for before every request", async () => {
  const sent: string[] = [];
  const fetchImpl: typeof fetch = async (_input, init) => {
    sent.push(((init?.headers ?? {}) as Record<string, string>)["authorization"] ?? "");
    return new Response(JSON.stringify({ private: true }), { status: 200 });
  };
  let n = 0;
  const github = new GitHubClient({ token: async () => ({ token: `ghs_${(n += 1)}`, bucket: "app" }), fetch: fetchImpl, baseUrl: "https://api.github.test" });
  await github.isPrivate("deanjstone/a-app");
  await github.isPrivate("deanjstone/a-app");
  assert.deepEqual(sent, ["Bearer ghs_1", "Bearer ghs_2"]);
});

test("a change of token bucket drops the old reading: the two tokens have separate limits", async () => {
  let bucket = "app";
  const fetchImpl: typeof fetch = async () =>
    new Response(JSON.stringify({ private: true }), { status: 200, headers: bucket === "app" ? budgetHeaders(300) : budgetHeaders(4000) });
  const github = new GitHubClient({ token: async () => ({ token: "t", bucket }), fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => NOW_IN_WINDOW });
  await github.isPrivate("deanjstone/a-app");
  assert.equal(github.rateStatus()?.state, "reserve");
  bucket = "pat";
  // Nothing is sent from the reserve of the other bucket: the reading is dropped before the request is judged.
  await github.isPrivate("deanjstone/a-app");
  assert.equal(github.rateStatus()?.state, "ok");
});

// --- the deploy lane: a reserve-exempt, deploy-only poll ------------------------

const DEPLOY_BRANCH_QUEUED = "GET /repos/deanjstone/a-app/actions/runs?status=queued&branch=deploy&per_page=20";
const DEPLOY_BRANCH_PENDING = "GET /repos/deanjstone/a-app/actions/runs?status=pending&branch=deploy&per_page=20";
const DISPATCH_QUEUED = "GET /repos/deanjstone/a-app/actions/runs?status=queued&event=workflow_dispatch&per_page=20";
const deployRun = (id: number) => ({ ...run(id), head_branch: "deploy", name: "Deploy" });

/** A client already in the reserve with `remaining` calls left, whose replies include the deploy listings. */
async function laneClient(remaining: number, extra: Record<string, Reply | (() => Reply)> = {}, now: () => number = () => NOW_IN_WINDOW) {
  const headers = budgetHeaders(remaining);
  const { fetchImpl, requests } = fakeGitHub({
    "GET /repos/deanjstone/a-app": { status: 200, headers, json: { private: true } },
    [DEPLOY_BRANCH_QUEUED]: { status: 200, etag: '"dq"', headers, json: { workflow_runs: [deployRun(7)] } },
    [DEPLOY_BRANCH_PENDING]: { status: 200, etag: '"dp"', headers, json: { workflow_runs: [] } },
    [DISPATCH_QUEUED]: { status: 200, etag: '"dd"', headers, json: { workflow_runs: [] } },
    [JOBS_7]: { status: 200, etag: '"j"', headers, json: { jobs: [queuedJob(70)] } },
    ...extra,
  });
  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now });
  await github.isPrivate("deanjstone/a-app");
  return { github, requests };
}

test("in the reserve the deploy lane still polls: deploy runs only, and their jobs", async () => {
  const { github, requests } = await laneClient(400);
  assert.equal(github.rateStatus()?.state, "reserve");
  assert.equal(github.rateStatus()?.laneOpen, true);
  const jobs = await github.queuedDeployJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => [job.jobId, job.headBranch, job.event]), [[70, "deploy", "push"]]);
  assert.deepEqual(
    requests.slice(1).map((request) => `${request.method} ${request.url.replace("https://api.github.test", "")}`),
    [DEPLOY_BRANCH_QUEUED, DEPLOY_BRANCH_PENDING, DISPATCH_QUEUED, JOBS_7],
  );
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), /reserve/);
});

test("the lane stops at its floor: under it nothing is sent, deploy polls included", async () => {
  const { github, requests } = await laneClient(100);
  assert.equal(github.rateStatus()?.state, "reserve");
  assert.equal(github.rateStatus()?.laneOpen, false);
  const sent = requests.length;
  await assert.rejects(github.queuedDeployJobs("deanjstone/a-app"), /not sent: rate limit reserve: 100 of 5000 left/);
  assert.equal(requests.length, sent);
});

test("the floor is a setting", async () => {
  const { fetchImpl } = fakeGitHub({ "GET /repos/deanjstone/a-app": { status: 200, headers: budgetHeaders(150), json: { private: true } } });
  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => NOW_IN_WINDOW, deployFloorCalls: 200 });
  await github.isPrivate("deanjstone/a-app");
  assert.equal(github.rateStatus()?.laneOpen, false);
});

test("a lane read revalidates with the old ETag however old it is, so a 304 stays free for the whole reserve", async () => {
  let now = NOW_IN_WINDOW;
  let phase: "first" | "second" = "first";
  const headers = budgetHeaders(400);
  const listing = (etag: string, runs: unknown[]) => (): Reply =>
    phase === "first" ? { status: 200, etag, headers, json: { workflow_runs: runs } } : { status: 304, headers };
  const { github, requests } = await laneClient(
    400,
    {
      [DEPLOY_BRANCH_QUEUED]: listing('"dq"', [deployRun(7)]),
      [DEPLOY_BRANCH_PENDING]: listing('"dp"', []),
      [DISPATCH_QUEUED]: listing('"dd"', []),
      [JOBS_7]: () => (phase === "first" ? { status: 200, etag: '"j"', headers, json: { jobs: [queuedJob(70)] } } : { status: 304, headers }),
    },
    () => now,
  );
  assert.equal((await github.queuedDeployJobs("deanjstone/a-app")).length, 1);
  phase = "second";
  now += 900_000;
  const sent = requests.length;
  assert.equal((await github.queuedDeployJobs("deanjstone/a-app")).length, 1, "the cached answer is served on the 304");
  assert.equal(requests.length - sent, 4);
  assert.ok(requests.slice(sent).every((request) => request.headers["if-none-match"] !== undefined));
});

test("in the reserve the lane can read a public repo's whole queue and its visibility, and no more", async () => {
  const headers = budgetHeaders(400);
  const { fetchImpl, requests } = fakeGitHub({
    "GET /repos/deanjstone/a-app": { status: 200, headers, json: { private: false } },
    [RUNS_QUEUED]: { status: 200, headers, json: { workflow_runs: [] } },
    [RUNS_ACTIVE]: { status: 200, headers, json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, headers, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, headers, json: { workflow_runs: [] } },
  });
  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => NOW_IN_WINDOW });
  await github.isPrivate("deanjstone/a-app");
  assert.equal(await github.isPrivate("deanjstone/a-app", { lane: true }), false);
  assert.deepEqual(await github.queuedJobs("deanjstone/a-app", { lane: true }), []);
  assert.equal(requests.length, 6);
  await assert.rejects(github.isPrivate("deanjstone/a-app"), /reserve/);
});

// --- a refused token says nothing about the token's limit ----------------------

/** What GitHub sends with a 401: the unauthenticated bucket, 60 an hour, whatever token was offered. */
const unauthenticatedHeaders = budgetHeaders(59, 60);

test("a 401's rate headers are the unauthenticated bucket's, not the token's: they put it nowhere near the reserve", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 401, headers: unauthenticatedHeaders, json: { message: "Bad credentials" } },
  });
  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => NOW_IN_WINDOW });
  await assert.rejects(github.queuedJobs("deanjstone/a-app"), /HTTP 401/);
  assert.equal(github.rateStatus(), undefined);
});

test("a 401 does not spoil the token's own reading, and the next poll is still sent", async () => {
  let refused = false;
  const { fetchImpl, requests } = fakeGitHub({
    "GET /repos/deanjstone/a-app": () =>
      refused ? { status: 401, headers: unauthenticatedHeaders, json: {} } : { status: 200, headers: budgetHeaders(4000), json: { private: true } },
  });
  const github = new GitHubClient({ token: "t", fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => NOW_IN_WINDOW });
  await github.isPrivate("deanjstone/a-app");
  refused = true;
  await assert.rejects(github.isPrivate("deanjstone/a-app"), /HTTP 401/);
  assert.deepEqual(github.rateStatus(), { state: "ok", laneOpen: true, remaining: 4000, limit: 5000, resetAtMs: RESET * 1000, billed: 2 });
  await assert.rejects(github.isPrivate("deanjstone/a-app"), /HTTP 401/);
  assert.equal(requests.length, 3, "the refused token is still tried again, not held back for an hour");
});

test("a queued job whose labels differ only in letter case from the runner's is listed", async () => {
  const { fetchImpl } = fakeGitHub({
    [RUNS_QUEUED]: { status: 200, etag: '"q1"', json: { workflow_runs: [run(7)] } },
    [RUNS_ACTIVE]: { status: 200, etag: '"a1"', json: { workflow_runs: [] } },
    [RUNS_PENDING]: { status: 200, json: { workflow_runs: [] } },
    [RUNS_RECENT]: { status: 200, etag: '"r1"', json: { workflow_runs: [] } },
    [JOBS_7]: {
      status: 200,
      etag: '"j1"',
      json: {
        jobs: [
          { id: 72, status: "queued", labels: ["ubuntu-latest"], created_at: "2026-11-03T10:00:05Z" },
          { id: 73, status: "queued", labels: ["Self-Hosted"], created_at: "2026-11-03T10:00:05Z" },
          { id: 74, status: "queued", labels: ["self-hosted", "Linux"], created_at: "2026-11-03T10:00:05Z" },
          { id: 75, status: "queued", labels: ["Self-Hosted", "Homelab", "Gpu"], created_at: "2026-11-03T10:00:05Z" },
        ],
      },
    },
  });
  const jobs = await client(fetchImpl).queuedJobs("deanjstone/a-app");
  assert.deepEqual(jobs.map((job) => job.jobId), [73, 74]);
});
