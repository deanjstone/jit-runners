import assert from "node:assert/strict";
import { chmod, mkdir, mkdtemp, readFile, rm, stat, utimes, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, test } from "node:test";
import { RunnerHost } from "../src/runner-host.ts";

let root: string;
let template: string;
let runs: string;
let tools: string;

/** A stand-in for the runner install: run.sh records how it was started, then does what the test says. */
async function writeTemplate(runScript: string): Promise<void> {
  await mkdir(join(template, "bin"), { recursive: true });
  await writeFile(join(template, "bin", "Runner.Listener"), "binary");
  await writeFile(join(template, "run.sh"), `#!/usr/bin/env bash\n${runScript}\n`);
  await chmod(join(template, "run.sh"), 0o755);
  await writeFile(
    join(template, ".env"),
    ["PATH=/fnm/bin:/usr/bin", `TMPDIR=${template}/_tmp`, "JOB_SLOT_WEIGHT=9", "GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=300", ""].join("\n"),
  );
}

beforeEach(async () => {
  root = await mkdtemp(join(tmpdir(), "jit-host-"));
  template = join(root, "template");
  runs = join(root, "runs");
  tools = join(root, "tool-cache");
  await mkdir(template, { recursive: true });
});

afterEach(async () => {
  await rm(root, { recursive: true, force: true });
});

const request = (overrides: Partial<{ name: string; weight: number; deploySlot: boolean; deployRunner: boolean }> = {}) => ({
  name: "jit-a-app-1",
  repo: "deanjstone/a-app",
  weight: 2,
  runnerId: 21,
  encodedJitConfig: "SECRETCFG",
  ...overrides,
});

async function waitFor(check: () => Promise<boolean>, what: string): Promise<void> {
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
  assert.fail(`timed out waiting for ${what}`);
}

test("the run directory is a hard-link copy of the template", async () => {
  await writeTemplate("sleep 0.2");
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  const original = await stat(join(template, "bin", "Runner.Listener"));
  const copy = await stat(join(runs, "jit-a-app-1", "bin", "Runner.Listener"));
  assert.equal(copy.ino, original.ino);
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
});

test("its .env is its own file: TMPDIR is its own, the weight is the repo's, the template is untouched", async () => {
  await writeTemplate("sleep 0.2");
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  const env = await readFile(join(runs, "jit-a-app-1", ".env"), "utf8");
  assert.match(env, new RegExp(`^TMPDIR=${join(runs, "jit-a-app-1", "_tmp")}$`, "m"));
  assert.match(env, /^JOB_SLOT_WEIGHT=2$/m);
  assert.doesNotMatch(env, /JOB_SLOT_WEIGHT=9/);
  assert.match(env, /^PATH=\/fnm\/bin:\/usr\/bin$/m);
  assert.match(env, /^GITHUB_ACTIONS_RUNNER_CHANNEL_TIMEOUT=300$/m);
  assert.equal((await stat(join(runs, "jit-a-app-1", "_tmp"))).isDirectory(), true);
  assert.match(await readFile(join(template, ".env"), "utf8"), /JOB_SLOT_WEIGHT=9/);
  assert.doesNotMatch(env, /^JOB_SLOT_DEPLOY=/m);
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
});

test("a deploy-slot launch writes JOB_SLOT_DEPLOY=1 and JOB_DEPLOY_SLOTS into .env", async () => {
  await writeTemplate("sleep 0.2");
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, deploySlots: 2 }).launch(
    request({ name: "jit-p-app-deploy", deploySlot: true }),
  );
  const env = await readFile(join(runs, "jit-p-app-deploy", ".env"), "utf8");
  assert.match(env, /^JOB_SLOT_DEPLOY=1$/m);
  assert.match(env, /^JOB_DEPLOY_SLOTS=2$/m);
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
});

test("the JIT config reaches the runner through its environment, not its arguments", async () => {
  await writeTemplate('echo "args=$#" > seen.txt; echo "cfg=$ACTIONS_RUNNER_INPUT_JITCONFIG" >> seen.txt');
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  await waitFor(async () => (await handle.poll()).exited, "exit");
  assert.equal(await readFile(join(runs, "jit-a-app-1", "seen.txt"), "utf8"), "args=0\ncfg=SECRETCFG\n");
  await handle.cleanup();
});

test("the runner does not inherit the dispatcher's credentials", async () => {
  await writeTemplate('echo "gh=${GH_TOKEN:-unset} bws=${BWS_ACCESS_TOKEN:-unset}" > seen.txt');
  process.env["GH_TOKEN"] = "leak-me";
  process.env["BWS_ACCESS_TOKEN"] = "leak-me-too";
  try {
    const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
    await waitFor(async () => (await handle.poll()).exited, "exit");
    assert.equal(await readFile(join(runs, "jit-a-app-1", "seen.txt"), "utf8"), "gh=unset bws=unset\n");
    await handle.cleanup();
  } finally {
    delete process.env["GH_TOKEN"];
    delete process.env["BWS_ACCESS_TOKEN"];
  }
});

test("the runner does not inherit the dispatcher's NODE_ENV, which would break React's act in a job's tests", async () => {
  await writeTemplate('echo "node_env=${NODE_ENV-unset} path=${PATH:+set}" > seen.txt');
  const previous = process.env["NODE_ENV"];
  process.env["NODE_ENV"] = "production";
  try {
    const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
    await waitFor(async () => (await handle.poll()).exited, "exit");
    assert.equal(await readFile(join(runs, "jit-a-app-1", "seen.txt"), "utf8"), "node_env=unset path=set\n");
    await handle.cleanup();
  } finally {
    if (previous === undefined) delete process.env["NODE_ENV"];
    else process.env["NODE_ENV"] = previous;
  }
});

test("the runner does not inherit the dispatcher's NODE_OPTIONS, whose 160 MB heap cap would OOM a job's node builds", async () => {
  await writeTemplate('echo "node_options=${NODE_OPTIONS-unset} path=${PATH:+set}" > seen.txt');
  const previous = process.env["NODE_OPTIONS"];
  process.env["NODE_OPTIONS"] = "--max-old-space-size=160";
  try {
    const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
    await waitFor(async () => (await handle.poll()).exited, "exit");
    assert.equal(await readFile(join(runs, "jit-a-app-1", "seen.txt"), "utf8"), "node_options=unset path=set\n");
    await handle.cleanup();
  } finally {
    if (previous === undefined) delete process.env["NODE_OPTIONS"];
    else process.env["NODE_OPTIONS"] = previous;
  }
});

test("poll reports the job once the runner logs it, and the exit once the process ends", async () => {
  await writeTemplate('echo "2026-11-03 10:00:00Z: Listening for Jobs"; sleep 0.3; echo "2026-11-03 10:00:05Z: Running job: Build"; sleep 0.3');
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  assert.equal((await handle.poll()).jobStarted, false);
  await waitFor(async () => (await handle.poll()).jobStarted, "the job to start");
  assert.equal((await handle.poll()).exited, false);
  await waitFor(async () => (await handle.poll()).exited, "exit");
  assert.equal((await handle.poll()).jobStarted, true);
  await handle.cleanup();
});

test("cleanup removes the run directory", async () => {
  await writeTemplate("true");
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
  await assert.rejects(stat(join(runs, "jit-a-app-1")), /ENOENT/);
});

test("stop ends a runner that is waiting for a job, and its whole process group", async () => {
  await writeTemplate("sleep 60 & wait");
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  handle.stop();
  await waitFor(async () => (await handle.poll()).exited, "exit after stop");
  await handle.cleanup();
});

test("a runner name that would leave the runs directory is refused", async () => {
  await writeTemplate("true");
  await assert.rejects(new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request({ name: "../escape" })), /runner name/);
});

test("a missing template says to run refresh-template.sh", async () => {
  await assert.rejects(
    new RunnerHost({ templateDir: join(root, "no-template"), runsDir: runs, toolCacheDir: tools }).launch(request()),
    /refresh-template\.sh/,
  );
});

test("a failed launch leaves no run directory behind", async () => {
  await writeTemplate("true");
  await rm(join(template, "run.sh"));
  await assert.rejects(new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request()), /run\.sh/);
  await assert.rejects(stat(join(runs, "jit-a-app-1")), /ENOENT/);
});

test("sweepStale removes run directories nothing is using and keeps the busy ones", async () => {
  await mkdir(join(runs, "jit-old-1"), { recursive: true });
  await mkdir(join(runs, "jit-busy-2"), { recursive: true });
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async (dir) => dir.endsWith("jit-busy-2") });
  const removed = await host.sweepStale();
  assert.deepEqual(removed, ["jit-old-1"]);
  await stat(join(runs, "jit-busy-2"));
  await assert.rejects(stat(join(runs, "jit-old-1")), /ENOENT/);
});

test("sweepStale never removes a directory this host launched, even before a process works in it", async () => {
  await writeTemplate("sleep 0.5");
  await mkdir(join(runs, "jit-old-1"), { recursive: true });
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async () => false });
  const handle = await host.launch(request({ name: "jit-a-app-1" }));
  const removed = await host.sweepStale();
  assert.deepEqual(removed, ["jit-old-1"]);
  await stat(join(runs, "jit-a-app-1"));
  // Poll, don't await handle.exited: the child is unref'd, so a bare await can outlive the event loop on a quiet runner.
  await waitFor(async () => (await handle.poll()).exited, "exit");
});

test("sweepStale on a runs directory that does not exist yet is a no-op", async () => {
  assert.deepEqual(await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).sweepStale(), []);
});

const DAY_MS = 86_400_000;

/** A directory and everything directly under it dated `ageDays` ago, as a leftover that nothing has touched since. */
async function writeStray(name: string, ageDays: number, children: string[] = ["share"]): Promise<void> {
  const dir = join(runs, name);
  await mkdir(dir, { recursive: true });
  const when = new Date(Date.now() - ageDays * DAY_MS);
  for (const child of children) {
    await mkdir(join(dir, child), { recursive: true });
    await utimes(join(dir, child), when, when);
  }
  await utimes(dir, when, when);
}

const exists = (path: string): Promise<boolean> => stat(path).then(() => true, () => false);

test("pruneStrays removes an old entry that is not a run directory: the 5.3 GB `.local` that sweepStale could never match", async () => {
  await writeStray(".local", 7, ["bin", "share"]);
  await writeStray("jit-old-1", 7);
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async () => false });
  const removed = await host.pruneStrays({ minAgeMs: 2 * DAY_MS });
  assert.deepEqual(removed, [".local"]);
  assert.equal(await exists(join(runs, ".local")), false);
  // A run directory is sweepStale's, not this one's.
  assert.ok(await exists(join(runs, "jit-old-1")));
});

test("pruneStrays keeps a stray younger than the minimum age", async () => {
  await writeStray(".local", 1);
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async () => false });
  assert.deepEqual(await host.pruneStrays({ minAgeMs: 2 * DAY_MS }), []);
  assert.ok(await exists(join(runs, ".local")));
});

test("pruneStrays keeps an old stray when something under it changed recently", async () => {
  await writeStray(".local", 7, ["bin", "share"]);
  const recent = new Date();
  await utimes(join(runs, ".local", "share"), recent, recent);
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async () => false });
  assert.deepEqual(await host.pruneStrays({ minAgeMs: 2 * DAY_MS }), []);
  assert.ok(await exists(join(runs, ".local", "share")));
});

test("pruneStrays keeps a stray a process works in", async () => {
  await writeStray(".local", 7);
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async (dir) => dir.endsWith(".local") });
  assert.deepEqual(await host.pruneStrays({ minAgeMs: 2 * DAY_MS }), []);
  assert.ok(await exists(join(runs, ".local")));
});

test("pruneStrays on a runs directory that does not exist yet is a no-op", async () => {
  assert.deepEqual(await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).pruneStrays({ minAgeMs: 1 }), []);
});

test("hasRunningJob is true while any run directory has a process in it, and ignores strays", async () => {
  await mkdir(join(runs, "jit-busy-2"), { recursive: true });
  await mkdir(join(runs, ".local"), { recursive: true });
  const busy = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async (dir) => dir.endsWith("jit-busy-2") });
  assert.equal(await busy.hasRunningJob(), true);
  const strayOnly = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async (dir) => dir.endsWith(".local") });
  assert.equal(await strayOnly.hasRunningJob(), false);
});

test("hasRunningJob counts a directory this host launched even before a process works in it", async () => {
  await writeTemplate("sleep 0.5");
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isInUse: async () => false });
  const handle = await host.launch(request({ name: "jit-a-app-1" }));
  assert.equal(await host.hasRunningJob(), true);
  await waitFor(async () => (await handle.poll()).exited, "exit");
});

test("hasRunningJob on a runs directory that does not exist yet is false", async () => {
  assert.equal(await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).hasRunningJob(), false);
});

test("every runner shares one tool cache outside its own _work, so setup-node stops downloading Node each job", async () => {
  await writeTemplate("sleep 0.2");
  const host = new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools });
  const first = await host.launch(request({ name: "jit-a-app-1" }));
  const second = await host.launch(request({ name: "jit-a-app-2" }));
  for (const name of ["jit-a-app-1", "jit-a-app-2"]) {
    const env = await readFile(join(runs, name, ".env"), "utf8");
    assert.match(env, new RegExp(`^RUNNER_TOOL_CACHE=${tools}$`, "m"));
    assert.match(env, new RegExp(`^AGENT_TOOLSDIRECTORY=${tools}$`, "m"));
    assert.ok(!tools.startsWith(join(runs, name)), "the tool cache is inside the run directory");
  }
  assert.equal((await stat(tools)).isDirectory(), true);
  await waitFor(async () => (await first.poll()).exited && (await second.poll()).exited, "exit");
  await first.cleanup();
  await second.cleanup();
  assert.equal((await stat(tools)).isDirectory(), true, "cleanup removed the shared tool cache");
});

test("a template that already sets a tool cache does not keep it", async () => {
  await writeTemplate("sleep 0.2");
  await writeFile(join(template, ".env"), ["PATH=/x", "RUNNER_TOOL_CACHE=/old/_work/_tool", "AGENT_TOOLSDIRECTORY=/old", ""].join("\n"));
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  const env = await readFile(join(runs, "jit-a-app-1", ".env"), "utf8");
  assert.equal(env.match(/^RUNNER_TOOL_CACHE=/gm)?.length, 1);
  assert.match(env, new RegExp(`^RUNNER_TOOL_CACHE=${tools}$`, "m"));
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
});

test("the handle's exited promise settles when the process ends", async () => {
  await writeTemplate("sleep 0.1");
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  // The runner is unref'd, so a bare await would let the test process exit first: hold the event loop open.
  const keepAlive = setTimeout(() => {}, 5000);
  await handle.exited;
  clearTimeout(keepAlive);
  assert.equal((await handle.poll()).exited, true);
  await handle.cleanup();
});

test("a runner whose process is gone without an exit event reads as exited on the next poll", async () => {
  await writeTemplate("sleep 30");
  let alive = true;
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools, isAlive: () => alive }).launch(request());
  assert.equal((await handle.poll()).exited, false);
  alive = false;
  assert.equal((await handle.poll()).exited, true);
  await handle.exited;
  handle.stop();
  await handle.cleanup();
});

test("a runner whose process is alive does not read as exited", async () => {
  await writeTemplate("sleep 30");
  const handle = await new RunnerHost({ templateDir: template, runsDir: runs, toolCacheDir: tools }).launch(request());
  assert.equal((await handle.poll()).exited, false);
  handle.stop();
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
});

/**
 * Unit isolation: a stand-in for `sudo -n systemd-run` and `sudo -n systemctl`. The fake systemd-run
 * records its arguments, loads the unit's EnvironmentFile the way systemd would, and runs the command after
 * `--` in the working directory; the fake systemctl records what it was asked.
 */
/** What systemd does with an EnvironmentFile: read KEY="value" lines literally (no expansion, `\\` and `"` unescaped), then run the command with exactly that environment. */
const FAKE_UNIT_LOADER = [
  "const fs = require(\"fs\");",
  "const [file, ...command] = process.argv.slice(1);",
  "const env = {};",
  "if (file) for (const line of fs.readFileSync(file, \"utf8\").split(\"\\n\")) { const match = /^([A-Za-z_][A-Za-z0-9_]*)=\"(.*)\"$/.exec(line); if (match) env[match[1]] = match[2].replace(/\\\\([\"\\\\])/g, \"$1\"); }",
  "const result = require(\"child_process\").spawnSync(command[0], command.slice(1), { env, stdio: \"inherit\" });",
  "process.exitCode = result.status ?? 1;",
].join(" ");

async function writeFakeSystemd(): Promise<{ systemdRun: string[]; systemctl: string[]; calls: string }> {
  const calls = join(root, "calls.log");
  const bin = join(root, "fake-bin");
  await mkdir(bin, { recursive: true });
  await writeFile(
    join(bin, "systemd-run"),
    [
      "#!/usr/bin/env bash",
      `printf 'systemd-run' >> ${calls}; for a in "$@"; do printf ' [%s]' "$a" >> ${calls}; done; echo >> ${calls}`,
      "[ -z \"$FAKE_SYSTEMD_RUN_FAIL\" ] || { echo \"Failed to start transient service: boom\" >&2; exit 1; }",
      "workdir=.; envfile=",
      'while [ $# -gt 0 ]; do',
      '  case "$1" in',
      '    --working-directory=*) workdir="${1#*=}" ;;',
      '    --property=EnvironmentFile=*) envfile="${1#--property=EnvironmentFile=}" ;;',
      "    --) shift; break ;;",
      "  esac",
      "  shift",
      "done",
      'cd "$workdir"',
      `echo $$ > ${join(root, "unit.pid")}`,
      "exec node -e '" + FAKE_UNIT_LOADER + "' \"$envfile\" \"$@\"",
      "",
    ].join("\n"),
  );
  await writeFile(join(bin, "systemctl"), `#!/usr/bin/env bash\nprintf 'systemctl' >> ${calls}; for a in "$@"; do printf ' [%s]' "$a" >> ${calls}; done; echo >> ${calls}\n[ -z "$FAKE_SYSTEMCTL_FAIL" ] || exit 5\n[ "$1" != stop ] || kill -TERM -- -"$(cat ${join(root, "unit.pid")})"\n`);
  await chmod(join(bin, "systemd-run"), 0o755);
  await chmod(join(bin, "systemctl"), 0o755);
  return { systemdRun: [join(bin, "systemd-run")], systemctl: [join(bin, "systemctl")], calls };
}

const unitOptions = { slice: "homelab-ci.slice", memoryHigh: "3G", memoryMax: "4G" };

async function unitHost(extra: { log?: (line: string) => void } = {}) {
  const fake = await writeFakeSystemd();
  const host = new RunnerHost({
    templateDir: template,
    runsDir: runs,
    toolCacheDir: tools,
    unit: { ...unitOptions, systemdRunCommand: fake.systemdRun, systemctlCommand: fake.systemctl },
    ...extra,
  });
  return { host, calls: fake.calls };
}

test("unit mode: the runner is its own transient unit under the CI slice, with the caps a standing runner had", async () => {
  await writeTemplate("sleep 0.2");
  const { host, calls } = await unitHost();
  const handle = await host.launch(request());
  await waitFor(async () => (await handle.poll()).exited, "exit");
  const line = (await readFile(calls, "utf8")).split("\n").find((entry) => entry.startsWith("systemd-run")) ?? "";
  for (const expected of [
    "[--unit=jit-a-app-1]",
    "[--slice=homelab-ci-jit_a_app_1.slice]",
    "[--collect]",
    "[--pipe]",
    `[--uid=${process.getuid?.()}]`,
    `[--gid=${process.getgid?.()}]`,
    `[--working-directory=${join(runs, "jit-a-app-1")}]`,
    "[--property=MemoryHigh=3G]",
    "[--property=MemoryMax=4G]",
    "[--property=Nice=10]",
    "[--property=IOSchedulingClass=best-effort]",
    "[--property=IOSchedulingPriority=7]",
    "[--property=TimeoutStopSec=60]",
  ]) {
    assert.ok(line.includes(expected), `${expected} missing from: ${line}`);
  }
  assert.match(line, /\[--\] \[bash\] \[run\.sh\]$/);
  await handle.cleanup();
});

test("unit mode: each job gets a slice of its own under the CI slice, so oomd's candidate walk reaches that job alone", async () => {
  await writeTemplate("sleep 0.1");
  const { host, calls } = await unitHost();
  const handle = await host.launch(request({ name: "jit-hub-ead99c" }));
  await waitFor(async () => (await handle.poll()).exited, "exit");
  const line = (await readFile(calls, "utf8")).split("\n").find((entry) => entry.startsWith("systemd-run")) ?? "";
  // A dash in a slice name is a level of the slice tree, so the job's name has none: `-` becomes `_`.
  assert.ok(line.includes("[--slice=homelab-ci-jit_hub_ead99c.slice]"), line);
  assert.ok(!/--slice=[^\]]*-jit-/.test(line), `the job's own dashes must not nest slices: ${line}`);
  await handle.cleanup();
});

test("unit mode: a deploy-class runner is left out of systemd-oomd's candidates, and keeps its own memory cap", async () => {
  await writeTemplate("sleep 0.1");
  const { host, calls } = await unitHost();
  const handle = await host.launch(request({ name: "jit-hub-dep001", deployRunner: true }));
  await waitFor(async () => (await handle.poll()).exited, "exit");
  const line = (await readFile(calls, "utf8")).split("\n").find((entry) => entry.startsWith("systemd-run")) ?? "";
  assert.ok(line.includes("[--property=ManagedOOMPreference=omit]"), line);
  assert.ok(line.includes("[--property=MemoryMax=4G]"), line);
  await handle.cleanup();
});

test("unit mode: an ordinary CI runner keeps oomd's default choice, with no preference set", async () => {
  await writeTemplate("sleep 0.1");
  const { host, calls } = await unitHost();
  const handle = await host.launch(request({ name: "jit-hub-ci001", deployRunner: false }));
  await waitFor(async () => (await handle.poll()).exited, "exit");
  const line = (await readFile(calls, "utf8")).split("\n").find((entry) => entry.startsWith("systemd-run")) ?? "";
  assert.ok(!line.includes("ManagedOOMPreference"), line);
  await handle.cleanup();
});

test("unit mode: the JIT config reaches the runner through a private file, never through the arguments", async () => {
  await writeTemplate('echo "cfg=$ACTIONS_RUNNER_INPUT_JITCONFIG" > seen.txt; sleep 0.3');
  const { host, calls } = await unitHost();
  const handle = await host.launch(request());
  const envFile = join(runs, "jit-a-app-1", "unit.env");
  assert.equal((await stat(envFile)).mode & 0o777, 0o600);
  await waitFor(async () => (await handle.poll()).exited, "exit");
  assert.equal(await readFile(join(runs, "jit-a-app-1", "seen.txt"), "utf8"), "cfg=SECRETCFG\n");
  assert.doesNotMatch(await readFile(calls, "utf8"), /SECRETCFG/);
  await handle.cleanup();
});

test("unit mode: the unit gets the dispatcher's environment minus its credentials, NODE_ENV and NODE_OPTIONS, values intact", async () => {
  await writeTemplate('echo "gh=${GH_TOKEN:-unset} node_env=${NODE_ENV-unset} node_options=${NODE_OPTIONS-unset} odd=$ODD path=${PATH:+set}" > seen.txt');
  process.env["GH_TOKEN"] = "leak-me";
  process.env["NODE_ENV"] = "production";
  process.env["NODE_OPTIONS"] = "--max-old-space-size=160";
  process.env["ODD"] = 'a "quoted" $HOME back\\slash';
  process.env["MULTILINE"] = "one\ntwo";
  try {
    const { host } = await unitHost();
    const handle = await host.launch(request());
    await waitFor(async () => (await handle.poll()).exited, "exit");
    assert.equal(await readFile(join(runs, "jit-a-app-1", "seen.txt"), "utf8"), 'gh=unset node_env=unset node_options=unset odd=a "quoted" $HOME back\\slash path=set\n');
    await handle.cleanup();
  } finally {
    delete process.env["GH_TOKEN"];
    delete process.env["NODE_ENV"];
    delete process.env["NODE_OPTIONS"];
    delete process.env["ODD"];
    delete process.env["MULTILINE"];
  }
});

test("unit mode: what systemd set for the dispatcher's own unit is not handed to the runner's", async () => {
  await writeTemplate('echo "inv=${INVOCATION_ID-unset} js=${JOURNAL_STREAM-unset}" > seen.txt');
  process.env["INVOCATION_ID"] = "dispatchers-own";
  process.env["JOURNAL_STREAM"] = "8:12345";
  try {
    const { host } = await unitHost();
    const handle = await host.launch(request());
    await waitFor(async () => (await handle.poll()).exited, "exit");
    assert.equal(await readFile(join(runs, "jit-a-app-1", "seen.txt"), "utf8"), "inv=unset js=unset\n");
    await handle.cleanup();
  } finally {
    delete process.env["INVOCATION_ID"];
    delete process.env["JOURNAL_STREAM"];
  }
});

test("unit mode: the private env file goes as soon as the runner has started, and cleanup leaves nothing", async () => {
  await writeTemplate('echo "Starting Runner listener"; sleep 0.6');
  const { host } = await unitHost();
  const handle = await host.launch(request());
  const envFile = join(runs, "jit-a-app-1", "unit.env");
  await waitFor(async () => {
    await handle.poll();
    return await stat(envFile).then(() => false, () => true);
  }, "the env file to be removed");
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
  await assert.rejects(stat(join(runs, "jit-a-app-1")), /ENOENT/);
});

test("unit mode: the unit's output lands in runner.log, so a started job is still seen", async () => {
  await writeTemplate('echo "2026-11-07 10:00:05Z: Running job: Build"; sleep 0.2');
  const { host } = await unitHost();
  const handle = await host.launch(request());
  await waitFor(async () => (await handle.poll()).jobStarted, "the job to start");
  await waitFor(async () => (await handle.poll()).exited, "exit");
  await handle.cleanup();
});

test("unit mode: stop asks systemd to stop that unit, which ends the runner and everything in its cgroup", async () => {
  await writeTemplate("sleep 30");
  const { host, calls } = await unitHost();
  const handle = await host.launch(request());
  await waitFor(async () => stat(join(root, "unit.pid")).then(() => true, () => false), "the unit to start");
  handle.stop();
  await waitFor(async () => (await readFile(calls, "utf8")).includes("systemctl [stop] [jit-a-app-1.service]"), "the stop call");
  await waitFor(async () => (await handle.poll()).exited, "exit once systemd has stopped the unit");
  await handle.cleanup();
});

test("unit mode: a stop systemd refuses is logged and the not-yet-started client is ended instead", async () => {
  await writeTemplate("sleep 30");
  const lines: string[] = [];
  process.env["FAKE_SYSTEMCTL_FAIL"] = "1";
  try {
    const { host } = await unitHost({ log: (line) => lines.push(line) });
    const handle = await host.launch(request());
    handle.stop();
    await waitFor(async () => (await handle.poll()).exited, "exit after the fallback");
    assert.ok(lines.some((line) => line.includes("jit-a-app-1") && line.includes("systemctl stop")), lines.join("\n"));
    await handle.cleanup();
  } finally {
    delete process.env["FAKE_SYSTEMCTL_FAIL"];
  }
});

test("unit mode: a systemd-run that fails leaves its message in runner.log and the handle exited without a job", async () => {
  await writeTemplate("sleep 30");
  process.env["FAKE_SYSTEMD_RUN_FAIL"] = "1";
  try {
    const { host } = await unitHost();
    const handle = await host.launch(request());
    await waitFor(async () => (await handle.poll()).exited, "exit");
    assert.equal((await handle.poll()).jobStarted, false);
    assert.match(await readFile(join(runs, "jit-a-app-1", "runner.log"), "utf8"), /Failed to start transient service: boom/);
    await handle.cleanup();
  } finally {
    delete process.env["FAKE_SYSTEMD_RUN_FAIL"];
  }
});
