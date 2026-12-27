import { createPrivateKey, createSign } from "node:crypto";

/** A token and which rate-limit bucket it draws on: a GitHub App installation has its own, a personal token shares the account's. */
export interface TokenGrant {
  token: string;
  bucket: string;
}
export type TokenSource = () => Promise<TokenGrant>;

export interface AppInstallationTokenOptions {
  appId: string;
  installationId: string;
  /** The app's private key, PEM. */
  privateKeyPem: string;
  fetch?: typeof fetch;
  baseUrl?: string;
  now?: () => number;
  /** An installation token is renewed this long before it expires. Default 5 min. */
  renewBeforeMs?: number;
}

/** GitHub accepts an app JWT for 10 minutes at most; it is also backdated a minute, for clock skew. */
const JWT_LIFETIME_S = 9 * 60;
const JWT_BACKDATE_S = 60;

/**
 * Installation access tokens for a GitHub App. An installation token draws on the installation's own REST
 * limit (5000 an hour, more with over 20 repos) instead of the account's, which every agent session shares. It lasts an
 * hour; this renews it before then. Needs no dependency: the app JWT is RS256 over node:crypto.
 */
export class AppInstallationToken {
  readonly #options: AppInstallationTokenOptions;
  #cached: { token: string; expiresAt: number } | undefined;
  #exchange: Promise<string> | undefined;

  constructor(options: AppInstallationTokenOptions) {
    this.#options = options;
  }

  async token(): Promise<string> {
    const now = (this.#options.now ?? Date.now)();
    const renewBefore = this.#options.renewBeforeMs ?? 300_000;
    if (this.#cached !== undefined && now < this.#cached.expiresAt - renewBefore) return this.#cached.token;
    this.#exchange ??= this.#fetchToken().finally(() => {
      this.#exchange = undefined;
    });
    return this.#exchange;
  }

  async #fetchToken(): Promise<string> {
    const { appId, installationId } = this.#options;
    const doFetch = this.#options.fetch ?? fetch;
    const response = await doFetch(`${this.#options.baseUrl ?? "https://api.github.com"}/app/installations/${installationId}/access_tokens`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${this.#appJwt()}`,
        accept: "application/vnd.github+json",
        "x-github-api-version": "2022-11-28",
        "user-agent": "homelab-jit-dispatcher",
      },
    });
    // The body is not quoted: it can echo what was sent.
    if (!response.ok) throw new Error(`GitHub App ${appId}: installation ${installationId} token request failed: HTTP ${response.status}`);
    const body = (await response.json()) as { token?: unknown; expires_at?: unknown };
    if (typeof body.token !== "string" || body.token === "") throw new Error(`GitHub App ${appId}: installation ${installationId} answer had no token`);
    const expiresAt = typeof body.expires_at === "string" ? Date.parse(body.expires_at) : Number.NaN;
    this.#cached = { token: body.token, expiresAt: Number.isFinite(expiresAt) ? expiresAt : (this.#options.now ?? Date.now)() + 3_600_000 };
    return body.token;
  }

  #appJwt(): string {
    const nowS = Math.floor((this.#options.now ?? Date.now)() / 1000);
    const part = (value: unknown) => Buffer.from(JSON.stringify(value)).toString("base64url");
    const unsigned = `${part({ alg: "RS256", typ: "JWT" })}.${part({ iat: nowS - JWT_BACKDATE_S, exp: nowS + JWT_LIFETIME_S, iss: this.#options.appId })}`;
    let key;
    try {
      key = createPrivateKey(this.#options.privateKeyPem);
    } catch {
      throw new Error(`GitHub App ${this.#options.appId}: the private key is not a PEM private key`);
    }
    return `${unsigned}.${createSign("RSA-SHA256").update(unsigned).sign(key).toString("base64url")}`;
  }
}

export interface FallbackOptions {
  app: { token(): Promise<string> };
  pat: string;
  log: (line: string) => void;
  now: () => number;
}

const FALLBACK_LOG_INTERVAL_MS = 5 * 60_000;

/**
 * The app's token while it works, the personal access token when it does not, so a broken app setup costs the budget and
 * not the CI. Every failure is tried again on the next request; it is logged at most every 5 minutes.
 */
export function appOrFallback(options: FallbackOptions): TokenSource {
  let lastLogged: number | undefined;
  return async () => {
    try {
      return { token: await options.app.token(), bucket: "app" };
    } catch (error) {
      const now = options.now();
      if (lastLogged === undefined || now - lastLogged >= FALLBACK_LOG_INTERVAL_MS) {
        lastLogged = now;
        options.log(`warning: GitHub App token unavailable (${error instanceof Error ? error.message : String(error)}): using the personal access token, which shares the account's rate limit`);
      }
      return { token: options.pat, bucket: "pat" };
    }
  };
}
