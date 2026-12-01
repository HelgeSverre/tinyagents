// SSE reading over a fetch body: complete events, with the idle timeout
// measured between received chunks (not as a throughput average).

import { CancelledError, IdleError } from "./types";

/** One `reader.read()`, abandoned after `idleMs` of no bytes. */
async function readChunk(
  reader: ReadableStreamDefaultReader<Uint8Array>,
  idleMs: number,
  signal?: AbortSignal,
): Promise<Uint8Array | null> {
  if (signal?.aborted) throw new CancelledError();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timedOut = new Promise<"timeout">((resolve) => {
    timer = setTimeout(() => resolve("timeout"), idleMs);
  });
  let result: ReadableStreamReadResult<Uint8Array> | "timeout";
  try {
    result = await Promise.race([reader.read(), timedOut]);
  } catch (err) {
    if (signal?.aborted) throw new CancelledError();
    throw err;
  } finally {
    clearTimeout(timer);
  }
  if (result === "timeout") throw new IdleError();
  if (result.done) return null;
  return result.value;
}

/**
 * Yields each event's joined `data:` payload. `event:` and comment lines are
 * ignored: both wire formats repeat the event type inside the JSON.
 */
export async function* readSse(
  body: ReadableStream<Uint8Array>,
  idleMs: number,
  signal?: AbortSignal,
): AsyncGenerator<string> {
  const reader = body.getReader();
  const decoder = new TextDecoder();
  let buffer = "";
  let data: string[] = [];
  try {
    for (;;) {
      const chunk = await readChunk(reader, idleMs, signal);
      if (chunk === null) break;
      buffer += decoder.decode(chunk, { stream: true });
      for (;;) {
        const newline = buffer.indexOf("\n");
        if (newline < 0) break;
        let line = buffer.slice(0, newline);
        buffer = buffer.slice(newline + 1);
        if (line.endsWith("\r")) line = line.slice(0, -1);
        if (line === "") {
          if (data.length > 0) {
            yield data.join("\n");
            data = [];
          }
        } else if (line.startsWith("data:")) {
          data.push(line.slice(5).replace(/^ +/, ""));
        }
      }
    }
    if (data.length > 0) yield data.join("\n");
  } finally {
    try {
      await reader.cancel();
    } catch {
      /* already closed */
    }
  }
}

/** Read a whole (non-SSE) body with the same idle guard. */
export async function readAll(
  body: ReadableStream<Uint8Array> | null,
  idleMs: number,
  signal?: AbortSignal,
): Promise<string> {
  if (!body) return "";
  const reader = body.getReader();
  const decoder = new TextDecoder();
  let out = "";
  try {
    for (;;) {
      const chunk = await readChunk(reader, idleMs, signal);
      if (chunk === null) break;
      out += decoder.decode(chunk, { stream: true });
    }
    out += decoder.decode();
  } finally {
    try {
      await reader.cancel();
    } catch {
      /* already closed */
    }
  }
  return out;
}
