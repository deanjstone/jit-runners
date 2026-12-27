import { mkdir, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import type { TickSummary } from "./dispatcher.ts";

/**
 * Records that the loop is alive and what its last tick saw. runner-watchdog.sh reads the file's age:
 * a stale heartbeat on an active unit is a wedged dispatcher.
 */
export async function writeHeartbeat(file: string, summary: TickSummary, at: Date): Promise<void> {
  await mkdir(dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.tmp`;
  const body = { at: at.toISOString(), pid: process.pid, ...summary };
  await writeFile(temporary, `${JSON.stringify(body)}\n`);
  await rename(temporary, file);
}

/**
 * Sleeps `ms`, or until `signal` aborts. The abort listener is removed when the timer fires: a listener left on the
 * long-lived stop signal per poll is a leak that grows for as long as the process runs.
 */
export function abortableSleep(ms: number, signal: AbortSignal): Promise<void> {
  if (signal.aborted) return Promise.resolve();
  return new Promise<void>((resolve) => {
    const onAbort = (): void => {
      clearTimeout(timer);
      resolve();
    };
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

const DEFAULT_MIN_REPOLL_MS = 1000;

export interface LoopOptions {
  tick: () => Promise<TickSummary>;
  heartbeatFile: string;
  /** The sleep between ticks; a function is read again before every sleep, so the pace can change. */
  intervalMs: number | (() => number);
  sleep: (ms: number) => Promise<void>;
  /** Settles when something worth an early tick has happened (a runner exited). Absent: the loop only sleeps. */
  wake?: () => Promise<void>;
  /** After a wake-up, wait this long before the next tick, so a wake-up that keeps firing cannot spin the loop. */
  minRepollMs?: number;
  shouldStop: () => boolean;
  log: (line: string) => void;
  now: () => Date;
}

/** Ticks until told to stop. A failing tick is logged and beaten as an error, never fatal: the next one may work. */
export async function runLoop(options: LoopOptions): Promise<void> {
  while (true) {
    let summary: TickSummary;
    try {
      summary = await options.tick();
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      options.log(`tick failed: ${message}`);
      summary = { state: "error", active: 0, queued: 0, started: [], errors: [message] };
    }
    for (const error of summary.errors) options.log(`error: ${error}`);
    try {
      await writeHeartbeat(options.heartbeatFile, summary, options.now());
    } catch (error) {
      options.log(`heartbeat not written: ${error instanceof Error ? error.message : String(error)}`);
    }
    if (options.shouldStop()) return;
    const { wake } = options;
    const intervalMs = typeof options.intervalMs === "function" ? options.intervalMs() : options.intervalMs;
    if (wake === undefined) {
      await options.sleep(intervalMs);
    } else {
      await Promise.race([
        options.sleep(intervalMs),
        wake().then(() => options.sleep(options.minRepollMs ?? DEFAULT_MIN_REPOLL_MS)),
      ]);
    }
    // A stop signal ends the sleep early; it must not buy one more tick that polls and starts a runner.
    if (options.shouldStop()) return;
  }
}
