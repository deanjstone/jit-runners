import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { chmod, mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { promisify } from "node:util";

const exec = promisify(execFile);
const MAIN = join(import.meta.dirname, "..", "src", "main.ts");

interface Outcome {
  code: number;
  stdout: string;
  stderr: string;
}

/** Runs main.ts against a throwaway HOME and a fake `bws`, never the box's real one. */
async function runMain(args: string[], options: { enrolment?: string; secrets?: unknown[]; env?: Record<string, string> }): Promise<Outcome> {
  const home = await mkdtemp(join(tmpdir(), "jit-main-"));
  try {
    const bin = join(home, "bin");
    await mkdir(bin);
    const secrets = options.secrets ?? [{ key: "HOMELAB_JIT_DISPATCHER_TOKEN", value: "ghp_fake-token" }];
    await writeFile(
      join(bin, "bws"),
      `#!/usr/bin/env bash\n[ -n "$BWS_ACCESS_TOKEN" ] || exit 9\ncat <<'JSON'\n${JSON.stringify(secrets)}\nJSON\n`,
    );
    await chmod(join(bin, "bws"), 0o755);
    await writeFile(join(home, ".bws_token"), "BWS_ACCESS_TOKEN=machine-token\n");
    await mkdir(join(home, ".config", "homelab-ci"), { recursive: true });
    if (options.enrolment !== undefined) {
      await writeFile(join(home, ".config", "homelab-ci", "jit-dispatcher.json"), options.enrolment);
    }
    try {
      const { stdout, stderr } = await exec(process.execPath, [MAIN, ...args], {
        env: { PATH: `${bin}:${process.env["PATH"] ?? ""}`, HOME: home, ...options.env },
        timeout: 20_000,
      });
      return { code: 0, stdout, stderr };
    } catch (error) {
      const failure = error as { code?: number; stdout?: string; stderr?: string };
      return { code: failure.code ?? 1, stdout: failure.stdout ?? "", stderr: failure.stderr ?? "" };
    }
  } finally {
    await rm(home, { recursive: true, force: true });
  }
}

test("--poll-only with nothing enrolled prints an empty queue and starts nothing", async () => {
  const outcome = await runMain(["--poll-only"], { enrolment: '{"repos":[]}' });
  assert.equal(outcome.code, 0, outcome.stderr);
  assert.deepEqual(JSON.parse(outcome.stdout), { repos: 0, queued: [] });
});

test("a missing secret fails naming the key, never a value", async () => {
  const outcome = await runMain(["--poll-only"], { enrolment: '{"repos":[]}', secrets: [{ key: "other", value: "ghp_leak" }] });
  assert.notEqual(outcome.code, 0);
  assert.match(outcome.stderr, /HOMELAB_JIT_DISPATCHER_TOKEN/);
  assert.doesNotMatch(outcome.stdout + outcome.stderr, /ghp_leak|machine-token/);
});

test("an enrolment that does not parse fails at start", async () => {
  const outcome = await runMain(["--poll-only"], { enrolment: "{nope" });
  assert.notEqual(outcome.code, 0);
  assert.match(outcome.stderr, /not valid JSON/);
});

test("the token never reaches the output", async () => {
  const outcome = await runMain(["--poll-only"], { enrolment: '{"repos":[]}' });
  assert.equal(outcome.code, 0, outcome.stderr);
  assert.doesNotMatch(outcome.stdout + outcome.stderr, /ghp_fake-token|machine-token/);
});

test("an enrolled deanjstone-hl repo with no second secret fails the preflight naming that secret, never a value", async () => {
  const outcome = await runMain(["--poll-only"], { enrolment: '{"repos":[{"repo":"deanjstone-hl/tool"}]}' });
  assert.notEqual(outcome.code, 0);
  assert.match(outcome.stderr, /HOMELAB_JIT_DISPATCHER_TOKEN_HL/);
  assert.match(outcome.stderr, /deanjstone-hl\/tool/);
  assert.doesNotMatch(outcome.stdout + outcome.stderr, /ghp_fake-token|machine-token/);
});

test("a missing second secret is harmless while no deanjstone-hl repo is enrolled", async () => {
  const outcome = await runMain(["--poll-only"], { enrolment: '{"repos":[]}', secrets: [{ key: "HOMELAB_JIT_DISPATCHER_TOKEN", value: "ghp_fake-token" }] });
  assert.equal(outcome.code, 0, outcome.stderr);
});

test("the second secret's name can be overridden and the override is the one named", async () => {
  const outcome = await runMain(["--poll-only"], {
    enrolment: '{"repos":[{"repo":"deanjstone-hl/tool"}]}',
    env: { JIT_SECRET_NAME_HL: "my-hl-token" },
  });
  assert.notEqual(outcome.code, 0);
  assert.match(outcome.stderr, /my-hl-token/);
});

test("--poll-only with no loop-state token still lists the queue and says why on stderr, not stdout", async () => {
  const outcome = await runMain(["--poll-only"], { enrolment: '{"repos":[]}', env: { JIT_LOOP_STATE_TOKEN_FILE: "/nonexistent/afk.token" } });
  assert.equal(outcome.code, 0, outcome.stderr);
  assert.deepEqual(JSON.parse(outcome.stdout), { repos: 0, queued: [] });
  assert.match(outcome.stderr, /no afk token at \/nonexistent\/afk\.token: no such file: no repo ranks as a trunk repo/);
});

test("--poll-only reads the trunk repos from loop-state and says which directives version", async () => {
  const server = createServer((request, response) => {
    request.resume();
    request.on("end", () => {
      const record = { trunk_repos: ["deanjstone/a-app"] };
      const text = JSON.stringify({ directives: { version: 35, record } });
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ jsonrpc: "2.0", id: 1, result: { content: [{ type: "text", text }] } }));
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as AddressInfo;
  const dir = await mkdtemp(join(tmpdir(), "jit-main-token-"));
  try {
    const tokenFile = join(dir, "afk.token");
    await writeFile(tokenFile, "loop-secret-token\n");
    const outcome = await runMain(["--poll-only"], {
      enrolment: '{"repos":[]}',
      env: { JIT_LOOP_STATE_URL: `http://127.0.0.1:${port}`, JIT_LOOP_STATE_TOKEN_FILE: tokenFile },
    });
    assert.equal(outcome.code, 0, outcome.stderr);
    assert.match(outcome.stderr, /trunk repos: 1 from loop-state directives v35/);
    assert.doesNotMatch(outcome.stdout + outcome.stderr, /loop-secret-token/);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    await rm(dir, { recursive: true, force: true });
  }
});
