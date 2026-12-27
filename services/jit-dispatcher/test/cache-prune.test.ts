import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, stat, symlink, utimes, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";
import { pruneToolCache } from "../src/cache-prune.ts";

let tools: string;

beforeEach(async () => {
  tools = await mkdtemp(join(tmpdir(), "jit-t-app-"));
});

afterEach(async () => {
  await rm(tools, { recursive: true, force: true });
});

const MB = 1024 * 1024;

/** `<tool>/<version>/x64/` plus the `x64.complete` marker, as actions/tool-cache lays a download out. */
async function addVersion(tool: string, version: string, ageDays: number, bytes = 0): Promise<void> {
  const dir = join(tools, tool, version);
  await mkdir(join(dir, "x64"), { recursive: true });
  await writeFile(join(dir, "x64.complete"), "");
  if (bytes > 0) await writeFile(join(dir, "x64", "payload"), Buffer.alloc(bytes));
  const when = new Date(Date.now() - ageDays * 86_400_000);
  await utimes(dir, when, when);
}

const exists = (path: string): Promise<boolean> => stat(path).then(() => true, () => false);

/** Sizes by `<tool>/<version>`, so a test states them instead of writing gigabytes. */
const sizes = (table: Record<string, number>) => async (path: string): Promise<number> => {
  const key = path.slice(tools.length + 1);
  const size = table[key];
  assert.notEqual(size, undefined, `no size given for ${key}`);
  return size ?? 0;
};

test("a tool cache under its cap loses nothing", async () => {
  await addVersion("node", "20.1.0", 30);
  await addVersion("node", "22.2.0", 1);
  const removed = await pruneToolCache({ dir: tools, maxBytes: 10 * MB, busy: async () => false, sizeOf: sizes({ "node/20.1.0": 3 * MB, "node/22.2.0": 3 * MB }) });
  assert.deepEqual(removed, []);
  assert.ok(await exists(join(tools, "node", "20.1.0")));
});

test("over the cap, the oldest versions go first until it fits, and the newest stays", async () => {
  await addVersion("node", "18.0.0", 90);
  await addVersion("node", "20.1.0", 30);
  await addVersion("node", "22.2.0", 1);
  await addVersion("Python", "3.12.1", 60);
  await addVersion("Python", "3.13.0", 2);
  const table = { "node/18.0.0": 4 * MB, "node/20.1.0": 4 * MB, "node/22.2.0": 4 * MB, "Python/3.12.1": 3 * MB, "Python/3.13.0": 3 * MB };
  const removed = await pruneToolCache({ dir: tools, maxBytes: 12 * MB, busy: async () => false, sizeOf: sizes(table) });
  // 18 MB over a 12 MB cap: node 18 (90 days) leaves 14, Python 3.12 (60 days) leaves 11.
  assert.deepEqual(removed, ["node/18.0.0", "Python/3.12.1"]);
  assert.equal(await exists(join(tools, "node", "18.0.0")), false);
  assert.equal(await exists(join(tools, "Python", "3.12.1")), false);
  assert.ok(await exists(join(tools, "node", "20.1.0")));
  assert.ok(await exists(join(tools, "node", "22.2.0")));
  assert.ok(await exists(join(tools, "Python", "3.13.0")));
});

test("it stops as soon as the cache fits", async () => {
  await addVersion("node", "18.0.0", 90);
  await addVersion("node", "20.1.0", 30);
  await addVersion("node", "22.2.0", 1);
  const removed = await pruneToolCache({ dir: tools, maxBytes: 8 * MB, busy: async () => false, sizeOf: sizes({ "node/18.0.0": 3 * MB, "node/20.1.0": 3 * MB, "node/22.2.0": 3 * MB }) });
  assert.deepEqual(removed, ["node/18.0.0"]);
  assert.ok(await exists(join(tools, "node", "20.1.0")));
});

test("the newest version of a tool is never removed, even when it alone is over the cap", async () => {
  await addVersion("node", "20.1.0", 30);
  await addVersion("node", "22.2.0", 1);
  const removed = await pruneToolCache({ dir: tools, maxBytes: 1 * MB, busy: async () => false, sizeOf: sizes({ "node/20.1.0": 5 * MB, "node/22.2.0": 5 * MB }) });
  assert.deepEqual(removed, ["node/20.1.0"]);
  assert.ok(await exists(join(tools, "node", "22.2.0")));
});

test("the removed version's marker goes with it, so setup-node downloads it again rather than trusting a hollow directory", async () => {
  await addVersion("node", "18.0.0", 90);
  await addVersion("node", "22.2.0", 1);
  await pruneToolCache({ dir: tools, maxBytes: 1 * MB, busy: async () => false, sizeOf: sizes({ "node/18.0.0": 5 * MB, "node/22.2.0": 5 * MB }) });
  assert.equal(await exists(join(tools, "node", "18.0.0", "x64.complete")), false);
});

test("Trivy's binary, its generations, the refresh lock and dot entries are never touched or counted", async () => {
  await addVersion("node", "18.0.0", 90);
  await addVersion("node", "22.2.0", 1);
  await mkdir(join(tools, "trivy.generations", "20261112T132505Z"), { recursive: true });
  await symlink(join(tools, "trivy.generations", "20261112T132505Z"), join(tools, "trivy"));
  await writeFile(join(tools, ".trivy-refresh.lock"), "");
  await mkdir(join(tools, ".hidden", "old"), { recursive: true });
  // sizeOf would fail the test if it were asked about anything but the node versions.
  const removed = await pruneToolCache({ dir: tools, maxBytes: 1 * MB, busy: async () => false, sizeOf: sizes({ "node/18.0.0": 5 * MB, "node/22.2.0": 5 * MB }) });
  assert.deepEqual(removed, ["node/18.0.0"]);
  assert.ok(await exists(join(tools, "trivy.generations", "20261112T132505Z")));
  assert.ok(await exists(join(tools, "trivy")));
  assert.ok(await exists(join(tools, ".trivy-refresh.lock")));
  assert.ok(await exists(join(tools, ".hidden", "old")));
});

test("it removes nothing while a runner is working: the job's PATH may point into the cache", async () => {
  await addVersion("node", "18.0.0", 90);
  await addVersion("node", "22.2.0", 1);
  const lines: string[] = [];
  const removed = await pruneToolCache({
    dir: tools,
    maxBytes: 1 * MB,
    busy: async () => true,
    sizeOf: sizes({ "node/18.0.0": 5 * MB, "node/22.2.0": 5 * MB }),
    log: (line) => lines.push(line),
  });
  assert.deepEqual(removed, []);
  assert.ok(await exists(join(tools, "node", "18.0.0")));
  assert.match(lines.join("\n"), /over its cap.*a runner is working.*later/);
});

test("a busy check is not made while the cache fits", async () => {
  await addVersion("node", "22.2.0", 1);
  let asked = false;
  await pruneToolCache({
    dir: tools,
    maxBytes: 10 * MB,
    busy: async () => {
      asked = true;
      return true;
    },
    sizeOf: sizes({ "node/22.2.0": 1 * MB }),
  });
  assert.equal(asked, false);
});

test("a tool cache that does not exist yet is a no-op", async () => {
  assert.deepEqual(await pruneToolCache({ dir: join(tools, "missing"), maxBytes: 1, busy: async () => false }), []);
});

test("with real files and the default size probe, the oldest version is removed to fit the cap", async () => {
  await addVersion("node", "18.0.0", 90, 2 * MB);
  await addVersion("node", "22.2.0", 1, 2 * MB);
  const removed = await pruneToolCache({ dir: tools, maxBytes: 3 * MB, busy: async () => false });
  assert.deepEqual(removed, ["node/18.0.0"]);
  assert.ok(await exists(join(tools, "node", "22.2.0", "x64", "payload")));
});
