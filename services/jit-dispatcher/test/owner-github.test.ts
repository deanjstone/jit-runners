import assert from "node:assert/strict";
import { test } from "node:test";
import { OwnerGitHub, type GitHubApi } from "../src/owner-github.ts";

/** A client that records which repos it was asked about and answers with its own label. */
function fakeClient(label: string, calls: string[]): GitHubApi {
  return {
    isPrivate: async (repo) => {
      calls.push(`${label} isPrivate ${repo}`);
      return true;
    },
    queuedJobs: async (repo) => {
      calls.push(`${label} queuedJobs ${repo}`);
      return [];
    },
    mintJitConfig: async (repo, name, extraLabels = []) => {
      calls.push(`${label} mint ${repo} ${name}${extraLabels.length > 0 ? ` +${extraLabels.join(",")}` : ""}`);
      return { runnerId: 1, encodedJitConfig: label };
    },
    deleteRunner: async (repo, runnerId) => {
      calls.push(`${label} delete ${repo} ${runnerId}`);
    },
  };
}

function router(options: { hl?: GitHubApi; hlProblem?: string; calls?: string[]; log?: (line: string) => void }): OwnerGitHub {
  const calls = options.calls ?? [];
  return new OwnerGitHub({
    fallback: { secretName: "HOMELAB_JIT_DISPATCHER_TOKEN", client: fakeClient("main", calls) },
    owners: {
      "deanjstone-hl": options.hl !== undefined
        ? { secretName: "HOMELAB_JIT_DISPATCHER_TOKEN_HL", client: options.hl }
        : { secretName: "HOMELAB_JIT_DISPATCHER_TOKEN_HL", problem: options.hlProblem ?? "no Bitwarden secret named HOMELAB_JIT_DISPATCHER_TOKEN_HL" },
    },
    log: options.log ?? (() => {}),
  });
}

test("a repo is served by the client for its owner, every call", async () => {
  const calls: string[] = [];
  const github = router({ hl: fakeClient("hl", calls), calls });
  await github.isPrivate("deanjstone/a-app");
  await github.queuedJobs("deanjstone/a-app");
  await github.mintJitConfig("deanjstone/a-app", "jit-a");
  await github.deleteRunner("deanjstone/a-app", 7);
  await github.isPrivate("deanjstone-hl/tool");
  await github.queuedJobs("deanjstone-hl/tool");
  await github.mintJitConfig("deanjstone-hl/tool", "jit-b", ["deploy"]);
  await github.deleteRunner("deanjstone-hl/tool", 8);
  assert.deepEqual(calls, [
    "main isPrivate deanjstone/a-app",
    "main queuedJobs deanjstone/a-app",
    "main mint deanjstone/a-app jit-a",
    "main delete deanjstone/a-app 7",
    "hl isPrivate deanjstone-hl/tool",
    "hl queuedJobs deanjstone-hl/tool",
    "hl mint deanjstone-hl/tool jit-b +deploy",
    "hl delete deanjstone-hl/tool 8",
  ]);
});

test("the owner is matched without regard to case", async () => {
  const calls: string[] = [];
  const github = router({ hl: fakeClient("hl", calls), calls });
  await github.isPrivate("DeanjStone-HL/tool");
  assert.deepEqual(calls, ["hl isPrivate DeanjStone-HL/tool"]);
});

test("an owner with no entry uses the main token, as before", async () => {
  const calls: string[] = [];
  const github = router({ hl: fakeClient("hl", calls), calls });
  await github.isPrivate("someone-else/thing");
  assert.deepEqual(calls, ["main isPrivate someone-else/thing"]);
});

test("with the second token missing, its repos fail naming the owner and the secret; the main token's repos still work", async () => {
  const calls: string[] = [];
  const github = router({ calls });
  for (const attempt of [
    () => github.isPrivate("deanjstone-hl/tool"),
    () => github.queuedJobs("deanjstone-hl/tool"),
    () => github.mintJitConfig("deanjstone-hl/tool", "jit-b"),
    () => github.deleteRunner("deanjstone-hl/tool", 8),
  ]) {
    await assert.rejects(attempt(), (error: Error) => {
      assert.match(error.message, /deanjstone-hl\/tool/);
      assert.match(error.message, /HOMELAB_JIT_DISPATCHER_TOKEN_HL/);
      return true;
    });
  }
  assert.equal(await github.isPrivate("deanjstone/a-app"), true);
  assert.deepEqual(calls, ["main isPrivate deanjstone/a-app"]);
});

test("servedRepos drops repos whose token is missing and logs one error per owner, not one per poll", () => {
  const lines: string[] = [];
  const github = router({ hlProblem: "the Bitwarden secret HOMELAB_JIT_DISPATCHER_TOKEN_HL is empty", log: (line) => lines.push(line) });
  const enrolled = [
    { repo: "deanjstone/a-app", weight: 1 },
    { repo: "deanjstone-hl/tool", weight: 1 },
    { repo: "deanjstone-hl/other", weight: 2 },
  ];
  assert.deepEqual(github.servedRepos(enrolled), [{ repo: "deanjstone/a-app", weight: 1 }]);
  assert.deepEqual(github.servedRepos(enrolled), [{ repo: "deanjstone/a-app", weight: 1 }]);
  assert.equal(lines.length, 1);
  assert.match(lines[0] ?? "", /deanjstone-hl/);
  assert.match(lines[0] ?? "", /HOMELAB_JIT_DISPATCHER_TOKEN_HL/);
  assert.match(lines[0] ?? "", /is empty/);
  assert.match(lines[0] ?? "", /deanjstone-hl\/tool/);
});

test("servedRepos keeps everything when the second token loaded", () => {
  const lines: string[] = [];
  const github = router({ hl: fakeClient("hl", []), log: (line) => lines.push(line) });
  const enrolled = [
    { repo: "deanjstone/a-app", weight: 1 },
    { repo: "deanjstone-hl/tool", weight: 1 },
  ];
  assert.deepEqual(github.servedRepos(enrolled), enrolled);
  assert.deepEqual(lines, []);
});

test("a GitHub failure on the second token's repo names the secret that made the call, never a value", async () => {
  const failing: GitHubApi = {
    ...fakeClient("hl", []),
    mintJitConfig: async () => {
      throw new Error("POST /repos/deanjstone-hl/tool/actions/runners/generate-jitconfig failed: HTTP 403");
    },
  };
  const github = router({ hl: failing });
  await assert.rejects(github.mintJitConfig("deanjstone-hl/tool", "jit-b"), (error: Error) => {
    assert.match(error.message, /HTTP 403/);
    assert.match(error.message, /HOMELAB_JIT_DISPATCHER_TOKEN_HL/);
    return true;
  });
});

// --- the worst budget of the tokens in use sets the pace ---------------------

const reading = (state: "ok" | "low" | "reserve", remaining: number) => ({ state, remaining, limit: 5000, resetAtMs: 1_800_003_600_000, billed: 0 });
const withRate = (label: string, status: ReturnType<typeof reading> | undefined): GitHubApi => ({ ...fakeClient(label, []), rateStatus: () => status });

test("the rate status is the worst of the tokens', and names the secret it came from", () => {
  const github = new OwnerGitHub({
    fallback: { secretName: "main-secret", client: withRate("main", reading("ok", 4000)) },
    owners: { "deanjstone-hl": { secretName: "hl-secret", client: withRate("hl", reading("low", 900)) } },
    log: () => {},
  });
  assert.deepEqual(github.rateStatus(), { ...reading("low", 900), token: "hl-secret" });
});

test("with no token having read a budget yet, the rate status is unknown", () => {
  const github = new OwnerGitHub({
    fallback: { secretName: "main-secret", client: withRate("main", undefined) },
    owners: {},
    log: () => {},
  });
  assert.equal(github.rateStatus(), undefined);
});

test("a token that did not load does not count, and clients without a budget are ignored", () => {
  const github = new OwnerGitHub({
    fallback: { secretName: "main-secret", client: fakeClient("main", []) },
    owners: { "deanjstone-hl": { secretName: "hl-secret", problem: "no secret" } },
    log: () => {},
  });
  assert.equal(github.rateStatus(), undefined);
});

test("of two clients in the same state, the one with less left is reported", () => {
  const github = new OwnerGitHub({
    fallback: { secretName: "main-secret", client: withRate("main", reading("low", 900)) },
    owners: { "deanjstone-hl": { secretName: "hl-secret", client: withRate("hl", reading("low", 700)) } },
    log: () => {},
  });
  assert.equal(github.rateStatus()?.token, "hl-secret");
});
