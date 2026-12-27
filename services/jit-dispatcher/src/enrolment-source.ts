import { readFile } from "node:fs/promises";
import { parseEnrolment, type EnrolledRepo } from "./config.ts";

/**
 * The enrolled repos, re-read on every call. A file that stops parsing after a good read (a half-saved
 * edit) keeps the last good list; one that is bad from the start throws, so a broken install fails loudly.
 */
export class EnrolmentSource {
  readonly #file: string;
  readonly #log: (line: string) => void;
  #lastGood: EnrolledRepo[] | undefined;
  #lastProblem = "";

  constructor(file: string, log: (line: string) => void) {
    this.#file = file;
    this.#log = log;
  }

  async repos(): Promise<EnrolledRepo[]> {
    let text: string;
    try {
      text = await readFile(this.#file, "utf8");
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      this.#note(`no enrolment file at ${this.#file}: serving no repos until one is written`);
      return [];
    }
    try {
      this.#lastGood = parseEnrolment(text).repos;
      this.#lastProblem = "";
      return this.#lastGood;
    } catch (error) {
      if (this.#lastGood === undefined) throw error;
      this.#note(`${error instanceof Error ? error.message : String(error)}: keeping the last good enrolment`);
      return this.#lastGood;
    }
  }

  #note(problem: string): void {
    if (problem === this.#lastProblem) return;
    this.#lastProblem = problem;
    this.#log(problem);
  }
}
