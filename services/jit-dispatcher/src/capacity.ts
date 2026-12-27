import { execFile } from "node:child_process";
import { readFile } from "node:fs/promises";
import { promisify } from "node:util";

const run = promisify(execFile);

/** The `full avg10` figure of /proc/pressure/io: the share of the last 10 s every task was stalled on I/O. */
export function parseIoFullAvg10(text: string): number | undefined {
  const match = /^full .*\bavg10=([0-9.]+)/m.exec(text);
  return match?.[1] === undefined ? undefined : Number(match[1]);
}

/** The `some` and `full` `avg60` figures of /proc/pressure/memory, in percent. */
export interface MemoryPressure {
  someAvg60: number;
  fullAvg60: number;
}

/** Both lines of /proc/pressure/memory, or undefined when either is missing: a half reading gates nothing. */
export function parseMemoryPressure(text: string): MemoryPressure | undefined {
  const some = /^some .*\bavg60=([0-9.]+)/m.exec(text)?.[1];
  const full = /^full .*\bavg60=([0-9.]+)/m.exec(text)?.[1];
  return some === undefined || full === undefined ? undefined : { someAvg60: Number(some), fullAvg60: Number(full) };
}

/** `MemAvailable` of /proc/meminfo in whole MB: what the kernel says can be handed out without swapping. */
export function parseMemAvailableMb(text: string): number | undefined {
  const kilobytes = /^MemAvailable:\s+([0-9]+)\s*kB/m.exec(text)?.[1];
  return kilobytes === undefined ? undefined : Math.floor(Number(kilobytes) / 1024);
}

export interface StartInputs {
  /** Box-wide slot capacity (~/.config/homelab-ci/job-slots). */
  capacity: number;
  /** Slots held right now, by any runner (`job-slot.sh held`). */
  held: number;
  /** Slots' worth of runners this dispatcher started, whether or not they hold their slots yet. */
  ownWeight: number;
  /** Slots one job of the repo takes. */
  weight: number;
  /** Which slot pool this check is against; `"deploy"` names deploy-only slots in the wait reason. */
  pool?: "regular" | "deploy";
  ioFullAvg10: number | undefined;
  ioFullMax: number;
  /** Undefined when /proc/pressure/memory could not be read: the other gates still apply. */
  memory: MemoryPressure | undefined;
  /** Start nothing while memory `some avg60` is at or above this percentage. */
  memoryPressureMax: number;
  /** Undefined when /proc/meminfo could not be read. */
  memAvailableMb: number | undefined;
  /** Start nothing while MemAvailable is under this many MB. */
  memAvailableMinMb: number;
  /**
   * Runners on the whole box, both pools, against one ceiling. Undefined skips the check.
   * `taken` is the larger of slots held and slots our runners will hold, summed over the regular and deploy pools.
   */
  box?: { taken: number; ceiling: number };
}

export type StartGate = "slots" | "io" | "memory-pressure" | "mem-available";

export type StartDecision = { start: true } | { start: false; gate: StartGate; reason: string };

/**
 * Whether one more runner may start. A runner started a moment ago takes its slots only when its job
 * begins, so the busier of "slots held" and "slots our runners will hold" counts as taken.
 */
export function decideStart(inputs: StartInputs): StartDecision {
  const needed = Math.min(inputs.weight, inputs.capacity);
  const taken = Math.max(inputs.held, inputs.ownWeight);
  const free = Math.max(0, inputs.capacity - taken);
  if (free < needed) {
    const label = inputs.pool === "deploy" ? "deploy slot" : "slot";
    return { start: false, gate: "slots", reason: `no free ${label} (${free} of ${inputs.capacity} free, job needs ${needed})` };
  }
  if (inputs.box !== undefined && inputs.box.taken + needed > inputs.box.ceiling) {
    return { start: false, gate: "slots", reason: `box at ${inputs.box.taken} of ${inputs.box.ceiling} runners (job needs ${needed})` };
  }
  if (inputs.ioFullAvg10 !== undefined && inputs.ioFullAvg10 > inputs.ioFullMax) {
    return { start: false, gate: "io", reason: `I/O pressure ${inputs.ioFullAvg10} is above ${inputs.ioFullMax} (full avg10)` };
  }
  if (inputs.memory !== undefined && inputs.memory.someAvg60 >= inputs.memoryPressureMax) {
    return {
      start: false,
      gate: "memory-pressure",
      reason: `memory pressure ${inputs.memory.someAvg60} is at or above ${inputs.memoryPressureMax} (some avg60, full avg60 ${inputs.memory.fullAvg60})`,
    };
  }
  if (inputs.memAvailableMb !== undefined && inputs.memAvailableMb < inputs.memAvailableMinMb) {
    return { start: false, gate: "mem-available", reason: `MemAvailable ${inputs.memAvailableMb} MB is under the ${inputs.memAvailableMinMb} MB floor` };
  }
  return { start: true };
}

/** Capacity from the host file the job-slot hooks read; absent or unreadable means the installer's default of 1. */
export async function readCapacity(file: string): Promise<number> {
  try {
    const value = Number((await readFile(file, "utf8")).replace(/[^0-9]/g, ""));
    return Number.isInteger(value) && value >= 1 ? value : 1;
  } catch {
    return 1;
  }
}

/** Slots held now. A failing script is an error: reading it as zero would start runners onto a full box. */
export async function heldSlots(jobSlotScript: string): Promise<number> {
  return readHeld(jobSlotScript, "held");
}

/** Deploy-only slots held now. */
export async function heldDeploySlots(jobSlotScript: string): Promise<number> {
  return readHeld(jobSlotScript, "held-deploy");
}

async function readHeld(jobSlotScript: string, action: "held" | "held-deploy"): Promise<number> {
  try {
    const { stdout } = await run("bash", [jobSlotScript, action]);
    const count = Number(stdout.trim());
    if (!Number.isInteger(count) || count < 0) throw new Error(`printed ${JSON.stringify(stdout.trim())}`);
    return count;
  } catch (error) {
    throw new Error(`job-slot.sh ${action} failed: ${error instanceof Error ? error.message : String(error)}`);
  }
}

export async function readIoFullAvg10(file = "/proc/pressure/io"): Promise<number | undefined> {
  try {
    return parseIoFullAvg10(await readFile(file, "utf8"));
  } catch {
    return undefined;
  }
}

export async function readMemoryPressure(file = "/proc/pressure/memory"): Promise<MemoryPressure | undefined> {
  try {
    return parseMemoryPressure(await readFile(file, "utf8"));
  } catch {
    return undefined;
  }
}

export async function readMemAvailableMb(file = "/proc/meminfo"): Promise<number | undefined> {
  try {
    return parseMemAvailableMb(await readFile(file, "utf8"));
  } catch {
    return undefined;
  }
}
