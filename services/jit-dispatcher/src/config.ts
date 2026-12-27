export interface EnrolledRepo {
  repo: string;
  /** How many of the box's job slots one of this repo's jobs takes (job-slot.sh's JOB_SLOT_WEIGHT). */
  weight: number;
}

export interface Enrolment {
  repos: EnrolledRepo[];
}

const REPO_NAME = /^[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9._-]+$/;

/** Parses the enrolment file: `{ "repos": [{ "repo": "owner/name", "weight": 2 }] }`. */
export function parseEnrolment(text: string): Enrolment {
  let parsed: unknown;
  try {
    parsed = JSON.parse(text);
  } catch (error) {
    throw new Error(`enrolment is not valid JSON: ${error instanceof Error ? error.message : String(error)}`);
  }
  const entries = isRecord(parsed) ? parsed["repos"] : undefined;
  if (!Array.isArray(entries)) {
    throw new Error('enrolment: "repos" must be an array');
  }
  const seen = new Set<string>();
  const repos = entries.map((entry: unknown, index): EnrolledRepo => {
    const repo = isRecord(entry) ? entry["repo"] : undefined;
    if (!isRecord(entry) || typeof repo !== "string") {
      throw new Error(`enrolment: repos[${index}] must be an object with a "repo" string`);
    }
    if (!REPO_NAME.test(repo) || repo.includes("..")) {
      throw new Error(`enrolment: repos[${index}] "${repo}" must be owner/name`);
    }
    const key = repo.toLowerCase();
    if (seen.has(key)) {
      throw new Error(`enrolment: ${repo} is listed twice`);
    }
    seen.add(key);
    const weight = "weight" in entry ? entry["weight"] : 1;
    if (typeof weight !== "number" || !Number.isInteger(weight) || weight < 1) {
      throw new Error(`enrolment: repos[${index}] weight must be a whole number of at least 1`);
    }
    return { repo, weight };
  });
  return { repos };
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
