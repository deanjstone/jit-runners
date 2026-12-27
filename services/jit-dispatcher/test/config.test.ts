import assert from "node:assert/strict";
import { test } from "node:test";
import { parseEnrolment } from "../src/config.ts";

test("parses repos with their slot weights", () => {
  const enrolment = parseEnrolment(
    JSON.stringify({ repos: [{ repo: "deanjstone/a-app" }, { repo: "deanjstone/l-app", weight: 2 }] }),
  );
  assert.deepEqual(enrolment.repos, [
    { repo: "deanjstone/a-app", weight: 1 },
    { repo: "deanjstone/l-app", weight: 2 },
  ]);
});

test("an empty repo list is valid: the dispatcher idles", () => {
  assert.deepEqual(parseEnrolment('{"repos":[]}').repos, []);
});

test("rejects JSON that does not parse", () => {
  assert.throws(() => parseEnrolment("{nope"), /not valid JSON/);
});

test("rejects a missing repos array", () => {
  assert.throws(() => parseEnrolment("{}"), /"repos" must be an array/);
});

for (const bad of ["alpha", "deanjstone/", "/alpha", "a/b/c", "dean stone/x", "deanjstone/../x"]) {
  test(`rejects the repo name ${JSON.stringify(bad)}`, () => {
    assert.throws(() => parseEnrolment(JSON.stringify({ repos: [{ repo: bad }] })), /owner\/name/);
  });
}

for (const weight of [0, -1, 1.5, "2", null]) {
  test(`rejects the weight ${JSON.stringify(weight)}`, () => {
    assert.throws(
      () => parseEnrolment(JSON.stringify({ repos: [{ repo: "deanjstone/x", weight }] })),
      /weight/,
    );
  });
}

test("rejects the same repo twice, case-insensitively", () => {
  assert.throws(
    () => parseEnrolment(JSON.stringify({ repos: [{ repo: "deanjstone/x" }, { repo: "DeanJStone/X" }] })),
    /listed twice/,
  );
});

test("rejects a repo entry that is not an object with a repo string", () => {
  assert.throws(() => parseEnrolment(JSON.stringify({ repos: ["deanjstone/x"] })), /repos\[0\]/);
});
