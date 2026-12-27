import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { getEventListeners } from "node:events";
import { test } from "node:test";
import type { TickSummary } from "../src/dispatcher.ts";
import { abortableSleep, runLoop, writeHeartbeat } from "../src/loop.ts";

const summary = (overrides: Partial<TickSummary> = {}): TickSummary => ({
  state: "idle",
  active: 0,
  queued: 0,
  started: [],
  errors: [],
  ...overrides,
});

async function inTempDir<T>(body: (dir: string) => Promise<T>): Promise<T> {
  const dir = await mkdtemp(join(tmpdir(), "jit-loop-"));
  try {
    return await body(dir);
  } finally {
    await rm(dir, { recursive: true });
  }
}

test("the heartbeat is a JSON file with the time, pid and last tick, written without leaving a temp file", async () => {
  await inTempDir(async (dir) => {
    const file = join(dir, "state", "heartbeat.json");
    await writeHeartbeat(file, summary({ state: "running", active: 1, queued: 3 }), new Date("2026-11-03T10:00:00Z"));
    const beat = JSON.parse(await readFile(file, "utf8")) as Record<string, unknown>;
    assert.equal(beat["at"], "2026-11-03T10:00:00.000Z");
    assert.equal(beat["pid"], process.pid);
    assert.equal(beat["state"], "running");
    assert.equal(beat["active"], 1);
    assert.equal(beat["queued"], 3);
    assert.deepEqual(await readdir(join(dir, "state")), ["heartbeat.json"]);
  });
});

test("the loop ticks, beats and sleeps until it is told to stop", async () => {
  await inTempDir(async (dir) => {
    let ticks = 0;
    let stop = false;
    const sleeps: number[] = [];
    await runLoop({
      tick: async () => {
        ticks += 1;
        if (ticks === 3) stop = true;
        return summary({ queued: ticks });
      },
      heartbeatFile: join(dir, "heartbeat.json"),
      intervalMs: 15_000,
      sleep: async (ms) => {
        sleeps.push(ms);
      },
      shouldStop: () => stop,
      log: () => {},
      now: () => new Date("2026-11-03T10:00:00Z"),
    });
    assert.equal(ticks, 3);
    assert.deepEqual(sleeps, [15_000, 15_000]);
    assert.equal((JSON.parse(await readFile(join(dir, "heartbeat.json"), "utf8")) as { queued: number }).queued, 3);
  });
});

test("a stop that arrives during the sleep ends the loop without another tick", async () => {
  await inTempDir(async (dir) => {
    let ticks = 0;
    let stop = false;
    await runLoop({
      tick: async () => {
        ticks += 1;
        return summary();
      },
      heartbeatFile: join(dir, "heartbeat.json"),
      intervalMs: 15_000,
      sleep: async () => {
        stop = true;
      },
      shouldStop: () => stop,
      log: () => {},
      now: () => new Date("2026-11-03T10:00:00Z"),
    });
    assert.equal(ticks, 1);
  });
});

test("a tick that throws is logged and recorded in the heartbeat, and the loop carries on", async () => {
  await inTempDir(async (dir) => {
    let ticks = 0;
    let stop = false;
    const logs: string[] = [];
    await runLoop({
      tick: async () => {
        ticks += 1;
        if (ticks === 2) stop = true;
        if (ticks === 1) throw new Error("boom");
        return summary();
      },
      heartbeatFile: join(dir, "heartbeat.json"),
      intervalMs: 1,
      sleep: async () => {},
      shouldStop: () => stop,
      log: (line) => logs.push(line),
      now: () => new Date("2026-11-03T10:00:00Z"),
    });
    assert.equal(ticks, 2);
    assert.match(logs.join("\n"), /boom/);
  });
});

test("the loop reports the error of a failed tick in that tick's heartbeat", async () => {
  await inTempDir(async (dir) => {
    const file = join(dir, "heartbeat.json");
    let stop = false;
    await runLoop({
      tick: async () => {
        stop = true;
        throw new Error("boom");
      },
      heartbeatFile: file,
      intervalMs: 1,
      sleep: async () => {},
      shouldStop: () => stop,
      log: () => {},
      now: () => new Date("2026-11-03T10:00:00Z"),
    });
    const beat = JSON.parse(await readFile(file, "utf8")) as { state: string; errors: string[] };
    assert.equal(beat.state, "error");
    assert.deepEqual(beat.errors, ["boom"]);
  });
});

test("a heartbeat that cannot be written is logged, not fatal", async () => {
  await inTempDir(async (dir) => {
    const blocker = join(dir, "a-file");
    await writeFile(blocker, "not a directory");
    let stop = false;
    const logs: string[] = [];
    await runLoop({
      tick: async () => {
        stop = true;
        return summary();
      },
      heartbeatFile: join(blocker, "heartbeat.json"),
      intervalMs: 1,
      sleep: async () => {},
      shouldStop: () => stop,
      log: (line) => logs.push(line),
      now: () => new Date(),
    });
    assert.match(logs.join("\n"), /heartbeat/);
  });
});

test("a wake-up cuts the sleep short, and a floor stops it spinning", async () => {
  let ticks = 0;
  let stop = false;
  const sleeps: number[] = [];
  const woken: boolean[] = [];
  await runLoop({
    tick: async () => {
      ticks += 1;
      if (ticks === 2) stop = true;
      return summary();
    },
    heartbeatFile: "/dev/null/unused",
    intervalMs: 5000,
    minRepollMs: 700,
    // The first sleep never ends on its own; only the wake-up can end it.
    sleep: (ms) => {
      sleeps.push(ms);
      return ms === 5000 ? new Promise<void>(() => {}) : Promise.resolve();
    },
    wake: async () => {
      woken.push(true);
    },
    shouldStop: () => stop,
    log: () => {},
    now: () => new Date("2026-11-03T10:00:00Z"),
  });
  assert.equal(ticks, 2);
  assert.deepEqual(woken, [true]);
  assert.deepEqual(sleeps, [5000, 700]);
});

test("without a wake-up the loop sleeps the whole interval", async () => {
  let ticks = 0;
  const sleeps: number[] = [];
  await runLoop({
    tick: async () => {
      ticks += 1;
      return summary();
    },
    heartbeatFile: "/dev/null/unused",
    intervalMs: 5000,
    sleep: async (ms) => {
      sleeps.push(ms);
    },
    shouldStop: () => ticks === 2,
    log: () => {},
    now: () => new Date("2026-11-03T10:00:00Z"),
  });
  assert.deepEqual(sleeps, [5000]);
});

test("the interval can be a function, read again before every sleep", async () => {
  await inTempDir(async (dir) => {
    let ticks = 0;
    let stop = false;
    const sleeps: number[] = [];
    let slow = false;
    await runLoop({
      tick: async () => {
        ticks += 1;
        if (ticks === 2) slow = true;
        if (ticks === 3) stop = true;
        return summary();
      },
      heartbeatFile: join(dir, "heartbeat.json"),
      intervalMs: () => (slow ? 60_000 : 15_000),
      sleep: async (ms) => {
        sleeps.push(ms);
      },
      shouldStop: () => stop,
      log: () => {},
      now: () => new Date("2026-11-03T10:00:00Z"),
    });
    assert.deepEqual(sleeps, [15_000, 60_000]);
  });
});

test("abortableSleep leaves no abort listener behind once the timer fires", async () => {
  const controller = new AbortController();
  for (let i = 0; i < 50; i += 1) await abortableSleep(1, controller.signal);
  assert.equal(getEventListeners(controller.signal, "abort").length, 0);
});

test("abortableSleep ends early when the signal aborts, and at once when it already has", async () => {
  const controller = new AbortController();
  const started = Date.now();
  const sleeping = abortableSleep(60_000, controller.signal);
  controller.abort();
  await sleeping;
  assert.ok(Date.now() - started < 5000);
  assert.equal(getEventListeners(controller.signal, "abort").length, 0);
  await abortableSleep(60_000, controller.signal);
});
