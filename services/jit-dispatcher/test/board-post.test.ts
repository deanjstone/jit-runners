import assert from "node:assert/strict";
import { mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { boardPoster } from "../src/board-post.ts";

const tokenFile = async (text: string): Promise<string> => {
  const dir = await mkdtemp(join(tmpdir(), "board-post-"));
  const file = join(dir, "token");
  await writeFile(file, text, { mode: 0o600 });
  return file;
};

const capture = (reply: () => Response) => {
  const seen: { url: string; init: RequestInit }[] = [];
  const fetcher = (async (url: string | URL | Request, init?: RequestInit) => {
    seen.push({ url: String(url), init: init ?? {} });
    return reply();
  }) as typeof fetch;
  return { seen, fetcher };
};

const toolResult = (text: string, isError = false) =>
  new Response(JSON.stringify({ result: { content: [{ type: "text", text }], isError } }), { status: 200 });

test("posts a board_post tool call to the board's /mcp with the device token and the repo", async () => {
  const { seen, fetcher } = capture(() => toolResult('{"ok":true}'));
  const post = boardPoster({ url: "https://board.example/", tokenFile: await tokenFile("s3cret\n"), repo: "github.com/deanjstone/jit-runners", fetch: fetcher, timeoutMs: 1000 });
  await post({ kind: "warning", importance: "high", body: "line one\n\nmore" });
  assert.equal(seen.length, 1);
  assert.equal(seen[0]?.url, "https://board.example/mcp");
  const headers = seen[0]?.init.headers as Record<string, string>;
  assert.equal(headers["authorization"], "Bearer s3cret");
  const payload = JSON.parse(String(seen[0]?.init.body)) as { method: string; params: { name: string; arguments: Record<string, unknown> } };
  assert.equal(payload.method, "tools/call");
  assert.equal(payload.params.name, "board_post");
  assert.deepEqual(payload.params.arguments, { kind: "warning", importance: "high", body: "line one\n\nmore", repo: "github.com/deanjstone/jit-runners" });
});

test("a missing or blank token file fails, naming the file and never a token", async () => {
  const { fetcher } = capture(() => toolResult("{}"));
  const missing = boardPoster({ url: "https://b", tokenFile: "/nonexistent/token", repo: "r", fetch: fetcher, timeoutMs: 1000 });
  await assert.rejects(missing({ kind: "warning", importance: "high", body: "x" }), /no board token at \/nonexistent\/token/);
  const blank = boardPoster({ url: "https://b", tokenFile: await tokenFile("  \n"), repo: "r", fetch: fetcher, timeoutMs: 1000 });
  await assert.rejects(blank({ kind: "warning", importance: "high", body: "x" }), /is blank/);
});

test("an HTTP error, a refused tool call and an unreachable board each throw with the reason", async () => {
  const file = await tokenFile("s3cret");
  const http = boardPoster({ url: "https://b", tokenFile: file, repo: "r", fetch: capture(() => new Response("nope s3cret", { status: 401 })).fetcher, timeoutMs: 1000 });
  await assert.rejects(http({ kind: "note", importance: "low", body: "x" }), (error: Error) => {
    assert.match(error.message, /HTTP 401/);
    assert.ok(!error.message.includes("s3cret"));
    return true;
  });
  const refused = boardPoster({ url: "https://b", tokenFile: file, repo: "r", fetch: capture(() => toolResult("unknown repo", true)).fetcher, timeoutMs: 1000 });
  await assert.rejects(refused({ kind: "note", importance: "low", body: "x" }), /board_post was refused: unknown repo/);
  const down = boardPoster({ url: "https://b", tokenFile: file, repo: "r", fetch: (async () => { throw new TypeError("fetch failed", { cause: { code: "ECONNREFUSED" } }); }) as typeof fetch, timeoutMs: 1000 });
  await assert.rejects(down({ kind: "note", importance: "low", body: "x" }), /board unreachable at https:\/\/b: ECONNREFUSED/);
});
