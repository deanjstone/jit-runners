import assert from "node:assert/strict";
import { createServer, type IncomingMessage, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { loopStateReader, parseTrunkRepos, TrunkRepoSource, type TrunkRepoRead } from "../src/trunk-repos.ts";

test("reads the trunk_repos list from the record, lower-cased", () => {
  assert.deepEqual([...parseTrunkRepos({ trunk_repos: ["deanjstone/frontend", "deanjstone/n-app", "DeanJStone/Spark"] })].sort(), [
    "deanjstone/frontend",
    "deanjstone/n-app",
    "deanjstone/spark",
  ]);
});

test("an absent key or an empty list means no trunk repos", () => {
  assert.equal(parseTrunkRepos({ version: 1 }).size, 0);
  assert.equal(parseTrunkRepos({ trunk_repos: [] }).size, 0);
});

test("a trunk_repos that is not a list, or an entry that is not owner/repo, throws rather than reading as none", () => {
  assert.throws(() => parseTrunkRepos({ trunk_repos: "deanjstone/x" }), /list/);
  assert.throws(() => parseTrunkRepos({ trunk_repos: ["not a repo"] }), /owner\/repo/);
  assert.throws(() => parseTrunkRepos({ trunk_repos: [42] }), /owner\/repo/);
});

/** A loop-state that answers `directives_read` with whatever `respond` returns; records each request. */
interface FakeLoopState {
  url: string;
  requests: { headers: IncomingMessage["headers"]; body: string; path: string | undefined }[];
  close: () => Promise<void>;
}

async function fakeLoopState(respond: () => { status: number; body: string }): Promise<FakeLoopState> {
  const requests: FakeLoopState["requests"] = [];
  const server: Server = createServer((request, response) => {
    const chunks: Buffer[] = [];
    request.on("data", (chunk: Buffer) => chunks.push(chunk));
    request.on("end", () => {
      requests.push({ headers: request.headers, body: Buffer.concat(chunks).toString("utf8"), path: request.url });
      const { status, body } = respond();
      response.writeHead(status, { "content-type": "application/json" });
      response.end(body);
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  return {
    url: `http://127.0.0.1:${port}`,
    requests,
    close: () => new Promise<void>((resolve) => server.close(() => resolve())),
  };
}

function toolResult(payload: unknown, isError = false): string {
  const text = typeof payload === "string" ? payload : JSON.stringify(payload);
  const result: { content: { type: string; text: string }[]; isError?: boolean } = { content: [{ type: "text", text }] };
  if (isError) result.isError = true;
  return JSON.stringify({ jsonrpc: "2.0", id: 1, result });
}

async function withToken<T>(body: (tokenFile: string) => Promise<T>): Promise<T> {
  const dir = await mkdtemp(join(tmpdir(), "jit-trunk-"));
  try {
    const tokenFile = join(dir, "afk.token");
    await writeFile(tokenFile, "loop-secret-token\n");
    return await body(tokenFile);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

test("the reader POSTs directives_read to /mcp with the afk token and returns the list and version", async () => {
  const server = await fakeLoopState(() => ({ status: 200, body: toolResult({ directives: { version: 35, record: { trunk_repos: ["deanjstone/a-app", "deanjstone/argus"] } } }) }));
  try {
    await withToken(async (tokenFile) => {
      const read = loopStateReader({ url: server.url, tokenFile, timeoutMs: 2000 });
      const result = await read();
      assert.equal(result.version, 35);
      assert.deepEqual([...result.repos].sort(), ["deanjstone/a-app", "deanjstone/argus"]);
    });
    const [request] = server.requests;
    assert.equal(request?.path, "/mcp");
    assert.equal(request?.headers["authorization"], "Bearer loop-secret-token");
    const body = JSON.parse(request?.body ?? "{}") as { method: string; params: { name: string } };
    assert.equal(body.method, "tools/call");
    assert.equal(body.params.name, "directives_read");
  } finally {
    await server.close();
  }
});

test("the reader fails with a reason, never the token, for a missing token file", async () => {
  const read = loopStateReader({ url: "http://127.0.0.1:1", tokenFile: "/nonexistent/afk.token", timeoutMs: 500 });
  await assert.rejects(read(), /no afk token at \/nonexistent\/afk\.token/);
});

test("the reader fails for a blank token file", async () => {
  await withToken(async (tokenFile) => {
    await writeFile(tokenFile, "\n");
    await assert.rejects(loopStateReader({ url: "http://127.0.0.1:1", tokenFile, timeoutMs: 500 })(), /is blank/);
  });
});

test("the reader fails with the HTTP status, and the message never holds the token", async () => {
  const server = await fakeLoopState(() => ({ status: 401, body: '{"error":"bad token"}' }));
  try {
    await withToken(async (tokenFile) => {
      const read = loopStateReader({ url: server.url, tokenFile, timeoutMs: 2000 });
      await assert.rejects(read(), (error: Error) => /HTTP 401/.test(error.message) && !error.message.includes("loop-secret-token"));
    });
  } finally {
    await server.close();
  }
});

test("the reader fails when loop-state is unreachable, saying where", async () => {
  const server = await fakeLoopState(() => ({ status: 200, body: "" }));
  const url = server.url;
  await server.close();
  await withToken(async (tokenFile) => {
    await assert.rejects(loopStateReader({ url, tokenFile, timeoutMs: 500 })(), (error: Error) => error.message.includes(`loop-state unreachable at ${url}`));
  });
});

test("the reader fails when loop-state holds no directives yet, or refuses the call, or answers something else", async () => {
  const cases: [string, string, RegExp][] = [
    ["no directives", toolResult({ directives: null }), /no directives yet/],
    ["a refusal", toolResult("tool not allowed for this role", true), /refused: tool not allowed/],
    ["not a tool result", '{"hello":"world"}', /something other than a tool result/],
    ["text that is not JSON", toolResult("oops"), /not JSON/],
    ["a record with a bad trunk_repos", toolResult({ directives: { version: 3, record: { trunk_repos: ["nope"] } } }), /owner\/repo/],
    ["no version", toolResult({ directives: { record: {} } }), /version/],
  ];
  for (const [label, body, expected] of cases) {
    const server = await fakeLoopState(() => ({ status: 200, body }));
    try {
      await withToken(async (tokenFile) => {
        await assert.rejects(loopStateReader({ url: server.url, tokenFile, timeoutMs: 2000 })(), expected, label);
      });
    } finally {
      await server.close();
    }
  }
});

/** A reader the test steers, and a clock the test advances: nothing here waits on real time. */
function steered(): { read: TrunkRepoRead; calls: () => number; answer: (next: { version: number; repos: string[] } | Error) => void } {
  let next: { version: number; repos: string[] } | Error = { version: 1, repos: [] };
  let calls = 0;
  return {
    read: async () => {
      calls += 1;
      if (next instanceof Error) throw next;
      return { version: next.version, repos: new Set(next.repos) };
    },
    calls: () => calls,
    answer: (value) => {
      next = value;
    },
  };
}

function clock(): { now: () => number; advance: (ms: number) => void } {
  let at = 1_000_000;
  return { now: () => at, advance: (ms) => void (at += ms) };
}

test("the source reads on the first call and then at most once per refresh interval", async () => {
  const reader = steered();
  const time = clock();
  const source = new TrunkRepoSource({ read: reader.read, log: () => {}, now: time.now, refreshMs: 30_000 });
  reader.answer({ version: 1, repos: ["deanjstone/n-app"] });
  assert.deepEqual([...(await source.repos())], ["deanjstone/n-app"]);
  reader.answer({ version: 2, repos: ["deanjstone/n-app", "deanjstone/spark"] });
  time.advance(29_999);
  assert.equal((await source.repos()).size, 1);
  assert.equal(reader.calls(), 1);
  time.advance(1);
  assert.equal((await source.repos()).size, 2);
  assert.equal(reader.calls(), 2);
});

test("the source says when the list it holds changes, with the directives version, and not on a re-read of the same list", async () => {
  const reader = steered();
  const time = clock();
  const logs: string[] = [];
  const source = new TrunkRepoSource({ read: reader.read, log: (line) => logs.push(line), now: time.now, refreshMs: 10 });
  reader.answer({ version: 35, repos: ["deanjstone/a-app"] });
  await source.repos();
  time.advance(10);
  await source.repos();
  assert.equal(logs.length, 1);
  assert.match(logs[0] ?? "", /trunk repos: 1 from loop-state directives v35/);
  reader.answer({ version: 36, repos: ["deanjstone/a-app", "deanjstone/argus"] });
  time.advance(10);
  await source.repos();
  assert.equal(logs.length, 2);
  assert.match(logs[1] ?? "", /trunk repos: 2 from loop-state directives v36/);
});

test("a read that fails from the start means no trunk repos and says why, once", async () => {
  const reader = steered();
  const time = clock();
  const logs: string[] = [];
  const source = new TrunkRepoSource({ read: reader.read, log: (line) => logs.push(line), now: time.now, refreshMs: 10 });
  reader.answer(new Error("loop-state unreachable at http://127.0.0.1:3791: refused"));
  assert.equal((await source.repos()).size, 0);
  time.advance(10);
  assert.equal((await source.repos()).size, 0);
  assert.equal(logs.length, 1);
  assert.match(logs[0] ?? "", /loop-state unreachable at http:\/\/127\.0\.0\.1:3791: refused: no repo ranks as a trunk repo/);
});

test("a read that fails after a good one keeps the last good list, says so once, and says when it recovers", async () => {
  const reader = steered();
  const time = clock();
  const logs: string[] = [];
  const source = new TrunkRepoSource({ read: reader.read, log: (line) => logs.push(line), now: time.now, refreshMs: 10 });
  reader.answer({ version: 35, repos: ["deanjstone/a-app"] });
  await source.repos();
  reader.answer(new Error("loop-state answered HTTP 503: down"));
  time.advance(10);
  assert.deepEqual([...(await source.repos())], ["deanjstone/a-app"]);
  time.advance(10);
  assert.deepEqual([...(await source.repos())], ["deanjstone/a-app"]);
  assert.equal(logs.length, 2);
  assert.match(logs[1] ?? "", /HTTP 503: down: keeping the last good trunk-repo list \(directives v35\)/);
  reader.answer({ version: 35, repos: ["deanjstone/a-app"] });
  time.advance(10);
  await source.repos();
  assert.equal(logs.length, 3);
  assert.match(logs[2] ?? "", /trunk repos: 1 from loop-state directives v35/);
});

test("a failed read is not retried until the refresh interval passes, so a hung loop-state cannot stall every tick", async () => {
  const reader = steered();
  const time = clock();
  const source = new TrunkRepoSource({ read: reader.read, log: () => {}, now: time.now, refreshMs: 30_000 });
  reader.answer(new Error("loop-state unreachable at x: timed out"));
  await source.repos();
  await source.repos();
  time.advance(29_999);
  await source.repos();
  assert.equal(reader.calls(), 1);
  time.advance(1);
  await source.repos();
  assert.equal(reader.calls(), 2);
});
