// The transcript contract: colours and the exact one-line renderings
// (SPECIFICATION.md → Colors, → Transcript format).

import { isatty } from "node:tty";
import { clip } from "./core";

/** Colour only when stdout is a terminal and NO_COLOR is unset or empty. */
export const useColor = isatty(1) && (process.env.NO_COLOR ?? "") === "";

const sgr = (code: string, s: string): string =>
  useColor ? `\u001b[${code}m${s}\u001b[0m` : s;

export const bold = (s: string) => sgr("1", s);
/** Status line, tool results. */
export const gray = (s: string) => sgr("90", s);
/** Tool calls, `[cancelled]`. */
export const yellow = (s: string) => sgr("33", s);
/** Errors. */
export const red = (s: string) => sgr("31", s);
/** Delegate lines. */
export const magenta = (s: string) => sgr("35", s);

const AGENT_CODES: Record<string, string> = {
  coder: "1;36",
  planner: "1;33",
  explorer: "1;35",
};

export const agentTag = (agent: string) => sgr(AGENT_CODES[agent] ?? "1;36", `[${agent}]`);

/**
 * Transcript writer. Keeps track of whether the cursor sits at column 0 so
 * `error: …` and `[cancelled]` can be forced onto a fresh line.
 */
export class Out {
  private atLineStart = true;

  write(s: string): void {
    if (!s) return;
    process.stdout.write(s);
    this.atLineStart = s.endsWith("\n");
  }

  /** A whole line, guaranteed to start at column 0. */
  line(s: string): void {
    if (!this.atLineStart) this.write("\n");
    this.write(s + "\n");
  }

  /** Ensure whatever was streamed is terminated before the next item. */
  freshLine(): void {
    if (!this.atLineStart) this.write("\n");
  }

  get atColumnZero(): boolean {
    return this.atLineStart;
  }
}

export function argSummary(name: string, input: any): string {
  const str = (k: string): string => (typeof input?.[k] === "string" ? input[k] : "");
  let s: string;
  switch (name) {
    case "bash":
      s = str("command");
      break;
    case "read":
    case "write":
      s = str("path");
      break;
    case "grep": {
      const p = str("path");
      s = str("pattern") + (p ? " in " + p : "");
      break;
    }
    case "read_history":
      s =
        typeof input?.expand_index === "number"
          ? `expand ${input.expand_index}`
          : `${input?.offset ?? 0}+${input?.limit ?? 20}`;
      break;
    case "task_create":
      s = str("title");
      break;
    case "task_update": {
      const status = str("status");
      s = `${str("id")} ${status || "text"}`;
      break;
    }
    case "task_list":
    case "task_get_active":
      s = "";
      break;
    default:
      s = JSON.stringify(input ?? {});
  }
  return clip(s, 80);
}

export const toolCallLine = (name: string, input: any) =>
  "  " + yellow(`⊙ ${name}(${argSummary(name, input)})`);

export const toolResultLine = (summary: string, isError: boolean) => {
  const s = `→ ${summary}`;
  return "    " + (isError && summary.startsWith("error:") ? red(s) : gray(s));
};

export const delegateStartLine = (agent: string, brief: string) =>
  "  " + magenta(`∘ delegate(${agent}, "${brief.replace(/\r?\n/g, " ") .slice(0, 60)}")`);

export const delegateEndLine = (outcome: string) => "  " + magenta(`∘ delegate → ${outcome}`);

export const charCount = (s: string) => `${Array.from(s).length} chars`;
