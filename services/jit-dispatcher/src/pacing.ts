import { RATE_RESERVE_CALLS, type RateStatus } from "./github.ts";

export interface PacerOptions {
  /** What the GitHub client says about the limit: the worst token's when there are several. */
  status: () => (RateStatus & { token?: string }) | undefined;
  /** The poll interval while the limit has plenty left. */
  normalMs: number;
  /** The poll interval when it is low: never faster than this. */
  slowMs: number;
  /** The poll interval in the reserve while the deploy lane is open. Default: `normalMs`. */
  laneMs?: number;
  log: (line: string) => void;
  now: () => number;
}

/** Smoothing of the cost of a pass: the weight of the newest one. */
const COST_WEIGHT = 0.5;

/**
 * Decides how long the loop sleeps between passes, from how much of the GitHub limit is left.
 *
 * Plenty left: the normal interval. Under a fifth: the slow interval, or longer when a pass costs enough that the
 * calls above the reserve would not last to the reset, so the dispatcher thins its polls out rather than spend down to
 * the reserve and go blind for the rest of the window. In the reserve: it polls nothing and wakes at the reset.
 * Each change is logged once per window.
 */
export function pollPacer(options: PacerOptions): () => number {
  let announced: string | undefined;
  let lastBilled: number | undefined;
  let passCost: number | undefined;

  const learnCost = (billed: number): void => {
    if (lastBilled !== undefined && billed >= lastBilled) {
      const delta = billed - lastBilled;
      passCost = passCost === undefined ? delta : COST_WEIGHT * delta + (1 - COST_WEIGHT) * passCost;
    }
    lastBilled = billed;
  };

  return () => {
    const status = options.status();
    if (status === undefined || status.state === "ok") {
      if (status !== undefined) learnCost(status.billed);
      if (announced !== undefined) {
        announced = undefined;
        options.log(`rate limit recovered: polling back to ${seconds(options.normalMs)}s`);
      }
      return options.normalMs;
    }
    learnCost(status.billed);
    const timeLeftMs = Math.max(0, status.resetAtMs - options.now());
    const token = status.token === undefined ? "" : ` on ${status.token}`;
    const reset = new Date(status.resetAtMs).toISOString();
    const lane = status.state === "reserve" && status.laneOpen === true;
    const key = `${status.state}${lane ? "+lane" : ""}@${status.resetAtMs}`;
    const first = announced !== key;
    announced = key;

    if (status.state === "reserve") {
      const laneMs = options.laneMs ?? options.normalMs;
      if (first && lane) {
        options.log(`warning: rate limit reserve: ${status.remaining} of ${status.limit} left${token}: polling stops to keep the last ${RATE_RESERVE_CALLS} calls for the account's other clients, but deploy jobs are still polled every ${seconds(laneMs)}s (only deploy runs, mostly free 304s), and everything resumes when the limit resets at ${reset}`);
      } else if (first) {
        options.log(`warning: rate limit reserve: ${status.remaining} of ${status.limit} left${token}: polling stops to keep the last ${RATE_RESERVE_CALLS} calls for the account's other clients, and the deploy lane is shut too: polling resumes when the limit resets at ${reset}`);
      }
      if (lane) return Math.max(1000, Math.min(laneMs, timeLeftMs + 1000));
      return Math.max(options.normalMs, Math.min(options.slowMs, timeLeftMs + 1000));
    }
    if (first) {
      options.log(`warning: rate limit low: ${status.remaining} of ${status.limit} left${token} (under 20%): polling slows to every ${seconds(options.slowMs)}s or longer until the limit resets at ${reset}`);
    }
    const spendable = status.remaining - RATE_RESERVE_CALLS;
    const lasting = passCost !== undefined && passCost > 0 ? (timeLeftMs * passCost) / spendable : 0;
    return Math.round(Math.max(options.slowMs, Math.min(lasting, timeLeftMs + 1000)));
  };
}

function seconds(ms: number): number {
  return Math.round(ms / 1000);
}
