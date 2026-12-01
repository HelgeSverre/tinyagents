// The interactive session: a scrollback transcript, a status line, and one
// prompt line. With a TTY on both ends the line editor reads the prompt;
// otherwise plain lines (pipes, the smoke test).

import fs from "node:fs";
import { isatty } from "node:tty";

import { type AgentKind, agentSpec } from "./agents";
import { type AgentRuntime, usedTokens } from "./agentloop";
import { contextWindow, fmtTokens, homeShorten } from "./core";
import { Editor, type Terminal } from "./editor";
import type { SessionLog } from "./session";
import {
  type Out,
  agentTag,
  bold,
  charCount,
  delegateEndLine,
  delegateStartLine,
  gray,
  toolCallLine,
  yellow,
} from "./transcript";
import { MissingKeyError, apiKey } from "./providers/types";

export function statusLine(sess: SessionLog, agent: AgentKind): string {
  const used = usedTokens(sess.entries(), agent);
  const model = agentSpec(agent).model;
  const budget = fmtTokens(contextWindow());
  return gray(
    [homeShorten(sess.pwd), agent, model, `${fmtTokens(used)}/${budget}`].join(" · "),
  );
}

/** Every provider some agent resolves to must have a key before the first
 *  request and before anything is written. */
export function ensureKeys(): void {
  for (const kind of ["explorer", "planner", "coder"] as AgentKind[]) {
    apiKey(agentSpec(kind).provider);
  }
}

/** Replays a resumed session into the scrollback, in transcript format. */
export function replay(out: Out, sess: SessionLog): void {
  for (const entry of sess.entries()) {
    switch (entry.type) {
      case "message": {
        const text = (entry.content ?? [])
          .filter((b: any) => b.type === "text")
          .map((b: any) => b.text)
          .join("");
        if (!text.trim()) break;
        if (entry.role === "user") out.write(bold("> ") + text.trim() + "\n");
        else out.write(agentTag(entry.agent) + " " + text.trim() + "\n");
        break;
      }
      case "tool_use":
        if (entry.name !== "delegate") out.line(toolCallLine(entry.name, entry.input));
        break;
      case "delegate_start":
        out.line(delegateStartLine(entry.to, entry.brief));
        break;
      case "delegate_end":
        out.line(delegateEndLine(charCount(entry.summary)));
        break;
      default:
        break;
    }
  }
}

let stdinBuffer = "";
let stdinDecoder = new TextDecoder();

/** A blocking line read for the non-TTY REPL. */
export function readPlainLine(): string | null {
  for (;;) {
    const newline = stdinBuffer.indexOf("\n");
    if (newline >= 0) {
      const line = stdinBuffer.slice(0, newline);
      stdinBuffer = stdinBuffer.slice(newline + 1);
      return line;
    }
    const chunk = Buffer.allocUnsafe(4096);
    let n: number;
    try {
      n = fs.readSync(0, chunk, 0, chunk.length, null);
    } catch {
      n = 0;
    }
    if (n <= 0) {
      if (stdinBuffer.length > 0) {
        const rest = stdinBuffer;
        stdinBuffer = "";
        return rest;
      }
      return null;
    }
    stdinBuffer += stdinDecoder.decode(chunk.subarray(0, n), { stream: true });
  }
}

export interface ReplOptions {
  runtime: AgentRuntime;
  sess: SessionLog;
  agent: AgentKind;
  resumed: boolean;
  term: Terminal;
  onExit(code: number): never;
}

const HELP = "/help\n/exit\n/quit\n";

export async function runInteractive(opts: ReplOptions): Promise<void> {
  const { runtime, sess, agent, term, onExit } = opts;
  const out = runtime.out;
  const interactive = isatty(0) && isatty(1);

  // Always the first line: no banner, no session path.
  out.write(statusLine(sess, agent) + "\n");
  if (opts.resumed) replay(out, sess);

  let editor: Editor | null = null;
  if (interactive && term.isSaved) {
    editor = new Editor(term, out, () => statusLine(sess, agent));
  }

  for (;;) {
    let line: string;
    if (editor) {
      const result = editor.readLine();
      if (result.kind === "eof") onExit(0);
      line = result.line;
    } else {
      out.write(bold("> "));
      const plain = readPlainLine();
      if (plain === null) {
        out.write("\n");
        onExit(0);
      }
      line = plain!.trim();
    }

    const text = editor ? line : line.trim();
    if (text.length === 0) continue;

    if (text.startsWith("/")) {
      if (text === "/exit" || text === "/quit") onExit(0);
      if (text === "/help") out.write(HELP);
      else out.write(`unknown command: ${text}  (try /help)\n`);
      continue;
    }

    try {
      ensureKeys();
    } catch (e) {
      if (e instanceof MissingKeyError) {
        // Nothing has been written yet: the session file is lazy.
        process.stderr.write("error: " + e.message + "\n");
        onExit(2);
      }
      throw e;
    }

    sess.appendMessage("user", agent, [{ type: "text", text }]);
    runtime.resetCancel();
    const result = await runtime.runTurn(agent);
    if (result.stopReason === "cancelled") out.line(yellow("[cancelled]"));
    out.write(statusLine(sess, agent) + "\n");
  }
}
