// `anthropic` wire format — Messages API, SSE.
//
// The session log already stores Anthropic-shaped blocks, so conversion is
// mostly filtering: drop thinking blocks (no signatures here), empty text, and
// messages left empty after that.

import { readAll, readSse } from "./sse";
import {
  type Delta,
  type ProviderRequest,
  ProviderError,
  httpErrorMessage,
  idleTimeout,
  zeroUsage,
} from "./types";

const ANTHROPIC_VERSION = "2023-06-01";

export function buildBody(req: ProviderRequest, stream: boolean): any {
  const body: any = {
    model: req.model,
    max_tokens: req.maxTokens,
    messages: messagesToWire(req.messages),
  };
  if (req.system) body.system = req.system;
  if (req.tools.length > 0) body.tools = req.tools;
  if (stream) body.stream = true;
  return body;
}

function messagesToWire(messages: any[]): any[] {
  const out: any[] = [];
  for (const message of messages) {
    const blocks: any[] = [];
    for (const block of message.content) {
      switch (block.type) {
        case "text":
          if (block.text) blocks.push(block);
          break;
        case "tool_use":
        case "tool_result":
          blocks.push(block);
          break;
        default:
          break;
      }
    }
    if (blocks.length === 0) continue;
    const last = out[out.length - 1];
    if (last && last.role === message.role) last.content.push(...blocks);
    else out.push({ role: message.role, content: blocks });
  }
  return out;
}

function endpoint(req: ProviderRequest): string {
  return req.baseUrl + "/v1/messages";
}

function headers(req: ProviderRequest): Record<string, string> {
  return {
    "x-api-key": req.apiKey,
    "anthropic-version": ANTHROPIC_VERSION,
    "content-type": "application/json",
    accept: "text/event-stream",
  };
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

  const toolIds: string[] = []; // content-block index → tool call id
  let stop = "end_turn";
  let usage = zeroUsage();
  let sawUsage = false;

  for await (const data of readSse(response.body, idleMs, signal)) {
    let event: any;
    try {
      event = JSON.parse(data);
    } catch {
      continue;
    }
    switch (event?.type) {
      case "message_start": {
        const u = event.message?.usage ?? {};
        usage = {
          in: u.input_tokens ?? 0,
          out: usage.out,
          cacheRead: u.cache_read_input_tokens ?? 0,
        };
        sawUsage = true;
        break;
      }
      case "content_block_start": {
        const index = event.index ?? 0;
        while (toolIds.length <= index) toolIds.push("");
        const block = event.content_block;
        if (block?.type === "tool_use") {
          toolIds[index] = block.id;
          yield { kind: "tool_start", callId: block.id, name: block.name };
        }
        break;
      }
      case "content_block_delta": {
        const index = event.index ?? 0;
        const delta = event.delta ?? {};
        if (delta.type === "text_delta") yield { kind: "text", text: delta.text ?? "" };
        else if (delta.type === "input_json_delta" && index < toolIds.length) {
          yield { kind: "tool_delta", callId: toolIds[index], chunk: delta.partial_json ?? "" };
        } else if (delta.type === "thinking_delta") yield { kind: "thinking", text: delta.thinking ?? "" };
        break;
      }
      case "message_delta": {
        const reason = event.delta?.stop_reason;
        if (typeof reason === "string") stop = anthropicStopReason(reason);
        const u = event.usage;
        if (u) {
          // Take the message_delta value; don't add it to message_start's.
          usage = {
            in: usage.in,
            out: u.output_tokens ?? usage.out,
            cacheRead: u.cache_read_input_tokens ?? usage.cacheRead,
          };
          sawUsage = true;
        }
        break;
      }
      case "message_stop":
        if (sawUsage) yield { kind: "usage", usage };
        if (signal.aborted) throw new ProviderError("cancelled");
        yield { kind: "stop", reason: stop };
        return;
      case "error":
        throw new ProviderError(event.error?.message ?? data);
      default:
        break;
    }
  }

  if (sawUsage) yield { kind: "usage", usage };
  if (signal.aborted) throw new ProviderError("cancelled");
  yield { kind: "stop", reason: stop };
}

export function anthropicStopReason(reason: string): string {
  switch (reason) {
    case "tool_use":
      return "tool_use";
    case "max_tokens":
      return "max_tokens";
    case "end_turn":
    case "stop_sequence":
      return "end_turn";
    default:
      return "end_turn";
  }
}
