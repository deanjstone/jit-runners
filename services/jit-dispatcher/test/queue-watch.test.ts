import assert from "node:assert/strict";
import { test } from "node:test";
import type { BoardMessage } from "../src/board-post.ts";
import type { JobHistorySource } from "../src/job-history.ts";
import { runQueueWatch } from "../src/queue-watch.ts";
import type { FinishedJob } from "../src/queue-wait.ts";

const MIN = 60_000;
const NOW = Date.parse("2026-11-09T00:00:00Z");

let nextId = 1;
const finished = (repo: string, event: string, branch: string, waitMin: number, runMin = 2): FinishedJob => {
  const id = nextId++;
  const createdAt = NOW - 3_600_000 + id * 1000;
  return {
    repo,
    runId: id,
    jobId: id,
    event,
    headBranch: branch,
    defaultBranch: "main",
    createdAt: new Date(createdAt).toISOString(),
    startedAt: new Date(createdAt + waitMin * MIN).toISOString(),
    completedAt: new Date(createdAt + (waitMin + runMin) * MIN).toISOString(),
  };
};

const harness = (byRepo: Record<string, FinishedJob[] | Error>, overrides: { dryRun?: boolean; post?: (message: BoardMessage) => Promise<void> } = {}) => {
  const posted: BoardMessage[] = [];
  const lines: string[] = [];
  const asked: number[] = [];
  const source: JobHistorySource = {
    finishedJobs: async (repo, sinceMs) => {
      asked.push(sinceMs);
      const answer = byRepo[repo];
      if (answer instanceof Error) throw answer;
      return answer ?? [];
    },
  };
  const run = () =>
    runQueueWatch({
      repos: Object.keys(byRepo),
      trunkRepos: async () => new Set(["deanjstone/a-app"]),
      source,
      post: overrides.post ?? (async (message) => void posted.push(message)),
      now: () => NOW,
      days: 7,
      dryRun: overrides.dryRun ?? false,
      log: (line) => void lines.push(line),
    });
  return { run, posted, lines, asked };
};

test("a class over its target posts one high-importance warning that names it, and the run is ok", async () => {
  const { run, posted } = harness({
    "deanjstone/a-app": [finished("deanjstone/a-app", "push", "main", 25), finished("deanjstone/a-app", "push", "main", 30)],
    "deanjstone/l-app": [finished("deanjstone/l-app", "pull_request", "feat/x", 3)],
  });
  const result = await run();
  assert.equal(result.ok, true);
  assert.equal(posted.length, 1);
  assert.equal(posted[0]?.kind, "warning");
  assert.equal(posted[0]?.importance, "high");
  assert.match(posted[0]?.body ?? "", /^CI queue wait over target: trunk/);
});

test("the window is the last seven days, counted back from now", async () => {
  const { run, asked } = harness({ "deanjstone/a-app": [] });
  await run();
  assert.deepEqual(asked, [NOW - 7 * 24 * 3_600_000]);
});

test("every class within target posts nothing and says each p90", async () => {
  const { run, posted, lines } = harness({ "deanjstone/l-app": [finished("deanjstone/l-app", "push", "main", 20), finished("deanjstone/l-app", "pull_request", "feat/x", 2)] });
  const result = await run();
  assert.equal(result.ok, true);
  assert.equal(posted.length, 0);
  assert.ok(lines.some((line) => /main.*p90 20 min.*target 30 min/.test(line)), lines.join("\n"));
  assert.ok(lines.some((line) => /deploy.*no jobs/.test(line)));
});

test("--dry-run prints the alert and posts nothing", async () => {
  const { run, posted, lines } = harness({ "deanjstone/a-app": [finished("deanjstone/a-app", "push", "main", 40)] }, { dryRun: true });
  await run();
  assert.equal(posted.length, 0);
  assert.ok(lines.some((line) => line.startsWith("[dry-run] would post")));
});

test("a repo that cannot be read fails the run, but the others are still checked and still alert", async () => {
  const { run, posted } = harness({
    "deanjstone/a-app": [finished("deanjstone/a-app", "push", "main", 40)],
    "deanjstone/l-app": new Error("HTTP 502"),
  });
  const result = await run();
  assert.equal(result.ok, false);
  assert.equal(posted.length, 1);
  assert.match(posted[0]?.body ?? "", /not read: deanjstone\/l-app \(HTTP 502\)/);
});

test("when no repo could be read the run fails and posts nothing: an empty week is not a pass", async () => {
  const { run, posted } = harness({ "deanjstone/a-app": new Error("HTTP 403") });
  const result = await run();
  assert.equal(result.ok, false);
  assert.equal(posted.length, 0);
});

test("a board that cannot be reached fails the run, so the alert is not lost silently", async () => {
  const { run } = harness({ "deanjstone/a-app": [finished("deanjstone/a-app", "push", "main", 40)] }, { post: async () => { throw new Error("board unreachable at https://b: ECONNREFUSED"); } });
  await assert.rejects(run(), /board unreachable/);
});

test("no enrolled repo is an error, not a pass", async () => {
  const { run } = harness({});
  await assert.rejects(run(), /no enrolled repos/);
});
