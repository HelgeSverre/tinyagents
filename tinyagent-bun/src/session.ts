// Append-only JSONL session log (SPECIFICATION.md → Data model).
//
// One file per session at ~/.tinyagent/sessions/<ulid>.jsonl. The file is
// created lazily on the first entry, so a missing-key failure or an immediate
// `/exit` leaves nothing behind. Session metadata is derived from the log —
// there is no sidecar `.meta.json`.

import fs from "node:fs";
import path from "node:path";
import {
  type Json,
  ensurePrivateDir,
  gitBranchOf,
  newUlid,
  nowIso,
  sessionsDir,
  writePrivateFile,
} from "./core";
import type { AgentKind } from "./agents";
import type { Usage } from "./providers/types";

export type Role = "user" | "assistant";

export type ContentBlock =
  | { type: "text"; text: string }
  | { type: "tool_use"; id: string; name: string; input: Json }
  | { type: "tool_result"; tool_use_id: string; content: string; is_error: boolean }
  | { type: "thinking"; thinking: string };

/** One JSONL line. The shape is validated by its `type`; per-type fields are
 *  read structurally, which keeps the reader tolerant of older lines. */
export type Entry = { type: string; id: string; ts: string } & Record<string, any>;

export function loadEntries(logPath: string): Entry[] {
  let raw: string;
  try {
    raw = fs.readFileSync(logPath, "utf8");
  } catch {
    return [];
  }
  const out: Entry[] = [];
  for (const line of raw.split("\n")) {
    if (!line.trim()) continue;
    try {
      out.push(JSON.parse(line) as Entry);
    } catch {
      /* a torn tail line is simply not an entry */
    }
  }
  return out;
}

export function sessionStart(logPath: string): Entry | null {
  for (const line of fs.existsSync(logPath) ? fs.readFileSync(logPath, "utf8").split("\n") : []) {
    if (!line.trim()) continue;
    try {
      return JSON.parse(line) as Entry;
    } catch {
      return null;
    }
  }
  return null;
}

export function sessionPath(id: string): string {
  return path.join(sessionsDir(), id + ".jsonl");
}

export function lastSessionId(): string | null {
  const dir = sessionsDir();
  let best: { id: string; mtime: number } | null = null;
  for (const name of fs.readdirSync(dir)) {
    if (!name.endsWith(".jsonl")) continue;
    const st = fs.statSync(path.join(dir, name));
    const id = name.slice(0, -".jsonl".length);
    if (!best || st.mtimeMs > best.mtime) best = { id, mtime: st.mtimeMs };
  }
  return best?.id ?? null;
}

export class SessionLog {
  readonly id: string;
  readonly path: string;
  readonly tasksDir: string;
  readonly tasks: TaskStore;
  readonly pwd: string;
  readonly gitBranch: string | null;

  private fd: number | null = null;
  private pendingStart: object | null = null;

  constructor(id: string, pwd: string) {
    this.id = id;
    this.path = sessionPath(id);
    this.tasksDir = path.join(sessionsDir(), id);
    this.tasks = new TaskStore(this.tasksDir, id);
    this.pwd = pwd;
    this.gitBranch = gitBranchOf(pwd);
  }

  /** Queued until the first entry: a session with no entries leaves no file. */
  queueSessionStart(agent: AgentKind, model: string): void {
    this.pendingStart = {
      type: "session_start",
      id: newUlid(),
      ts: nowIso(),
      cwd: this.pwd,
      git_branch: this.gitBranch,
      agent,
      model,
    };
  }

  private write(entry: object): void {
    if (this.fd === null) {
      const fresh = !fs.existsSync(this.path);
      this.fd = fs.openSync(this.path, "a", 0o600);
      if (fresh) fs.fchmodSync(this.fd, 0o600);
      if (this.pendingStart) {
        fs.writeSync(this.fd, JSON.stringify(this.pendingStart) + "\n");
        this.pendingStart = null;
      }
    }
    fs.writeSync(this.fd, JSON.stringify(entry) + "\n");
  }

  appendMessage(
    role: Role,
    agent: AgentKind,
    content: ContentBlock[],
    usage?: Usage,
    stopReason?: string,
  ): void {
    const entry: Record<string, any> = {
      type: "message",
      id: newUlid(),
      ts: nowIso(),
      role,
      agent,
      content,
    };
    if (usage) entry.usage = { in: usage.in, out: usage.out, cache_read: usage.cacheRead };
    if (stopReason) entry.stop_reason = stopReason;
    this.write(entry);
  }

  appendToolUse(callId: string, name: string, input: Json, agent: AgentKind): void {
    this.write({
      type: "tool_use",
      id: newUlid(),
      ts: nowIso(),
      agent,
      call_id: callId,
      name,
      input,
    });
  }

  appendToolResult(callId: string, agent: AgentKind, result: ToolResultShape): void {
    this.write({
      type: "tool_result",
      id: newUlid(),
      ts: nowIso(),
      agent,
      call_id: callId,
      is_error: result.isError,
      content: result.content,
      truncated: result.truncated,
      original_bytes: result.originalBytes,
    });
  }

  appendDelegateStart(from: AgentKind, to: AgentKind, parentCallId: string, brief: string): void {
    this.write({
      type: "delegate_start",
      id: newUlid(),
      ts: nowIso(),
      from,
      to,
      parent_call_id: parentCallId,
      brief,
    });
  }

  appendDelegateEnd(from: AgentKind, to: AgentKind, parentCallId: string, summary: string): void {
    this.write({
      type: "delegate_end",
      id: newUlid(),
      ts: nowIso(),
      from,
      to,
      parent_call_id: parentCallId,
      summary,
    });
  }

  entries(): Entry[] {
    return loadEntries(this.path);
  }

  close(): void {
    if (this.fd !== null) {
      try {
        fs.closeSync(this.fd);
      } catch {
        /* already gone */
      }
      this.fd = null;
    }
  }
}

export interface ToolResultShape {
  content: string;
  isError: boolean;
  truncated: boolean;
  originalBytes: number;
}

/** The active task file: `sessions/<ulid>/tasks-<uuid>.json` (pointer in `.active`). */
export class TaskStore {
  constructor(
    readonly dir: string,
    readonly sessionId: string,
  ) {}

  private get pointerPath(): string {
    return path.join(this.dir, ".active");
  }

  currentFile(): string | null {
    try {
      const name = fs.readFileSync(this.pointerPath, "utf8").trim();
      return name ? path.join(this.dir, name) : null;
    } catch {
      return null;
    }
  }

  load(): any | null {
    const file = this.currentFile();
    if (!file) return null;
    try {
      return JSON.parse(fs.readFileSync(file, "utf8"));
    } catch {
      return null;
    }
  }

  save(doc: any): void {
    const file = this.currentFile();
    if (file) writePrivateFile(file, JSON.stringify(doc, null, 2));
  }

  create(title: string, items: string[]): any {
    ensurePrivateDir(this.dir);
    const prior = this.currentFile();
    if (prior && fs.existsSync(prior)) {
      const archive = path.join(this.dir, "archive");
      ensurePrivateDir(archive);
      fs.renameSync(prior, path.join(archive, path.basename(prior)));
    }
    const id = newUlid();
    const name = `tasks-${id}.json`;
    const doc = {
      id,
      session_id: this.sessionId,
      created_at: nowIso(),
      updated_at: nowIso(),
      title,
      items: items.map((text, i) => ({ id: `t${i + 1}`, status: "pending", text })),
    };
    writePrivateFile(path.join(this.dir, name), JSON.stringify(doc, null, 2));
    writePrivateFile(this.pointerPath, name);
    return doc;
  }

  /** The active list as markdown, or "" when there is none. */
  renderMarkdown(): string {
    const doc = this.load();
    if (!doc) return "";
    const marks: Record<string, string> = {
      done: "[x]",
      in_progress: "[~]",
      skipped: "[-]",
    };
    let md = `# ${doc.title}\n`;
    for (const item of doc.items ?? []) {
      md += `- ${marks[item.status] ?? "[ ]"} ${item.id} ${item.text}\n`;
    }
    return md;
  }
}
