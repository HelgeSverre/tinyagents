// `read_history(offset?, limit?, types?, role?, query?, expand_index?)` —
// windowed random-access into the session JSONL (SPECIFICATION.md →
// Safe buffer + read_history).

import { clip } from "../core";
import { type Entry, loadEntries } from "../session";
import { fail, type ToolCtx, type ToolResult } from "./registry";

export const readHistorySchema = {
  type: "object",
  properties: {
    offset: { type: "integer" },
    limit: { type: "integer" },
    types: { type: "array", items: { type: "string" } },
    role: { type: "string" },
    query: { type: "string" },
    expand_index: { type: "integer" },
  },
};

function preview(s: string): string {
  const flat = s.replace(/\n/g, " ");
  return clip(flat, 200);
}

/** `[<index>] <ts> <type> <who>: <preview>` */
function render(entries: Entry[], index: number): string {
  const entry = entries[index];
  let who = "-";
  let body = "";
  switch (entry.type) {
    case "message": {
      who = `${entry.agent}/${entry.role}`;
      const parts: string[] = [];
      for (const block of entry.content ?? []) {
        if (block.type === "text") parts.push(block.text + " ");
        else if (block.type === "tool_use") parts.push(`[${block.name} call] `);
      }
      body = parts.join("");
      break;
    }
    case "tool_use":
      who = `${entry.agent}/${entry.name}`;
      body = JSON.stringify(entry.input ?? {});
      break;
    case "tool_result": {
      let name = "?";
      for (let j = index - 1; j >= 0; j--) {
        if (entries[j].type === "tool_use" && entries[j].call_id === entry.call_id) {
          name = entries[j].name;
          break;
        }
      }
      who = `${entry.agent}/${name}`;
      body = (entry.is_error ? "[error] " : "") + entry.content;
      break;
    }
    case "delegate_start":
      who = `${entry.from}→${entry.to}`;
      body = entry.brief;
      break;
    case "delegate_end":
      who = `${entry.from}→${entry.to}`;
      body = entry.summary;
      break;
    case "session_start":
      // `<who>` is `-` for session_start.
      body = `model=${entry.model} cwd=${entry.cwd}`;
      break;
  }
  return `[${index}] ${entry.ts} ${entry.type} ${who}: ${preview(String(body).trim())}`;
}

export async function readHistoryRun(input: any, ctx: ToolCtx): Promise<ToolResult> {
  const entries = loadEntries(ctx.sessionPath);

  if (input?.expand_index !== undefined && input?.expand_index !== null) {
    const index = Number(input.expand_index);
    if (!Number.isInteger(index) || index < 0 || index >= entries.length) {
      return fail(
        `index out of range: ${input.expand_index} (entries 0..${entries.length - 1})`,
      );
    }
    return {
      content: JSON.stringify(entries[index]),
      isError: false,
      truncated: false,
      originalBytes: 0,
      summary: "1 entries",
    };
  }

  const offset = Math.max(0, Number.isInteger(input?.offset) ? input.offset : 0);
  const limit = Number.isInteger(input?.limit) ? input.limit : 20;
  const types: string[] = Array.isArray(input?.types) ? input.types.map(String) : [];
  const role = typeof input?.role === "string" ? input.role : "";
  const query = typeof input?.query === "string" ? input.query.toLowerCase() : "";

  const lines: string[] = [];
  for (let i = offset; i < entries.length && lines.length < limit; i++) {
    const entry = entries[i];
    if (types.length > 0 && !types.includes(entry.type)) continue;
    if (role && entry.role !== role) continue;
    const line = render(entries, i);
    if (query && !line.toLowerCase().includes(query)) continue;
    lines.push(line);
  }
  let content =
    lines.length > 0 ? lines.join("\n") : "(no matching entries)";
  content += `\n(${entries.length} entries in session, indices 0..${entries.length - 1})`;
  return {
    content,
    isError: false,
    truncated: false,
    originalBytes: Buffer.byteLength(content, "utf8"),
    summary: `${lines.length} entries`,
  };
}

/** The one-line manifest in the system prompt: `cutoff` is the first entry
 *  still in the request. */
export function historyManifest(entries: Entry[], cutoff: number): string {
  const last = entries.length - 1;
  if (cutoff <= 0) return `History: entries 0..${last} are all in context.`;
  return (
    `History: entries 0..${cutoff - 1} are not in context; call read_history to fetch them. ` +
    `Entries ${cutoff}..${last} follow.`
  );
}
