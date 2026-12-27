import { readFileSync } from "node:fs";

/** One machine's rules, from config/machines/<name>.env. Mirrors scripts/check-machine-profile.sh. */
export interface MachineProfile {
  kind: "laptop" | "homelab";
  /** Passwordless sudo for the dispatcher. Always false on a laptop. */
  sudo: boolean;
  events: string[];
  runnerLabels: string[];
}

const KINDS = ["laptop", "homelab"] as const;

/** Parses a profile's KEY=VALUE text and refuses the rules from #287: no pull_request on any machine, no sudo on the laptop. */
export function parseMachineProfile(text: string): MachineProfile {
  const values = new Map<string, string>();
  for (const line of text.split("\n")) {
    const separator = line.indexOf("=");
    if (separator === -1) continue;
    values.set(line.slice(0, separator), line.slice(separator + 1));
  }

  const kind = values.get("MACHINE_KIND") ?? "laptop";
  if (!(KINDS as readonly string[]).includes(kind)) {
    throw new Error(`MACHINE_KIND must be 'laptop' or 'homelab' (got '${kind}')`);
  }
  const sudoSetting = values.get("MACHINE_SUDO") ?? "";
  if (kind === "laptop" && sudoSetting !== "no") {
    throw new Error(`MACHINE_SUDO must be 'no' on a laptop (got '${sudoSetting || "unset"}'): sudo not allowed`);
  }
  if (kind === "homelab" && sudoSetting !== "yes" && sudoSetting !== "no") {
    throw new Error(`MACHINE_SUDO must be 'yes' or 'no' (got '${sudoSetting || "unset"}')`);
  }

  const events = splitList(values.get("MACHINE_EVENTS") ?? "");
  if (events.includes("pull_request")) {
    throw new Error("MACHINE_EVENTS must not include pull_request");
  }

  const runnerLabels = splitList(values.get("MACHINE_RUNNER_LABEL") ?? "");
  if (runnerLabels.length === 0) {
    throw new Error("MACHINE_RUNNER_LABEL is required: the label the machine's jobs run on");
  }

  return { kind: kind as MachineProfile["kind"], sudo: sudoSetting === "yes", events, runnerLabels };
}

/** Reads and parses a profile file; the dispatcher refuses to start on a profile that fails. */
export function loadMachineProfile(path: string): MachineProfile {
  return parseMachineProfile(readFileSync(path, "utf8"));
}

function splitList(raw: string): string[] {
  return raw.split(",").map((item) => item.trim()).filter((item) => item !== "");
}
