// Rebuilding a request from the JSONL log (SPECIFICATION.md → Rebuilding a
// request from the log, → Safe buffer).
//
// Repairs happen in the request only; the log is never rewritten.

import { contextWindow } from "./core";
import type { AgentKind } from "./agents";
import type { Entry } from "./session";
import type { NeutralMessage } from "./providers/types";

const SAFE_BUFFER_RATIO = 0.3;

/** Indices of the `message` / `tool_result` entries that belong in this
 *  agent's request. Standalone `tool_use` entries duplicate the assistant
 *  message's blocks and are skipped. */
export function agentEntries(entries: Entry[], forAgent: AgentKind): number[] {
  const mine: number[] = [];
  const callers: string[] = []; // `from` of each open delegate span
  for (let i = 0; i < entries.length; i++) {
    const entry = entries[i];
    if (entry.type === "delegate_start") {
      callers.push(entry.from);
      continue;
    }
    if (entry.type === "delegate_end") {
      callers.pop();
      continue;
    }
    if (entry.type !== "message" && entry.type !== "tool_result") continue;
    // Rule 1: inside a delegation this agent made, everything is the callee's.
    if (callers.includes(forAgent)) continue;
    if (entry.agent && entry.agent !== forAgent) continue;
    mine.push(i);
  }
  return mine;
}

const isUserMessage = (entry: Entry) => entry.type === "message" && entry.role === "user";

/** ceil(utf8_bytes(entry JSON line) / 4) — no tokenizer dependency. */
export function entryTokens(entry: Entry): number {
  return Math.ceil(Buffer.byteLength(JSON.stringify(entry), "utf8") / 4);
}

interface RawMessage {
  role: "user" | "assistant";
  content: any[];
}

/** Rules 2–5: every tool_use gets a result, orphan results drop, duplicate
 *  call ids keep the first, same-role neighbours merge. */
function repair(messages: RawMessage[]): NeutralMessage[] {
  const results = new Map<string, any>();
  for (const message of messages) {
    for (const block of message.content) {
      if (block.type === "tool_result" && !results.has(block.tool_use_id)) {
        results.set(block.tool_use_id, block);
      }
    }
  }

  const seen = new Set<string>();
  const ordered: RawMessage[] = [];
  for (const message of messages) {
    const content: any[] = [];
    const answers: any[] = [];
    for (const block of message.content) {
      if (block.type === "tool_result") continue; // re-attached after its tool_use
      if (block.type === "tool_use") {
        if (seen.has(block.id)) continue;
        seen.add(block.id);
        content.push(block);
        answers.push(
          results.get(block.id) ?? {
            type: "tool_result",
            tool_use_id: block.id,
            is_error: true,
            content: "[tool call interrupted: no result recorded]",
          },
        );
      } else {
        content.push(block);
      }
    }
    if (content.length > 0) ordered.push({ role: message.role, content });
    if (answers.length > 0) ordered.push({ role: "user", content: answers });
  }

  const merged: NeutralMessage[] = [];
  for (const message of ordered) {
    const last = merged[merged.length - 1];
    if (last && last.role === message.role) last.content.push(...message.content);
    else merged.push({ role: message.role, content: [...message.content] });
  }
  return merged;
}

export interface BuiltRequest {
  messages: NeutralMessage[];
  /** Index of the first entry still in the buffer; older ones go in the manifest. */
  cutoff: number;
}

export function buildMessages(entries: Entry[], forAgent: AgentKind): BuiltRequest {
  const mine = agentEntries(entries, forAgent);

  // Newest first while the running total fits; stop at the first misfit.
  const budget = Math.floor(SAFE_BUFFER_RATIO * contextWindow());
  let used = 0;
  let first = mine.length;
  while (first > 0) {
    const tokens = entryTokens(entries[mine[first - 1]]);
    if (used + tokens > budget) break;
    used += tokens;
    first--;
  }

  // Rule 0: start at a user turn. If none fits, the newest user message alone
  // still goes (an empty request is a 400).
  while (first < mine.length && !isUserMessage(entries[mine[first]])) first++;
  if (first === mine.length) {
    for (let k = mine.length - 1; k >= 0; k--) {
      if (isUserMessage(entries[mine[k]])) {
        first = k;
        break;
      }
    }
  }

  const raw: RawMessage[] = [];
  let pending: any[] = []; // consecutive tool results → one user message
  for (let k = first; k < mine.length; k++) {
    const entry = entries[mine[k]];
    if (entry.type === "tool_result") {
      pending.push({
        type: "tool_result",
        tool_use_id: entry.call_id,
        content: entry.content,
        is_error: entry.is_error,
      });
    } else {
      if (pending.length > 0) {
        raw.push({ role: "user", content: pending });
        pending = [];
      }
      raw.push({ role: entry.role, content: entry.content });
    }
  }
  if (pending.length > 0) raw.push({ role: "user", content: pending });

  return { messages: repair(raw), cutoff: first < mine.length ? mine[first] : entries.length };
}
