import { execFile } from "node:child_process";
import { lstat, readdir, rm } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";

const run = promisify(execFile);

/** The refresh timer's own entries: a symlink to the live generation and the generations behind it. It keeps two, so it bounds them. */
const TRIVY_ENTRIES = new Set(["trivy", "trivy.generations"]);

export interface ToolCachePruneOptions {
  /** The shared tool cache every runner uses as RUNNER_TOOL_CACHE. */
  dir: string;
  /** What `<tool>/<version>` directories may take together, Trivy's entries and dot entries left out. */
  maxBytes: number;
  /** Whether a runner is working. A job's PATH may point into the cache, so nothing is removed while one is. */
  busy: () => Promise<boolean>;
  /** The disk use of one directory in bytes. Default: `du -sk -x` at idle I/O priority. */
  sizeOf?: (path: string) => Promise<number>;
  log?: (line: string) => void;
}

interface Version {
  /** `<tool>/<version>`, the name this function returns. */
  name: string;
  path: string;
  tool: string;
  modifiedMs: number;
  bytes: number;
}

/**
 * Keeps the `<tool>/<version>` directories (what actions/tool-cache writes: Node, Python, FFmpeg, ...) under a size cap by
 * removing the oldest download first. Every one is rebuilt by the next job that wants it (`setup-node` downloads in a median
 * 8 s), so a wrong guess costs a download and not a failed job. The newest version of each tool always stays, so a cache that
 * is over its cap with one version of each tool does not remove what the next job needs only to download it again.
 *
 * Age is when a version was downloaded: tool-cache does not mark a use, and a read does not reliably move atime. Trivy's
 * entries and anything starting with a dot are not this function's: it never reads them. It lists the cache and measures one
 * version at a time, so it never walks the 3.4 GB of Trivy generations.
 */
export async function pruneToolCache(options: ToolCachePruneOptions): Promise<string[]> {
  const sizeOf = options.sizeOf ?? diskUse;
  const log = options.log ?? (() => {});
  const versions = await listVersions(options.dir);
  if (versions.length === 0) return [];
  let total = 0;
  for (const version of versions) {
    version.bytes = await sizeOf(version.path);
    total += version.bytes;
  }
  if (total <= options.maxBytes) return [];
  if (await options.busy()) {
    log(`tool cache is ${megabytes(total)} MB, over its cap of ${megabytes(options.maxBytes)} MB, but a runner is working: pruning it later`);
    return [];
  }
  const newest = new Map<string, Version>();
  for (const version of versions) {
    const kept = newest.get(version.tool);
    if (kept === undefined || version.modifiedMs > kept.modifiedMs) newest.set(version.tool, version);
  }
  const oldestFirst = versions.filter((version) => newest.get(version.tool) !== version).sort((a, b) => a.modifiedMs - b.modifiedMs || a.name.localeCompare(b.name));
  const removed: string[] = [];
  for (const version of oldestFirst) {
    if (total <= options.maxBytes) break;
    await rm(version.path, { recursive: true, force: true });
    total -= version.bytes;
    removed.push(version.name);
  }
  if (total > options.maxBytes) {
    log(`tool cache is still ${megabytes(total)} MB, over its cap of ${megabytes(options.maxBytes)} MB: only the newest version of each tool is left`);
  }
  return removed;
}

async function listVersions(dir: string): Promise<Version[]> {
  let tools: string[];
  try {
    tools = await readdir(dir);
  } catch {
    return [];
  }
  const versions: Version[] = [];
  for (const tool of tools.sort()) {
    if (tool.startsWith(".") || TRIVY_ENTRIES.has(tool)) continue;
    const toolPath = join(dir, tool);
    if (!(await lstat(toolPath).catch(() => undefined))?.isDirectory()) continue;
    for (const name of (await readdir(toolPath).catch(() => [])).sort()) {
      if (name.startsWith(".")) continue;
      const path = join(toolPath, name);
      const info = await lstat(path).catch(() => undefined);
      if (info === undefined || !info.isDirectory()) continue;
      versions.push({ name: `${tool}/${name}`, path, tool, modifiedMs: info.mtimeMs, bytes: 0 });
    }
  }
  return versions;
}

/** `du -sk -x` of one directory, at idle I/O priority and the lowest CPU priority: the HDD is shared with the jobs. */
async function diskUse(path: string): Promise<number> {
  const args = ["-sk", "-x", path];
  let stdout: string;
  try {
    ({ stdout } = await run("ionice", ["-c3", "nice", "-n19", "du", ...args], { timeout: 120_000 }));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    ({ stdout } = await run("du", args, { timeout: 120_000 }));
  }
  const kilobytes = Number.parseInt(stdout, 10);
  if (!Number.isFinite(kilobytes)) throw new Error(`du gave no size for ${path}`);
  return kilobytes * 1024;
}

function megabytes(bytes: number): number {
  return Math.round(bytes / (1024 * 1024));
}
