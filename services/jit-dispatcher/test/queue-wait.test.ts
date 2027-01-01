import assert from "node:assert/strict";
import { test } from "node:test";
import { CLASS_TARGET_MS, formatAlert, percentile, queueWaitReport, type FinishedJob } from "../src/queue-wait.ts";

const MIN = 60_000;
const T0 = Date.parse("2026-11-09T00:00:00Z");

let nextId = 1;
/** A finished job that waited `waitMin` for a runner and ran `runMin`. */
const finished = (waitMin: number, overrides: Partial<FinishedJob> = {}, runMin = 2): FinishedJob => {
  const id = nextId++;
  const createdAt = T0 + id * 1000;
  return {
    repo: "deanjstone/a-app",
    runId: id,
    jobId: id,
    event: "pull_request",
    headBranch: "feat/x",
    defaultBranch: "main",
    createdAt: new Date(createdAt).toISOString(),
    startedAt: new Date(createdAt + waitMin * MIN).toISOString(),
    completedAt: new Date(createdAt + (waitMin + runMin) * MIN).toISOString(),
    ...overrides,
  };
};

const push = (branch: string, overrides: Partial<FinishedJob> = {}): Partial<FinishedJob> => ({ event: "push", headBranch: branch, ...overrides });

const classReport = (jobs: FinishedJob[], cls: "pr" | "trunk" | "main" | "deploy", trunkRepos: string[] = []) => {
  const found = queueWaitReport(jobs, new Set(trunkRepos)).find((entry) => entry.class === cls);
  assert.ok(found);
  return found;
};

test("percentile interpolates linearly, as the ci-time-per-repo research does", () => {
  assert.equal(percentile([10], 0.9), 10);
  assert.equal(percentile([0, 10], 0.9), 9);
  assert.equal(percentile([1, 2, 3, 4, 5, 6, 7, 8, 9, 10], 0.9), 9.1);
  assert.equal(percentile([5, 1, 3], 0.5), 3);
});

test("percentile of nothing is undefined, not zero", () => {
  assert.equal(percentile([], 0.9), undefined);
});

test("the targets are the owner's: 15, 15, 30 and 60 minutes", () => {
  assert.deepEqual(CLASS_TARGET_MS, { pr: 15 * MIN, trunk: 15 * MIN, main: 30 * MIN, deploy: 60 * MIN });
});

test("a pull request job counts in the pr class", () => {
  const report = classReport([finished(3), finished(5)], "pr");
  assert.equal(report.jobs, 2);
});

test("a push to main in a trunk repo is the trunk class, 15 min", () => {
  const jobs = [finished(20, push("main", { repo: "deanjstone/t-app" }))];
  const report = classReport(jobs, "trunk", ["deanjstone/t-app"]);
  assert.equal(report.jobs, 1);
  assert.equal(report.targetMs, 15 * MIN);
  assert.equal(report.over, true);
  assert.equal(classReport(jobs, "main", ["deanjstone/t-app"]).jobs, 0);
});

test("the trunk list is matched case-insensitively", () => {
  const jobs = [finished(1, push("main", { repo: "DeanJStone/a-app" }))];
  assert.equal(classReport(jobs, "trunk", ["deanjstone/a-app"]).jobs, 1);
});

test("the same push in a repo that is not a trunk repo is the main class, 30 min", () => {
  const jobs = [finished(20, push("main", { repo: "deanjstone/l-app" }))];
  const report = classReport(jobs, "main", ["deanjstone/t-app"]);
  assert.equal(report.jobs, 1);
  assert.equal(report.targetMs, 30 * MIN);
  assert.equal(report.over, false);
});

test("the push a squash merge makes on main is classed by its branch, whatever the PR's branch was", () => {
  // The squash commit lands on main with the PR's branch gone: the run's head_branch is main.
  const squash = finished(4, push("main", { repo: "deanjstone/l-app" }));
  assert.equal(classReport([squash], "main").jobs, 1);
  assert.equal(classReport([squash], "pr").jobs, 0);
});

test("a push to deploy and a workflow_dispatch are the deploy class, 60 min", () => {
  const jobs = [finished(50, push("deploy")), finished(70, { event: "workflow_dispatch", headBranch: "main" })];
  const report = classReport(jobs, "deploy");
  assert.equal(report.jobs, 2);
  assert.equal(report.targetMs, 60 * MIN);
});

test("a push to a branch that is not main or deploy ranks as a pr, as the dispatcher ranks it", () => {
  assert.equal(classReport([finished(1, push("feat/y"))], "pr").jobs, 1);
});

test("p90 is read over a class's own jobs and compared with that class's target", () => {
  const waits = [1, 2, 3, 4, 5, 6, 7, 8, 9, 30];
  const jobs = waits.map((wait) => finished(wait));
  const report = classReport(jobs, "pr");
  assert.ok(report.p90Ms !== undefined);
  assert.equal(Math.round(report.p90Ms / MIN * 10) / 10, 11.1);
  assert.equal(report.over, false);
  const slower = classReport([...jobs, ...[40, 41, 42].map((wait) => finished(wait))], "pr");
  assert.equal(slower.over, true);
});

test("a p90 exactly on the target is not over it", () => {
  const report = classReport([finished(15), finished(15)], "pr");
  assert.equal(report.p90Ms, 15 * MIN);
  assert.equal(report.over, false);
});

test("a class with no jobs has no p90 and is not over", () => {
  const report = classReport([finished(1)], "deploy");
  assert.equal(report.jobs, 0);
  assert.equal(report.p90Ms, undefined);
  assert.equal(report.over, false);
});

test("a job that started before it was created (clock skew) counts as no wait", () => {
  const skewed = finished(0, {}, 1);
  skewed.startedAt = new Date(Date.parse(skewed.createdAt) - 5 * MIN).toISOString();
  assert.equal(classReport([skewed], "pr").p90Ms, 0);
});

test("a job with an unreadable timestamp is left out, not counted as zero", () => {
  const broken = finished(1);
  broken.startedAt = "";
  const report = classReport([broken, finished(10)], "pr");
  assert.equal(report.jobs, 1);
  assert.equal(report.p90Ms, 10 * MIN);
});

test("the top three repos are by job-minutes over the whole week, not only the missed class", () => {
  const jobs = [
    finished(1, { repo: "deanjstone/o-app" }, 100),
    finished(1, { repo: "deanjstone/o-app" }, 50),
    finished(1, { repo: "deanjstone/t-app" }, 120),
    finished(1, { repo: "deanjstone/example" }, 30),
    finished(1, { repo: "deanjstone/l-app" }, 10),
    finished(40, push("main", { repo: "deanjstone/a-app" }), 5),
  ];
  const report = classReport(jobs, "main");
  assert.deepEqual(report.topRepos, [
    { repo: "deanjstone/o-app", jobMinutes: 150 },
    { repo: "deanjstone/t-app", jobMinutes: 120 },
    { repo: "deanjstone/example", jobMinutes: 30 },
  ]);
});

test("every class is reported, in the owner's order", () => {
  assert.deepEqual(queueWaitReport([], new Set()).map((entry) => entry.class), ["pr", "trunk", "main", "deploy"]);
});

test("the alert names each missed class with its p90, target and job count, and the top repos", () => {
  const jobs = [
    ...[20, 22, 25].map((wait) => finished(wait, push("main", { repo: "deanjstone/t-app" }), 30)),
    finished(2, { repo: "deanjstone/o-app" }, 90),
  ];
  const reports = queueWaitReport(jobs, new Set(["deanjstone/t-app"]));
  const text = formatAlert(reports, { days: 7, failures: [] });
  assert.match(text, /^CI queue wait over target: trunk/);
  assert.match(text, /trunk.*p90 24\.\d min.*target 15 min.*3 jobs/s);
  assert.match(text, /deanjstone\/o-app: 90 job-min/);
  assert.match(text, /deanjstone\/t-app: 90 job-min/);
  assert.ok(!/\bpr\b.*p90/.test(text), "a class within target is not listed as a miss");
});

test("the alert says which repos could not be read, so a low p90 is not trusted", () => {
  const jobs = [finished(40, push("main"), 1)];
  const reports = queueWaitReport(jobs, new Set(["deanjstone/a-app"]));
  const text = formatAlert(reports, { days: 7, failures: [{ repo: "deanjstone/l-app", reason: "HTTP 502" }] });
  assert.match(text, /not read: deanjstone\/l-app \(HTTP 502\)/);
});
