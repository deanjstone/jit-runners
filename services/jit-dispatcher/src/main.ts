import { access } from "node:fs/promises";
import { homedir } from "node:os";
import { randomBytes } from "node:crypto";
import { heldDeploySlots, heldSlots, readCapacity, readIoFullAvg10, readMemAvailableMb, readMemoryPressure } from "./capacity.ts";
import { AppInstallationToken, appOrFallback } from "./app-token.ts";
import { fetchSecretByName } from "./credential.ts";
import { Dispatcher } from "./dispatcher.ts";
import { EnrolmentSource } from "./enrolment-source.ts";
import { GitHubClient } from "./github.ts";
import { OwnerGitHub, type OwnerToken } from "./owner-github.ts";
import { abortableSleep, runLoop } from "./loop.ts";
import { pollPacer } from "./pacing.ts";
import { pollEnrolled } from "./poll-only.ts";
import { classifyJob, rankJobs } from "./rank.ts";
import { RunnerHost } from "./runner-host.ts";
import { settingsFromEnv } from "./settings.ts";
import { loadMachineProfile } from "./machine-profile.ts";
import { pruneToolCache } from "./cache-prune.ts";
import { housekeepingPass, scheduleHousekeeping, startUp } from "./startup.ts";
import { loopStateReader, TrunkRepoSource } from "./trunk-repos.ts";

const log = (line: string): void => {
  console.log(line);
};

/**
 * `node src/main.ts`            run the dispatcher until SIGTERM
 * `node src/main.ts --poll-only` list what is queued for the enrolled repos, ranked, and exit. Starts no
 *                               runner, so it is the safe check that the token and enrolment work.
 */
async function main(): Promise<void> {
  const pollOnly = process.argv.includes("--poll-only");
  const settings = settingsFromEnv(process.env, homedir());
  if (settings.machineProfileFile !== undefined) {
    // A profile that breaks the #287 rules stops the dispatcher before it polls or starts anything.
    const profile = loadMachineProfile(settings.machineProfileFile);
    log(`machine profile: ${profile.kind}, sudo ${profile.sudo ? "yes" : "no"}, labels ${profile.runnerLabels.join(",")}`);
  }

  // With a GitHub App configured, its installation token has a rate limit of its own and the personal access token is
  // the fallback; a key that cannot be read leaves every owner on the personal token.
  let appKey: string | undefined;
  if (settings.app !== undefined) {
    try {
      appKey = await fetchSecretByName(settings.app.keySecretName, { tokenFile: settings.bwsTokenFile });
    } catch (error) {
      log(`error: GitHub App ${settings.app.appId}: ${error instanceof Error ? error.message : String(error)}: using the personal access tokens, which share the account's rate limit`);
    }
  }
  const clientFor = async (secretName: string, installationId: string | undefined): Promise<GitHubClient> => {
    const pat = await fetchSecretByName(secretName, { tokenFile: settings.bwsTokenFile });
    const note = pollOnly ? (line: string) => console.error(line) : log;
    const token = settings.app !== undefined && appKey !== undefined && installationId !== undefined
      ? appOrFallback({ app: new AppInstallationToken({ appId: settings.app.appId, installationId, privateKeyPem: appKey }), pat, log: note, now: () => Date.now() })
      : pat;
    if (typeof token !== "string") note(`${secretName}: using GitHub App ${settings.app?.appId ?? ""} installation ${installationId ?? ""}, the personal token is the fallback`);
    return new GitHubClient({ token, revalidateMs: settings.revalidateMs, unfilteredMs: settings.unfilteredPollMs, deployFloorCalls: settings.deployFloorCalls, log: note });
  };

  // The main token is required: without it nothing can be served. Another owner's token that fails to load
  // costs only that owner's repos, so a missing second secret cannot stop the deanjstone repos.
  const fallback = { secretName: settings.secretName, client: await clientFor(settings.secretName, settings.app?.installations.main) };
  const owners: Record<string, OwnerToken> = {};
  for (const [owner, secretName] of Object.entries(settings.ownerSecretNames)) {
    try {
      owners[owner] = { secretName, client: await clientFor(secretName, owner === "deanjstone-hl" ? settings.app?.installations.hl : undefined) };
    } catch (error) {
      owners[owner] = { secretName, problem: error instanceof Error ? error.message : String(error) };
    }
  }
  const github = new OwnerGitHub({ fallback, owners, log });
  const enrolment = new EnrolmentSource(settings.enrolmentFile, log);
  // --poll-only prints JSON on stdout, so its notes go to stderr.
  const trunk = new TrunkRepoSource({
    read: loopStateReader({ url: settings.loopStateUrl, tokenFile: settings.loopStateTokenFile, timeoutMs: 5000 }),
    log: pollOnly ? (line) => console.error(line) : log,
    now: () => Date.now(),
    refreshMs: settings.trunkRefreshMs,
  });
  const repos = await enrolment.repos();

  if (pollOnly) {
    const queued = await pollEnrolled({ repos: repos.map((entry) => entry.repo), github, note: (line) => console.error(line) });
    const rank = { now: Date.now(), trunkRepos: await trunk.repos(), mainAgedMs: settings.mainAgedMs, deployAgedMs: settings.deployAgedMs };
    const ranked = rankJobs(queued, rank).map((job) => ({ ...job, ...classifyJob(job, rank) }));
    console.log(JSON.stringify({ repos: repos.length, queued: ranked }));
    return;
  }

  const host = new RunnerHost({ templateDir: settings.templateDir, runsDir: settings.runsDir, toolCacheDir: settings.toolCacheDir, unit: settings.runnerUnit, deploySlots: settings.deploySlots, log });
  // The first heartbeat comes before the slow cleanup, which then runs behind the loop.
  const sweep = () => host.sweepStale();
  const prune = async (): Promise<string[]> => [
    ...(await host.pruneStrays({ minAgeMs: settings.strayMinAgeMs })),
    ...(await pruneToolCache({ dir: settings.toolCacheDir, maxBytes: settings.toolCacheMaxBytes, busy: () => host.hasRunningJob(), log })),
  ];
  await startUp({ heartbeatFile: settings.heartbeatFile, now: () => new Date(), log, sweep, prune });

  const stopping = new AbortController();
  const dispatcher = new Dispatcher({
    repos: async () => github.servedRepos(await enrolment.repos()),
    github,
    launch: (request) => host.launch(request),
    capacity: () => readCapacity(settings.slotsFile),
    heldSlots: () => heldSlots(settings.jobSlotScript),
    deploySlots: settings.deploySlots,
    heldDeploySlots: () => heldDeploySlots(settings.jobSlotScript),
    ioFullAvg10: () => readIoFullAvg10(),
    memoryPressure: () => readMemoryPressure(),
    memAvailableMb: () => readMemAvailableMb(),
    isDraining: () => access(settings.drainFile).then(() => true, () => false),
    isStopping: () => stopping.signal.aborted,
    now: () => Date.now(),
    newName: (repo) => `jit-${repo.split("/")[1] ?? "repo"}-${randomBytes(3).toString("hex")}`,
    log,
    ioFullMax: settings.ioFullMax,
    memoryPressureMax: settings.memoryPressureMax,
    memAvailableMinMb: settings.memAvailableMinMb,
    idleTimeoutMs: settings.idleTimeoutMs,
    staleQueueMs: settings.staleQueueMs,
    trunkRepos: () => trunk.repos(),
    mainAgedMs: settings.mainAgedMs,
    deployAgedMs: settings.deployAgedMs,
  });

  // Not awaited: it ends when `stopping` aborts, and a pass that is mid-way is left to finish on its own.
  void scheduleHousekeeping({
    intervalMs: settings.housekeepingMs,
    signal: stopping.signal,
    sleep: (ms) => abortableSleep(ms, stopping.signal),
    pass: () => housekeepingPass({ log, sweep, prune }),
  });
  for (const signal of ["SIGTERM", "SIGINT"] as const) {
    process.on(signal, () => {
      log(`${signal}: stopping. Runners with a job are left to finish`);
      stopping.abort();
    });
  }
  const pace = pollPacer({ status: () => github.rateStatus(), normalMs: settings.pollIntervalMs, slowMs: settings.slowPollIntervalMs, laneMs: settings.deployLanePollMs, log, now: () => Date.now() });
  log(`dispatcher up: ${repos.length} repo(s) enrolled, polling every ${settings.pollIntervalMs / 1000}s (${settings.slowPollIntervalMs / 1000}s or slower while the GitHub rate limit is low)`);
  await runLoop({
    tick: () => dispatcher.tick(),
    heartbeatFile: settings.heartbeatFile,
    intervalMs: pace,
    sleep: (ms) => abortableSleep(ms, stopping.signal),
    wake: () => dispatcher.nextExit(),
    shouldStop: () => stopping.signal.aborted,
    log,
    now: () => new Date(),
  });
}

main().catch((error: unknown) => {
  console.error(`jit-dispatcher: ${error instanceof Error ? error.message : String(error)}`);
  process.exitCode = 1;
});
