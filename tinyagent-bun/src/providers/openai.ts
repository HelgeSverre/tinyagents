// `openai` wire format — Chat Completions, SSE.

import { readAll, readSse } from "./sse";
import {
  type Delta,
  type ProviderRequest,
  ProviderError,
  httpErrorMessage,
  idleTimeout,
  zeroUsage,
} from "./types";

export function buildBody(req: ProviderRequest, stream: boolean): any {
  const body: any = {
    model: req.model,
    max_completion_tokens: req.maxTokens,
    messages: messagesToWire(req.system, req.messages),
  };
  // gpt-6-luna rejects function tools at any effort but "none"; an explicitly
  // empty variable omits the field for servers that don't know it.
  const effort = "OPENAI_REASONING_EFFORT" in process.env ? process.env.OPENAI_REASONING_EFFORT : "none";
  if (effort) body.reasoning_effort = effort;
  const tools = toolsToWire(req.tools);
  if (tools.length > 0) body.tools = tools;
  if (stream) {
    body.stream = true;
    body.stream_options = { include_usage: true };
  }
  return body;
}

function toolsToWire(tools: any[]): any[] {
  return tools.map((t) => ({
    type: "function",
    function: { name: t.name, description: t.description, parameters: t.input_schema },
  }));
}

function messagesToWire(system: string, messages: any[]): any[] {
  const out: any[] = [];
  if (system) out.push({ role: "system", content: system });
  for (const message of messages) {
    const text: string[] = [];
    const calls: any[] = [];
    const results: any[] = [];
    for (const block of message.content) {
      switch (block.type) {
        case "text":
          if (block.text) text.push(block.text);
          break;
        case "tool_use":
          calls.push({
            id: block.id,
            type: "function",
            function: { name: block.name, arguments: JSON.stringify(block.input ?? {}) },
          });
          break;
        case "tool_result": {
          // Chat Completions has no error flag: errors carry an "Error: " prefix.
          const payload = typeof block.content === "string" ? block.content : JSON.stringify(block.content);
          results.push({
            role: "tool",
            tool_call_id: block.tool_use_id,
            content: block.is_error ? "Error: " + payload : payload,
          });
          break;
        }
        default:
          break;
      }
    }
    if (message.role === "user") {
      out.push(...results);
      if (text.length > 0) out.push({ role: "user", content: text.join("\n") });
    } else if (message.role === "assistant") {
      if (text.length === 0 && calls.length === 0) continue;
      const assistant: any = { role: "assistant", content: text.length > 0 ? text.join("\n") : null };
      if (calls.length > 0) assistant.tool_calls = calls;
      out.push(assistant);
    }
  }
  return out;
}

function endpoint(req: ProviderRequest): string {
  return req.baseUrl + "/chat/completions";
}

function headers(req: ProviderRequest): Record<string, string> {
  return {
    authorization: "Bearer " + req.apiKey,
    "content-type": "application/json",
    accept: "text/event-stream",
  };
}

function stopReason(finish: unknown): string {
  switch (finish) {
    case "tool_calls":
      return "tool_use";
    case "length":
      return "max_tokens";
    default:
      return "end_turn";
  }
}

export async function callOnce(req: ProviderRequest): Promise<{ status: number; body: string }> {
  const response = await fetch(endpoint(req), {
    method: "POST",
    headers: headers(req),
    body: JSON.stringify(buildBody(req, false)),
    signal: AbortSignal.timeout(idleTimeout() * 1000),
  });
  const body = await readAll(response.body, idleTimeout());
  return { status: response.status, body };
}

export async function* stream(req: ProviderRequest, signal: AbortSignal): AsyncGenerator<Delta> {
  const idleMs = idleTimeout() * 1000;
  const response = await fetch(endpoint(req), {
    method: "POST",
    headers: headers(req),
    body: JSON.stringify(buildBody(req, true)),
    signal,
  });
  if (!response.ok) {
    const body = await readAll(response.body, idleMs, signal);
    throw new ProviderError(httpErrorMessage(response.status, body));
  }
  if (!response.body) throw new ProviderError("empty response body");

  const callIds: string[] = []; // tool_calls[].index → call id
  let stop = "end_turn";
  let usage = zeroUsage();
  let sawUsage = false;

  for await (const data of readSse(response.body, idleMs, signal)) {
    if (data === "[DONE]") break;
    let event: any;
    try {
      event = JSON.parse(data);
    } catch {
      continue;
    }
    if (event?.error) {
      throw new ProviderError(event.error.message ?? data);
    }
    const u = event?.usage;
    if (u && typeof u === "object") {
      usage = {
        in: u.prompt_tokens ?? 0,
        out: u.completion_tokens ?? 0,
        cacheRead: u.prompt_tokens_details?.cached_tokens ?? 0,
      };
      sawUsage = true;
    }
    const choice = event?.choices?.[0];
    if (!choice) continue;
    const delta = choice.delta ?? {};
    if (typeof delta.content === "string" && delta.content.length > 0) {
      yield { kind: "text", text: delta.content };
    }
    for (const call of delta.tool_calls ?? []) {
      const index = call.index ?? 0;
      while (callIds.length <= index) callIds.push("");
      if (!callIds[index]) {
        callIds[index] = call.id || `call_${Math.random().toString(36).slice(2, 12)}`;
        yield { kind: "tool_start", callId: callIds[index], name: call.function?.name ?? "" };
      }
      const args = call.function?.arguments;
      if (typeof args === "string" && args.length > 0) {
        yield { kind: "tool_delta", callId: callIds[index], chunk: args };
      }
    }
    if (typeof choice.finish_reason === "string") stop = stopReason(choice.finish_reason);
  }

  if (sawUsage) yield { kind: "usage", usage };
  if (signal.aborted) throw new ProviderError("cancelled");
  yield { kind: "stop", reason: stop };
}
