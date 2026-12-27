import { readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import { test } from "node:test";
import { loadMachineProfile, parseMachineProfile } from "../src/machine-profile.ts";

const repoRoot = fileURLToPath(new URL("../../../", import.meta.url));
const laptop = "MACHINE_KIND=laptop\nMACHINE_SUDO=no\nMACHINE_EVENTS=push,workflow_dispatch\nMACHINE_RUNNER_LABEL=wsl2-deploy\n";
const homelab = "MACHINE_KIND=homelab\nMACHINE_SUDO=yes\nMACHINE_EVENTS=push,workflow_dispatch,schedule\nMACHINE_RUNNER_LABEL=homelab,deploy\n";

test("a laptop profile parses into its kind, sudo, events and runner label", () => {
  assert.deepEqual(parseMachineProfile(laptop), {
    kind: "laptop",
    sudo: false,
    events: ["push", "workflow_dispatch"],
    runnerLabels: ["wsl2-deploy"],
  });
});

test("a homelab profile may keep sudo for its dispatcher", () => {
  assert.equal(parseMachineProfile(homelab).sudo, true);
});

test("a laptop profile with sudo is refused", () => {
  assert.throws(() => parseMachineProfile(laptop.replace("MACHINE_SUDO=no", "MACHINE_SUDO=yes")), /sudo not allowed/);
});

test("a laptop profile with no MACHINE_SUDO line is refused", () => {
  assert.throws(() => parseMachineProfile(laptop.replace("MACHINE_SUDO=no\n", "")), /sudo not allowed/);
});

test("any profile listing pull_request is refused", () => {
  assert.throws(() => parseMachineProfile(laptop.replace("push,workflow_dispatch", "push,pull_request")), /must not include pull_request/);
  assert.throws(() => parseMachineProfile(homelab.replace("schedule", "pull_request")), /must not include pull_request/);
});

test("an unknown kind is refused", () => {
  assert.throws(() => parseMachineProfile(laptop.replace("MACHINE_KIND=laptop", "MACHINE_KIND=windows")), /MACHINE_KIND must be/);
});

test("a profile with no runner label is refused", () => {
  assert.throws(() => parseMachineProfile(laptop.replace("MACHINE_RUNNER_LABEL=wsl2-deploy", "MACHINE_RUNNER_LABEL=")), /MACHINE_RUNNER_LABEL is required/);
});

test("the committed laptop and homelab profiles parse", () => {
  assert.equal(loadMachineProfile(join(repoRoot, "config/machines/laptop.env")).kind, "laptop");
  assert.equal(loadMachineProfile(join(repoRoot, "config/machines/homelab.env")).kind, "homelab");
});

test("the laptop deploy job template runs only on the laptop's label and on no pull_request event", () => {
  const template = readFileSync(join(repoRoot, "docs/templates/laptop-deploy-job.yml"), "utf8");
  const profile = loadMachineProfile(join(repoRoot, "config/machines/laptop.env"));
  assert.match(template, new RegExp(`runs-on: \\[self-hosted, ${profile.runnerLabels[0]}\\]`));
  assert.doesNotMatch(template, /^\s*pull_request(_target)?:/m);
  assert.doesNotMatch(template, /^\s*(run|uses):.*sudo/m);
  assert.match(template, /concurrency:\s*\n\s*group:/);
});
