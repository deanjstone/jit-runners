import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { test } from "node:test";
import { settingsFromEnv } from "../src/settings.ts";

test("defaults put everything under the home directory", () => {
  const settings = settingsFromEnv({}, "/home/runner");
  assert.equal(settings.enrolmentFile, "/home/runner/.config/homelab-ci/jit-dispatcher.json");
  assert.equal(settings.drainFile, "/home/runner/.config/homelab-ci/jit-dispatcher.drain");
  assert.equal(settings.slotsFile, "/home/runner/.config/homelab-ci/job-slots");
  assert.equal(settings.templateDir, "/home/runner/.local/share/jit-runner-template");
  assert.equal(settings.runsDir, "/home/runner/.cache/jit-dispatcher/runs");
  assert.equal(settings.heartbeatFile, "/home/runner/.cache/jit-dispatcher/heartbeat.json");
  assert.equal(settings.toolCacheDir, "/home/runner/.cache/jit-dispatcher/tool-cache");
  assert.equal(settings.bwsTokenFile, "/home/runner/.bws_token");
  assert.equal(settings.secretName, "HOMELAB_JIT_DISPATCHER_TOKEN");
  assert.deepEqual(settings.ownerSecretNames, { "deanjstone-hl": "HOMELAB_JIT_DISPATCHER_TOKEN_HL" });
  assert.equal(settings.pollIntervalMs, 15_000);
  assert.equal(settings.ioFullMax, 40);
  assert.equal(settings.idleTimeoutMs, 600_000);
  assert.equal(settings.memoryPressureMax, 20);
  assert.equal(settings.memAvailableMinMb, 2500);
  assert.equal(settings.staleQueueMs, 600_000);
  assert.equal(settings.revalidateMs, 300_000);
  assert.equal(settings.loopStateUrl, "http://127.0.0.1:3791");
  assert.equal(settings.loopStateTokenFile, "/home/runner/.argus/loop-state/afk.token");
  assert.equal(settings.trunkRefreshMs, 30_000);
  assert.equal(settings.mainAgedMs, 1_800_000);
  assert.equal(settings.deployAgedMs, 600_000);
  assert.equal(settings.toolCacheMaxBytes, 3 * 1024 * 1024 * 1024);
  assert.equal(settings.strayMinAgeMs, 172_800_000);
  assert.equal(settings.housekeepingMs, 3_600_000);
});

test("the job-slot script is the one next to the dispatcher in the repo", () => {
  assert.match(settingsFromEnv({}, "/home/runner").jobSlotScript, /services\/gh-actions-runner\/job-slot\.sh$/);
});

test("environment overrides win", () => {
  const settings = settingsFromEnv(
    {
      JIT_ENROLMENT_FILE: "/x/enrol.json",
      JIT_POLL_SEC: "30",
      JIT_IO_FULL_MAX: "55",
      JIT_IDLE_TIMEOUT_SEC: "120",
      JIT_MEM_PSI_MAX: "35",
      JIT_MEM_AVAILABLE_MIN_MB: "3000",
      JIT_STALE_QUEUE_SEC: "900",
      JIT_FULL_POLL_SEC: "120",
      JIT_SECRET_NAME: "other-name",
      JIT_SECRET_NAME_HL: "other-hl-name",
      JIT_TOOL_CACHE_DIR: "/x/tools",
      JIT_LOOP_STATE_URL: "http://loop.example:9/",
      JIT_LOOP_STATE_TOKEN_FILE: "/x/afk.token",
      JIT_TRUNK_REFRESH_SEC: "60",
      JIT_MAIN_AGED_SEC: "900",
      JIT_DEPLOY_AGED_SEC: "1200",
      JIT_TOOL_CACHE_MAX_MB: "512",
      JIT_STRAY_MIN_AGE_SEC: "600",
      JIT_HOUSEKEEPING_SEC: "900",
    },
    "/home/runner",
  );
  assert.equal(settings.toolCacheMaxBytes, 512 * 1024 * 1024);
  assert.equal(settings.strayMinAgeMs, 600_000);
  assert.equal(settings.housekeepingMs, 900_000);
  assert.equal(settings.enrolmentFile, "/x/enrol.json");
  assert.equal(settings.pollIntervalMs, 30_000);
  assert.equal(settings.ioFullMax, 55);
  assert.equal(settings.idleTimeoutMs, 120_000);
  assert.equal(settings.memoryPressureMax, 35);
  assert.equal(settings.memAvailableMinMb, 3000);
  assert.equal(settings.staleQueueMs, 900_000);
  assert.equal(settings.revalidateMs, 120_000);
  assert.equal(settings.secretName, "other-name");
  assert.deepEqual(settings.ownerSecretNames, { "deanjstone-hl": "other-hl-name" });
  assert.equal(settings.toolCacheDir, "/x/tools");
  assert.equal(settings.loopStateUrl, "http://loop.example:9");
  assert.equal(settings.loopStateTokenFile, "/x/afk.token");
  assert.equal(settings.trunkRefreshMs, 60_000);
  assert.equal(settings.mainAgedMs, 900_000);
  assert.equal(settings.deployAgedMs, 1_200_000);
});

for (const [key, value] of [["JIT_POLL_SEC", "0"], ["JIT_POLL_SEC", "soon"], ["JIT_IO_FULL_MAX", "-1"], ["JIT_IDLE_TIMEOUT_SEC", "1.5"], ["JIT_MEM_PSI_MAX", "0"], ["JIT_MEM_AVAILABLE_MIN_MB", "lots"], ["JIT_STALE_QUEUE_SEC", "0"], ["JIT_FULL_POLL_SEC", "never"], ["JIT_MAIN_AGED_SEC", "0"], ["JIT_DEPLOY_AGED_SEC", "an hour"], ["JIT_TRUNK_REFRESH_SEC", "0"], ["JIT_TOOL_CACHE_MAX_MB", "0"], ["JIT_STRAY_MIN_AGE_SEC", "-5"], ["JIT_HOUSEKEEPING_SEC", "hourly"]] as const) {
  test(`${key}=${value} is rejected`, () => {
    assert.throws(() => settingsFromEnv({ [key]: value }, "/home/runner"), new RegExp(key));
  });
}

test("each runner gets its own systemd unit under the CI slice by default", () => {
  const settings = settingsFromEnv({}, "/home/runner");
  assert.deepEqual(settings.runnerUnit, { slice: "homelab-ci.slice", memoryHigh: "3G", memoryMax: "4G" });
});

test("JIT_RUNNER_ISOLATION=none runs runners as children of the dispatcher again", () => {
  assert.equal(settingsFromEnv({ JIT_RUNNER_ISOLATION: "none" }, "/home/runner").runnerUnit, undefined);
  assert.notEqual(settingsFromEnv({ JIT_RUNNER_ISOLATION: "unit" }, "/home/runner").runnerUnit, undefined);
});

test("an unknown JIT_RUNNER_ISOLATION is refused rather than guessed", () => {
  assert.throws(() => settingsFromEnv({ JIT_RUNNER_ISOLATION: "scope" }, "/home/runner"), /JIT_RUNNER_ISOLATION/);
});

test("the per-runner slice and memory caps are overridable", () => {
  const settings = settingsFromEnv({ JIT_RUNNER_SLICE: "other.slice", JIT_RUNNER_MEMORY_HIGH: "2G", JIT_RUNNER_MEMORY_MAX: "3G" }, "/home/runner");
  assert.deepEqual(settings.runnerUnit, { slice: "other.slice", memoryHigh: "2G", memoryMax: "3G" });
});

test("a memory cap that is not a systemd size is refused", () => {
  assert.throws(() => settingsFromEnv({ JIT_RUNNER_MEMORY_MAX: "lots" }, "/home/runner"), /JIT_RUNNER_MEMORY_MAX/);
});

test("JIT_DIRECTIVES_FILE is refused: the directives are loop-state's record now, and an ignored setting would be silent", () => {
  assert.throws(() => settingsFromEnv({ JIT_DIRECTIVES_FILE: "/x/directives.md" }, "/home/runner"), /JIT_DIRECTIVES_FILE.*JIT_LOOP_STATE_URL/);
});

test("polling defaults to 15 s, slows to 60 s when the rate limit is low, and reads the unfiltered listing every 5 min", () => {
  const settings = settingsFromEnv({}, "/home/runner");
  assert.equal(settings.pollIntervalMs, 15_000);
  assert.equal(settings.slowPollIntervalMs, 60_000);
  assert.equal(settings.unfilteredPollMs, 300_000);
});

test("the slow poll and unfiltered cadence are tunable, and refuse a nonsense value", () => {
  const settings = settingsFromEnv({ JIT_SLOW_POLL_SEC: "120", JIT_UNFILTERED_POLL_SEC: "600" }, "/home/runner");
  assert.equal(settings.slowPollIntervalMs, 120_000);
  assert.equal(settings.unfilteredPollMs, 600_000);
  assert.throws(() => settingsFromEnv({ JIT_SLOW_POLL_SEC: "0" }, "/home/runner"), /JIT_SLOW_POLL_SEC/);
  assert.throws(() => settingsFromEnv({ JIT_UNFILTERED_POLL_SEC: "often" }, "/home/runner"), /JIT_UNFILTERED_POLL_SEC/);
});

test("no GitHub App is configured by default: the personal access tokens are used", () => {
  const settings = settingsFromEnv({}, "/home/runner");
  assert.equal(settings.app, undefined);
});

test("JIT_APP_ID with an installation turns the GitHub App on, with the key's default secret name", () => {
  const settings = settingsFromEnv({ JIT_APP_ID: "12345", JIT_APP_INSTALLATION_ID: "678" }, "/home/runner");
  assert.deepEqual(settings.app, { appId: "12345", keySecretName: "HOMELAB_JIT_DISPATCHER_APP_KEY", installations: { main: "678" } });
});

test("the deanjstone-hl installation and the key's secret name can be set", () => {
  const settings = settingsFromEnv({ JIT_APP_ID: "12345", JIT_APP_INSTALLATION_ID: "678", JIT_APP_INSTALLATION_ID_HL: "910", JIT_APP_KEY_SECRET: "other-key" }, "/home/runner");
  assert.deepEqual(settings.app, { appId: "12345", keySecretName: "other-key", installations: { main: "678", hl: "910" } });
});

test("an app id without any installation, or an installation without an app id, is refused", () => {
  assert.throws(() => settingsFromEnv({ JIT_APP_ID: "12345" }, "/home/runner"), /JIT_APP_INSTALLATION_ID/);
  assert.throws(() => settingsFromEnv({ JIT_APP_INSTALLATION_ID: "678" }, "/home/runner"), /JIT_APP_ID/);
});

test("an installation id that is not digits is refused", () => {
  assert.throws(() => settingsFromEnv({ JIT_APP_ID: "1", JIT_APP_INSTALLATION_ID: "abc" }, "/home/runner"), /JIT_APP_INSTALLATION_ID/);
});

test("the weekly queue-wait check posts to the ops hub's board for the homelab repo, with the device token", () => {
  const settings = settingsFromEnv({}, "/home/runner");
  const { tailnetHost } = JSON.parse(readFileSync(new URL("../../../links.json", import.meta.url), "utf8")) as { tailnetHost: string };
  assert.equal(settings.boardUrl, `https://${tailnetHost}`);
  assert.equal(settings.boardTokenFile, "/home/runner/.argus/notice-board/token");
  assert.equal(settings.boardRepo, "github.com/deanjstone/jit-runners");
  assert.equal(settings.queueWatchDays, 7);
});

test("the board URL, token file and repo, and the window, can be set; a bad window is refused", () => {
  const settings = settingsFromEnv({ QUEUE_WATCH_BOARD_URL: "http://b.example:1/", QUEUE_WATCH_BOARD_TOKEN_FILE: "/x/t", QUEUE_WATCH_BOARD_REPO: "github.com/o/r", QUEUE_WATCH_DAYS: "14" }, "/home/runner");
  assert.equal(settings.boardUrl, "http://b.example:1");
  assert.equal(settings.boardTokenFile, "/x/t");
  assert.equal(settings.boardRepo, "github.com/o/r");
  assert.equal(settings.queueWatchDays, 14);
  assert.throws(() => settingsFromEnv({ QUEUE_WATCH_DAYS: "0" }, "/home/runner"), /QUEUE_WATCH_DAYS/);
});

test("the deploy lane polls every 30 s and stops 100 calls from empty by default", () => {
  const settings = settingsFromEnv({}, "/home/runner");
  assert.equal(settings.deployLanePollMs, 30_000);
  assert.equal(settings.deployFloorCalls, 100);
});

test("the deploy lane's pace and floor are tunable, and refuse a nonsense value", () => {
  const settings = settingsFromEnv({ JIT_DEPLOY_LANE_POLL_SEC: "20", JIT_DEPLOY_FLOOR_CALLS: "250" }, "/home/runner");
  assert.equal(settings.deployLanePollMs, 20_000);
  assert.equal(settings.deployFloorCalls, 250);
  assert.throws(() => settingsFromEnv({ JIT_DEPLOY_LANE_POLL_SEC: "0" }, "/home/runner"), /JIT_DEPLOY_LANE_POLL_SEC/);
  assert.throws(() => settingsFromEnv({ JIT_DEPLOY_FLOOR_CALLS: "few" }, "/home/runner"), /JIT_DEPLOY_FLOOR_CALLS/);
});

test("deploy slots default to 1, accept 0 to disable, and refuse negatives or non-integers", () => {
  assert.equal(settingsFromEnv({}, "/home/runner").deploySlots, 1);
  assert.equal(settingsFromEnv({ JIT_DEPLOY_SLOTS: "0" }, "/home/runner").deploySlots, 0);
  assert.equal(settingsFromEnv({ JIT_DEPLOY_SLOTS: "2" }, "/home/runner").deploySlots, 2);
  assert.throws(() => settingsFromEnv({ JIT_DEPLOY_SLOTS: "-1" }, "/home/runner"), /JIT_DEPLOY_SLOTS/);
  assert.throws(() => settingsFromEnv({ JIT_DEPLOY_SLOTS: "1.5" }, "/home/runner"), /JIT_DEPLOY_SLOTS/);
  assert.throws(() => settingsFromEnv({ JIT_DEPLOY_SLOTS: "one" }, "/home/runner"), /JIT_DEPLOY_SLOTS/);
});

test("LINKS_TAILNET_HOST overrides the registry's tailnet host for the board URL", () => {
  assert.equal(settingsFromEnv({ LINKS_TAILNET_HOST: "invented-tailnet.ts.net" }, "/home/runner").boardUrl, "https://invented-tailnet.ts.net");
});

test("an unset or empty LINKS_TAILNET_HOST keeps the registry's tailnet host", () => {
  const { tailnetHost } = JSON.parse(readFileSync(new URL("../../../links.json", import.meta.url), "utf8")) as { tailnetHost: string };
  assert.equal(settingsFromEnv({}, "/home/runner").boardUrl, `https://${tailnetHost}`);
  assert.equal(settingsFromEnv({ LINKS_TAILNET_HOST: "" }, "/home/runner").boardUrl, `https://${tailnetHost}`);
});

test("a LINKS_TAILNET_HOST that is not a bare tailnet name is refused", () => {
  for (const bad of ["https://invented-tailnet.ts.net", "invented-tailnet.ts.net:443", "box.example.com", "ts.net"]) {
    assert.throws(() => settingsFromEnv({ LINKS_TAILNET_HOST: bad }, "/home/runner"), /LINKS_TAILNET_HOST/);
  }
});

test("a bad LINKS_TAILNET_HOST is refused even when the board URL is set", () => {
  const env = { LINKS_TAILNET_HOST: "box.example.com", QUEUE_WATCH_BOARD_URL: "http://b.example:1" };
  assert.throws(() => settingsFromEnv(env, "/home/runner"), /LINKS_TAILNET_HOST/);
});

test("the machine profile file is unset by default and set from JIT_MACHINE_PROFILE_FILE", () => {
  assert.equal(settingsFromEnv({}, "/home/runner").machineProfileFile, undefined);
  assert.equal(settingsFromEnv({ JIT_MACHINE_PROFILE_FILE: "/x/laptop.env" }, "/home/runner").machineProfileFile, "/x/laptop.env");
});
