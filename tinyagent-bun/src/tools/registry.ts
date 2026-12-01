// Tool contract + registry (SPECIFICATION.md → Tool catalog).
//
// One value per tool: schema, transcript summary and an async runner. Each
// agent's toolset is a subset of the registry, so the request schemas and the
// dispatcher come from the same source of truth.

import fs from "node:fs";
import path from "node:path";

import { lineCount, truncateOutput } from "../core";
import type { TaskStore } from "../session";
import { readHistorySchema, readHistoryRun } from "./history";
import { taskSchemas, taskCreate, taskUpdate, taskList, taskGetActive } from "./task";
import { delegateSchema } from "./delegate";

export interface ToolResult {
  content: string;
  isError: boolean;
  truncated: boolean;
  originalBytes: number;
  /** The transcript's `→ <summary>`; never logged. */
  summary?: string;
}

export const ok = (content: string, summary?: string, originalBytes?: number): ToolResult => ({
  content,
  isError: false,
  truncated: false,
  originalBytes: originalBytes ?? Buffer.byteLength(content, "utf8"),
  summary,
});

export const fail = (content: string): ToolResult => ({
  content,
  isError: true,
  truncated: false,
  originalBytes: Buffer.byteLength(content, "utf8"),
});

export interface ToolCtx {
  sessionPath: string;
  tasks: TaskStore;
  isCancelled(): boolean;
}

export interface Tool {
  name: string;
  description: string;
  input_schema: any;
  run(input: any, ctx: ToolCtx): Promise<ToolResult>;
}

// ── minimal JSON-Schema validation (required + primitive type) ──────────────

export function validateSchema(input: any, schema: any): string | null {
  if (!schema || typeof schema !== "object") return null;
  for (const required of schema.required ?? []) {
    if (input?.[required] === undefined || input?.[required] === null) {
      return `missing required field: ${required}`;
    }
  }
  for (const [key, sub] of Object.entries<any>(schema.properties ?? {})) {
    if (input?.[key] === undefined) continue;
    const want = sub?.type;
    const value = input[key];
    const okType =
      want === "string"
        ? typeof value === "string"
        : want === "integer"
          ? Number.isInteger(value)
          : want === "number"
            ? typeof value === "number"
            : want === "boolean"
              ? typeof value === "boolean"
              : want === "array"
                ? Array.isArray(value)
                : want === "object"
                  ? typeof value === "object"
                  : true;
    if (!okType) return `field ${key} expected ${want}`;
  }
  return null;
}

// ── read ────────────────────────────────────────────────────────────────────

export const readTool: Tool = {
  name: "read",
  description: "Read a text file, optionally a [offset, offset+limit) line window.",
  input_schema: {
    type: "object",
    properties: {
      path: { type: "string", description: "File path to read." },
      offset: { type: "integer", description: "0-based starting line." },
      limit: { type: "integer", description: "Max lines (default 2000)." },
    },
    required: ["path"],
  },
  async run(input) {
    const err = validateSchema(input, this.input_schema);
    if (err) return fail(err);
    const file = String(input.path);
    const offset = Number.isInteger(input.offset) ? input.offset : 0;
    const limit = Number.isInteger(input.limit) ? input.limit : 2000;

    let raw: string;
    try {
      raw = fs.readFileSync(file, "utf8");
    } catch (e: any) {
      if (e?.code === "ENOENT") return fail(`no such file: ${file}`);
      if (e?.code === "EISDIR") return fail(`read error: is a directory: ${file}`);
      return fail(`read error: ${e?.message ?? e}`);
    }
    const head = raw.slice(0, 8192);
    if (head.includes("\u0000")) return fail(`binary file rejected: ${file}`);

    const lines = raw.split("\n");
    if (lines.length > 0 && lines[lines.length - 1] === "") lines.pop();
    const start = Math.max(0, offset);
    const stop = Math.min(lines.length, start + limit);
    let body = "";
    for (let i = start; i < stop; i++) {
      body += lines[i];
      if (i < lines.length - 1 || raw.endsWith("\n")) body += "\n";
    }
    const { body: clipped, truncated, originalBytes } = truncateOutput(body);
    return {
      content: clipped,
      isError: false,
      truncated,
      originalBytes,
      summary: `${lineCount(body)} lines`,
    };
  },
};

// ── write ───────────────────────────────────────────────────────────────────

export const writeTool: Tool = {
  name: "write",
  description: "Write content to a file. Creates parent directories. Overwrites freely.",
  input_schema: {
    type: "object",
    properties: { path: { type: "string" }, content: { type: "string" } },
    required: ["path", "content"],
  },
  async run(input) {
    const err = validateSchema(input, this.input_schema);
    if (err) return fail(err);
    const file = String(input.path);
    const content = typeof input.content === "string" ? input.content : String(input.content);
    const parent = path.dirname(file);
    if (parent && parent !== "." && !fs.existsSync(parent)) {
      try {
        fs.mkdirSync(parent, { recursive: true });
      } catch (e: any) {
        return fail(`mkdir failed: ${e?.message ?? e}`);
      }
    }
    try {
      fs.writeFileSync(file, content);
    } catch (e: any) {
      return fail(`write failed: ${e?.message ?? e}`);
    }
    const bytes = Buffer.byteLength(content, "utf8");
    return ok(JSON.stringify({ bytes_written: bytes }), `${bytes} bytes`, bytes);
  },
};

// ── bash ────────────────────────────────────────────────────────────────────

const GROUP_GRACE_MS = 2000;

function signalNumber(name: string | undefined): number {
  switch (name) {
    case "SIGHUP":
      return 1;
    case "SIGINT":
      return 2;
    case "SIGKILL":
      return 9;
    case "SIGTERM":
      return 15;
    default:
      return 15;
  }
}

function killGroup(pid: number, signal: NodeJS.Signals): void {
  try {
    process.kill(-pid, signal);
  } catch {
    /* group already gone */
  }
}

function groupAlive(pid: number): boolean {
  try {
    process.kill(-pid, 0);
    return true;
  } catch {
    return false;
  }
}

export const bashTool: Tool = {
  name: "bash",
  description: "Run a bash command, capture merged stdout+stderr, return output.",
  input_schema: {
    type: "object",
    properties: {
      command: { type: "string" },
      timeout_s: { type: "integer", description: "default 120s" },
    },
    required: ["command"],
  },
  async run(input, ctx) {
    const err = validateSchema(input, this.input_schema);
    if (err) return fail(err);
    const command = String(input.command);
    const timeout = Number.isInteger(input.timeout_s) ? input.timeout_s : 120;

    const proc = Bun.spawn(["bash", "-c", command], {
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
      // Session log/spec: own process group so a timeout kills the whole tree.
      detached: true,
    });

    const chunks: Uint8Array[] = [];
    let total = 0;
    const drain = async (stream: ReadableStream<Uint8Array> | undefined) => {
      if (!stream) return;
      const reader = stream.getReader();
      try {
        for (;;) {
          const { done, value } = await reader.read();
          if (done) return;
          if (value) {
            total += value.byteLength;
            if (total <= 4 * 100_000) chunks.push(value);
          }
        }
      } catch {
        /* pipe closed under us */
      }
    };
    const readers = Promise.all([drain(proc.stdout), drain(proc.stderr)]);

    const deadline = Date.now() + timeout * 1000;
    let ending: "exited" | "timeout" | "cancelled" = "exited";
    let termAt = 0;
    while (proc.exitCode === null && proc.signalCode === null) {
      if (ending === "exited" && (ctx.isCancelled() || Date.now() > deadline)) {
        ending = ctx.isCancelled() ? "cancelled" : "timeout";
        termAt = Date.now();
        killGroup(proc.pid, "SIGTERM");
      } else if (ending !== "exited" && Date.now() - termAt > GROUP_GRACE_MS && groupAlive(proc.pid)) {
        killGroup(proc.pid, "SIGKILL");
      }
      await Bun.sleep(20);
    }
    const code = await proc.exited;
    // A backgrounded child can hold the pipe open after the shell is gone.
    await Promise.race([readers, Bun.sleep(GROUP_GRACE_MS)]);
    if (ending !== "exited" && groupAlive(proc.pid)) {
      killGroup(proc.pid, "SIGKILL");
    }

    const output = Buffer.concat(chunks).toString("utf8");
    if (ending === "cancelled") {
      return { content: "[cancelled by user]", isError: true, truncated: false, originalBytes: total, summary: "cancelled" };
    }
    const { body, truncated } = truncateOutput(output);
    if (ending === "timeout") {
      const sep = body === "" || body.endsWith("\n") ? "" : "\n";
      return {
        content: body + sep + `[killed after ${timeout}s timeout]`,
        isError: true,
        truncated,
        originalBytes: total,
        summary: `killed after ${timeout}s timeout`,
      };
    }
    const sep = body === "" || body.endsWith("\n") ? "" : "\n";
    const exitCode = code ?? 128 + signalNumber(proc.signalCode ?? undefined);
    // A non-zero exit is an ordinary result: `is_error` stays false.
    return {
      content: body + sep + `exit=${exitCode}`,
      isError: false,
      truncated,
      originalBytes: total,
      summary: `exit=${exitCode} · ${lineCount(output)} lines`,
    };
  },
};

// ── grep ────────────────────────────────────────────────────────────────────

export const grepTool: Tool = {
  name: "grep",
  description: "Search files with ripgrep (or grep -R fallback). Respects .gitignore.",
  input_schema: {
    type: "object",
    properties: {
      pattern: { type: "string" },
      path: { type: "string" },
      glob: { type: "string" },
      case_insensitive: { type: "boolean" },
    },
    required: ["pattern"],
  },
  async run(input) {
    const err = validateSchema(input, this.input_schema);
    if (err) return fail(err);
    const pattern = String(input.pattern);
    const searchPath = typeof input.path === "string" && input.path ? input.path : ".";
    const glob = typeof input.glob === "string" ? input.glob : "";
    const insensitive = input.case_insensitive === true;

    const rg = Bun.which("rg");
    const argv = rg
      ? ["rg", "--no-heading", "--line-number", "--color=never", ...(insensitive ? ["-i"] : []), ...(glob ? ["--glob", glob] : []), pattern, searchPath]
      : ["grep", "-R", "-n", ...(insensitive ? ["-i"] : []), pattern, searchPath];

    const proc = Bun.spawn(argv, { stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const [stdout, stderr] = await Promise.all([
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
    ]);
    const code = await proc.exited;
    const output = stdout + stderr;
    const { body, truncated, originalBytes } = truncateOutput(output);
    // rg exit=1 means "no matches found"; not an error.
    const matches = output.split("\n").filter((line) => line.length > 0).length;
    const isError = code !== 0 && code !== 1 && output.length === 0;
    return {
      content: body,
      isError,
      truncated,
      originalBytes,
      summary: matches === 0 ? "no matches" : `${matches} matches`,
    };
  },
};

// ── read_history ────────────────────────────────────────────────────────────

export const readHistoryTool: Tool = {
  name: "read_history",
  description: "Read older session entries (paged summaries, or one fully expanded).",
  input_schema: readHistorySchema,
  run: readHistoryRun,
};

// ── task_* ──────────────────────────────────────────────────────────────────

export const taskTools: Tool[] = [
  { ...taskSchemas.create, run: taskCreate },
  { ...taskSchemas.update, run: taskUpdate },
  { ...taskSchemas.list, run: taskList },
  { ...taskSchemas.getActive, run: taskGetActive },
];

// ── delegate (implemented by the agent runtime itself) ──────────────────────

export const delegateToolSpec = delegateSchema;

export class ToolRegistry {
  private tools = new Map<string, Tool>();

  constructor(tools: Tool[]) {
    for (const tool of tools) this.tools.set(tool.name, tool);
  }

  get(name: string): Tool | undefined {
    return this.tools.get(name);
  }

  /** The Anthropic `tools` array shape (OpenAI derives its own). */
  schemas(names: string[]): { name: string; description: string; input_schema: any }[] {
    const out: { name: string; description: string; input_schema: any }[] = [];
    for (const name of names) {
      const tool = this.tools.get(name);
      if (tool) out.push({ name: tool.name, description: tool.description, input_schema: tool.input_schema });
    }
    return out;
  }

  async dispatch(name: string, input: any, ctx: ToolCtx): Promise<ToolResult> {
    const tool = this.tools.get(name);
    if (!tool) return fail(`unknown tool: ${name}`);
    try {
      return await tool.run(input, ctx);
    } catch (e: any) {
      return fail(`tool error: ${e?.message ?? e}`);
    }
  }
}
