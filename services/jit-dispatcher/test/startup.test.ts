import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { housekeepingPass, scheduleHousekeeping, startUp } from "../src/startup.ts";

async function inTempDir<T>(body: (dir: string) => Promise<T>): Promise<T> {
  const dir = await mkdtemp(join(tmpdir(), "jit-startup-"));
  try {
    return await body(dir);
  } finally {
    await rm(dir, { recursive: true });
  }
}

const NOW = new Date("2026-11-06T04:27:00Z");

test("start-up beats a starting heartbeat while the stale-directory cleanup is still running", async () => {
  await inTempDir(async (dir) => {
    const file = join(dir, "heartbeat.json");
    // A cleanup that takes 118 s on the HDD, as on 6 Nov: it does not settle until the test says so.
    let finishSweep: (names: string[]) => void = () => {};
    const sweep = new Promise<string[]>((resolve) => {
      finishSweep = resolve;
    });
    const logs: string[] = [];

    const { housekeeping } = await startUp({ heartbeatFile: file, now: () => NOW, log: (line) => logs.push(line), sweep: () => sweep });

    const beat = JSON.parse(await readFile(file, "utf8")) as { pid: number; state: string; at: string; errors: string[] };
    assert.equal(beat.pid, process.pid);
    assert.equal(beat.state, "starting");
    assert.equal(beat.at, NOW.toISOString());
    assert.deepEqual(beat.errors, []);
    assert.deepEqual(logs, ["removing stale run directories in the background"]);

    finishSweep(["jit-argus-f6f984", "jit-a-app-984aff"]);
    await housekeeping;
    assert.equal(logs.at(-1), "removed 2 stale run directories: jit-argus-f6f984, jit-a-app-984aff");
  });
});

test("the starting heartbeat is written before the cleanup begins", async () => {
  await inTempDir(async (dir) => {
    const file = join(dir, "heartbeat.json");
    let seenAtSweep: string | undefined;
    const { housekeeping } = await startUp({
      heartbeatFile: file,
      now: () => NOW,
      log: () => {},
      sweep: async () => {
        seenAtSweep = await readFile(file, "utf8").catch(() => undefined);
        return [];
      },
    });
    await housekeeping;
    assert.match(seenAtSweep ?? "", /"state":"starting"/);
  });
});

test("a cleanup that finds nothing says nothing; one directory is singular", async () => {
  await inTempDir(async (dir) => {
    const quiet: string[] = [];
    const none = await startUp({ heartbeatFile: join(dir, "a.json"), now: () => NOW, log: (line) => quiet.push(line), sweep: async () => [] });
    await none.housekeeping;
    assert.deepEqual(quiet, ["removing stale run directories in the background"]);

    const one: string[] = [];
    const single = await startUp({ heartbeatFile: join(dir, "b.json"), now: () => NOW, log: (line) => one.push(line), sweep: async () => ["jit-x-1"] });
    await single.housekeeping;
    assert.equal(one.at(-1), "removed 1 stale run directory: jit-x-1");
  });
});

test("a cleanup that fails is logged and never rejects, so the dispatcher keeps polling", async () => {
  await inTempDir(async (dir) => {
    const logs: string[] = [];
    const { housekeeping } = await startUp({
      heartbeatFile: join(dir, "heartbeat.json"),
      now: () => NOW,
      log: (line) => logs.push(line),
      sweep: async () => {
        throw new Error("EBUSY: device busy");
      },
    });
    await housekeeping;
    assert.match(logs.join("\n"), /stale run-directory cleanup failed: EBUSY: device busy/);
  });
});

test("a heartbeat that cannot be written is logged and the cleanup still runs", async () => {
  await inTempDir(async (dir) => {
    const logs: string[] = [];
    let swept = false;
    const { housekeeping } = await startUp({
      heartbeatFile: "/dev/null/heartbeat.json",
      now: () => NOW,
      log: (line) => logs.push(line),
      sweep: async () => {
        swept = true;
        return [];
      },
    });
    await housekeeping;
    assert.match(logs.join("\n"), /heartbeat not written/);
    assert.equal(swept, true);
    assert.ok(dir.length > 0);
  });
});

test("after the run-directory sweep, start-up prunes the caches and logs what it removed", async () => {
  await inTempDir(async (dir) => {
    const order: string[] = [];
    const logs: string[] = [];
    const { housekeeping } = await startUp({
      heartbeatFile: join(dir, "heartbeat.json"),
      now: () => NOW,
      log: (line) => logs.push(line),
      sweep: async () => {
        order.push("sweep");
        return [];
      },
      prune: async () => {
        order.push("prune");
        return [".local", "node/18.0.0"];
      },
    });
    await housekeeping;
    assert.deepEqual(order, ["sweep", "prune"]);
    assert.equal(logs.at(-1), "pruned 2 cache entries: .local, node/18.0.0");
  });
});

test("a prune that throws is logged and does not stop anything", async () => {
  const logs: string[] = [];
  await housekeepingPass({
    log: (line) => logs.push(line),
    sweep: async () => ["jit-old-1"],
    prune: async () => {
      throw new Error("du: Input/output error");
    },
  });
  assert.deepEqual(logs, ["removed 1 stale run directory: jit-old-1", "cache prune failed: du: Input/output error"]);
});

test("a sweep that throws is logged, and the prune still runs", async () => {
  const logs: string[] = [];
  await housekeepingPass({
    log: (line) => logs.push(line),
    sweep: async () => {
      throw new Error("EACCES");
    },
    prune: async () => ["node/18.0.0"],
  });
  assert.deepEqual(logs, ["stale run-directory cleanup failed: EACCES", "pruned 1 cache entry: node/18.0.0"]);
});

test("a pass that removes nothing logs nothing, so an hourly pass does not fill the journal", async () => {
  const logs: string[] = [];
  await housekeepingPass({ log: (line) => logs.push(line), sweep: async () => [], prune: async () => [] });
  assert.deepEqual(logs, []);
});

test("the periodic housekeeping waits, runs a pass, waits again, and stops when told to", async () => {
  const stopping = new AbortController();
  const events: string[] = [];
  let passes = 0;
  await scheduleHousekeeping({
    intervalMs: 3_600_000,
    signal: stopping.signal,
    sleep: async (ms) => {
      events.push(`sleep ${ms}`);
    },
    pass: async () => {
      passes += 1;
      events.push(`pass ${passes}`);
      if (passes === 2) stopping.abort();
    },
  });
  assert.deepEqual(events, ["sleep 3600000", "pass 1", "sleep 3600000", "pass 2"]);
});

test("the periodic housekeeping runs no pass when it is told to stop during the wait", async () => {
  const stopping = new AbortController();
  let passes = 0;
  await scheduleHousekeeping({
    intervalMs: 1000,
    signal: stopping.signal,
    sleep: async () => stopping.abort(),
    pass: async () => {
      passes += 1;
    },
  });
  assert.equal(passes, 0);
});
