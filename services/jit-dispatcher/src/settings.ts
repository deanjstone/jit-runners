import { readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

/** How each runner becomes its own systemd unit, so an oomd kill of one job ends that job and nothing else. */
export interface RunnerUnitSettings {
  /** The slice each job's own slice is a child of (`homelab-ci-<job>.slice`). oomd watches those, so a kill reaches one job and not its neighbours or the dispatcher. */
  slice: string;
  /** MemoryHigh and MemoryMax of one runner, in systemd's size syntax: the caps the standing runners had. */
  memoryHigh: string;
  memoryMax: string;
}

/** A GitHub App whose installation tokens replace the personal access tokens, each with its own rate limit. */
export interface AppSettings {
  appId: string;
  /** The Bitwarden Secrets Manager key of the app's PEM private key. */
  keySecretName: string;
  /** The installation ids: `main` for the main owner's repos, `hl` for deanjstone-hl's. An owner without one keeps its personal token. */
  installations: { main?: string; hl?: string };
}

export interface Settings {
  /** The machine profile (config/machines/<name>.env) the dispatcher refuses to start without a valid one. Undefined: no profile check. */
  machineProfileFile: string | undefined;
  enrolmentFile: string;
  drainFile: string;
  slotsFile: string;
  jobSlotScript: string;
  templateDir: string;
  runsDir: string;
  heartbeatFile: string;
  /** Shared by every runner as RUNNER_TOOL_CACHE, outside each job's throwaway directory. */
  toolCacheDir: string;
  bwsTokenFile: string;
  /** The Bitwarden Secrets Manager key of the GitHub token. */
  secretName: string;
  /**
   * The key of the token for each owner other than the main one, by lower-cased owner name. A fine-grained
   * token has one resource owner, so `deanjstone-hl` repos need their own.
   */
  ownerSecretNames: Record<string, string>;
  /** Undefined: the personal access tokens are used. */
  app: AppSettings | undefined;
  pollIntervalMs: number;
  /** The poll interval while the shared GitHub limit is low (under 20% left): never faster. */
  slowPollIntervalMs: number;
  /** The poll interval in the rate-limit reserve, while the deploy lane is open: only deploy jobs are polled, mostly as free 304s. */
  deployLanePollMs: number;
  /** The deploy lane stops polling once this few calls are left in the window: the last of the reserve stays for the account's other clients. */
  deployFloorCalls: number;
  /** The unfiltered run listing is read at most this often per repo; it only guards the status-filtered ones. */
  unfilteredPollMs: number;
  /** Start nothing while /proc/pressure/io `full avg10` is above this percentage. */
  ioFullMax: number;
  idleTimeoutMs: number;
  /** Start nothing while /proc/pressure/memory `some avg60` is at or above this percentage. */
  memoryPressureMax: number;
  /** Start nothing while MemAvailable is under this many MB. */
  memAvailableMinMb: number;
  /** A job queued this long is stale: it is logged, never treated as covered, and started despite I/O pressure. */
  staleQueueMs: number;
  /** A cached GitHub answer older than this is fetched whole again instead of revalidated with an ETag. */
  revalidateMs: number;
  /** loop-state's base URL: the directives record is read from it for `trunk_repos`. */
  loopStateUrl: string;
  /** The afk role's loop-state token file, whose first word is the bearer token. */
  loopStateTokenFile: string;
  /** The trunk-repo list is read from loop-state at most this often. */
  trunkRefreshMs: number;
  /** A main push queued this long goes ahead of every class. The owner's target: 30 min. */
  mainAgedMs: number;
  /** A deploy job queued this long goes ahead of every class. Default 10 min. */
  deployAgedMs: number;
  /** Dedicated slots reserved for `deploy`-labelled jobs only, on top of regular `job-slots` capacity. 0 disables. */
  deploySlots: number;
  /** The notice board's base URL: the weekly queue-wait check posts its alert there. */
  boardUrl: string;
  /** The board's device token file, whose first word is the bearer token. */
  boardTokenFile: string;
  /** `host/owner/repo` the alert is addressed to. */
  boardRepo: string;
  /** The queue-wait check's window, in days (the owner's target is a 7-day p90). */
  queueWatchDays: number;
  /** Undefined (`JIT_RUNNER_ISOLATION=none`) starts runners as children of the dispatcher's own cgroup, as before an earlier issue. */
  runnerUnit: RunnerUnitSettings | undefined;
  /** The `<tool>/<version>` directories of the tool cache are pruned, oldest download first, to stay under this many bytes. Trivy's entries are not counted. */
  toolCacheMaxBytes: number;
  /** An entry of the runs directory that is not a run directory is removed once it and what is directly under it is this old. */
  strayMinAgeMs: number;
  /** How often the stale-directory sweep and the cache prune run after the one at start-up. */
  housekeepingMs: number;
}

/** Every setting with its default; the unit and the .env override them. See .env.example. */
export function settingsFromEnv(env: Record<string, string | undefined>, home: string): Settings {
  if (env["JIT_DIRECTIVES_FILE"] !== undefined) {
    throw new Error("JIT_DIRECTIVES_FILE is retired: the directives are loop-state's record, so a file path is ignored. Remove it, and set JIT_LOOP_STATE_URL and JIT_LOOP_STATE_TOKEN_FILE if the defaults do not fit");
  }
  const config = join(home, ".config", "homelab-ci");
  const state = join(home, ".cache", "jit-dispatcher");
  const tailnetOverride = tailnetHostOverride(env);
  return {
    machineProfileFile: env["JIT_MACHINE_PROFILE_FILE"] === "" ? undefined : env["JIT_MACHINE_PROFILE_FILE"],
    enrolmentFile: env["JIT_ENROLMENT_FILE"] ?? join(config, "jit-dispatcher.json"),
    drainFile: env["JIT_DRAIN_FILE"] ?? join(config, "jit-dispatcher.drain"),
    slotsFile: env["JOB_SLOTS_FILE"] ?? join(config, "job-slots"),
    jobSlotScript: env["JIT_JOB_SLOT_SCRIPT"] ?? fileURLToPath(new URL("../../gh-actions-runner/job-slot.sh", import.meta.url)),
    templateDir: env["JIT_TEMPLATE_DIR"] ?? join(home, ".local", "share", "jit-runner-template"),
    runsDir: env["JIT_RUNS_DIR"] ?? join(state, "runs"),
    heartbeatFile: env["JIT_HEARTBEAT_FILE"] ?? join(state, "heartbeat.json"),
    toolCacheDir: env["JIT_TOOL_CACHE_DIR"] ?? join(state, "tool-cache"),
    bwsTokenFile: env["JIT_BWS_TOKEN_FILE"] ?? join(home, ".bws_token"),
    secretName: env["JIT_SECRET_NAME"] ?? "HOMELAB_JIT_DISPATCHER_TOKEN",
    ownerSecretNames: { "deanjstone-hl": env["JIT_SECRET_NAME_HL"] ?? "HOMELAB_JIT_DISPATCHER_TOKEN_HL" },
    app: appFromEnv(env),
    pollIntervalMs: positiveInteger(env, "JIT_POLL_SEC", 15) * 1000,
    slowPollIntervalMs: positiveInteger(env, "JIT_SLOW_POLL_SEC", 60) * 1000,
    deployLanePollMs: positiveInteger(env, "JIT_DEPLOY_LANE_POLL_SEC", 30) * 1000,
    deployFloorCalls: positiveInteger(env, "JIT_DEPLOY_FLOOR_CALLS", 100),
    unfilteredPollMs: positiveInteger(env, "JIT_UNFILTERED_POLL_SEC", 300) * 1000,
    ioFullMax: positiveInteger(env, "JIT_IO_FULL_MAX", 40),
    idleTimeoutMs: positiveInteger(env, "JIT_IDLE_TIMEOUT_SEC", 600) * 1000,
    memoryPressureMax: positiveInteger(env, "JIT_MEM_PSI_MAX", 20),
    memAvailableMinMb: positiveInteger(env, "JIT_MEM_AVAILABLE_MIN_MB", 2500),
    staleQueueMs: positiveInteger(env, "JIT_STALE_QUEUE_SEC", 600) * 1000,
    revalidateMs: positiveInteger(env, "JIT_FULL_POLL_SEC", 300) * 1000,
    loopStateUrl: nonEmpty(env, "JIT_LOOP_STATE_URL", "http://127.0.0.1:3791").replace(/\/+$/, ""),
    loopStateTokenFile: env["JIT_LOOP_STATE_TOKEN_FILE"] ?? join(home, ".argus", "loop-state", "afk.token"),
    trunkRefreshMs: positiveInteger(env, "JIT_TRUNK_REFRESH_SEC", 30) * 1000,
    mainAgedMs: positiveInteger(env, "JIT_MAIN_AGED_SEC", 1800) * 1000,
    deployAgedMs: positiveInteger(env, "JIT_DEPLOY_AGED_SEC", 600) * 1000,
    deploySlots: nonNegativeInteger(env, "JIT_DEPLOY_SLOTS", 1),
    boardUrl: nonEmpty(env, "QUEUE_WATCH_BOARD_URL", () => tailnetOrigin(tailnetOverride)).replace(/\/+$/, ""),
    boardTokenFile: env["QUEUE_WATCH_BOARD_TOKEN_FILE"] ?? join(home, ".argus", "notice-board", "token"),
    boardRepo: nonEmpty(env, "QUEUE_WATCH_BOARD_REPO", "github.com/deanjstone/jit-runners"),
    queueWatchDays: positiveInteger(env, "QUEUE_WATCH_DAYS", 7),
    runnerUnit: runnerUnitFromEnv(env),
    toolCacheMaxBytes: positiveInteger(env, "JIT_TOOL_CACHE_MAX_MB", 3072) * 1024 * 1024,
    strayMinAgeMs: positiveInteger(env, "JIT_STRAY_MIN_AGE_SEC", 172_800) * 1000,
    housekeepingMs: positiveInteger(env, "JIT_HOUSEKEEPING_SEC", 3600) * 1000,
  };
}

function appFromEnv(env: Record<string, string | undefined>): AppSettings | undefined {
  const appId = nonEmpty(env, "JIT_APP_ID", "");
  const main = nonEmpty(env, "JIT_APP_INSTALLATION_ID", "");
  const hl = nonEmpty(env, "JIT_APP_INSTALLATION_ID_HL", "");
  if (appId === "" && main === "" && hl === "") return undefined;
  if (appId === "") throw new Error("JIT_APP_INSTALLATION_ID needs JIT_APP_ID: set both, or neither to keep the personal access tokens");
  if (!/^[A-Za-z0-9]+$/.test(appId)) throw new Error(`JIT_APP_ID must be the app's id, got ${JSON.stringify(appId)}`);
  if (main === "" && hl === "") throw new Error("JIT_APP_ID needs JIT_APP_INSTALLATION_ID (or JIT_APP_INSTALLATION_ID_HL): the installation whose token to use");
  for (const [key, value] of [["JIT_APP_INSTALLATION_ID", main], ["JIT_APP_INSTALLATION_ID_HL", hl]] as const) {
    if (value !== "" && !/^[0-9]+$/.test(value)) throw new Error(`${key} must be an installation id (digits), got ${JSON.stringify(value)}`);
  }
  const installations: AppSettings["installations"] = {};
  if (main !== "") installations.main = main;
  if (hl !== "") installations.hl = hl;
  return { appId, keySecretName: nonEmpty(env, "JIT_APP_KEY_SECRET", "HOMELAB_JIT_DISPATCHER_APP_KEY"), installations };
}

function positiveInteger(env: Record<string, string | undefined>, key: string, fallback: number): number {
  const raw = env[key];
  if (raw === undefined || raw === "") return fallback;
  const value = Number(raw);
  if (!Number.isInteger(value) || value < 1) throw new Error(`${key} must be a whole number of at least 1, got ${JSON.stringify(raw)}`);
  return value;
}

function nonNegativeInteger(env: Record<string, string | undefined>, key: string, fallback: number): number {
  const raw = env[key];
  if (raw === undefined || raw === "") return fallback;
  const value = Number(raw);
  if (!Number.isInteger(value) || value < 0) throw new Error(`${key} must be a whole number of at least 0, got ${JSON.stringify(raw)}`);
  return value;
}

function runnerUnitFromEnv(env: Record<string, string | undefined>): RunnerUnitSettings | undefined {
  const mode = env["JIT_RUNNER_ISOLATION"] ?? "unit";
  if (mode === "none") return undefined;
  if (mode !== "unit") throw new Error(`JIT_RUNNER_ISOLATION must be "unit" or "none", got ${JSON.stringify(mode)}`);
  return {
    slice: nonEmpty(env, "JIT_RUNNER_SLICE", "homelab-ci.slice"),
    memoryHigh: systemdSize(env, "JIT_RUNNER_MEMORY_HIGH", "3G"),
    memoryMax: systemdSize(env, "JIT_RUNNER_MEMORY_MAX", "4G"),
  };
}

function nonEmpty(env: Record<string, string | undefined>, key: string, fallback: string | (() => string)): string {
  const raw = env[key];
  if (raw !== undefined && raw !== "") return raw;
  return typeof fallback === "function" ? fallback() : fallback;
}

/** The deployment's tailnet host from LINKS_TAILNET_HOST, or undefined when unset or empty. A set value must be a bare *.ts.net name. */
function tailnetHostOverride(env: Record<string, string | undefined>): string | undefined {
  const raw = env["LINKS_TAILNET_HOST"];
  if (raw === undefined || raw === "") return undefined;
  if (!/^[a-z0-9-]+(\.[a-z0-9-]+)*\.ts\.net$/.test(raw)) {
    throw new Error("LINKS_TAILNET_HOST must be a bare *.ts.net name (no scheme, port or path)");
  }
  return raw;
}

/** The tailnet origin on the default HTTPS port, where Tailscale Serve publishes the ops hub: the LINKS_TAILNET_HOST override when set, else the registry's `tailnetHost`, so no host is written here. */
function tailnetOrigin(override: string | undefined): string {
  if (override !== undefined) return `https://${override}`;
  const registry = JSON.parse(readFileSync(fileURLToPath(new URL("../../../links.json", import.meta.url)), "utf8")) as { tailnetHost?: unknown };
  if (typeof registry.tailnetHost !== "string" || registry.tailnetHost === "") throw new Error("links.json names no tailnetHost");
  return `https://${registry.tailnetHost}`;
}

/** A size systemd takes as a memory cap: digits and an optional K, M, G or T suffix. */
function systemdSize(env: Record<string, string | undefined>, key: string, fallback: string): string {
  const value = nonEmpty(env, key, fallback);
  if (!/^[1-9][0-9]*[KMGT]?$/.test(value)) throw new Error(`${key} must be a size such as 3G or 2048M, got ${JSON.stringify(value)}`);
  return value;
}
