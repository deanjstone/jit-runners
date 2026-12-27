import type { EnrolledRepo } from "./config.ts";
import type { CallOptions, MintedRunner, RateStatus } from "./github.ts";
import type { QueuedJob } from "./rank.ts";

/** The calls the dispatcher makes against GitHub; `GitHubClient` is one token's worth of them. */
export interface GitHubApi {
  /** What the token's last answer said about its REST limit. Absent on a client that does not track it. */
  rateStatus?(): RateStatus | undefined;
  isPrivate(repo: string, options?: CallOptions): Promise<boolean>;
  queuedJobs(repo: string, options?: CallOptions): Promise<QueuedJob[]>;
  /** Only the deploy-class jobs: the one poll the reserve lets through. Absent on a client without a lane. */
  queuedDeployJobs?(repo: string): Promise<QueuedJob[]>;
  mintJitConfig(repo: string, name: string, extraLabels?: readonly string[]): Promise<MintedRunner>;
  deleteRunner(repo: string, runnerId: number): Promise<void>;
}

/**
 * The token for one owner: a loaded client, or the reason there is none. A fine-grained token has one
 * resource owner, so each owner's repos need their own.
 */
export type OwnerToken =
  | { secretName: string; client: GitHubApi }
  | { secretName: string; problem: string };

export interface OwnerGitHubOptions {
  /** The token for every owner without an entry in `owners`. */
  fallback: { secretName: string; client: GitHubApi };
  /** Tokens for other owners, keyed by the lower-cased owner name. */
  owners: Record<string, OwnerToken>;
  log: (line: string) => void;
}

/**
 * Sends each call to the client whose token belongs to the repo's owner. An owner whose token did not
 * load is not an outage for the others: `servedRepos` drops its repos, with one logged error each, and
 * a call that still reaches one fails naming the secret.
 */
export class OwnerGitHub implements GitHubApi {
  readonly #fallback: { secretName: string; client: GitHubApi };
  readonly #owners: Map<string, OwnerToken>;
  readonly #log: (line: string) => void;
  readonly #reported = new Set<string>();

  constructor(options: OwnerGitHubOptions) {
    this.#fallback = options.fallback;
    this.#owners = new Map(Object.entries(options.owners).map(([owner, token]) => [owner.toLowerCase(), token]));
    this.#log = options.log;
  }

  /** The enrolled repos this process has a token for. A repo without one is reported once and left out. */
  servedRepos(repos: EnrolledRepo[]): EnrolledRepo[] {
    const unserved = new Map<string, string[]>();
    const served = repos.filter(({ repo }) => {
      const token = this.#tokenFor(repo);
      if (!("problem" in token)) return true;
      unserved.set(ownerOf(repo), [...(unserved.get(ownerOf(repo)) ?? []), repo]);
      return false;
    });
    for (const [owner, names] of unserved) {
      if (this.#reported.has(owner)) continue;
      this.#reported.add(owner);
      const token = this.#owners.get(owner);
      if (token === undefined || !("problem" in token)) continue;
      this.#log(
        `error: no token for owner ${owner}: ${token.problem}. Not serving ${names.join(", ")} until the Bitwarden secret ${token.secretName} is stored and the dispatcher restarts`,
      );
    }
    return served;
  }

  /** The worst reading of the tokens in use (reserve, then low, then the least left), with the secret it came from. */
  rateStatus(): (RateStatus & { token: string }) | undefined {
    const order = { reserve: 0, low: 1, ok: 2 } as const;
    let worst: (RateStatus & { token: string }) | undefined;
    for (const { secretName, client } of [this.#fallback, ...this.#owners.values()].filter(isLoaded)) {
      const status = client.rateStatus?.();
      if (status === undefined) continue;
      if (worst === undefined || order[status.state] < order[worst.state] || (status.state === worst.state && status.remaining < worst.remaining)) {
        worst = { ...status, token: secretName };
      }
    }
    return worst;
  }

  isPrivate(repo: string, options?: CallOptions): Promise<boolean> {
    return this.#call(repo, (client) => client.isPrivate(repo, options));
  }

  queuedJobs(repo: string, options?: CallOptions): Promise<QueuedJob[]> {
    return this.#call(repo, (client) => client.queuedJobs(repo, options));
  }

  queuedDeployJobs(repo: string): Promise<QueuedJob[]> {
    return this.#call(repo, (client) => {
      if (client.queuedDeployJobs === undefined) throw new Error(`${repo}: this token's client has no deploy lane`);
      return client.queuedDeployJobs(repo);
    });
  }

  mintJitConfig(repo: string, name: string, extraLabels?: readonly string[]): Promise<MintedRunner> {
    return this.#call(repo, (client) => client.mintJitConfig(repo, name, extraLabels));
  }

  deleteRunner(repo: string, runnerId: number): Promise<void> {
    return this.#call(repo, (client) => client.deleteRunner(repo, runnerId));
  }

  #tokenFor(repo: string): OwnerToken {
    return this.#owners.get(ownerOf(repo)) ?? this.#fallback;
  }

  /** Runs `work` with the repo's client. A failure is annotated with the secret whose token made the call. */
  async #call<T>(repo: string, work: (client: GitHubApi) => Promise<T>): Promise<T> {
    const token = this.#tokenFor(repo);
    if ("problem" in token) {
      throw new Error(`${repo}: no token for owner ${ownerOf(repo)}: ${token.problem} (Bitwarden secret ${token.secretName})`);
    }
    try {
      return await work(token.client);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      throw new Error(`${message} (token: ${token.secretName})`, { cause: error });
    }
  }
}

function isLoaded(token: OwnerToken): token is { secretName: string; client: GitHubApi } {
  return !("problem" in token);
}

function ownerOf(repo: string): string {
  return (repo.split("/")[0] ?? "").toLowerCase();
}
