// Step 2 + Step 3 provider client.
//
// Step 2: non-streaming POST to Anthropic Messages API. Returns raw response
// body as a String; caller prints to stderr. (debugPrompt, unchanged.)
//
// Step 3: streaming POST via SSE (`"stream": true`). We shell out to curl
// (`curl -N --no-buffer`) via sys.io.Process and read the child's stdout
// line-by-line. Each SSE event is parsed and dispatched to a set of
// callbacks. Cancellation is cooperative: a shared stopFlag plus
// `process.kill()` from the caller thread.
//
// Why curl for streaming?
//   `haxe.Http.onBytes` on hxcpp does NOT stream — it fires once with the
//   full body. `onData` ditto. There is no event-based network API in the
//   hxcpp stdlib that delivers partial chunks. curl is ubiquitous on dev
//   machines and `sys.io.Process` gives us per-line stdout reads + kill().
//   This is the same pattern the F# impl used before .NET shipped first-
//   class SSE types.
//
// This file is single-threaded from its own point of view: the caller is
// expected to run streamPrompt on a dedicated reader thread.

import haxe.Json;
import sys.io.Process;
#if !use_curl
import haxe.Http;
#end

// Callbacks are plain function refs — no Promises, no Futures. The reader
// thread calls these synchronously as SSE events arrive.
typedef StreamCallbacks = {
    var onChunk : (text:String) -> Void;                 // every text_delta
    var onStop  : (inTok:Int, outTok:Int) -> Void;       // message_stop final usage
    var onError : (msg:String) -> Void;                  // transport / HTTP / parse
};

// Step 6 — agent-loop streaming callbacks.
//
// streamAgent parses text_delta + tool_use content blocks in the same
// stream. Each Anthropic `content_block_start` with type=tool_use emits
// onToolStart(id, name). Subsequent `content_block_delta` with
// delta.type=input_json_delta append `partial_json` to that block's
// buffer; `content_block_stop` on that index fires onToolStop with the
// accumulated JSON string (caller parses).
//
// onStop carries the provider-reported stop_reason so the agent loop
// can decide whether to dispatch tools (stop_reason=tool_use) or return
// control to the user (end_turn / max_tokens / stop_sequence).
typedef AgentCallbacks = {
    var onChunk     : (text:String) -> Void;                                 // text_delta
    var onToolStart : (callId:String, name:String, index:Int) -> Void;       // content_block_start: tool_use
    var onToolStop  : (callId:String, name:String, index:Int, inputJson:String) -> Void; // content_block_stop on a tool_use block
    var onStop      : (stopReason:String, inTok:Int, outTok:Int) -> Void;    // message_stop
    var onError     : (msg:String) -> Void;                                  // transport / HTTP / parse
};

// StopFlag: any object with a ref-accessible bool. We keep the type
// deliberately open so Main can back it with hx.concurrent.atomic.AtomicBool
// OR a mutex-guarded bool — the Provider just reads via .get().
// In practice Main uses hx.concurrent.atomic.AtomicBool which exposes .get().
// If that class name proves wrong (see JOURNAL), substitute a Mutex + Bool.
typedef StopFlag = { function get():Bool; };

class Provider {
    public static inline var ENDPOINT    = "https://api.anthropic.com/v1/messages";
    public static inline var API_VERSION = "2023-06-01";
    public static inline var MODEL       = "claude-opus-4-5";
    public static inline var MAX_TOKENS  = 1024;

    // ---- Step 2: non-streaming debug prompt (UNCHANGED) --------------------

    // POST prompt → raw JSON response body. Throws on transport / HTTP error;
    // caller maps to exit 1. Missing API key is the caller's responsibility.
    public static function debugPrompt(prompt:String, apiKey:String):String {
        var body = Json.stringify({
            model: MODEL, max_tokens: MAX_TOKENS,
            messages: [ { role: "user", content: prompt } ]
        });
#if use_curl
        var p = new Process("curl", [
            "-sS", "--fail-with-body", "-X", "POST", ENDPOINT,
            "-H", "content-type: application/json",
            "-H", "anthropic-version: " + API_VERSION,
            "-H", "x-api-key: " + apiKey,
            "--data-binary", "@-"
        ]);
        p.stdin.writeString(body);
        p.stdin.close();
        var out = p.stdout.readAll().toString();
        var err = p.stderr.readAll().toString();
        var code = p.exitCode();
        p.close();
        if (code != 0) throw "curl exit " + code + ": " + err + " | body: " + out;
        return out;
#else
        var http = new Http(ENDPOINT);
        http.addHeader("content-type",     "application/json");
        http.addHeader("anthropic-version", API_VERSION);
        http.addHeader("x-api-key",         apiKey);
        http.setPostData(body);

        var result:String = null;
        var error:String  = null;
        http.onData  = function(d:String) { result = d; };
        http.onError = function(m:String) { error  = m; };
        http.request(true);

        if (error != null) {
            var extra = (http.responseData != null) ? " | body: " + http.responseData : "";
            throw "http error: " + error + extra;
        }
        return result;
#end
    }

    // ---- Step 3: streaming ------------------------------------------------

    // Spawn curl, stream SSE, dispatch to callbacks. Blocks the calling
    // thread until the stream ends, is cancelled (stopFlag.get() == true),
    // or errors out. Cancellation cleanup: we kill the curl child and
    // return; callbacks won't fire after cancel.
    //
    // activeProcess is set to the spawned Process so the *input* thread can
    // `.kill()` it as a backstop in case the stopFlag poll is stuck on a
    // readLine() that never returns. This is the belt-and-braces approach
    // recommended in the task brief.
    public static function streamPrompt(
        prompt  : String,
        apiKey  : String,
        cb      : StreamCallbacks,
        stopFlag: StopFlag,
        onProcess: (p:Process) -> Void   // called once, right after spawn
    ):Void {
        var body = Json.stringify({
            model      : MODEL,
            max_tokens : MAX_TOKENS,
            stream     : true,
            messages   : [ { role: "user", content: prompt } ]
        });

        var p:Process = null;
        try {
            // `-N`  : --no-buffer, flush every byte as received.
            // `-s`  : silent (no progress meter).
            // `-S`  : still show errors.
            // `--fail-with-body` : non-zero exit on HTTP error; body still
            //                      comes through stdout so we can surface it.
            p = new Process("curl", [
                "-N", "-sS", "--fail-with-body", "-X", "POST", ENDPOINT,
                "-H", "content-type: application/json",
                "-H", "anthropic-version: " + API_VERSION,
                "-H", "x-api-key: " + apiKey,
                "-H", "accept: text/event-stream",
                "--data-binary", "@-"
            ]);
            p.stdin.writeString(body);
            p.stdin.close();
            onProcess(p);
        } catch (e:Dynamic) {
            cb.onError("spawn curl: " + Std.string(e));
            return;
        }

        // SSE parser state. Anthropic emits `event: X\ndata: {...}\n\n`
        // pairs. We collect `data:` lines until a blank line terminates
        // the event, then parse JSON and dispatch.
        var dataBuf = new StringBuf();

        try {
            while (true) {
                if (stopFlag.get()) break;

                var line:String;
                try {
                    // Process.stdout is a haxe.io.Input; readLine() blocks
                    // until '\n' or EOF. On EOF it throws haxe.io.Eof.
                    //
                    // Cancellation race: if stopFlag flips while we're blocked
                    // inside readLine(), we don't see it until the next line
                    // arrives — curl's own keepalive pings (Anthropic sends
                    // `event: ping` roughly every 15s) unblock us. Backstop:
                    // the caller also calls p.kill() which EOFs the pipe.
                    line = p.stdout.readLine();
                } catch (_:haxe.io.Eof) {
                    break;
                }

                if (line == null) break;

                // SSE framing: blank line = end of event.
                if (line.length == 0) {
                    var data = dataBuf.toString();
                    dataBuf = new StringBuf();
                    if (data.length == 0) continue;
                    if (!handleEvent(data, cb)) break;  // message_stop / error
                    continue;
                }

                // Comment line (keepalive ping from some SSE servers).
                if (StringTools.startsWith(line, ":")) continue;

                if (StringTools.startsWith(line, "data:")) {
                    var rest = line.substr(5);
                    if (rest.length > 0 && rest.charCodeAt(0) == 0x20) rest = rest.substr(1);
                    if (dataBuf.length > 0) dataBuf.add("\n");
                    dataBuf.add(rest);
                    continue;
                }

                // `event:` lines and unknown fields: ignored — we key off
                // the `type` field inside the JSON payload instead, which
                // Anthropic always includes.
            }
        } catch (e:Dynamic) {
            cb.onError("stream read: " + Std.string(e));
        }

        // Drain + teardown. If we broke out via stopFlag, kill the child
        // so it doesn't linger. If it already exited, kill() is a no-op
        // on most unices (ESRCH) — we swallow any error.
        try {
            if (stopFlag.get()) p.kill();
        } catch (_:Dynamic) {}

        var code:Int = -1;
        try { code = p.exitCode(); } catch (_:Dynamic) {}
        var err:String = "";
        try { err = p.stderr.readAll().toString(); } catch (_:Dynamic) {}
        try { p.close(); } catch (_:Dynamic) {}

        // If curl failed non-cancelled, surface that. Code 0 on success,
        // non-zero otherwise (curl's own codes or Anthropic HTTP errors
        // via --fail-with-body).
        if (code != 0 && !stopFlag.get()) {
            cb.onError("curl exit " + code + (err.length > 0 ? ": " + err : ""));
        }
    }

    // Returns false when we've seen the terminal event and should stop
    // reading. Returns true to continue.
    static function handleEvent(data:String, cb:StreamCallbacks):Bool {
        var obj:Dynamic;
        try {
            obj = Json.parse(data);
        } catch (e:Dynamic) {
            cb.onError("SSE parse: " + Std.string(e) + " | data=" + data);
            return false;
        }
        var type:String = obj.type;
        if (type == null) return true;

        switch (type) {
            case "content_block_delta":
                // The interesting event: delta.type == "text_delta"
                // carries delta.text — one token (or partial token) to print.
                var delta:Dynamic = obj.delta;
                if (delta == null) return true;
                var dtype:String = delta.type;
                if (dtype == "text_delta") {
                    var text:String = delta.text;
                    if (text != null && text.length > 0) cb.onChunk(text);
                }
                return true;

            case "message_delta":
                // Final usage arrives here on Anthropic's stream. We stash
                // it until `message_stop` fires. Anthropic's current
                // behaviour is to put `output_tokens` on `message_delta`
                // and `input_tokens` on `message_start`; the `delta`
                // object itself carries `stop_reason` / `stop_sequence`
                // which we don't need at step 3.
                var usage:Dynamic = obj.usage;
                if (usage != null && usage.output_tokens != null) {
                    _lastOutTok = usage.output_tokens;
                }
                return true;

            case "message_start":
                var msg:Dynamic = obj.message;
                if (msg != null) {
                    var u:Dynamic = msg.usage;
                    if (u != null) {
                        _lastInTok  = (u.input_tokens  != null) ? u.input_tokens  : 0;
                        _lastOutTok = (u.output_tokens != null) ? u.output_tokens : 0;
                    }
                }
                return true;

            case "message_stop":
                cb.onStop(_lastInTok, _lastOutTok);
                return false;

            case "error":
                var e:Dynamic = obj.error;
                var msg:String = (e != null && e.message != null) ? e.message : data;
                cb.onError("stream error: " + msg);
                return false;

            default:
                // content_block_start, content_block_stop, ping, etc. —
                // step 3 MVP only needs text_delta. Tool blocks land at step 6.
                return true;
        }
    }

    // Sticky usage counters between message_start / message_delta / message_stop.
    // Only one stream at a time per process, so statics are fine for step 3.
    // (If we ever run concurrent streams, these move onto a per-stream struct.)
    static var _lastInTok:Int  = 0;
    static var _lastOutTok:Int = 0;

    // Sticky stop_reason carried from `message_delta.delta.stop_reason` to
    // `message_stop` — Anthropic's SSE emits it on the delta frame, but the
    // agent loop needs to see it together with final usage on the stop
    // frame. Reset at the start of each streamAgent / streamPrompt call
    // via a cold start is implicit (previous stream's value is overwritten
    // during the new stream's message_delta frame).
    static var _lastStopReason:String = null;

    // ---- Step 6: streamAgent (full messages + tools + tool_use parsing) ---
    //
    // Same pipeline as streamPrompt, but:
    //   - Accepts a pre-built `messages` array (Dynamic — the caller must
    //     already have shaped each entry as { role, content } per
    //     Anthropic's Messages API, including prior assistant tool_use
    //     blocks + user tool_result blocks).
    //   - Accepts `tools` — an array of tool-spec Dynamics with the
    //     Anthropic shape `{ name, description, input_schema }`. See
    //     AgentLoop.toolsForRequest().
    //   - Parses `content_block_start` with `content_block.type == "tool_use"`
    //     to capture `id`, `name`, and the content_block `index`.
    //   - Parses `content_block_delta` with `delta.type == "input_json_delta"`
    //     accumulating `partial_json` strings into a per-index buffer.
    //   - Fires onToolStop on `content_block_stop` for a tool_use index with
    //     the accumulated JSON-string input.
    //   - Captures `message_delta.delta.stop_reason` for the final onStop.
    //
    // AgentLoop consumes these callbacks to queue tool executions once the
    // stream terminates (stop_reason == "tool_use") or to return to the
    // user (end_turn / max_tokens / stop_sequence).
    public static function streamAgent(
        messages : Array<Dynamic>,
        tools    : Array<Dynamic>,
        system   : Null<String>,
        apiKey   : String,
        cb       : AgentCallbacks,
        stopFlag : StopFlag,
        onProcess: (p:Process) -> Void
    ):Void {
        // Request body. Anthropic's Messages API accepts:
        //   { model, max_tokens, stream, messages, tools?, system? }
        // `system` is the top-level system prompt (string, not a role).
        // `tools` is an array of {name, description, input_schema}. We
        // leave `tool_choice` unset so the model decides when to call.
        var bodyObj:Dynamic = {
            model:      MODEL,
            max_tokens: MAX_TOKENS,
            stream:     true,
            messages:   messages
        };
        if (tools != null && tools.length > 0) {
            Reflect.setField(bodyObj, "tools", tools);
        }
        if (system != null && system.length > 0) {
            Reflect.setField(bodyObj, "system", system);
        }
        var body = Json.stringify(bodyObj);

        // Reset per-stream sticky state. Matters when streamAgent is
        // called repeatedly in a turn loop — the previous turn's
        // stop_reason would otherwise leak.
        _lastInTok = 0;
        _lastOutTok = 0;
        _lastStopReason = null;

        // Per-block state: name, call_id, partial_json buffer, keyed by
        // the integer `index` Anthropic assigns to each content block in
        // the streamed assistant message. Text blocks have an entry too
        // (name=null), which keeps the dispatch-on-stop logic uniform.
        var blocks = new Map<Int, AgentBlockState>();

        var p:Process = null;
        try {
            p = new Process("curl", [
                "-N", "-sS", "--fail-with-body", "-X", "POST", ENDPOINT,
                "-H", "content-type: application/json",
                "-H", "anthropic-version: " + API_VERSION,
                "-H", "x-api-key: " + apiKey,
                "-H", "accept: text/event-stream",
                "--data-binary", "@-"
            ]);
            p.stdin.writeString(body);
            p.stdin.close();
            onProcess(p);
        } catch (e:Dynamic) {
            cb.onError("spawn curl: " + Std.string(e));
            return;
        }

        var dataBuf = new StringBuf();

        try {
            while (true) {
                if (stopFlag.get()) break;

                var line:String;
                try {
                    line = p.stdout.readLine();
                } catch (_:haxe.io.Eof) {
                    break;
                }

                if (line == null) break;

                if (line.length == 0) {
                    var data = dataBuf.toString();
                    dataBuf = new StringBuf();
                    if (data.length == 0) continue;
                    if (!handleAgentEvent(data, cb, blocks)) break;
                    continue;
                }

                if (StringTools.startsWith(line, ":")) continue;

                if (StringTools.startsWith(line, "data:")) {
                    var rest = line.substr(5);
                    if (rest.length > 0 && rest.charCodeAt(0) == 0x20) rest = rest.substr(1);
                    if (dataBuf.length > 0) dataBuf.add("\n");
                    dataBuf.add(rest);
                    continue;
                }
            }
        } catch (e:Dynamic) {
            cb.onError("stream read: " + Std.string(e));
        }

        try {
            if (stopFlag.get()) p.kill();
        } catch (_:Dynamic) {}

        var code:Int = -1;
        try { code = p.exitCode(); } catch (_:Dynamic) {}
        var err:String = "";
        try { err = p.stderr.readAll().toString(); } catch (_:Dynamic) {}
        try { p.close(); } catch (_:Dynamic) {}

        if (code != 0 && !stopFlag.get()) {
            cb.onError("curl exit " + code + (err.length > 0 ? ": " + err : ""));
        }
    }

    // Agent-event handler. Mirrors handleEvent but also dispatches tool_use
    // blocks. Returns false on terminal events (message_stop / error).
    static function handleAgentEvent(
        data:String, cb:AgentCallbacks, blocks:Map<Int, AgentBlockState>
    ):Bool {
        var obj:Dynamic;
        try {
            obj = Json.parse(data);
        } catch (e:Dynamic) {
            cb.onError("SSE parse: " + Std.string(e) + " | data=" + data);
            return false;
        }
        var type:String = obj.type;
        if (type == null) return true;

        switch (type) {
            case "message_start":
                var msg:Dynamic = obj.message;
                if (msg != null) {
                    var u:Dynamic = msg.usage;
                    if (u != null) {
                        _lastInTok  = (u.input_tokens  != null) ? u.input_tokens  : 0;
                        _lastOutTok = (u.output_tokens != null) ? u.output_tokens : 0;
                    }
                }
                return true;

            case "content_block_start":
                // Two interesting cases: `type: "text"` (no-op, accumulate
                // via text_delta) and `type: "tool_use"` (capture id+name).
                var idx:Int = (obj.index != null) ? obj.index : 0;
                var cb0:Dynamic = obj.content_block;
                if (cb0 == null) return true;
                var ctype:String = cb0.type;
                var st = new AgentBlockState();
                st.type = ctype;
                if (ctype == "tool_use") {
                    st.callId = cb0.id;
                    st.name   = cb0.name;
                    blocks.set(idx, st);
                    cb.onToolStart(st.callId, st.name, idx);
                } else {
                    blocks.set(idx, st);
                }
                return true;

            case "content_block_delta":
                var idx:Int = (obj.index != null) ? obj.index : 0;
                var delta:Dynamic = obj.delta;
                if (delta == null) return true;
                var dtype:String = delta.type;
                if (dtype == "text_delta") {
                    var text:String = delta.text;
                    if (text != null && text.length > 0) cb.onChunk(text);
                } else if (dtype == "input_json_delta") {
                    // partial_json is a *string* fragment — Anthropic
                    // chunks the tool input's JSON encoding across
                    // multiple deltas. Concatenation is byte-wise;
                    // parsing happens on content_block_stop.
                    var frag:String = delta.partial_json;
                    if (frag == null) return true;
                    var st = blocks.get(idx);
                    if (st == null) {
                        // Shouldn't happen — content_block_start fires
                        // first per the API contract. Bail quietly.
                        return true;
                    }
                    if (st.jsonBuf == null) st.jsonBuf = new StringBuf();
                    st.jsonBuf.add(frag);
                }
                return true;

            case "content_block_stop":
                var idx:Int = (obj.index != null) ? obj.index : 0;
                var st = blocks.get(idx);
                if (st == null) return true;
                if (st.type == "tool_use") {
                    var jsonStr = (st.jsonBuf != null) ? st.jsonBuf.toString() : "";
                    // Anthropic sometimes emits zero input_json_delta
                    // frames for tools with empty input — pass "{}" so
                    // the caller's Json.parse doesn't choke on "".
                    if (jsonStr.length == 0) jsonStr = "{}";
                    cb.onToolStop(st.callId, st.name, idx, jsonStr);
                }
                blocks.remove(idx);
                return true;

            case "message_delta":
                var usage:Dynamic = obj.usage;
                if (usage != null && usage.output_tokens != null) {
                    _lastOutTok = usage.output_tokens;
                }
                var d:Dynamic = obj.delta;
                if (d != null && d.stop_reason != null) {
                    _lastStopReason = d.stop_reason;
                }
                return true;

            case "message_stop":
                var sr = (_lastStopReason != null) ? _lastStopReason : "end_turn";
                cb.onStop(sr, _lastInTok, _lastOutTok);
                return false;

            case "error":
                var e:Dynamic = obj.error;
                var msg:String = (e != null && e.message != null) ? e.message : data;
                cb.onError("stream error: " + msg);
                return false;

            default:
                // ping, etc.
                return true;
        }
    }
}

// Per-content-block scratch state for streamAgent. Kept out of the
// Provider class's static field list so two streams on separate threads
// can't corrupt each other (each call to streamAgent owns its own Map).
private class AgentBlockState {
    public var type:String;        // "text" | "tool_use"
    public var callId:String;      // only set for tool_use
    public var name:String;        // only set for tool_use
    public var jsonBuf:StringBuf;  // accumulated input_json_delta partial_json
    public function new() {}
}
