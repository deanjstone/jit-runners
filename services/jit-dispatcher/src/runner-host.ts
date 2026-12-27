import { execFile, spawn } from "node:child_process";
import { closeSync, openSync } from "node:fs";
import { access, lstat, mkdir, readdir, readFile, readlink, rm, writeFile } from "node:fs/promises";
import { join, resolve, sep } from "node:path";
import { promisify } from "node:util";
import type { LaunchRequest, RunnerHandle, RunnerState } from "./dispatcher.ts";

const run = promisify(execFile);

const RUN_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
/** Never handed to a runner: the dispatcher's own credentials. */
const SECRET_ENV = /TOKEN|SECRET|PASSWORD|^BWS_|^GH_|^GITHUB_/i;
/**
 * Set for the dispatcher's own node process and wrong for a job. NODE_ENV=production breaks React's `act` in a job's
 * tests. NODE_OPTIONS carries the dispatcher's 160 MB V8 heap cap, which ran
 * every job's node builds out of heap.
 */
const DISPATCHER_ONLY_ENV = ["NODE_ENV", "NODE_OPTIONS"];

/**
 * Run each runner as its own transient systemd unit instead of as a child of the dispatcher. The
 * dispatcher's cgroup then holds no job, so systemd-oomd, which kills a whole cgroup, ends the one runner using
 * the memory and never the dispatcher or the jobs beside it, and a dispatcher restart or crash leaves every
 * runner running.
 */
export interface RunnerUnitOptions {
  /** The slice each job's own slice is a child of, `homelab-ci.slice`. oomd watches the per-job slices, not this one. */
  slice: string;
  memoryHigh: string;
  memoryMax: string;
  /** What starts a unit. Default `sudo -n systemd-run`: runner has passwordless sudo and a system service has no polkit session. */
  systemdRunCommand?: string[];
  /** What stops one. Default `sudo -n systemctl`. */
  systemctlCommand?: string[];
}

const DEFAULT_SYSTEMD_RUN = ["sudo", "-n", "systemd-run"];
const DEFAULT_SYSTEMCTL = ["sudo", "-n", "systemctl"];
/** Set by systemd for the dispatcher's own unit. A runner unit gets its own from systemd, never the dispatcher's. */
const SYSTEMD_UNIT_ENV = /^(INVOCATION_ID|JOURNAL_STREAM|MAINPID|MANAGERPID|NOTIFY_SOCKET|LISTEN_[A-Z]+|MEMORY_PRESSURE_[A-Z]+|SYSTEMD_[A-Z_]+)$/;
/** The runner's environment as a private file the unit reads (EnvironmentFile=), so the JIT config is never an argument `ps` shows. */
const UNIT_ENV_FILE = "unit.env";

export interface RunnerHostOptions {
  /** The runner install every job's directory is copied from (refresh-template.sh). */
  templateDir: string;
  /** Where each job's throwaway runner directory lives. Must be on the template's filesystem. */
  runsDir: string;
  /** One directory every runner uses as its tool cache (RUNNER_TOOL_CACHE), so a Node download outlives its job. */
  toolCacheDir: string;
  /** Whether any process still works inside this directory. Injected by tests. */
  isInUse?: (dir: string) => Promise<boolean>;
  /** Whether a process id is still a live process. Injected by tests. */
  isAlive?: (pid: number) => boolean;
  /** Run each runner as its own systemd unit. Absent: a child process of this one. */
  unit?: RunnerUnitOptions;
  /** Deploy-only slot pool capacity written as JOB_DEPLOY_SLOTS for deploy-slot runners. Default 1. */
  deploySlots?: number;
  /** Where a failed stop is reported. */
  log?: (line: string) => void;
}

/** Starts one throwaway runner per job from a template directory. */
export class RunnerHost {
  readonly #templateDir: string;
  readonly #runsDir: string;
  readonly #toolCacheDir: string;
  readonly #isInUse: (dir: string) => Promise<boolean>;
  readonly #isAlive: (pid: number) => boolean;
  readonly #unit: RunnerUnitOptions | undefined;
  readonly #deploySlots: number;
  readonly #log: (line: string) => void;
  /** Directories this host made. The start-up sweep runs beside the loop and must not touch them. */
  readonly #launched = new Set<string>();

  constructor(options: RunnerHostOptions) {
    this.#templateDir = options.templateDir;
    this.#runsDir = resolve(options.runsDir);
    this.#toolCacheDir = resolve(options.toolCacheDir);
    this.#isInUse = options.isInUse ?? processUsesDirectory;
    this.#isAlive = options.isAlive ?? processIsAlive;
    this.#unit = options.unit;
    this.#deploySlots = options.deploySlots ?? 1;
    this.#log = options.log ?? (() => {});
  }

  /**
   * Copies the template (hard links, so it costs inodes and not 600 MB of reads), gives the copy its own
   * .env, and starts `run.sh` with the JIT config in its environment, where `ps` cannot show it.
   */
  async launch(request: LaunchRequest): Promise<RunnerHandle> {
    const dir = this.#runDir(request.name);
    this.#launched.add(request.name);
    try {
      await access(this.#templateDir);
    } catch {
      throw new Error(`the runner template ${this.#templateDir} is missing: run services/jit-dispatcher/refresh-template.sh`);
    }
    await mkdir(this.#runsDir, { recursive: true });
    await mkdir(this.#toolCacheDir, { recursive: true });
    try {
      await run("cp", ["-al", this.#templateDir, dir]);
      await access(join(dir, "run.sh")).catch(() => {
        throw new Error(`run.sh is missing from the runner template ${this.#templateDir}`);
      });
      await this.#writeEnv(dir, request.weight, request.deploySlot === true);
      return await this.#spawn(dir, request);
    } catch (error) {
      await rm(dir, { recursive: true, force: true });
      throw error;
    }
  }

  /**
   * Removes run directories no process is using: what a crashed dispatcher left behind. Returns their names.
   * It lists the runs directory once, so it only ever removes what was already there, and it skips any
   * directory this host launched: it runs beside the loop and a fresh copy has no process in it yet.
   */
  async sweepStale(): Promise<string[]> {
    let names: string[];
    try {
      names = await readdir(this.#runsDir);
    } catch {
      return [];
    }
    const removed: string[] = [];
    for (const name of names) {
      if (!RUN_NAME.test(name) || this.#launched.has(name)) continue;
      const dir = this.#runDir(name);
      if (await this.#isInUse(dir)) continue;
      await rm(dir, { recursive: true, force: true });
      removed.push(name);
    }
    return removed;
  }

  /**
   * Removes what is in the runs directory but is not a run directory: its names never match `RUN_NAME`, so `sweepStale`
   * cannot see them. On 13 Nov 2026 that was `.local`, a 5.3 GB pnpm store and a Trivy binary left by an early job
   *. An entry goes only when it is older than `minAgeMs`, so is everything directly under it, and no
   * process works in it. Returns their names.
   */
  async pruneStrays(options: { minAgeMs: number; now?: () => number }): Promise<string[]> {
    let names: string[];
    try {
      names = await readdir(this.#runsDir);
    } catch {
      return [];
    }
    const cutoff = (options.now ?? Date.now)() - options.minAgeMs;
    const removed: string[] = [];
    for (const name of names) {
      if (RUN_NAME.test(name)) continue;
      const path = join(this.#runsDir, name);
      if ((await newestModification(path)) > cutoff) continue;
      if (await this.#isInUse(path)) continue;
      await rm(path, { recursive: true, force: true });
      removed.push(name);
    }
    return removed;
  }

  /** Whether any run directory is in use, or was started by this process and has no process in it yet. */
  async hasRunningJob(): Promise<boolean> {
    let names: string[];
    try {
      names = await readdir(this.#runsDir);
    } catch {
      return false;
    }
    for (const name of names) {
      if (!RUN_NAME.test(name)) continue;
      if (this.#launched.has(name) && (await access(this.#runDir(name)).then(() => true, () => false))) return true;
      if (await this.#isInUse(this.#runDir(name))) return true;
    }
    return false;
  }

  /**
   * Stops the runner's unit, which ends the listener and everything the job started in its cgroup. A unit that is
   * not there yet (systemd-run is still starting it) cannot be stopped by name: end the client instead, which
   * stops it being created.
   */
  async #stopUnit(unit: RunnerUnitOptions, name: string, clientPid: number): Promise<void> {
    const [command = "systemctl", ...base] = unit.systemctlCommand ?? DEFAULT_SYSTEMCTL;
    try {
      await run(command, [...base, "stop", `${name}.service`]);
    } catch (error) {
      this.#log(`${name}: systemctl stop ${name}.service failed (${error instanceof Error ? error.message.split("\n")[0] : String(error)}), ending its systemd-run instead`);
      killGroup(clientPid);
    }
  }

  #runDir(name: string): string {
    if (!RUN_NAME.test(name)) throw new Error(`runner name ${JSON.stringify(name)} is not a plain file name`);
    const dir = resolve(this.#runsDir, name);
    if (!dir.startsWith(this.#runsDir + sep)) throw new Error(`runner name ${JSON.stringify(name)} leaves the runs directory`);
    return dir;
  }

  /** The template's .env as this job's own file: its TMPDIR, the repo's slot weight for the job hooks, and the shared tool cache. */
  async #writeEnv(dir: string, weight: number, deploySlot: boolean): Promise<void> {
    const envFile = join(dir, ".env");
    const template = await readFile(envFile, "utf8").catch(() => "");
    const kept = template.split("\n").filter((line) => line !== "" && !/^(TMPDIR|JOB_SLOT_WEIGHT|JOB_SLOT_DEPLOY|JOB_DEPLOY_SLOTS|RUNNER_TOOL_CACHE|AGENT_TOOLSDIRECTORY)=/.test(line));
    // The copy's .env is a hard link to the template's. Unlink it first so the write below makes a new file.
    await rm(envFile, { force: true });
    await writeFile(
      envFile,
      [
        ...kept,
        `TMPDIR=${join(dir, "_tmp")}`,
        `JOB_SLOT_WEIGHT=${weight}`,
        ...(deploySlot ? ["JOB_SLOT_DEPLOY=1", `JOB_DEPLOY_SLOTS=${this.#deploySlots}`] : []),
        `RUNNER_TOOL_CACHE=${this.#toolCacheDir}`,
        `AGENT_TOOLSDIRECTORY=${this.#toolCacheDir}`,
        "",
      ].join("\n"),
    );
    await mkdir(join(dir, "_tmp"), { recursive: true });
  }

  async #spawn(dir: string, request: LaunchRequest): Promise<RunnerHandle> {
    const logPath = join(dir, "runner.log");
    const env: Record<string, string> = {};
    for (const [key, value] of Object.entries(process.env)) {
      if (value !== undefined && !SECRET_ENV.test(key)) env[key] = value;
    }
    for (const key of DISPATCHER_ONLY_ENV) delete env[key];
    const unit = this.#unit;
    let command: string;
    let args: string[];
    const unitEnvFile = join(dir, UNIT_ENV_FILE);
    if (unit === undefined) {
      env["ACTIONS_RUNNER_INPUT_JITCONFIG"] = request.encodedJitConfig;
      command = "bash";
      args = ["run.sh"];
    } else {
      const unitEnv = Object.fromEntries(Object.entries(env).filter(([key]) => !SYSTEMD_UNIT_ENV.test(key)));
      await writeFile(unitEnvFile, environmentFile({ ...unitEnv, ACTIONS_RUNNER_INPUT_JITCONFIG: request.encodedJitConfig }), { mode: 0o600 });
      const [runner = "systemd-run", ...runnerArgs] = unit.systemdRunCommand ?? DEFAULT_SYSTEMD_RUN;
      command = runner;
      args = [...runnerArgs, ...unitArguments(unit, request.name, dir, unitEnvFile, request.deployRunner === true), "--", "bash", "run.sh"];
    }
    const logFd = openSync(logPath, "a");
    const child = spawn(command, args, { cwd: dir, env, detached: true, stdio: ["ignore", logFd, logFd] });
    closeSync(logFd);

    let exited = false;
    let markExited: () => void = () => {};
    const exitedPromise = new Promise<void>((resolve) => {
      markExited = () => {
        exited = true;
        resolve();
      };
      child.on("exit", markExited);
      child.on("error", markExited);
    });
    child.unref();

    return {
      name: request.name,
      repo: request.repo,
      weight: request.weight,
      runnerId: request.runnerId,
      exited: exitedPromise,
      poll: async (): Promise<RunnerState> => {
        const log = await readFile(logPath, "utf8").catch(() => "");
        // Output means the unit has started and read its environment: the JIT config need not stay on disk.
        if (unit !== undefined && log !== "") await rm(unitEnvFile, { force: true });
        // The exit event is the normal signal. A process that is gone without it must not hold a slot for good.
        if (!exited && child.pid !== undefined && !this.#isAlive(child.pid)) markExited();
        return { exited, jobStarted: log.includes("Running job:") };
      },
      stop: () => {
        if (exited || child.pid === undefined) return;
        if (unit === undefined) {
          killGroup(child.pid);
          return;
        }
        void this.#stopUnit(unit, request.name, child.pid);
      },
      cleanup: async () => {
        await rm(dir, { recursive: true, force: true });
      },
    };
  }
}

/** The latest modification time of an entry and of everything directly under it, in ms. One level only: this runs on a 5 GB tree on an HDD. */
async function newestModification(path: string): Promise<number> {
  const info = await lstat(path).catch(() => undefined);
  if (info === undefined) return Number.POSITIVE_INFINITY;
  let newest = info.mtimeMs;
  if (!info.isDirectory()) return newest;
  for (const child of await readdir(path).catch(() => [])) {
    const childInfo = await lstat(join(path, child)).catch(() => undefined);
    if (childInfo !== undefined) newest = Math.max(newest, childInfo.mtimeMs);
  }
  return newest;
}

function killGroup(pid: number): void {
  try {
    process.kill(-pid, "SIGTERM");
  } catch {
    // The group is already gone.
  }
}

/**
 * The slice of one job: `homelab-ci.slice` + `jit-hub-ead99c` is `homelab-ci-jit_hub_ead99c.slice`, a child of
 * `homelab-ci.slice` by systemd's naming. systemd-oomd takes its candidates from the descendants of the
 * cgroup it watches and, on systemd 255, walks all of them past each kill that reports an error. Watching the shared
 * slice made every job in it a candidate, so one job under pressure took its neighbours with it (17 Nov 2026, 06:48
 * and 07:16 AEDT). The policy now sits on the per-job slices (config/runner-memory/homelab-ci-.slice.d-oomd.conf),
 * where the job is the only candidate. A dash in a slice name is a level of the slice tree, so the job's own dashes
 * become `_`: they must not nest the job under another repo's slice.
 */
export function jobSlice(slice: string, name: string): string {
  const parent = slice.endsWith(".slice") ? slice.slice(0, -".slice".length) : slice;
  return `${parent}-${name.replaceAll("-", "_")}.slice`;
}

/**
 * The systemd-run options that make one runner a unit of its own, with the caps and I/O class the dispatcher's own unit sets.
 * A deploy-class runner is `omit`ted from systemd-oomd's candidates. Each job has its own watched slice
 *, so the unit is the only candidate of its walk: `avoid` would only rank it and oomd would still kill it.
 * `omit` leaves it out, and its MemoryMax still caps it inside its own cgroup, not through oomd.
 */
function unitArguments(unit: RunnerUnitOptions, name: string, dir: string, envFile: string, deploy: boolean): string[] {
  const uid = process.getuid?.();
  const gid = process.getgid?.();
  if (uid === undefined || gid === undefined) throw new Error("unit isolation needs a POSIX user and group id");
  return [
    "--quiet",
    "--no-ask-password",
    "--collect",
    "--pipe",
    `--unit=${name}`,
    `--description=JIT GitHub Actions runner ${name}`,
    `--slice=${jobSlice(unit.slice, name)}`,
    `--uid=${uid}`,
    `--gid=${gid}`,
    `--working-directory=${dir}`,
    `--property=EnvironmentFile=${envFile}`,
    `--property=MemoryHigh=${unit.memoryHigh}`,
    `--property=MemoryMax=${unit.memoryMax}`,
    "--property=IOAccounting=yes",
    "--property=IOSchedulingClass=best-effort",
    "--property=IOSchedulingPriority=7",
    "--property=Nice=10",
    "--property=TimeoutStopSec=60",
    ...(deploy ? ["--property=ManagedOOMPreference=omit"] : []),
  ];
}

/**
 * An EnvironmentFile body: one `KEY="value"` per line, `\` and `"` escaped. A name systemd would not take or a value
 * that spans lines is left out, because it cannot be written faithfully.
 */
function environmentFile(env: Record<string, string>): string {
  const lines: string[] = [];
  for (const [key, value] of Object.entries(env)) {
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key) || /[\n\r\0]/.test(value)) continue;
    lines.push(`${key}="${value.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`);
  }
  return `${lines.join("\n")}\n`;
}

/** Whether signal 0 reaches the process: EPERM still means it exists. */
function processIsAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

/** A process whose working directory is inside this one. Reads /proc, so it sees only this user's processes. */
async function processUsesDirectory(dir: string): Promise<boolean> {
  let pids: string[];
  try {
    pids = (await readdir("/proc")).filter((entry) => /^[0-9]+$/.test(entry));
  } catch {
    // No /proc to read: assume busy, because removing the directory of a running job is the worse mistake.
    return true;
  }
  for (const pid of pids) {
    const cwd = await readlink(`/proc/${pid}/cwd`).catch(() => "");
    if (cwd === dir || cwd.startsWith(dir + sep)) return true;
  }
  return false;
}
