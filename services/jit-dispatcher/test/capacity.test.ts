import assert from "node:assert/strict";
import { chmod, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { decideStart, heldDeploySlots, heldSlots, parseIoFullAvg10, parseMemAvailableMb, parseMemoryPressure, readCapacity, readMemAvailableMb, readMemoryPressure } from "../src/capacity.ts";

const PSI = [
  "some avg10=12.50 avg60=30.00 avg300=20.00 total=123456",
  "full avg10=41.25 avg60=60.00 avg300=50.00 total=654321",
  "",
].join("\n");

test("reads the full avg10 line of /proc/pressure/io", () => {
  assert.equal(parseIoFullAvg10(PSI), 41.25);
});

test("unreadable pressure text counts as no pressure data", () => {
  assert.equal(parseIoFullAvg10("nonsense"), undefined);
});

const MEMORY_PSI = [
  "some avg10=1.00 avg60=22.50 avg300=9.00 total=123456",
  "full avg10=0.50 avg60=7.25 avg300=3.00 total=654321",
  "",
].join("\n");

test("reads the some and full avg60 lines of /proc/pressure/memory", () => {
  assert.deepEqual(parseMemoryPressure(MEMORY_PSI), { someAvg60: 22.5, fullAvg60: 7.25 });
});

test("memory pressure text missing either line counts as no data", () => {
  assert.equal(parseMemoryPressure("nonsense"), undefined);
  assert.equal(parseMemoryPressure("some avg10=1.00 avg60=2.00 avg300=3.00 total=1\n"), undefined);
});

test("MemAvailable is read from /proc/meminfo in whole MB", () => {
  const meminfo = "MemTotal:        8000000 kB\nMemFree:          100000 kB\nMemAvailable:    2560000 kB\nBuffers: 5 kB\n";
  assert.equal(parseMemAvailableMb(meminfo), 2500);
});

test("meminfo without MemAvailable counts as no data", () => {
  assert.equal(parseMemAvailableMb("MemTotal: 8000000 kB\n"), undefined);
});

test("unreadable memory files read as no data, never as an error or zero", async () => {
  assert.equal(await readMemoryPressure("/nonexistent/pressure/memory"), undefined);
  assert.equal(await readMemAvailableMb("/nonexistent/meminfo"), undefined);
});

test("memory files on disk are parsed", async () => {
  const dir = await mkdtemp(join(tmpdir(), "jit-mem-"));
  try {
    await writeFile(join(dir, "psi"), MEMORY_PSI);
    await writeFile(join(dir, "meminfo"), "MemAvailable:    3072000 kB\n");
    assert.deepEqual(await readMemoryPressure(join(dir, "psi")), { someAvg60: 22.5, fullAvg60: 7.25 });
    assert.equal(await readMemAvailableMb(join(dir, "meminfo")), 3000);
  } finally {
    await rm(dir, { recursive: true });
  }
});

const base = {
  capacity: 2,
  held: 0,
  ownWeight: 0,
  weight: 1,
  ioFullAvg10: 0,
  ioFullMax: 40,
  memory: { someAvg60: 2, fullAvg60: 0.5 } as { someAvg60: number; fullAvg60: number } | undefined,
  memoryPressureMax: 20,
  memAvailableMb: 4000 as number | undefined,
  memAvailableMinMb: 2500,
};

test("starts a job when slots are free and the disk is calm", () => {
  assert.deepEqual(decideStart(base), { start: true });
});

test("waits when every slot is taken", () => {
  assert.deepEqual(decideStart({ ...base, held: 2 }), { start: false, gate: "slots", reason: "no free slot (0 of 2 free, job needs 1)" });
});

test("a weight-2 job needs two free slots", () => {
  assert.equal(decideStart({ ...base, held: 1, weight: 2 }).start, false);
  assert.equal(decideStart({ ...base, held: 0, weight: 2 }).start, true);
});

test("a weight above the capacity is clamped to it, as job-slot.sh does", () => {
  assert.equal(decideStart({ ...base, capacity: 1, weight: 2 }).start, true);
});

test("runners started but not yet holding slots count against the free slots", () => {
  assert.equal(decideStart({ ...base, held: 0, ownWeight: 2 }).start, false);
});

test("a runner's slots are not counted twice once it holds them", () => {
  assert.equal(decideStart({ ...base, capacity: 3, held: 2, ownWeight: 2 }).start, true);
});

test("the box-wide ceiling blocks a start once deploy and regular runners reach it", () => {
  assert.deepEqual(decideStart({ ...base, capacity: 2, box: { taken: 2, ceiling: 2 } }), {
    start: false,
    gate: "slots",
    reason: "box at 2 of 2 runners (job needs 1)",
  });
});

test("the box-wide ceiling lets a start through while a runner slot remains", () => {
  assert.equal(decideStart({ ...base, capacity: 2, box: { taken: 1, ceiling: 2 } }).start, true);
});

test("waits while the disk is saturated", () => {
  const decision = decideStart({ ...base, ioFullAvg10: 55 });
  assert.equal(decision.start, false);
  assert.match(decision.start ? "" : decision.reason, /I\/O pressure 55/);
});

test("missing pressure data does not block a start", () => {
  assert.equal(decideStart({ ...base, ioFullAvg10: undefined }).start, true);
});

test("waits while memory pressure is at or above the limit", () => {
  for (const someAvg60 of [20, 35.5]) {
    const decision = decideStart({ ...base, memory: { someAvg60, fullAvg60: 4 } });
    assert.equal(decision.start, false);
    if (decision.start) continue;
    assert.equal(decision.gate, "memory-pressure");
    assert.match(decision.reason, new RegExp(`memory pressure ${someAvg60} is at or above 20`));
    assert.match(decision.reason, /full avg60 4/);
  }
});

test("starts when memory pressure is just under the limit", () => {
  assert.equal(decideStart({ ...base, memory: { someAvg60: 19.99, fullAvg60: 0 } }).start, true);
});

test("waits while MemAvailable is under the floor, and starts at the floor", () => {
  const low = decideStart({ ...base, memAvailableMb: 2499 });
  assert.equal(low.start, false);
  if (!low.start) {
    assert.equal(low.gate, "mem-available");
    assert.match(low.reason, /MemAvailable 2499 MB is under the 2500 MB floor/);
  }
  assert.equal(decideStart({ ...base, memAvailableMb: 2500 }).start, true);
});

test("unreadable memory data falls back to the other gates", () => {
  assert.equal(decideStart({ ...base, memory: undefined, memAvailableMb: undefined }).start, true);
  assert.equal(decideStart({ ...base, memory: undefined, ioFullAvg10: 55 }).start, false);
});

test("the slot and disk gates still report first", () => {
  const decision = decideStart({ ...base, held: 2, memory: { someAvg60: 90, fullAvg60: 80 }, memAvailableMb: 10 });
  assert.equal(decision.start === false && decision.gate, "slots");
});

test("capacity comes from the host file", async () => {
  const dir = await mkdtemp(join(tmpdir(), "jit-cap-"));
  try {
    const file = join(dir, "job-slots");
    await writeFile(file, "3\n");
    assert.equal(await readCapacity(file), 3);
  } finally {
    await rm(dir, { recursive: true });
  }
});

test("no capacity file means one slot, the installer's default", async () => {
  assert.equal(await readCapacity("/nonexistent/job-slots"), 1);
});

test("a capacity file that is not a positive number means one slot", async () => {
  const dir = await mkdtemp(join(tmpdir(), "jit-cap-"));
  try {
    const file = join(dir, "job-slots");
    await writeFile(file, "lots\n");
    assert.equal(await readCapacity(file), 1);
  } finally {
    await rm(dir, { recursive: true });
  }
});

test("held slots are whatever job-slot.sh held prints", async () => {
  const dir = await mkdtemp(join(tmpdir(), "jit-held-"));
  try {
    const script = join(dir, "job-slot.sh");
    await writeFile(script, '#!/usr/bin/env bash\n[ "$1" = held ] && echo 2\n');
    await chmod(script, 0o755);
    assert.equal(await heldSlots(script), 2);
  } finally {
    await rm(dir, { recursive: true });
  }
});

test("a job-slot.sh that fails is an error, never zero slots held", async () => {
  const dir = await mkdtemp(join(tmpdir(), "jit-held-"));
  try {
    const script = join(dir, "job-slot.sh");
    await writeFile(script, "#!/usr/bin/env bash\nexit 3\n");
    await chmod(script, 0o755);
    await assert.rejects(heldSlots(script), /job-slot/);
  } finally {
    await rm(dir, { recursive: true });
  }
});

test("heldDeploySlots reads job-slot.sh held-deploy and errors on failure", async () => {
  const dir = await mkdtemp(join(tmpdir(), "jit-held-deploy-"));
  try {
    const script = join(dir, "job-slot.sh");
    await writeFile(script, '#!/usr/bin/env bash\n[ "$1" = held-deploy ] && echo 1\n');
    await chmod(script, 0o755);
    assert.equal(await heldDeploySlots(script), 1);

    await writeFile(script, "#!/usr/bin/env bash\nexit 3\n");
    await assert.rejects(heldDeploySlots(script), /job-slot\.sh held-deploy failed/);
  } finally {
    await rm(dir, { recursive: true });
  }
});

test("decideStart names deploy slots when the deploy pool is full", () => {
  assert.deepEqual(
    decideStart({ ...base, capacity: 1, held: 1, pool: "deploy" }),
    { start: false, gate: "slots", reason: "no free deploy slot (0 of 1 free, job needs 1)" },
  );
});
