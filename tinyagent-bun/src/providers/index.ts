// One place that picks a wire format. Everything above speaks the neutral
// request/delta shapes from types.ts.

import * as anthropic from "./anthropic";
import * as openai from "./openai";
import type { Delta, ProviderRequest } from "./types";

export async function* streamRequest(
  req: ProviderRequest,
  signal: AbortSignal,
): AsyncGenerator<Delta> {
  if (req.provider === "anthropic") {
    yield* anthropic.stream(req, signal);
  } else {
    yield* openai.stream(req, signal);
  }
}

export function callOnce(req: ProviderRequest): Promise<{ status: number; body: string }> {
  return req.provider === "anthropic" ? anthropic.callOnce(req) : openai.callOnce(req);
}

export * from "./types";
