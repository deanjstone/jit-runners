import { homedir } from "node:os";
import { AppInstallationToken, appOrFallback, type TokenSource } from "./app-token.ts";
import { boardPoster } from "./board-post.ts";
import { fetchSecretByName } from "./credential.ts";
import { EnrolmentSource } from "./enrolment-source.ts";
import { DEFAULT_MAX_RATE_LIMIT_WAITS, GitHubJobHistory, type JobHistorySource, type RateWaitBudget } from "./job-history.ts";
import { runQueueWatch } from "./queue-watch.ts";
import { settingsFromEnv } from "./settings.ts";
import { loopStateReader } from "./trunk-repos.ts";

const log = (line: string): void => {
  console.log(`queue-watch: ${line}`);
};

/**
 * `node src/queue-watch-main.ts`            measure the last 7 days and post to the notice board when a class misses
 * `node src/queue-watch-main.ts --dry-run`  the same, printing the alert instead of posting it
 *
 * Each repo is read with the token of its owner, using the GitHub App installation token when configured (with the
 * personal access token as fallback, an earlier issue, #642). All owner clients share one rate-limit wait budget so a busy
 * week pauses cleanly across hourly resets without discarding earlier repos.
 */
async function main(): Promise<void> {
  const dryRun = process.argv.includes("--dry-run");
  const settings = settingsFromEnv(process.env, homedir());
  const enrolment = new EnrolmentSource(settings.enrolmentFile, log);
  const repos = (await enrolment.repos()).map((entry) => entry.repo);

  let appKey: string | undefined;
  if (settings.app !== undefined) {
    try {
      appKey = await fetchSecretByName(settings.app.keySecretName, { tokenFile: settings.bwsTokenFile });
    } catch (error) {
      log(`error: GitHub App ${settings.app.appId}: ${error instanceof Error ? error.message : String(error)}: using the personal access tokens, which share the account's rate limit`);
    }
  }

  const secretByOwner = new Map<string, string>(Object.entries(settings.ownerSecretNames));
  const clients = new Map<string, JobHistorySource>();
  const waitBudget: RateWaitBudget = { used: 0, limit: DEFAULT_MAX_RATE_LIMIT_WAITS };
  const source: JobHistorySource = {
    finishedJobs: async (repo, sinceMs) => {
      const owner = (repo.split("/")[0] ?? "").toLowerCase();
      let client = clients.get(owner);
      if (client === undefined) {
        const secretName = secretByOwner.get(owner) ?? settings.secretName;
        const pat = await fetchSecretByName(secretName, { tokenFile: settings.bwsTokenFile });
        const installationId = owner === "deanjstone-hl" ? settings.app?.installations.hl : settings.app?.installations.main;
        const token: string | TokenSource = settings.app !== undefined && appKey !== undefined && installationId !== undefined
          ? appOrFallback({ app: new AppInstallationToken({ appId: settings.app.appId, installationId, privateKeyPem: appKey }), pat, log, now: () => Date.now() })
          : pat;
        client = new GitHubJobHistory({ token, waitBudget, log });
        clients.set(owner, client);
      }
      return client.finishedJobs(repo, sinceMs);
    },
  };

  const readTrunk = loopStateReader({ url: settings.loopStateUrl, tokenFile: settings.loopStateTokenFile, timeoutMs: 5000 });
  const post = boardPoster({ url: settings.boardUrl, tokenFile: settings.boardTokenFile, repo: settings.boardRepo, timeoutMs: 10_000 });
  const result = await runQueueWatch({
    repos,
    // A wrong trunk list would mis-class every push, so a failed read fails the run and no figure is reported.
    trunkRepos: async () => (await readTrunk()).repos,
    source,
    post,
    now: () => Date.now(),
    days: settings.queueWatchDays,
    dryRun,
    log,
  });
  if (!result.ok) process.exitCode = 1;
}

main().catch((error: unknown) => {
  console.error(`queue-watch: ${error instanceof Error ? error.message : String(error)}`);
  process.exitCode = 1;
});
