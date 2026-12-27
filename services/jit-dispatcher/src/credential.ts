import { execFile } from "node:child_process";
import { readFile } from "node:fs/promises";
import { promisify } from "node:util";

const run = promisify(execFile);

export interface CredentialOptions {
  /** `~/.bws_token`: a `BWS_ACCESS_TOKEN=...` line. */
  tokenFile: string;
  /** Runs `bws` with these args and environment and returns stdout. Injected by tests. */
  runBws?: (args: string[], env: Record<string, string>) => Promise<string>;
}

export function parseBwsTokenFile(text: string): string {
  const match = /^\s*(?:export\s+)?BWS_ACCESS_TOKEN=(?:"([^"\n]*)"|'([^'\n]*)'|(\S+))\s*$/m.exec(text);
  const token = match?.[1] ?? match?.[2] ?? match?.[3];
  if (token === undefined || token === "") {
    throw new Error("the Bitwarden token file has no BWS_ACCESS_TOKEN line");
  }
  return token;
}

/**
 * The value of the Bitwarden Secrets Manager secret with this exact key. The machine token reaches
 * `bws` through its environment so it never shows in a process listing, and no message here quotes
 * a secret value or a bws error, which can echo the token.
 */
export async function fetchSecretByName(name: string, options: CredentialOptions): Promise<string> {
  const accessToken = parseBwsTokenFile(await readFile(options.tokenFile, "utf8"));
  const runBws = options.runBws ?? defaultRunBws;
  let listing: unknown;
  try {
    listing = JSON.parse(await runBws(["secret", "list", "-o", "json"], { BWS_ACCESS_TOKEN: accessToken })) as unknown;
  } catch {
    throw new Error("bws secret list failed (is bws installed and the token file current?)");
  }
  const secret = Array.isArray(listing)
    ? listing.find((entry: unknown) => typeof entry === "object" && entry !== null && (entry as { key?: unknown }).key === name)
    : undefined;
  if (secret === undefined) {
    throw new Error(`no Bitwarden secret named ${name}`);
  }
  const value = (secret as { value?: unknown }).value;
  if (typeof value !== "string" || value === "") {
    throw new Error(`the Bitwarden secret ${name} is empty`);
  }
  return value;
}

async function defaultRunBws(args: string[], env: Record<string, string>): Promise<string> {
  const { stdout } = await run("bws", args, { env: { ...process.env, ...env }, maxBuffer: 16 * 1024 * 1024 });
  return stdout;
}
