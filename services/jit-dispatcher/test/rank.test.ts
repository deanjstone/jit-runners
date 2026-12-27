import assert from "node:assert/strict";
import { test } from "node:test";
import { classifyJob, DEPLOY_LABEL, hasLabel, RELEASE_TEST_LABEL, rankJobs, runnerLabelsFor, type QueuedJob, type RankContext } from "../src/rank.ts";

const MIN = 60_000;
const NOW = Date.parse("2026-11-06T05:00:00Z");

const job = (overrides: Partial<QueuedJob>): QueuedJob => ({
  repo: "deanjstone/a-app",
  runId: 1,
  jobId: 1,
  event: "pull_request",
  headBranch: "feat/x",
  defaultBranch: "main",
  createdAt: "2026-11-06T04:59:00Z",
  ...overrides,
});

/** A job queued `minutes` before NOW. */
const queuedFor = (minutes: number, overrides: Partial<QueuedJob>): QueuedJob =>
  job({ createdAt: new Date(NOW - minutes * MIN).toISOString(), ...overrides });

const context = (overrides: Partial<RankContext> = {}): RankContext => ({
  now: NOW,
  trunkRepos: new Set<string>(),
  mainAgedMs: 30 * MIN,
  deployAgedMs: 60 * MIN,
  ...overrides,
});

const ids = (jobs: readonly QueuedJob[]): number[] => jobs.map((entry) => entry.jobId);

const push = (branch: string, overrides: Partial<QueuedJob> = {}): Partial<QueuedJob> => ({ event: "push", headBranch: branch, ...overrides });

test("a pull request goes before a main push, which goes before a deploy push", () => {
  const pr = queuedFor(1, { jobId: 1 });
  const main = queuedFor(8, push("main", { jobId: 2 }));
  const deploy = queuedFor(9, push("deploy", { jobId: 3 }));
  assert.deepEqual(ids(rankJobs([deploy, main, pr], context())), [1, 2, 3]);
});

test("a deploy burst does not hold back a later PR check (config PR 1170 waited 50+ minutes behind one)", () => {
  const burst = Array.from({ length: 10 }, (_, index) =>
    queuedFor(12 - index * 0.5, push("deploy", { repo: "deanjstone/argus", jobId: 100 + index })),
  );
  const prCheck = queuedFor(3, { repo: "deanjstone/t-app", jobId: 7 });
  const ranked = rankJobs([...burst, prCheck], context());
  assert.equal(ranked[0]?.jobId, 7);
  assert.deepEqual(ids(ranked.slice(1)), burst.map((entry) => entry.jobId));
});

test("class order holds across repos: another repo's PR beats this repo's older main push", () => {
  const oldMain = queuedFor(20, push("main", { repo: "deanjstone/argus", jobId: 1 }));
  const newPr = queuedFor(1, { repo: "deanjstone/l-app", jobId: 2 });
  assert.equal(rankJobs([oldMain, newPr], context())[0]?.repo, "deanjstone/l-app");
});

test("within a class the oldest job goes first", () => {
  const later = queuedFor(2, { jobId: 1 });
  const earlier = queuedFor(9, { jobId: 2 });
  assert.deepEqual(ids(rankJobs([later, earlier], context())), [2, 1]);
});

test("a push to main in a trunk repo ranks with pull requests, ahead of other repos' main pushes", () => {
  const trunk = context({ trunkRepos: new Set(["deanjstone/n-app"]) });
  const otherMain = queuedFor(10, push("main", { repo: "deanjstone/argus", jobId: 1 }));
  const trunkPush = queuedFor(1, push("main", { repo: "deanjstone/n-app", jobId: 2 }));
  const pr = queuedFor(5, { jobId: 3 });
  // FIFO inside the shared class: the PR (5 min) before the trunk push (1 min), both before the other main push.
  assert.deepEqual(ids(rankJobs([otherMain, trunkPush, pr], trunk)), [3, 2, 1]);
});

test("an older trunk push goes ahead of a newer PR: the two share a class and queue FIFO", () => {
  const trunk = context({ trunkRepos: new Set(["deanjstone/n-app"]) });
  const trunkPush = queuedFor(6, push("main", { repo: "deanjstone/n-app", jobId: 1 }));
  const pr = queuedFor(2, { jobId: 2 });
  assert.deepEqual(ids(rankJobs([pr, trunkPush], trunk)), [1, 2]);
});

test("the trunk list is matched case-insensitively and only for pushes to the default branch", () => {
  const trunk = context({ trunkRepos: new Set(["deanjstone/n-app"]) });
  assert.equal(classifyJob(queuedFor(1, push("main", { repo: "DeanJStone/n-app" })), trunk).class, "trunk");
  assert.equal(classifyJob(queuedFor(1, push("deploy", { repo: "deanjstone/n-app" })), trunk).class, "deploy");
  assert.equal(classifyJob(queuedFor(1, push("feat/x", { repo: "deanjstone/n-app" })), trunk).class, "pr");
  assert.equal(classifyJob(queuedFor(1, push("main", { repo: "deanjstone/argus" })), trunk).class, "main");
});

test("a repo outside the trunk list gets no trunk class", () => {
  assert.equal(classifyJob(queuedFor(1, push("main", { repo: "deanjstone/n-app" })), context()).class, "main");
});

test("workflow_dispatch is a deploy-class job on any branch (the hub rollback card dispatches a prior tag)", () => {
  assert.equal(classifyJob(queuedFor(1, { event: "workflow_dispatch", headBranch: "main" }), context()).class, "deploy");
  assert.equal(classifyJob(queuedFor(1, { event: "workflow_dispatch", headBranch: "v1.13.1" }), context()).class, "deploy");
});

test("a push to a feature branch is a check: it ranks with pull requests", () => {
  assert.equal(classifyJob(queuedFor(1, push("feat/x")), context()).class, "pr");
});

test("a pull_request event never counts as main or deploy, even when the head branch is named main or deploy", () => {
  assert.equal(classifyJob(queuedFor(1, { event: "pull_request", headBranch: "main" }), context()).class, "pr");
  assert.equal(classifyJob(queuedFor(1, { event: "pull_request_target", headBranch: "deploy" }), context()).class, "pr");
});

test("the default branch is read per repo: master counts as main", () => {
  const master = queuedFor(1, push("master", { jobId: 1, defaultBranch: "master" }));
  const pr = queuedFor(9, { jobId: 2 });
  assert.equal(classifyJob(master, context()).class, "main");
  assert.deepEqual(ids(rankJobs([master, pr], context())), [2, 1]);
});

test("a main push queued 30 minutes moves ahead of newer pull requests", () => {
  const aged = queuedFor(31, push("main", { repo: "deanjstone/argus", jobId: 1 }));
  const fresh = queuedFor(2, { jobId: 2 });
  const ranked = rankJobs([fresh, aged], context());
  assert.deepEqual(ids(ranked), [1, 2]);
  assert.deepEqual(classifyJob(aged, context()), { class: "main", aged: true, releaseLast: false });
});

test("a main push queued under 30 minutes still waits behind pull requests", () => {
  const young = queuedFor(29, push("main", { repo: "deanjstone/argus", jobId: 1 }));
  const fresh = queuedFor(2, { jobId: 2 });
  assert.deepEqual(ids(rankJobs([young, fresh], context())), [2, 1]);
  assert.equal(classifyJob(young, context()).aged, false);
});

test("the main threshold is inclusive: exactly 30 minutes counts as aged", () => {
  assert.equal(classifyJob(queuedFor(30, push("main")), context()).aged, true);
});

test("a deploy job queued 60 minutes moves ahead of newer pull requests and main pushes", () => {
  const aged = queuedFor(61, push("deploy", { repo: "deanjstone/argus", jobId: 1 }));
  const main = queuedFor(5, push("main", { jobId: 2 }));
  const pr = queuedFor(2, { jobId: 3 });
  assert.deepEqual(ids(rankJobs([pr, main, aged], context())), [1, 3, 2]);
  assert.deepEqual(classifyJob(aged, context()), { class: "deploy", aged: true, releaseLast: false });
});

test("a deploy job queued 45 minutes is not aged: the deploy threshold is 60, not the main one", () => {
  const deploy = queuedFor(45, push("deploy", { jobId: 1 }));
  const pr = queuedFor(1, { jobId: 2 });
  assert.deepEqual(ids(rankJobs([deploy, pr], context())), [2, 1]);
  assert.equal(classifyJob(deploy, context()).aged, false);
});

test("an aged job joins the first class and queues FIFO there: an older PR is not jumped by a younger aged deploy, and the aged ones go ahead of the fresh PR", () => {
  const oldPr = queuedFor(70, { jobId: 1 });
  const agedDeploy = queuedFor(65, push("deploy", { jobId: 2 }));
  const agedMain = queuedFor(40, push("main", { jobId: 3 }));
  const freshPr = queuedFor(1, { jobId: 4 });
  assert.deepEqual(ids(rankJobs([freshPr, agedMain, agedDeploy, oldPr], context())), [1, 2, 3, 4]);
});

test("thresholds come from the context", () => {
  const short = context({ mainAgedMs: 5 * MIN, deployAgedMs: 10 * MIN });
  assert.equal(classifyJob(queuedFor(6, push("main")), short).aged, true);
  assert.equal(classifyJob(queuedFor(11, push("deploy")), short).aged, true);
  assert.equal(classifyJob(queuedFor(9, push("deploy")), short).aged, false);
});

test("a pull request is never aged: it is already in the first class", () => {
  assert.deepEqual(classifyJob(queuedFor(500, {}), context()), { class: "pr", aged: false, releaseLast: false });
});

test("an unreadable createdAt is never aged and sorts last in its class", () => {
  const broken = job({ jobId: 1, createdAt: "not-a-date", ...push("main") });
  assert.equal(classifyJob(broken, context()).aged, false);
  const pr = queuedFor(1, { jobId: 2 });
  assert.deepEqual(ids(rankJobs([broken, pr], context())), [2, 1]);
});

test("does not reorder its input", () => {
  const input = [queuedFor(1, { jobId: 1 }), queuedFor(1, push("main", { jobId: 2 }))];
  rankJobs(input, context());
  assert.deepEqual(ids(input), [1, 2]);
});

test("equal age and class fall back to repo then job id, so the order is stable", () => {
  const a = queuedFor(3, { repo: "deanjstone/b", jobId: 5 });
  const b = queuedFor(3, { repo: "deanjstone/a", jobId: 9 });
  const c = queuedFor(3, { repo: "deanjstone/a", jobId: 7 });
  assert.deepEqual(ids(rankJobs([a, b, c], context())), [7, 9, 5]);
});

const release = (overrides: Partial<QueuedJob> = {}): Partial<QueuedJob> => push("deploy", { workflowName: "Release", ...overrides });
const deployJob = (overrides: Partial<QueuedJob> = {}): Partial<QueuedJob> => push("deploy", { workflowName: "Deploy", ...overrides });

test("the Release test queued before a deploy job of the same promotion goes after it", () => {
  const test = queuedFor(1, release({ jobId: 1 }));
  const deploy = queuedFor(0.9, deployJob({ jobId: 2 }));
  assert.deepEqual(ids(rankJobs([test, deploy], context())), [2, 1]);
  assert.equal(classifyJob(test, context()).releaseLast, true);
  assert.equal(classifyJob(deploy, context()).releaseLast, false);
});

test("a Release test goes after every deploy job, in any repo, and after pull requests and main pushes", () => {
  const test = queuedFor(20, release({ repo: "deanjstone/t-app", jobId: 1 }));
  const otherDeploy = queuedFor(2, deployJob({ repo: "deanjstone-hl/hub", jobId: 2 }));
  const main = queuedFor(3, push("main", { jobId: 3 }));
  const pr = queuedFor(1, { jobId: 4 });
  assert.deepEqual(ids(rankJobs([test, otherDeploy, main, pr], context())), [4, 3, 2, 1]);
});

test("Release tests queue FIFO among themselves", () => {
  const later = queuedFor(2, release({ jobId: 1 }));
  const earlier = queuedFor(9, release({ jobId: 2 }));
  assert.deepEqual(ids(rankJobs([later, earlier], context())), [2, 1]);
});

test("the starvation guard still applies: a Release test queued 60 minutes goes ahead of newer deploys and pull requests", () => {
  const starved = queuedFor(61, release({ jobId: 1 }));
  const deploy = queuedFor(1, deployJob({ jobId: 2 }));
  const pr = queuedFor(2, { jobId: 3 });
  assert.deepEqual(ids(rankJobs([deploy, pr, starved], context())), [1, 3, 2]);
  assert.deepEqual(classifyJob(starved, context()), { class: "deploy", aged: true, releaseLast: false });
});

test("a Release test queued 59 minutes still waits behind a fresh deploy job", () => {
  const test = queuedFor(59, release({ jobId: 1 }));
  const deploy = queuedFor(1, deployJob({ jobId: 2 }));
  assert.deepEqual(ids(rankJobs([test, deploy], context())), [2, 1]);
  assert.equal(classifyJob(test, context()).aged, false);
});

test("only the workflow named Release is ranked last: another deploy-class workflow, or one that merely contains the word, is not", () => {
  assert.equal(classifyJob(queuedFor(1, push("deploy", { workflowName: "Deploy" })), context()).releaseLast, false);
  assert.equal(classifyJob(queuedFor(1, push("deploy", { workflowName: "Release notes" })), context()).releaseLast, false);
  assert.equal(classifyJob(queuedFor(1, push("deploy")), context()).releaseLast, false);
});

test("a job that is not deploy-class keeps its class even when its workflow is named Release", () => {
  assert.deepEqual(classifyJob(queuedFor(1, { workflowName: "Release" }), context()), { class: "pr", aged: false, releaseLast: false });
  assert.equal(classifyJob(queuedFor(1, push("main", { workflowName: "Release" })), context()).releaseLast, false);
});

const HOMELAB_LABELS = ["self-hosted", "homelab"];
const asksDeploy = (overrides: Partial<QueuedJob> = {}): Partial<QueuedJob> => ({ labels: [...HOMELAB_LABELS, DEPLOY_LABEL], ...overrides });

test("the deploy label is the word `deploy`", () => {
  assert.equal(DEPLOY_LABEL, "deploy");
});

test("a job that asks for the deploy label is deploy-class, whatever event or branch it came from", () => {
  assert.equal(classifyJob(queuedFor(1, asksDeploy()), context()).class, "deploy");
  assert.equal(classifyJob(queuedFor(1, asksDeploy(push("main"))), context({ trunkRepos: new Set(["deanjstone/a-app"]) })).class, "deploy");
  assert.equal(classifyJob(queuedFor(1, { labels: HOMELAB_LABELS }), context()).class, "pr");
});

test("a deploy-labelled job ranks after a pull request and a main push, and its starvation guard applies", () => {
  const pr = queuedFor(1, { jobId: 1 });
  const main = queuedFor(8, push("main", { jobId: 2 }));
  const labelled = queuedFor(9, asksDeploy({ jobId: 3 }));
  assert.deepEqual(ids(rankJobs([labelled, main, pr], context())), [1, 2, 3]);
  const aged = queuedFor(61, asksDeploy({ jobId: 4 }));
  assert.equal(rankJobs([pr, aged], context())[0]?.jobId, 4);
});

test("a Release test that asks for the deploy label is still ranked after the deploy jobs", () => {
  const releaseJob = queuedFor(2, push("deploy", asksDeploy({ jobId: 1, workflowName: "Release" })));
  const deploy = queuedFor(1, push("deploy", asksDeploy({ jobId: 2, workflowName: "Deploy" })));
  assert.deepEqual(ids(rankJobs([releaseJob, deploy], context())), [2, 1]);
});

test("a runner for a deploy job that is not the Release test gets the deploy label", () => {
  assert.deepEqual(runnerLabelsFor(queuedFor(1, push("deploy", { workflowName: "Deploy" })), context()), [DEPLOY_LABEL]);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, { event: "workflow_dispatch", headBranch: "main", workflowName: "Deploy" }), context()), [DEPLOY_LABEL]);
});

test("a runner for the Release test, a CI job, a PR check or a main push never gets the deploy label", () => {
  assert.deepEqual(runnerLabelsFor(queuedFor(1, release()), context()), []);
  assert.deepEqual(runnerLabelsFor(queuedFor(70, release()), context()), []);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, { workflowName: "CI" }), context()), []);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, push("main", { workflowName: "CI" })), context()), []);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, push("main", { workflowName: "CI" })), context({ trunkRepos: new Set(["deanjstone/a-app"]) })), []);
});

test("a job that asks for the deploy label always gets a runner with it, even the Release test (or it would queue forever)", () => {
  assert.deepEqual(runnerLabelsFor(queuedFor(1, push("deploy", asksDeploy({ workflowName: "Release" }))), context()), [DEPLOY_LABEL]);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, asksDeploy({ workflowName: "CI" })), context()), [DEPLOY_LABEL]);
});

const asksReleaseTest = (overrides: Partial<QueuedJob> = {}): Partial<QueuedJob> => ({ labels: [...HOMELAB_LABELS, RELEASE_TEST_LABEL], ...overrides });

test("the release-test label is the word `release-test`", () => {
  assert.equal(RELEASE_TEST_LABEL, "release-test");
});

test("a job that asks for the release-test label gets a runner with it and never the deploy label, so a deploy runner cannot be handed the test", () => {
  const test = queuedFor(1, release(asksReleaseTest()));
  assert.deepEqual(runnerLabelsFor(test, context()), [RELEASE_TEST_LABEL]);
  assert.deepEqual(runnerLabelsFor(queuedFor(70, release(asksReleaseTest())), context()), [RELEASE_TEST_LABEL]);
});

test("a job that asks for the release-test label gets it whatever its workflow name (or it would queue for a runner nobody mints)", () => {
  assert.deepEqual(runnerLabelsFor(queuedFor(1, push("deploy", asksReleaseTest({ workflowName: "Deploy" }))), context()), [RELEASE_TEST_LABEL]);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, asksReleaseTest({ workflowName: "CI" })), context()), [RELEASE_TEST_LABEL]);
});

test("a job that asks for both labels gets both", () => {
  const both = queuedFor(1, push("deploy", { labels: [...HOMELAB_LABELS, DEPLOY_LABEL, RELEASE_TEST_LABEL] }));
  assert.deepEqual(runnerLabelsFor(both, context()), [DEPLOY_LABEL, RELEASE_TEST_LABEL]);
});

test("a deploy job and an ordinary job never get the release-test label", () => {
  assert.deepEqual(runnerLabelsFor(queuedFor(1, push("deploy", { workflowName: "Deploy" })), context()), [DEPLOY_LABEL]);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, push("deploy", asksDeploy({ workflowName: "Deploy" }))), context()), [DEPLOY_LABEL]);
  assert.deepEqual(runnerLabelsFor(queuedFor(1, { workflowName: "CI" }), context()), []);
});

test("a test that asks for the release-test label is ranked after the deploy jobs, even if its workflow name is not Release", () => {
  const test = queuedFor(2, push("deploy", asksReleaseTest({ jobId: 1, workflowName: "Something else" })));
  const deploy = queuedFor(1, push("deploy", asksDeploy({ jobId: 2, workflowName: "Deploy" })));
  assert.deepEqual(ids(rankJobs([test, deploy], context())), [2, 1]);
  assert.equal(classifyJob(test, context()).releaseLast, true);
});

test("a release-test job queued 60 minutes is aged like any Release job and goes ahead", () => {
  const starved = queuedFor(61, push("deploy", asksReleaseTest({ jobId: 1 })));
  assert.deepEqual(classifyJob(starved, context()), { class: "deploy", aged: true, releaseLast: false });
});

test("a label matches whatever its letter case, as GitHub matches labels", () => {
  assert.equal(hasLabel(["Self-Hosted", "Homelab"], "homelab"), true);
  assert.equal(hasLabel(["self-hosted", "DEPLOY"], DEPLOY_LABEL), true);
  assert.equal(hasLabel(["self-hosted", "homelab"], DEPLOY_LABEL), false);
  assert.equal(hasLabel(undefined, DEPLOY_LABEL), false);
});
