import assert from "node:assert/strict";
import { test } from "node:test";
import { HeldBackError } from "../src/github.ts";
import { pollEnrolled } from "../src/poll-only.ts";
import type { QueuedJob } from "../src/rank.ts";

const job = (repo: string, jobId: number): QueuedJob => ({
  repo,
  runId: jobId,
  jobId,
  event: "push",
  headBranch: "main",
  defaultBranch: "main",
  createdAt: "2026-11-18T00:00:00Z",
});

const fakeGitHub = (privateRepos: Record<string, boolean>, jobs: Record<string, QueuedJob[]>, polled: string[]) => ({
  isPrivate: async (repo: string) => privateRepos[repo] ?? true,
  queuedJobs: async (repo: string) => {
    polled.push(repo);
    return jobs[repo] ?? [];
  },
});

test("a public enrolled repo is noted as deploy-only, and the repos after it are still listed", async () => {
  const polled: string[] = [];
  const notes: string[] = [];
  const queued = await pollEnrolled({
    repos: ["deanjstone/w-app", "deanjstone/a-app", "deanjstone/l-app"],
    github: fakeGitHub({ "deanjstone/w-app": false }, { "deanjstone/a-app": [job("deanjstone/a-app", 1)], "deanjstone/l-app": [job("deanjstone/l-app", 2)] }, polled),
    note: (line) => notes.push(line),
  });
  assert.deepEqual(polled, ["deanjstone/w-app", "deanjstone/a-app", "deanjstone/l-app"]);
  assert.deepEqual(queued.map((entry) => entry.jobId), [1, 2]);
  assert.deepEqual(notes, ["deanjstone/w-app: public: deploy-only"]);
});

test("a public repo's deploy job is listed", async () => {
  const deploy: QueuedJob = { ...job("deanjstone/o-app", 5), event: "push", headBranch: "deploy", headRepo: "deanjstone/o-app", labels: ["self-hosted", "homelab", "deploy"] };
  const queued = await pollEnrolled({
    repos: ["deanjstone/o-app"],
    github: fakeGitHub({ "deanjstone/o-app": false }, { "deanjstone/o-app": [deploy] }, []),
    note: () => {},
  });
  assert.deepEqual(queued, [deploy]);
});

test("a public repo with a job the dispatcher would refuse lists nothing of it and says why", async () => {
  const notes: string[] = [];
  const queued = await pollEnrolled({
    repos: ["deanjstone/o-app", "deanjstone/a-app"],
    github: fakeGitHub({ "deanjstone/o-app": false }, { "deanjstone/o-app": [{ ...job("deanjstone/o-app", 5), event: "pull_request" }], "deanjstone/a-app": [job("deanjstone/a-app", 1)] }, []),
    note: (line) => notes.push(line),
  });
  assert.deepEqual(queued.map((entry) => entry.jobId), [1]);
  assert.equal(notes[0], "deanjstone/o-app: public: deploy-only");
  assert.match(notes[1] ?? "", /^warning: deanjstone\/o-app is public and not served: job 5 /);
});

test("a private repo's queue is listed with no note", async () => {
  const notes: string[] = [];
  const queued = await pollEnrolled({
    repos: ["deanjstone/a-app"],
    github: fakeGitHub({}, { "deanjstone/a-app": [job("deanjstone/a-app", 7)] }, []),
    note: (line) => notes.push(line),
  });
  assert.equal(queued.length, 1);
  assert.deepEqual(notes, []);
});

test("a repo whose token is rejected still fails the preflight, naming the repo", async () => {
  await assert.rejects(
    pollEnrolled({
      repos: ["deanjstone/a-app"],
      github: { isPrivate: async () => { throw new Error("GET /repos/deanjstone/a-app failed: HTTP 401"); }, queuedJobs: async () => [] },
      note: () => {},
    }),
    /HTTP 401/,
  );
});

test("a poll held back by the rate-limit reserve passes the preflight, noted with the reset time, and the repos after it are still checked", async () => {
  const notes: string[] = [];
  const held = new HeldBackError("GET /repos/deanjstone/tool/actions/runs?status=queued&per_page=100 not sent: rate limit reserve: 121 of 5000 left, kept for the account's other clients until 2026-11-24T03:40:03.000Z");
  const wrapped = new Error(`${held.message} (token: HOMELAB_JIT_DISPATCHER_TOKEN)`, { cause: held });
  const queued = await pollEnrolled({
    repos: ["deanjstone/tool", "deanjstone/a-app"],
    github: {
      isPrivate: async () => true,
      queuedJobs: async (repo) => {
        if (repo === "deanjstone/tool") throw wrapped;
        return [job(repo, 3)];
      },
    },
    note: (line) => notes.push(line),
  });
  assert.deepEqual(queued.map((entry) => entry.jobId), [3]);
  assert.equal(notes.length, 1);
  assert.match(notes[0] ?? "", /^warning: deanjstone\/tool: poll held back by the rate-limit reserve, not a failure: .*until 2026-11-24T03:40:03\.000Z/);
  assert.doesNotMatch(notes[0] ?? "", /secret/i);
});

test("a held-back repo-visibility read passes the preflight too", async () => {
  const notes: string[] = [];
  const queued = await pollEnrolled({
    repos: ["deanjstone/tool"],
    github: { isPrivate: async () => { throw new HeldBackError("GET /repos/deanjstone/tool not sent: rate limit reserve: 100 of 5000 left"); }, queuedJobs: async () => [] },
    note: (line) => notes.push(line),
  });
  assert.deepEqual(queued, []);
  assert.match(notes[0] ?? "", /held back by the rate-limit reserve/);
});
