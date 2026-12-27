import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fetchSecretByName, parseBwsTokenFile } from "../src/credential.ts";

test("reads BWS_ACCESS_TOKEN from the token file, with or without export and quotes", () => {
  assert.equal(parseBwsTokenFile("BWS_ACCESS_TOKEN=abc.def\n"), "abc.def");
  assert.equal(parseBwsTokenFile("export BWS_ACCESS_TOKEN='abc.def'\n"), "abc.def");
  assert.equal(parseBwsTokenFile('# note\nBWS_ACCESS_TOKEN="abc.def"\n'), "abc.def");
});

test("a token file with no BWS_ACCESS_TOKEN is an error that does not quote the file", () => {
  assert.throws(() => parseBwsTokenFile("OTHER=hunter2\n"), (error: Error) => {
    assert.match(error.message, /BWS_ACCESS_TOKEN/);
    assert.doesNotMatch(error.message, /hunter2/);
    return true;
  });
});

async function withTokenFile<T>(body: (file: string) => Promise<T>): Promise<T> {
  const dir = await mkdtemp(join(tmpdir(), "jit-cred-"));
  try {
    const file = join(dir, ".bws_token");
    await writeFile(file, "BWS_ACCESS_TOKEN=machine-token\n");
    return await body(file);
  } finally {
    await rm(dir, { recursive: true });
  }
}

test("fetches the secret whose key is the given name; the access token goes in the environment, not argv", async () => {
  await withTokenFile(async (tokenFile) => {
    const calls: { args: string[]; env: Record<string, string> }[] = [];
    const value = await fetchSecretByName("HOMELAB_JIT_DISPATCHER_TOKEN", {
      tokenFile,
      runBws: async (args, env) => {
        calls.push({ args, env });
        return JSON.stringify([
          { key: "something-else", value: "wrong" },
          { key: "HOMELAB_JIT_DISPATCHER_TOKEN", value: "ghp_the-right-one" },
        ]);
      },
    });
    assert.equal(value, "ghp_the-right-one");
    assert.equal(calls[0]?.env["BWS_ACCESS_TOKEN"], "machine-token");
    assert.ok(!calls[0]?.args.join(" ").includes("machine-token"));
  });
});

test("a missing secret names the key but never a value", async () => {
  await withTokenFile(async (tokenFile) => {
    await assert.rejects(
      fetchSecretByName("HOMELAB_JIT_DISPATCHER_TOKEN", {
        tokenFile,
        runBws: async () => JSON.stringify([{ key: "other", value: "ghp_leak-me" }]),
      }),
      (error: Error) => {
        assert.match(error.message, /HOMELAB_JIT_DISPATCHER_TOKEN/);
        assert.doesNotMatch(error.message, /ghp_leak-me|machine-token/);
        return true;
      },
    );
  });
});

test("a secret that exists but is empty is an error", async () => {
  await withTokenFile(async (tokenFile) => {
    await assert.rejects(
      fetchSecretByName("k", { tokenFile, runBws: async () => JSON.stringify([{ key: "k", value: "" }]) }),
      /empty/,
    );
  });
});

test("a bws failure does not carry bws's output into the error", async () => {
  await withTokenFile(async (tokenFile) => {
    await assert.rejects(
      fetchSecretByName("k", {
        tokenFile,
        runBws: async () => {
          throw new Error("bws: Authorization failed for token machine-token");
        },
      }),
      (error: Error) => {
        assert.match(error.message, /bws secret list failed/);
        assert.doesNotMatch(error.message, /machine-token/);
        return true;
      },
    );
  });
});
