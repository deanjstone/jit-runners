import assert from "node:assert/strict";
import { test } from "node:test";
import { publicQueue, publicRefusal } from "../src/public-repo.ts";
import type { QueuedJob } from "../src/rank.ts";

const deployJob = (overrides: Partial<QueuedJob> = {}): QueuedJob => ({
  repo: "deanjstone/o-app",
  runId: 10,
  jobId: 11,
  event: "push",
  headBranch: "deploy",
  defaultBranch: "main",
  headRepo: "deanjstone/o-app",
  labels: ["self-hosted", "homelab", "deploy"],
  createdAt: "2026-11-18T00:00:00Z",
  ...overrides,
});

test("a push to deploy that asks for the deploy label, from the repo itself, is served", () => {
  assert.equal(publicRefusal(deployJob()), undefined);
});

test("workflow_dispatch and schedule runs of the repo itself are served", () => {
  assert.equal(publicRefusal(deployJob({ event: "workflow_dispatch", headBranch: "main" })), undefined);
  assert.equal(publicRefusal(deployJob({ event: "schedule", headBranch: "main" })), undefined);
});

test("the repo name is compared without regard to case", () => {
  assert.equal(publicRefusal(deployJob({ headRepo: "DeanjStone/o-app" })), undefined);
});

test("pull_request, pull_request_target and a push to any other branch are refused", () => {
  for (const event of ["pull_request", "pull_request_target"]) {
    assert.match(publicRefusal(deployJob({ event })) ?? "", /pull_request/);
  }
  assert.match(publicRefusal(deployJob({ headBranch: "main" })) ?? "", /push to main/);
  assert.match(publicRefusal(deployJob({ event: "workflow_run" })) ?? "", /workflow_run/);
});

test("a fork's run is refused whatever its event, and a run that names no head repository is refused", () => {
  assert.match(publicRefusal(deployJob({ headRepo: "someone/argus" })) ?? "", /someone\/argus/);
  assert.match(publicRefusal(deployJob({ headRepo: undefined })) ?? "", /head repository/);
});

test("a job that does not ask for the deploy label is refused", () => {
  assert.match(publicRefusal(deployJob({ labels: ["self-hosted", "homelab"] })) ?? "", /deploy label/);
  assert.match(publicRefusal(deployJob({ labels: undefined })) ?? "", /deploy label/);
});

test("a public repo's queue is served whole only when every job in it passes", () => {
  const good = deployJob({ jobId: 1 });
  assert.deepEqual(publicQueue([good, deployJob({ jobId: 2, event: "workflow_dispatch" })]), { jobs: [good, deployJob({ jobId: 2, event: "workflow_dispatch" })] });
  assert.deepEqual(publicQueue([]), { jobs: [] });
});

test("one job that fails holds the whole queue, and the reason names it: a runner minted for the good job could take it", () => {
  const held = publicQueue([deployJob({ jobId: 1 }), deployJob({ jobId: 2, runId: 20, event: "pull_request", headBranch: "feat/x", labels: ["self-hosted", "homelab"] })]);
  assert.ok("held" in held);
  assert.match(held.held, /job 2/);
  assert.match(held.held, /run 20/);
  assert.match(held.held, /pull_request on feat\/x/);
});

test("a queued job that asks only for self-hosted holds a public repo's queue (#615)", () => {
  const held = publicQueue([deployJob({ labels: ["self-hosted"], event: "pull_request", headBranch: "feat/x" })]);
  assert.ok("held" in held);
});

test("a deploy label in another letter case still counts as the deploy label", () => {
  assert.equal(publicRefusal(deployJob({ labels: ["Self-Hosted", "Homelab", "Deploy"] })), undefined);
});

test("a public job asking for self-hosted in another letter case, without deploy, is refused", () => {
  assert.equal(publicRefusal(deployJob({ labels: ["Self-Hosted", "Homelab"] })), "it does not ask for the deploy label");
});
