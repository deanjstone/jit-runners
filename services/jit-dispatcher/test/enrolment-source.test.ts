import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { EnrolmentSource } from "../src/enrolment-source.ts";

async function inTempDir<T>(body: (dir: string) => Promise<T>): Promise<T> {
  const dir = await mkdtemp(join(tmpdir(), "jit-enrol-"));
  try {
    return await body(dir);
  } finally {
    await rm(dir, { recursive: true });
  }
}

test("reads the enrolment file on every call, so enrolling a repo needs no restart", async () => {
  await inTempDir(async (dir) => {
    const file = join(dir, "jit-dispatcher.json");
    const source = new EnrolmentSource(file, () => {});
    await writeFile(file, '{"repos":[{"repo":"deanjstone/a-app"}]}');
    assert.deepEqual(await source.repos(), [{ repo: "deanjstone/a-app", weight: 1 }]);
    await writeFile(file, '{"repos":[{"repo":"deanjstone/a-app"},{"repo":"deanjstone/l-app","weight":2}]}');
    assert.equal((await source.repos()).length, 2);
  });
});

test("a file that stops parsing keeps the last good list and says so", async () => {
  await inTempDir(async (dir) => {
    const file = join(dir, "jit-dispatcher.json");
    const logs: string[] = [];
    const source = new EnrolmentSource(file, (line) => logs.push(line));
    await writeFile(file, '{"repos":[{"repo":"deanjstone/a-app"}]}');
    await source.repos();
    await writeFile(file, '{"repos":[{"repo":');
    assert.deepEqual(await source.repos(), [{ repo: "deanjstone/a-app", weight: 1 }]);
    assert.match(logs.join("\n"), /keeping the last good enrolment/);
  });
});

test("a missing file serves nothing, so the dispatcher idles until the owner enrols a repo", async () => {
  await inTempDir(async (dir) => {
    const logs: string[] = [];
    const source = new EnrolmentSource(join(dir, "absent.json"), (line) => logs.push(line));
    assert.deepEqual(await source.repos(), []);
    assert.match(logs.join("\n"), /no enrolment file/);
  });
});

test("the same problem is logged once, not on every poll", async () => {
  await inTempDir(async (dir) => {
    const logs: string[] = [];
    const source = new EnrolmentSource(join(dir, "absent.json"), (line) => logs.push(line));
    await source.repos();
    await source.repos();
    assert.equal(logs.length, 1);
  });
});

test("the first read of a file that does not parse is an error, so a bad install fails loudly", async () => {
  await inTempDir(async (dir) => {
    const file = join(dir, "jit-dispatcher.json");
    await writeFile(file, "{nope");
    await assert.rejects(new EnrolmentSource(file, () => {}).repos(), /not valid JSON/);
  });
});
