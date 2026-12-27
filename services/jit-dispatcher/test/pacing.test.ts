import assert from "node:assert/strict";
import { test } from "node:test";
import { pollPacer } from "../src/pacing.ts";
import type { RateStatus } from "../src/github.ts";

const RESET_MS = 1_800_003_600_000;
const status = (state: RateStatus["state"], remaining: number, resetAtMs = RESET_MS, billed = 0): RateStatus => ({ state, remaining, limit: 5000, resetAtMs, billed });

/** The clock a pacer reads: 30 minutes before the reset unless a test moves it. */
const clock = { now: RESET_MS - 1_800_000 };

function pacerFor(read: () => RateStatus | undefined) {
  clock.now = RESET_MS - 1_800_000;
  const lines: string[] = [];
  const next = pollPacer({ status: read, normalMs: 15_000, slowMs: 60_000, log: (line) => lines.push(line), now: () => clock.now });
  return { next, lines };
}

test("polls at the normal interval while the budget is ok or unknown", () => {
  const { next, lines } = pacerFor(() => undefined);
  assert.equal(next(), 15_000);
  const ok = pacerFor(() => status("ok", 4000));
  assert.equal(ok.next(), 15_000);
  assert.deepEqual([...lines, ...ok.lines], []);
});

test("below 20% it slows to the slow interval and says so once, with the numbers and the reset", () => {
  let current = status("low", 900);
  const { next, lines } = pacerFor(() => current);
  assert.equal(next(), 60_000);
  current = status("low", 850);
  assert.equal(next(), 60_000);
  assert.equal(lines.length, 1);
  assert.match(lines[0] ?? "", /rate limit low: 900 of 5000 left/);
  assert.match(lines[0] ?? "", /60s/);
  assert.ok((lines[0] ?? "").includes(new Date(RESET_MS).toISOString()));
});

test("in the reserve it keeps the slow interval, says polling is stopped, and says so once", () => {
  let current = status("low", 900);
  const { next, lines } = pacerFor(() => current);
  next();
  current = status("reserve", 500);
  assert.equal(next(), 60_000);
  assert.equal(next(), 60_000);
  assert.equal(lines.length, 2);
  assert.match(lines[1] ?? "", /reserve/);
  assert.match(lines[1] ?? "", /500 of 5000/);
});

test("when the budget is back it returns to the normal interval and says so once", () => {
  let current: RateStatus | undefined = status("low", 900);
  const { next, lines } = pacerFor(() => current);
  next();
  current = undefined;
  assert.equal(next(), 15_000);
  assert.equal(next(), 15_000);
  assert.equal(lines.length, 2);
  assert.match(lines[1] ?? "", /back to 15s/);
});

test("a second low window is announced again", () => {
  let current: RateStatus | undefined = status("low", 900);
  const { next, lines } = pacerFor(() => current);
  next();
  current = undefined;
  next();
  current = status("low", 800, RESET_MS + 3_600_000);
  next();
  assert.equal(lines.filter((line) => /rate limit low/.test(line)).length, 2);
});

// --- slow enough to last until the reset ------------------------------------------------------

test("when a pass costs more than the slow interval allows, the interval stretches so the spare calls last to the reset", () => {
  // 900 left, 500 kept back: 400 to spend over the 30 minutes to the reset. A pass costing 100 calls: 4 passes, one every 450 s.
  let billed = 0;
  const { next } = pacerFor(() => status("low", 900, RESET_MS, billed));
  next();
  billed = 100;
  assert.equal(next(), 450_000);
});

test("a cheap pass keeps the slow interval, not a faster one", () => {
  let billed = 0;
  const { next } = pacerFor(() => status("low", 900, RESET_MS, billed));
  next();
  billed = 2;
  assert.equal(next(), 60_000);
});

test("the interval never sleeps past the reset", () => {
  let billed = 0;
  const { next } = pacerFor(() => status("low", 520, RESET_MS, billed));
  next();
  billed = 500;
  clock.now = RESET_MS - 100_000;
  assert.equal(next(), 101_000);
});

test("in the reserve it wakes at the reset, at most one slow interval away", () => {
  const { next } = pacerFor(() => status("reserve", 480));
  clock.now = RESET_MS - 20_000;
  assert.equal(next(), 21_000);
  clock.now = RESET_MS - 1_800_000;
  assert.equal(next(), 60_000);
});

// --- the deploy lane ---

const lane = (remaining: number, laneOpen: boolean): RateStatus => ({ ...status("reserve", remaining), laneOpen });

test("in the reserve with the lane open it polls at the lane interval and says deploy jobs are still served, once", () => {
  clock.now = RESET_MS - 1_800_000;
  const lines: string[] = [];
  const next = pollPacer({ status: () => lane(400, true), normalMs: 15_000, slowMs: 60_000, laneMs: 30_000, log: (line) => lines.push(line), now: () => clock.now });
  assert.equal(next(), 30_000);
  assert.equal(next(), 30_000);
  assert.equal(lines.length, 1);
  assert.match(lines[0] ?? "", /reserve: 400 of 5000 left/);
  assert.match(lines[0] ?? "", /deploy jobs are still polled every 30s/);
});

test("with the lane shut it falls back to the reserve pace and says the lane is shut", () => {
  let current = lane(400, true);
  clock.now = RESET_MS - 1_800_000;
  const lines: string[] = [];
  const next = pollPacer({ status: () => current, normalMs: 15_000, slowMs: 60_000, laneMs: 30_000, log: (line) => lines.push(line), now: () => clock.now });
  next();
  current = lane(90, false);
  assert.equal(next(), 60_000);
  assert.equal(lines.length, 2);
  assert.match(lines[1] ?? "", /deploy lane is shut/);
});

test("without a lane interval the lane polls at the normal one", () => {
  clock.now = RESET_MS - 1_800_000;
  const next = pollPacer({ status: () => lane(400, true), normalMs: 15_000, slowMs: 60_000, log: () => {}, now: () => clock.now });
  assert.equal(next(), 15_000);
});
