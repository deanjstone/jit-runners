import assert from "node:assert/strict";
import { createVerify, generateKeyPairSync } from "node:crypto";
import { test } from "node:test";
import { AppInstallationToken, appOrFallback } from "../src/app-token.ts";

const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const PEM = privateKey.export({ type: "pkcs8", format: "pem" }).toString();
const NOW = 1_800_000_000_000;

const b64 = (text: string) => Buffer.from(text, "base64url").toString("utf8");

interface Call {
  url: string;
  method: string;
  authorization: string;
}

function fakeGitHub(replies: (call: number) => { status: number; json?: unknown }) {
  const calls: Call[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const headers = (init?.headers ?? {}) as Record<string, string>;
    calls.push({ url: String(input), method: init?.method ?? "GET", authorization: headers["authorization"] ?? "" });
    const reply = replies(calls.length);
    return new Response(JSON.stringify(reply.json ?? {}), { status: reply.status });
  };
  return { fetchImpl, calls };
}

const grant = (token: string, expiresAt: number) => ({ status: 201, json: { token, expires_at: new Date(expiresAt).toISOString() } });

function source(fetchImpl: typeof fetch, clock: { now: number }) {
  return new AppInstallationToken({ appId: "12345", installationId: "678", privateKeyPem: PEM, fetch: fetchImpl, baseUrl: "https://api.github.test", now: () => clock.now });
}

test("asks for an installation token with a short-lived RS256 JWT signed by the app's key", async () => {
  const { fetchImpl, calls } = fakeGitHub(() => grant("ghs_one", NOW + 3_600_000));
  assert.equal(await source(fetchImpl, { now: NOW }).token(), "ghs_one");
  const call = calls[0];
  assert.equal(call?.method, "POST");
  assert.equal(call?.url, "https://api.github.test/app/installations/678/access_tokens");
  const jwt = (call?.authorization ?? "").replace(/^Bearer /, "");
  const [header, payload, signature] = jwt.split(".") as [string, string, string];
  assert.deepEqual(JSON.parse(b64(header)), { alg: "RS256", typ: "JWT" });
  const claims = JSON.parse(b64(payload)) as { iss: string; iat: number; exp: number };
  assert.equal(claims.iss, "12345");
  assert.ok(claims.iat <= NOW / 1000 - 30, "issued in the past, to forgive clock skew");
  assert.ok(claims.exp > NOW / 1000 && claims.exp - claims.iat <= 600, "expires within GitHub's 10 minutes");
  const verifier = createVerify("RSA-SHA256").update(`${header}.${payload}`);
  assert.ok(verifier.verify(publicKey, Buffer.from(signature, "base64url")));
});

test("the token is kept until 5 minutes before it expires, then renewed", async () => {
  const clock = { now: NOW };
  const { fetchImpl, calls } = fakeGitHub((call) => grant(`ghs_${call}`, NOW + 3_600_000));
  const app = source(fetchImpl, clock);
  assert.equal(await app.token(), "ghs_1");
  clock.now = NOW + 3_600_000 - 301_000;
  assert.equal(await app.token(), "ghs_1");
  assert.equal(calls.length, 1);
  clock.now = NOW + 3_600_000 - 299_000;
  assert.equal(await app.token(), "ghs_2");
});

test("callers that arrive together share one exchange", async () => {
  const { fetchImpl, calls } = fakeGitHub(() => grant("ghs_one", NOW + 3_600_000));
  const app = source(fetchImpl, { now: NOW });
  assert.deepEqual(await Promise.all([app.token(), app.token(), app.token()]), ["ghs_one", "ghs_one", "ghs_one"]);
  assert.equal(calls.length, 1);
});

test("a refused exchange names the status, never the key or the body, and is tried again next time", async () => {
  const { fetchImpl, calls } = fakeGitHub((call) => (call === 1 ? { status: 401, json: { message: "A JSON web token could not be decoded", secret: PEM } } : grant("ghs_ok", NOW + 3_600_000)));
  const app = source(fetchImpl, { now: NOW });
  await assert.rejects(app.token(), (error: Error) => {
    assert.match(error.message, /HTTP 401/);
    assert.match(error.message, /installation 678/);
    assert.ok(!error.message.includes("BEGIN") && !error.message.includes("decoded"));
    return true;
  });
  assert.equal(await app.token(), "ghs_ok");
  assert.equal(calls.length, 2);
});

test("a key that is not a PEM private key fails with a plain message", async () => {
  const { fetchImpl } = fakeGitHub(() => grant("x", NOW));
  const app = new AppInstallationToken({ appId: "1", installationId: "2", privateKeyPem: "not a key", fetch: fetchImpl, now: () => NOW });
  await assert.rejects(app.token(), /private key/);
});

test("an answer with no token is an error", async () => {
  const { fetchImpl } = fakeGitHub(() => ({ status: 201, json: {} }));
  await assert.rejects(source(fetchImpl, { now: NOW }).token(), /no token/);
});

// --- the fallback to the personal access token ---------------------------------------------

test("uses the app's token while it works, in its own rate-limit bucket", async () => {
  const lines: string[] = [];
  const grantFor = appOrFallback({ app: { token: async () => "ghs_app" }, pat: "ghp_pat", log: (line) => lines.push(line), now: () => NOW });
  assert.deepEqual(await grantFor(), { token: "ghs_app", bucket: "app" });
  assert.deepEqual(lines, []);
});

test("falls back to the PAT when the app cannot get a token, saying so once per 5 minutes", async () => {
  const lines: string[] = [];
  const clock = { now: NOW };
  const grantFor = appOrFallback({
    app: { token: async () => { throw new Error("POST … failed: HTTP 401"); } },
    pat: "ghp_pat",
    log: (line) => lines.push(line),
    now: () => clock.now,
  });
  assert.deepEqual(await grantFor(), { token: "ghp_pat", bucket: "pat" });
  await grantFor();
  assert.equal(lines.length, 1);
  assert.match(lines[0] ?? "", /GitHub App token unavailable \(POST … failed: HTTP 401\): using the personal access token/);
  clock.now += 301_000;
  await grantFor();
  assert.equal(lines.length, 2);
});

test("goes back to the app's token as soon as it works again", async () => {
  let working = false;
  const grantFor = appOrFallback({
    app: { token: async () => { if (!working) throw new Error("down"); return "ghs_app"; } },
    pat: "ghp_pat",
    log: () => {},
    now: () => NOW,
  });
  assert.equal((await grantFor()).bucket, "pat");
  working = true;
  assert.equal((await grantFor()).bucket, "app");
});
