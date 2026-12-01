// The agent loop: build a request from the log, stream it, execute tool
// calls inline, append results, repeat — until the model stops asking for
// tools, the user cancels, a provider fails, or 50 round-trips pass.

import {
  type AgentKind,
  type AgentSpec,
  PROMPTS,
  TOOLSETS,
  agentSpec,
  renderPrompt,
} from "./agents";
import { buildMessages } from "./request";
import type { ContentBlock, Entry, SessionLog } from "./session";
import {
  CancelledError,
  IdleError,
  type NeutralMessage,
  ProviderError,
  type Usage,
  buildRequest,
  idleTimeout,
  zeroUsage,
} from "./providers/types";
import { streamRequest } from "./providers";
import {
  type Out,
  agentTag,
  charCount,
  delegateEndLine,
  delegateStartLine,
  red,
  toolCallLine,
  toolResultLine,
} from "./transcript";
import {
  type Tool,
  type ToolCtx,
  ToolRegistry,
  type ToolResult,
  bashTool,
  delegateToolSpec,
  fail,
  grepTool,
  readHistoryTool,
  readTool,
  taskTools,
  writeTool,
} from "./tools/registry";
import { historyManifest } from "./tools/history";

export type StopReason = "end_turn" | "tool_use" | "max_tokens" | "cancelled" | "error" | "loop_cap";

export interface TurnResult {
  text: string;
  stopReason: StopReason;
  error: string;
}

interface StreamOutcome {
  blocks: ContentBlock[];
  stopReason: StopReason;
  usage: Usage;
  error: string;
}

const MAX_ROUND_TRIPS = 50;
const MAX_OUTPUT_TOKENS = 32_000;

function cancelledResult(): ToolResult {
  return {
    content: "[cancelled by user]",
    isError: true,
    truncated: false,
    originalBytes: 0,
    summary: "cancelled",
  };
}

function summaryOf(result: ToolResult): string {
  if (result.summary) return result.summary;
  if (result.isError) {
    const firstLine = (result.content.split("\n").find((l) => l.trim().length > 0) ?? "").trim();
    return `error: ${firstLine.slice(0, 80)}`;
  }
  return "ok";
}

export class AgentRuntime {
  /** Agent whose loop is currently running (the delegate caller). */
  private currentAgent: AgentKind = "coder";
  private currentCallId = "";
  private subAgentAbort: "" | "error" | "cancelled" = "";
  private cancelRequested = false;
  private abortCtl: AbortController | null = null;

  private readonly registry: ToolRegistry;
  private readonly ctx: ToolCtx;
  private active = 0;

  constructor(
    readonly sess: SessionLog,
    readonly out: Out,
  ) {
    const delegate: Tool = {
      ...delegateToolSpec,
      run: (input) => this.runDelegate(input),
    };
    this.registry = new ToolRegistry([
      readTool,
      writeTool,
      bashTool,
      grepTool,
      readHistoryTool,
      ...taskTools,
      delegate,
    ]);
    this.ctx = {
      sessionPath: sess.path,
      tasks: sess.tasks,
      isCancelled: () => this.cancelRequested,
    };
  }

  /** SIGINT while a turn is in flight: abort the stream / kill the tool. */
  requestCancel(): void {
    this.cancelRequested = true;
    this.abortCtl?.abort();
  }

  /** True while a model round-trip or tool is running. */
  get busy(): boolean {
    return this.active > 0;
  }

  toolsFor(agent: AgentKind) {
    return this.registry.schemas(TOOLSETS[agent]);
  }

  resetCancel(): void {
    this.cancelRequested = false;
    this.abortCtl = null;
    this.subAgentAbort = "";
  }

  systemPrompt(spec: AgentSpec, entries: Entry[], cutoff: number): string {
    const tools = TOOLSETS[spec.kind]
      .map((name) => {
        const tool = this.registry.get(name);
        return tool ? `- ${tool.name} — ${tool.description}\n` : "";
      })
      .join("");
    let prompt = renderPrompt(PROMPTS[spec.kind], {
      pwd: this.sess.pwd,
      gitBranch: this.sess.gitBranch,
      model: spec.model,
      tasksMd: this.sess.tasks.renderMarkdown(),
      toolsMd: tools,
    });
    const manifest = historyManifest(entries, cutoff);
    if (manifest && entries.length > 0) prompt += "\n" + manifest;
    return prompt;
  }

  // ── one provider round-trip ───────────────────────────────────────────────

  private async streamOnce(
    spec: AgentSpec,
    system: string,
    messages: NeutralMessage[],
    tools: { name: string; description: string; input_schema: any }[],
    agent: AgentKind,
  ): Promise<StreamOutcome> {
    const outcome: StreamOutcome = {
      blocks: [],
      stopReason: "end_turn",
      usage: zeroUsage(),
      error: "",
    };

    let currentText = "";
    let inBlock = false; // the `[agent] ` prefix has been printed for this block
    let atLineStart = true;
    const toolNames = new Map<string, string>();
    const toolInputs = new Map<string, string>();
    const toolOrder: string[] = [];

    const put = (s: string) => {
      if (!s) return;
      this.out.write(s);
      atLineStart = s.endsWith("\n");
    };

    this.abortCtl = new AbortController();
    const signal = this.abortCtl.signal;
    try {
      const req = buildRequest(spec.provider, spec.model, system, messages, tools, MAX_OUTPUT_TOKENS);
      for await (const delta of streamRequest(req, signal)) {
        switch (delta.kind) {
          case "text":
            currentText += delta.text;
            if (inBlock) {
              put(delta.text);
            } else {
              const shown = delta.text.replace(/^\s+/, "");
              if (shown.length > 0) {
                if (!atLineStart) put("\n");
                put(agentTag(agent) + " " + shown);
                inBlock = true;
              }
            }
            break;
          case "tool_start":
            if (currentText.length > 0) {
              outcome.blocks.push({ type: "text", text: currentText });
              currentText = "";
            }
            inBlock = false;
            toolNames.set(delta.callId, delta.name);
            toolInputs.set(delta.callId, "");
            toolOrder.push(delta.callId);
            break;
          case "tool_delta":
            toolInputs.set(delta.callId, (toolInputs.get(delta.callId) ?? "") + delta.chunk);
            break;
          case "usage":
            outcome.usage = {
              in: Math.max(outcome.usage.in, delta.usage.in),
              out: Math.max(outcome.usage.out, delta.usage.out),
              cacheRead: Math.max(outcome.usage.cacheRead, delta.usage.cacheRead),
            };
            break;
          case "thinking":
            break;
          case "stop":
            outcome.stopReason = normalizeStop(delta.reason);
            break;
        }
        if (delta.kind === "stop") break;
      }
    } catch (err: any) {
      if (signal.aborted || err instanceof CancelledError || this.cancelRequested) {
        outcome.stopReason = "cancelled";
      } else if (err instanceof IdleError) {
        outcome.stopReason = "error";
        outcome.error = `no data from ${spec.provider} for ${idleTimeout()}s`;
      } else if (err instanceof ProviderError) {
        outcome.stopReason = "error";
        outcome.error = err.message;
      } else {
        outcome.stopReason = "error";
        outcome.error = err?.message ?? String(err);
      }
    } finally {
      this.abortCtl = null;
    }

    if (!atLineStart) put("\n");
    if (currentText.length > 0) outcome.blocks.push({ type: "text", text: currentText });
    for (const callId of toolOrder) {
      let input: any = {};
      const raw = toolInputs.get(callId) ?? "";
      if (raw.length > 0) {
        try {
          input = JSON.parse(raw);
        } catch {
          input = {};
        }
      }
      outcome.blocks.push({
        type: "tool_use",
        id: callId,
        name: toolNames.get(callId) ?? "",
        input,
      });
    }
    return outcome;
  }

  // ── tools ─────────────────────────────────────────────────────────────────

  private async runTool(toolUse: Extract<ContentBlock, { type: "tool_use" }>): Promise<ToolResult> {
    if (toolUse.name === "delegate") {
      this.out.line(
        delegateStartLine(String(toolUse.input?.agent ?? ""), String(toolUse.input?.brief ?? "")),
      );
    } else {
      this.out.line(toolCallLine(toolUse.name, toolUse.input));
    }
    this.currentCallId = toolUse.id;
    let result = await this.registry.dispatch(toolUse.name, toolUse.input, this.ctx);
    if (this.cancelRequested) result = cancelledResult();
    if (toolUse.name === "delegate" && result.summary) {
      // The sub-agent ran: `∘ delegate → <n> chars | cancelled | error: …`.
      this.out.line(delegateEndLine(result.summary));
    } else {
      this.out.line(toolResultLine(summaryOf(result), result.isError));
    }
    return result;
  }

  private async runDelegate(input: any): Promise<ToolResult> {
    const targetName = input?.agent;
    if (targetName !== "explorer" && targetName !== "planner") {
      return fail(`unknown agent: ${targetName} (delegate to explorer or planner)`);
    }
    const target = targetName as AgentKind;
    const caller = this.currentAgent;
    if (target === caller) {
      return fail(`cannot delegate to ${target}: an agent cannot delegate to itself`);
    }
    const brief = typeof input?.brief === "string" ? input.brief : "";
    const parentCall = this.currentCallId;

    this.sess.appendDelegateStart(caller, target, parentCall, brief);
    this.sess.appendMessage("user", target, [{ type: "text", text: brief }]);
    const result = await this.runTurn(target, true);

    let toolResult: ToolResult;
    switch (result.stopReason) {
      case "end_turn":
        toolResult = {
          content: result.text,
          isError: false,
          truncated: false,
          originalBytes: Buffer.byteLength(result.text, "utf8"),
          summary: charCount(result.text),
        };
        break;
      case "error":
        this.subAgentAbort = "error";
        toolResult = fail(`[delegate failed: ${result.error}]`);
        toolResult.summary = `error: ${result.error}`;
        break;
      case "cancelled":
        this.subAgentAbort = "cancelled";
        toolResult = cancelledResult();
        break;
      case "loop_cap":
        toolResult = fail(result.error);
        toolResult.summary = `error: ${result.error}`;
        break;
      default: {
        const text = `${result.text}\n[${target} stopped: ${result.stopReason}]`;
        toolResult = {
          content: text,
          isError: false,
          truncated: false,
          originalBytes: Buffer.byteLength(text, "utf8"),
          summary: charCount(text),
        };
      }
    }
    this.sess.appendDelegateEnd(caller, target, parentCall, toolResult.content);
    return toolResult;
  }

  // ── the loop ──────────────────────────────────────────────────────────────

  async runTurn(agent: AgentKind, nested = false): Promise<TurnResult> {
    const previousAgent = this.currentAgent;
    this.currentAgent = agent;
    this.active++;
    const spec = agentSpec(agent);
    const result: TurnResult = { text: "", stopReason: "end_turn", error: "" };
    let trips = 0;

    try {
      for (;;) {
        if (this.cancelRequested) {
          result.stopReason = "cancelled";
          return result;
        }
        if (trips === MAX_ROUND_TRIPS) {
          result.error = `stopped after ${MAX_ROUND_TRIPS} model round-trips`;
          if (!nested) this.out.line(red("error: " + result.error));
          result.stopReason = "loop_cap";
          return result;
        }
        trips++;

        const entries = this.sess.entries();
        const { messages, cutoff } = buildMessages(entries, agent);
        const tools = this.registry.schemas(TOOLSETS[agent]);
        const system = this.systemPrompt(spec, entries, cutoff);

        const outcome = await this.streamOnce(spec, system, messages, tools, agent);
        result.stopReason = outcome.stopReason;

        if (outcome.stopReason === "error") {
          // A provider error never writes an assistant message.
          result.error = outcome.error;
          if (!nested) this.out.line(red("error: " + outcome.error));
          return result;
        }

        const cancelled = outcome.stopReason === "cancelled";
        // Keep what was said, without usage; a half-streamed tool call never ran.
        const blocks: ContentBlock[] = cancelled
          ? outcome.blocks.filter(
              (b): b is Extract<ContentBlock, { type: "text" }> => b.type === "text" && b.text.length > 0,
            )
          : outcome.blocks;

        if (blocks.length > 0) {
          this.sess.appendMessage(
            "assistant",
            agent,
            blocks,
            cancelled ? undefined : outcome.usage,
            outcome.stopReason,
          );
        }
        result.text = blocks
          .filter((b): b is Extract<ContentBlock, { type: "text" }> => b.type === "text")
          .map((b) => b.text)
          .join("");

        if (cancelled) return result;

        const toolUses = blocks.filter(
          (b): b is Extract<ContentBlock, { type: "tool_use" }> => b.type === "tool_use",
        );
        if (toolUses.length === 0) return result;

        for (const toolUse of toolUses) {
          this.sess.appendToolUse(toolUse.id, toolUse.name, toolUse.input, agent);
          const toolResult = this.cancelRequested ? cancelledResult() : await this.runTool(toolUse);
          this.sess.appendToolResult(toolUse.id, agent, toolResult);
          if (this.subAgentAbort) break;
        }

        if (this.cancelRequested) {
          result.stopReason = "cancelled";
          return result;
        }
        if (this.subAgentAbort === "error") {
          // Already printed in the delegate line; the turn ends here.
          result.stopReason = "error";
          result.error = "";
          return result;
        }
        if (this.subAgentAbort === "cancelled") {
          result.stopReason = "cancelled";
          return result;
        }
      }
    } finally {
      this.currentAgent = previousAgent;
      this.active--;
    }
  }
}

function normalizeStop(reason: string): StopReason {
  switch (reason) {
    case "tool_use":
      return "tool_use";
    case "max_tokens":
      return "max_tokens";
    case "cancelled":
      return "cancelled";
    case "error":
      return "error";
    default:
      return "end_turn";
  }
}

/** Used by the status line: in+out of the agent's most recent assistant message. */
export function usedTokens(entries: Entry[], agent: AgentKind): number {
  for (let i = entries.length - 1; i >= 0; i--) {
    const entry = entries[i];
    if (entry.type === "message" && entry.role === "assistant" && entry.agent === agent && entry.usage) {
      return (entry.usage.in ?? 0) + (entry.usage.out ?? 0);
    }
  }
  return 0;
}
