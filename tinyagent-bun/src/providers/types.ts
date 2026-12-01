// The provider contract: one request shape, one delta stream. Everything
// above this module speaks `ProviderRequest` / `Delta` and never asks which
// wire format is underneath.

import { env, envInt } from "../core";

export type ProviderKind = "openai" | "anthropic";

export function parseProvider(s: string): ProviderKind | null {
  const v = s.trim().toLowerCase();
  return v === "openai" || v === "anthropic" ? v : null;
}

/** Configuration error → exit 2. */
export class ConfigError extends Error {}
/** A provider some agent resolves to has no key → exit 2. */
export class MissingKeyError extends Error {}
/** Transport/HTTP failure → exit 1 (the turn ends). */
export class ProviderError extends Error {}
/** No bytes for the idle timeout. */
export class IdleError extends Error {}
/** The in-flight request was aborted by Ctrl-C. */
export class CancelledError extends Error {}

export interface Usage {
  in: number;
  out: number;
  cacheRead: number;
}

export const zeroUsage = (): Usage => ({ in: 0, out: 0, cacheRead: 0 });

export interface NeutralMessage {
  role: "user" | "assistant";
  /** Anthropic-shaped blocks: text | tool_use | tool_result | thinking. */
  content: any[];
}

export interface ToolSchema {
  name: string;
  description: string;
  input_schema: any;
}

export interface ProviderRequest {
  provider: ProviderKind;
  apiKey: string;
  baseUrl: string;
  model: string;
  system: string;
  messages: NeutralMessage[];
  tools: ToolSchema[];
  maxTokens: number;
}

export type Delta =
  | { kind: "text"; text: string }
  | { kind: "tool_start"; callId: string; name: string }
  | { kind: "tool_delta"; callId: string; chunk: string }
  | { kind: "thinking"; text: string }
  | { kind: "usage"; usage: Usage }
  | { kind: "stop"; reason: string };

export function keyVar(p: ProviderKind): "OPENAI_API_KEY" | "ANTHROPIC_API_KEY" {
  return p === "openai" ? "OPENAI_API_KEY" : "ANTHROPIC_API_KEY";
}

export function apiKey(p: ProviderKind): string {
  const v = env(keyVar(p));
  if (!v) {
    throw new MissingKeyError(`${keyVar(p)} is not set (needed for the ${p} provider)`);
  }
  return v;
}

/** `{OPENAI,ANTHROPIC}_BASE_URL` with one trailing `/` stripped. */
export function baseUrl(p: ProviderKind): string {
  const [name, fallback] =
    p === "openai"
      ? ["OPENAI_BASE_URL", "https://api.openai.com/v1"]
      : ["ANTHROPIC_BASE_URL", "https://api.anthropic.com"];
  let url = env(name) ?? fallback;
  if (url.endsWith("/")) url = url.slice(0, -1);
  return url;
}

/** TINYAGENT_IDLE_TIMEOUT (seconds), default 120. */
export function idleTimeout(): number {
  const v = envInt("TINYAGENT_IDLE_TIMEOUT", 120);
  return v > 0 ? v : 120;
}

export function buildRequest(
  p: ProviderKind,
  model: string,
  system: string,
  messages: NeutralMessage[],
  tools: ToolSchema[],
  maxTokens: number,
): ProviderRequest {
  return {
    provider: p,
    apiKey: apiKey(p),
    baseUrl: baseUrl(p),
    model,
    system,
    messages,
    tools,
    maxTokens,
  };
}

/** Both providers wrap failures as `{"error":{"message":…}}`. */
export function errorMessageOf(body: string): string {
  try {
    const parsed = JSON.parse(body);
    const message = parsed?.error?.message;
    if (typeof message === "string" && message.length > 0) return message;
    if (typeof parsed?.message === "string" && parsed.message.length > 0) return parsed.message;
  } catch {
    /* not JSON */
  }
  return body;
}

export function httpErrorMessage(status: number, body: string): string {
  const trimmed = body.trim();
  try {
    const message = JSON.parse(body)?.error?.message;
    if (typeof message === "string" && message.length > 0) return message;
  } catch {
    /* not JSON */
  }
  return `http ${status}` + (trimmed ? `: ${trimmed}` : "");
}
