import { readFile } from "node:fs/promises";

const REPO_NAME = /^[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9._-]+$/;

/** The trunk repos and the version of the directives record they came from. */
export interface TrunkRepoList {
  version: number;
  repos: Set<string>;
}

export type TrunkRepoRead = () => Promise<TrunkRepoList>;

/**
 * The `trunk_repos` list of loop-state's directives record, lower-cased. An absent key is an empty list (the
 * directives' own meaning). A value that is not a list, or an entry that is not `owner/repo`, throws, so a
 * wrong record is not read as "no trunk repos".
 */
export function parseTrunkRepos(record: Record<string, unknown>): Set<string> {
  const value = record["trunk_repos"];
  if (value === undefined || value === null) return new Set();
  if (!Array.isArray(value)) throw new Error("trunk_repos in the directives record is not a list");
  const repos = new Set<string>();
  for (const entry of value) {
    if (typeof entry !== "string" || !REPO_NAME.test(entry)) throw new Error(`trunk_repos entry ${JSON.stringify(entry)} must be owner/repo`);
    repos.add(entry.toLowerCase());
  }
  return repos;
}

export interface LoopStateReaderOptions {
  /** The loop-state base URL; the dispatcher runs on the same host, so the loopback listener, not the tailnet one. */
  url: string;
  /** The afk role's token file: first word is the bearer token. */
  tokenFile: string;
  timeoutMs: number;
}

/**
 * Reads the directives from loop-state the way config's `hooks/directives_effective.py` does: a stateless
 * `POST <url>/mcp` carrying a `tools/call` of `directives_read`, with the afk role's token (an earlier issue,
 * an earlier issue). Every failure throws an Error that says why and never holds the token.
 */
export function loopStateReader(options: LoopStateReaderOptions): TrunkRepoRead {
  const base = options.url.replace(/\/+$/, "");
  return async () => {
    let token: string;
    try {
      token = (await readFile(options.tokenFile, "utf8")).split(/\s+/).find((word) => word !== "") ?? "";
    } catch (error) {
      const reason = (error as NodeJS.ErrnoException).code === "ENOENT" ? "no such file" : error instanceof Error ? error.message : String(error);
      throw new Error(`no afk token at ${options.tokenFile}: ${reason}`);
    }
    if (token === "") throw new Error(`${options.tokenFile} is blank`);

    let status: number;
    let body: string;
    try {
      const response = await fetch(`${base}/mcp`, {
        method: "POST",
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json", accept: "application/json, text/event-stream" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "directives_read", arguments: {} } }),
        signal: AbortSignal.timeout(options.timeoutMs),
      });
      status = response.status;
      body = await response.text();
    } catch (error) {
      const timedOut = error instanceof Error && error.name === "TimeoutError";
      const cause = (error as { cause?: { code?: string } }).cause?.code;
      throw new Error(`loop-state unreachable at ${base}: ${timedOut ? `no answer in ${options.timeoutMs} ms` : (cause ?? (error instanceof Error ? error.message : String(error)))}`);
    }
    if (status < 200 || status >= 300) throw new Error(`loop-state answered HTTP ${status}: ${body.slice(0, 200).trim()}`);

    let text: string;
    try {
      const result = (JSON.parse(body) as { result: { content: { text: string }[]; isError?: boolean } }).result;
      text = result.content[0]?.text ?? "";
      if (result.isError === true) throw new RefusedError(`directives_read was refused: ${text.slice(0, 200).trim()}`);
    } catch (error) {
      if (error instanceof RefusedError) throw error;
      throw new Error(`loop-state answered something other than a tool result: ${body.slice(0, 200).trim()}`);
    }
    let payload: { directives?: { version?: unknown; record?: unknown } | null };
    try {
      payload = JSON.parse(text) as typeof payload;
    } catch {
      throw new Error(`directives_read returned text that is not JSON: ${text.slice(0, 200).trim()}`);
    }
    const entry = payload.directives;
    if (entry === null || entry === undefined) throw new Error("loop-state holds no directives yet (directives: null)");
    if (typeof entry.version !== "number" || !Number.isInteger(entry.version) || entry.version < 1) throw new Error("the directives entry has no positive integer version");
    if (typeof entry.record !== "object" || entry.record === null || Array.isArray(entry.record)) throw new Error("the directives entry has no record");
    return { version: entry.version, repos: parseTrunkRepos(entry.record as Record<string, unknown>) };
  };
}

class RefusedError extends Error {}

export interface TrunkRepoSourceOptions {
  read: TrunkRepoRead;
  log: (line: string) => void;
  now: () => number;
  /** Read at most this often, a failed read included, so a hung loop-state costs one timeout per interval and not one per tick. */
  refreshMs: number;
}

/**
 * The trunk repos from loop-state's directives, refreshed at most every `refreshMs`, so an edit to the record
 * needs no restart. The fallback is explicit, never silent: a read that fails after a good one keeps the last
 * good list; a read that fails from the start means no trunk repos (ranking is then by event class alone, and a
 * classification is never worth stopping CI for). Either way the journal says why, once per distinct problem,
 * and says when the list is read again.
 */
export class TrunkRepoSource {
  readonly #options: TrunkRepoSourceOptions;
  #lastGood: TrunkRepoList | undefined;
  #lastReadAt: number | undefined;
  #lastProblem = "";
  #announced = "";

  constructor(options: TrunkRepoSourceOptions) {
    this.#options = options;
  }

  async repos(): Promise<ReadonlySet<string>> {
    const now = this.#options.now();
    if (this.#lastReadAt !== undefined && now - this.#lastReadAt < this.#options.refreshMs) return this.#lastGood?.repos ?? new Set();
    this.#lastReadAt = now;
    try {
      this.#lastGood = await this.#options.read();
    } catch (error) {
      return this.#fallback(error);
    }
    this.#lastProblem = "";
    this.#announce(this.#lastGood);
    return this.#lastGood.repos;
  }

  #fallback(error: unknown): ReadonlySet<string> {
    const reason = error instanceof Error ? error.message : String(error);
    this.#announced = "";
    if (this.#lastGood === undefined) {
      this.#note(`${reason}: no repo ranks as a trunk repo`);
      return new Set();
    }
    this.#note(`${reason}: keeping the last good trunk-repo list (directives v${this.#lastGood.version})`);
    return this.#lastGood.repos;
  }

  #announce(list: TrunkRepoList): void {
    const line = `trunk repos: ${list.repos.size} from loop-state directives v${list.version}`;
    if (line === this.#announced) return;
    this.#announced = line;
    this.#options.log(line);
  }

  #note(problem: string): void {
    if (problem === this.#lastProblem) return;
    this.#lastProblem = problem;
    this.#options.log(problem);
  }
}
