import { readFile } from "node:fs/promises";

export interface BoardMessage {
  kind: "note" | "finding" | "question" | "answer" | "decision" | "handoff" | "warning";
  importance: "low" | "normal" | "high";
  body: string;
}

export interface BoardPosterOptions {
  /** The board's base URL (the ops hub, which absorbed the notice board). */
  url: string;
  /** The device token file: first word is the bearer token. */
  tokenFile: string;
  /** `host/owner/repo` the message is addressed to. */
  repo: string;
  timeoutMs: number;
  fetch?: typeof fetch;
}

/**
 * Posts to the notice board the way loop-state's directives are read (trunk-repos.ts): a stateless `POST <url>/mcp`
 * carrying a `tools/call` of `board_post` with the device token. Every failure throws an Error that says why and never
 * holds the token.
 */
export function boardPoster(options: BoardPosterOptions): (message: BoardMessage) => Promise<void> {
  const base = options.url.replace(/\/+$/, "");
  const send = options.fetch ?? fetch;
  return async (message) => {
    let token: string;
    try {
      token = (await readFile(options.tokenFile, "utf8")).split(/\s+/).find((word) => word !== "") ?? "";
    } catch (error) {
      const reason = (error as NodeJS.ErrnoException).code === "ENOENT" ? "no such file" : error instanceof Error ? error.message : String(error);
      throw new Error(`no board token at ${options.tokenFile}: ${reason}`);
    }
    if (token === "") throw new Error(`${options.tokenFile} is blank`);

    let status: number;
    let text: string;
    try {
      const response = await send(`${base}/mcp`, {
        method: "POST",
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json", accept: "application/json, text/event-stream" },
        body: JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: { name: "board_post", arguments: { kind: message.kind, importance: message.importance, body: message.body, repo: options.repo } },
        }),
        signal: AbortSignal.timeout(options.timeoutMs),
      });
      status = response.status;
      text = await response.text();
    } catch (error) {
      const timedOut = error instanceof Error && error.name === "TimeoutError";
      const cause = (error as { cause?: { code?: string } }).cause?.code;
      throw new Error(`board unreachable at ${base}: ${timedOut ? `no answer in ${options.timeoutMs} ms` : (cause ?? (error instanceof Error ? error.message : String(error)))}`);
    }
    // The body is not quoted on an HTTP error: a proxy page can echo the Authorization header.
    if (status < 200 || status >= 300) throw new Error(`board answered HTTP ${status}`);
    let result: { content?: { text?: string }[]; isError?: boolean } | undefined;
    try {
      result = (JSON.parse(text) as { result?: typeof result }).result;
    } catch {
      throw new Error(`board answered something other than JSON: ${text.slice(0, 200).trim()}`);
    }
    if (result === undefined) throw new Error(`board answered something other than a tool result: ${text.slice(0, 200).trim()}`);
    if (result.isError === true) throw new Error(`board_post was refused: ${(result.content?.[0]?.text ?? "").slice(0, 200).trim()}`);
  };
}
