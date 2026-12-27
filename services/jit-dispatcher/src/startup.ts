import type { TickSummary } from "./dispatcher.ts";
import { writeHeartbeat } from "./loop.ts";

export interface StartUpOptions {
  heartbeatFile: string;
  now: () => Date;
  log: (line: string) => void;
  /** Removes run directories nothing uses and returns their names. Hard-linked runner copies on the HDD take minutes. */
  sweep: () => Promise<string[]>;
  /** Removes what would otherwise grow without bound under ~/.cache/jit-dispatcher and returns what it removed. Runs after the sweep, never beside it. */
  prune?: () => Promise<string[]>;
}

export interface StartedUp {
  /** Settles when the cleanup has finished or failed. Never rejects. The loop does not wait for it. */
  housekeeping: Promise<void>;
}

/**
 * Reaches the first heartbeat before the slow housekeeping. deploy.sh waits a fixed time for the new
 * process to beat; the 6 Nov deploy lost that race because removing two stale run directories took 118 s
 * before the loop's first beat. The `starting` beat says the process is alive, and the
 * cleanup runs behind the loop. Its names are fixed when it lists the runs directory, so a directory the
 * loop creates afterwards is not in its list and cannot be swept from under a launch.
 */
export async function startUp(options: StartUpOptions): Promise<StartedUp> {
  const starting: TickSummary = { state: "starting", active: 0, queued: 0, started: [], errors: [] };
  try {
    await writeHeartbeat(options.heartbeatFile, starting, options.now());
  } catch (error) {
    options.log(`heartbeat not written: ${describe(error)}`);
  }
  options.log("removing stale run directories in the background");
  return { housekeeping: housekeepingPass(options) };
}

export interface HousekeepingOptions {
  log: (line: string) => void;
  sweep: () => Promise<string[]>;
  prune?: () => Promise<string[]>;
}

/** The sweep, then the prune, one after the other: the HDD takes one heavy job at a time. Logs only what it removed or what failed, and never rejects. */
export async function housekeepingPass(options: HousekeepingOptions): Promise<void> {
  try {
    const removed = await options.sweep();
    if (removed.length > 0) {
      options.log(`removed ${removed.length} stale run director${removed.length === 1 ? "y" : "ies"}: ${removed.join(", ")}`);
    }
  } catch (error) {
    options.log(`stale run-directory cleanup failed: ${describe(error)}`);
  }
  if (options.prune === undefined) return;
  try {
    const removed = await options.prune();
    if (removed.length > 0) {
      options.log(`pruned ${removed.length} cache entr${removed.length === 1 ? "y" : "ies"}: ${removed.join(", ")}`);
    }
  } catch (error) {
    options.log(`cache prune failed: ${describe(error)}`);
  }
}

export interface ScheduleHousekeepingOptions {
  intervalMs: number;
  signal: AbortSignal;
  sleep: (ms: number) => Promise<void>;
  pass: () => Promise<void>;
}

/**
 * Runs `pass` every `intervalMs` until told to stop, the next wait starting when the last pass ends, so two passes never
 * overlap. Without it the cleanup runs once per start and a dispatcher that stays up for weeks never prunes.
 */
export async function scheduleHousekeeping(options: ScheduleHousekeepingOptions): Promise<void> {
  while (!options.signal.aborted) {
    await options.sleep(options.intervalMs);
    if (options.signal.aborted) return;
    await options.pass();
  }
}

function describe(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
