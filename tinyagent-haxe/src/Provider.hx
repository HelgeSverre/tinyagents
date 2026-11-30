// Provider layer: two wire formats (SPEC §Providers).
//
//   openai    — Chat Completions SSE at {OPENAI_BASE_URL}/chat/completions
//   anthropic — Messages SSE at {ANTHROPIC_BASE_URL}/v1/messages
//
// Conversation history is always held in the provider-neutral shape the
// JSONL stores: Anthropic-style `{role, content:[blocks]}` messages with
// `text` / `tool_use` / `tool_result` blocks. `Provider.requestBody`
// translates that into the active wire format at request-build time, so a
// session can hop providers between turns.
//
// Transport is curl via sys.io.Process for both streaming and the one-shot
// `--debug-prompt` call. `haxe.Http` on hxcpp does not stream (onData fires
// once with the full body), and one transport is easier to reason about than
// two. curl is fed its whole request — URL, headers, body — as a config file
// on stdin (`-K -`), so the API key never appears in argv (`ps`) or on disk.
//
// Threading: `stream` blocks its calling thread. The caller hands in a
// StopFlag (polled per SSE line) and gets the curl Process via onProcess, so
// the SIGINT watcher can SIGTERM it to unblock a pending readLine().

import haxe.Json;
import sys.io.Process;
import Posix.Interrupt;

enum Wire {
    OpenAI;
    Anthropic;
}

// One agent's resolved provider + model.
typedef ModelSpec = {
    var agent    : String;
    var wire     : Wire;
    var provider : String;   // "openai" | "anthropic" — as it appears in config
    var model    : String;
};

// Thrown by Providers.apiKey; callers map it to exit code 2.
class MissingKey {
    public var variable(default, null):String;
    public function new(variable:String) this.variable = variable;
    public function toString():String return variable + " not set";
}

typedef AgentCallbacks = {
    var onChunk     : (text:String) -> Void;
    var onToolStart : (callId:String, name:String) -> Void;
    var onToolStop  : (callId:String, name:String, inputJson:String) -> Void;
    var onStop      : (stopReason:String, usage:Usage) -> Void;
    var onError     : (msg:String) -> Void;
};

typedef Usage = { inTok:Int, outTok:Int, cacheRead:Int };

typedef StopFlag = { function get():Bool; };

// ---------------------------------------------------------------------------
// Resolution + configuration (env vars only)
// ---------------------------------------------------------------------------

class Providers {
    public static final AGENTS = ["explorer", "planner", "coder"];

    // First match wins: TINYAGENT_<AGENT>_PROVIDER → TINYAGENT_PROVIDER → openai.
    // Model: TINYAGENT_<AGENT>_MODEL → TINYAGENT_MODEL → provider default.
    // An empty variable counts as unset.
    public static function resolve(agent:String):ModelSpec {
        var up = agent.toUpperCase();
        var variable = firstSetName(["TINYAGENT_" + up + "_PROVIDER", "TINYAGENT_PROVIDER"]);
        var name = variable != null ? env(variable) : "openai";
        var wire = switch (name) {
            case "openai": OpenAI;
            case "anthropic": Anthropic;
            case other: throw '$variable: unknown provider "$other" (expected openai or anthropic)';
        };
        var model = firstSet(["TINYAGENT_" + up + "_MODEL", "TINYAGENT_MODEL"]);
        if (model == null) model = defaultModel(wire, agent);
        return { agent: agent, wire: wire, provider: name, model: model };
    }

    // Startup check: every agent's provider must be known. Returns an error
    // message or null. Keys are deliberately NOT checked here.
    public static function validate():Null<String> {
        for (a in AGENTS) {
            try resolve(a) catch (e:String) return e;
        }
        return null;
    }

    public static function defaultModel(wire:Wire, agent:String):String {
        return switch [wire, agent] {
            case [OpenAI, _]: "gpt-6-luna";
            case [Anthropic, "explorer"]: "claude-haiku-5-5";
            case [Anthropic, _]: "claude-opus-5-5";
        };
    }

    public static function keyVariable(wire:Wire):String {
        return switch (wire) {
            case OpenAI: "OPENAI_API_KEY";
            case Anthropic: "ANTHROPIC_API_KEY";
        };
    }

    // Every provider some agent resolves to must have its key — checked
    // before the first request and before anything is written, so a missing
    // explorer key fails up front rather than mid-turn.
    public static function checkKeys():Void {
        for (a in AGENTS) apiKey(resolve(a).wire);
    }

    public static function apiKey(wire:Wire):String {
        var v = keyVariable(wire);
        var k = env(v);
        if (k == null) throw new MissingKey(v);
        return k;
    }

    public static function endpoint(wire:Wire):String {
        return switch (wire) {
            case OpenAI: baseUrl("OPENAI_BASE_URL", "https://api.openai.com/v1") + "/chat/completions";
            case Anthropic: baseUrl("ANTHROPIC_BASE_URL", "https://api.anthropic.com") + "/v1/messages";
        };
    }

    // OPENAI_REASONING_EFFORT: unset → "none"; set to "" → omit the field.
    public static function reasoningEffort():Null<String> {
        var v = Sys.getEnv("OPENAI_REASONING_EFFORT");
        if (v == null) return "none";
        return v == "" ? null : v;
    }

    // SPEC §Timeouts: the stream idle timeout, `TINYAGENT_IDLE_TIMEOUT`
    // seconds (a positive integer) or 120.
    public static function idleTimeout():Int {
        var v = env("TINYAGENT_IDLE_TIMEOUT");
        var n = v == null ? null : Std.parseInt(v);
        return (n == null || n <= 0) ? 120 : n;
    }

    public static function contextWindow():Int {
        var v = env("TINYAGENT_CONTEXT_WINDOW");
        var n = v == null ? null : Std.parseInt(v);
        return (n == null || n <= 0) ? 1000000 : n;
    }

    // Strip exactly one trailing "/".
    static function baseUrl(variable:String, fallback:String):String {
        var b = env(variable);
        if (b == null) b = fallback;
        return StringTools.endsWith(b, "/") ? b.substr(0, b.length - 1) : b;
    }

    static function firstSetName(names:Array<String>):Null<String> {
        for (n in names) if (env(n) != null) return n;
        return null;
    }

    static function firstSet(names:Array<String>):Null<String> {
        for (n in names) {
            var v = env(n);
            if (v != null) return v;
        }
        return null;
    }

    static function env(name:String):Null<String> {
        var v = Sys.getEnv(name);
        return (v == null || v == "") ? null : v;
    }
}

// ---------------------------------------------------------------------------
// Request building + transport
// ---------------------------------------------------------------------------

class Provider {
    public static inline var ANTHROPIC_VERSION = "2023-06-01";
    public static inline var MAX_TOKENS = 32000;
    // Anthropic rejects large max_tokens on non-streaming requests.
    public static inline var DEBUG_MAX_TOKENS = 1024;

    // `messages` are neutral (Anthropic-shaped); `tools` are
    // `{name, description, input_schema}`.
    public static function requestBody(
        spec:ModelSpec, system:Null<String>, messages:Array<Dynamic>,
        tools:Array<Dynamic>, stream:Bool, maxTokens:Int
    ):String {
        var hasTools = tools != null && tools.length > 0;
        var body:Dynamic = switch (spec.wire) {
            case OpenAI:
                var b:Dynamic = { model: spec.model, stream: stream };
                if (stream) b.stream_options = { include_usage: true };
                b.max_completion_tokens = maxTokens;
                var effort = Providers.reasoningEffort();
                if (effort != null) b.reasoning_effort = effort;
                b.messages = OpenAiCodec.messages(system, messages);
                if (hasTools) b.tools = OpenAiCodec.tools(tools);
                b;
            case Anthropic:
                var b:Dynamic = { model: spec.model, max_tokens: maxTokens };
                if (system != null && system.length > 0) b.system = system;
                b.messages = messages;
                if (hasTools) b.tools = tools;
                b.stream = stream;
                b;
        };
        return Json.stringify(body);
    }

    // One non-streaming request; returns the raw response body. Throws a
    // String on transport / HTTP error (message includes the response body).
    public static function complete(
        spec:ModelSpec, key:String, system:Null<String>,
        messages:Array<Dynamic>, tools:Array<Dynamic>
    ):String {
        var p = spawnCurl(spec, key, requestBody(spec, system, messages, tools, false, DEBUG_MAX_TOKENS), false);
        var out = p.stdout.readAll().toString();
        var err = p.stderr.readAll().toString();
        var code = p.exitCode();
        p.close();
        if (code != 0) throw "curl exit " + code + (err.length > 0 ? ": " + StringTools.trim(err) : "") + " | body: " + out;
        return out;
    }

    // Streamed request. Blocks until the stream ends, errors, or is
    // cancelled. Callbacks never fire after cancellation is observed.
    public static function stream(
        spec:ModelSpec, key:String, system:Null<String>,
        messages:Array<Dynamic>, tools:Array<Dynamic>, maxTokens:Int,
        cb:AgentCallbacks, stopFlag:StopFlag, onProcess:(p:Process) -> Void
    ):Void {
        var p:Process = null;
        try {
            p = spawnCurl(spec, key, requestBody(spec, system, messages, tools, true, maxTokens), true);
            onProcess(p);
        } catch (e:Dynamic) {
            cb.onError("spawn curl: " + Std.string(e));
            return;
        }

        var decoder:SseDecoder = switch (spec.wire) {
            case OpenAI: new OpenAiDecoder(cb);
            case Anthropic: new AnthropicDecoder(cb);
        };

        // SSE framing: `data:` lines accumulate until a blank line ends the
        // event. `event:` lines are ignored (both formats carry the type in
        // the JSON). Anything else is collected: on an HTTP error curl
        // (--fail-with-body) hands us a plain JSON error body instead.
        var dataBuf = new StringBuf();
        var other = new StringBuf();
        var finished = false;
        var idle = new IdleWatch(p, Providers.idleTimeout());
        try {
            while (!finished && !stopFlag.get()) {
                var line = try p.stdout.readLine() catch (_:haxe.io.Eof) null;
                if (line == null) break;
                idle.touch();
                if (StringTools.endsWith(line, "\r")) line = line.substr(0, line.length - 1);
                if (line.length == 0) {
                    var data = dataBuf.toString();
                    dataBuf = new StringBuf();
                    if (data.length > 0 && !decoder.feed(data)) finished = true;
                } else if (StringTools.startsWith(line, "data:")) {
                    var rest = line.substr(5);
                    if (StringTools.startsWith(rest, " ")) rest = rest.substr(1);
                    if (dataBuf.length > 0) dataBuf.add("\n");
                    dataBuf.add(rest);
                } else if (!StringTools.startsWith(line, ":") && !StringTools.startsWith(line, "event:")) {
                    other.add(line);
                    other.add("\n");
                }
            }
            // A final event without its trailing blank line.
            if (!finished && !stopFlag.get() && dataBuf.length > 0) finished = !decoder.feed(dataBuf.toString());
        } catch (e:Dynamic) {
            if (!stopFlag.get() && !idle.fired()) cb.onError("stream read: " + Std.string(e));
        }
        idle.stop();

        var cancelled = stopFlag.get();
        if (cancelled) Interrupt.terminate(p);
        var code = try p.exitCode() catch (_:Dynamic) -1;
        var err = try p.stderr.readAll().toString() catch (_:Dynamic) "";
        try p.close() catch (_:Dynamic) {}
        if (cancelled || decoder.failed) return;

        if (idle.fired() || (code == 28 && err.indexOf("too slow") >= 0)) {
            // No bytes for the idle window (our watchdog, or curl's
            // low-speed backstop). Partial text is never logged.
            cb.onError('no data from ${spec.provider} for ${Providers.idleTimeout()}s');
        } else if (code != 0) {
            cb.onError(errorMessage(other.toString(), "curl exit " + code + (err.length > 0 ? ": " + StringTools.trim(err) : "")));
        } else if (!finished) {
            // Clean EOF without a terminal event: a non-SSE 200 body, or a
            // server that skips [DONE] / message_stop.
            var body = StringTools.trim(other.toString());
            if (body.length > 0) cb.onError(errorMessage(body, body));
            else decoder.finish();
        }
    }

    // `{"error":{"message":…}}` → message; otherwise the fallback.
    public static function errorMessage(body:String, fallback:String):String {
        try {
            var o:Dynamic = Json.parse(StringTools.trim(body));
            if (o != null && o.error != null) {
                var m:Dynamic = o.error.message;
                return m != null ? Std.string(m) : Json.stringify(o.error);
            }
        } catch (_:Dynamic) {}
        return fallback;
    }

    static function spawnCurl(spec:ModelSpec, key:String, body:String, streaming:Bool):Process {
        var cfg = new StringBuf();
        inline function opt(name:String, value:String) cfg.add(name + " = \"" + configEscape(value) + "\"\n");
        opt("url", Providers.endpoint(spec.wire));
        opt("request", "POST");
        opt("header", "content-type: application/json");
        switch (spec.wire) {
            case OpenAI:
                opt("header", "authorization: Bearer " + key);
            case Anthropic:
                opt("header", "x-api-key: " + key);
                opt("header", "anthropic-version: " + ANTHROPIC_VERSION);
        }
        if (streaming) opt("header", "accept: text/event-stream");
        opt("data-binary", body);
        // SPEC §Timeouts. Connect 30 s; no overall request timeout. The
        // stream idle timeout is IdleWatch; curl's low-speed abort (< 1
        // byte/s for <idle> s, exit 28 "Operation too slow") is a backstop.
        opt("connect-timeout", "30");
        if (streaming) {
            opt("speed-limit", "1");
            opt("speed-time", Std.string(Providers.idleTimeout()));
        }

        var args = ["-sS", "--fail-with-body", "-K", "-"];
        if (streaming) args.unshift("-N");
        var p = new Process("curl", args);
        p.stdin.writeString(cfg.toString());
        p.stdin.close();
        return p;
    }

    // curl config files unescape \\ \" \n \r \t inside double quotes.
    static function configEscape(s:String):String {
        var b = new StringBuf();
        for (i in 0...s.length) {
            var c = StringTools.fastCodeAt(s, i);
            switch (c) {
                case "\\".code: b.add("\\\\");
                case '"'.code: b.add("\\\"");
                case "\n".code: b.add("\\n");
                case "\r".code: b.add("\\r");
                case "\t".code: b.add("\\t");
                default: b.addChar(c);
            }
        }
        return b.toString();
    }
}

// SPEC §Timeouts: SIGTERMs curl when no SSE line has arrived for `seconds`.
// curl's own speed-limit/speed-time averages over a ~5 s window, so it fires
// several seconds late; this tracks the last line itself.
private class IdleWatch {
    var m = new sys.thread.Mutex();
    var last:Float;
    var done = false;
    var hit = false;

    public function new(p:Process, seconds:Int) {
        last = Sys.time();
        sys.thread.Thread.create(function() {
            while (true) {
                Sys.sleep(0.1);
                m.acquire();
                var expired = !done && Sys.time() - last >= seconds;
                if (expired) hit = true;
                var stop = done || expired;
                m.release();
                if (expired) Interrupt.terminate(p);
                if (stop) return;
            }
        });
    }

    public function touch():Void {
        m.acquire();
        last = Sys.time();
        m.release();
    }

    public function stop():Void {
        m.acquire();
        done = true;
        m.release();
    }

    public function fired():Bool {
        m.acquire();
        var h = hit;
        m.release();
        return h;
    }
}

// ---------------------------------------------------------------------------
// openai codec: neutral history → Chat Completions messages
// ---------------------------------------------------------------------------

private class OpenAiCodec {
    public static function messages(system:Null<String>, history:Array<Dynamic>):Array<Dynamic> {
        var out:Array<Dynamic> = [];
        if (system != null && system.length > 0) out.push({ role: "system", content: system });
        for (m in history) {
            var blocks:Array<Dynamic> = m.content;
            var text = new StringBuf();
            if (m.role == "assistant") {
                var calls:Array<Dynamic> = [];
                for (b in blocks) switch (b.type) {
                    case "text": text.add(b.text);
                    case "tool_use":
                        calls.push({
                            id: b.id, type: "function",
                            "function": { name: b.name, arguments: Json.stringify(b.input != null ? b.input : {}) }
                        });
                    default:
                }
                var s = text.toString();
                var msg:Dynamic = { role: "assistant", content: s.length > 0 ? s : null };
                if (calls.length > 0) msg.tool_calls = calls;
                out.push(msg);
            } else {
                // One `tool` message per result, then any text as a user message.
                for (b in blocks) switch (b.type) {
                    case "tool_result":
                        var c:String = b.content;
                        out.push({ role: "tool", tool_call_id: b.tool_use_id, content: b.is_error == true ? "Error: " + c : c });
                    case "text": text.add(b.text);
                    default:
                }
                if (text.length > 0) out.push({ role: "user", content: text.toString() });
            }
        }
        return out;
    }

    public static function tools(tools:Array<Dynamic>):Array<Dynamic> {
        return [for (t in tools) {
            type: "function",
            "function": { name: t.name, description: t.description, parameters: t.input_schema }
        }];
    }
}

// ---------------------------------------------------------------------------
// SSE decoders — one per wire format, both emitting the same callbacks
// ---------------------------------------------------------------------------

private interface SseDecoder {
    var failed(default, null):Bool;
    // Handle one event's data. Returns false on the terminal event.
    function feed(data:String):Bool;
    // Stream ended without a terminal event: flush what we have.
    function finish():Void;
}

private class OpenAiDecoder implements SseDecoder {
    public var failed(default, null) = false;
    var cb:AgentCallbacks;
    var stopReason = "end_turn";
    var usage:Usage = { inTok: 0, outTok: 0, cacheRead: 0 };
    // Tool calls keyed by `index`; arguments arrive as string fragments.
    var calls = new Map<Int, { id:String, name:String, args:StringBuf }>();
    var order:Array<Int> = [];

    public function new(cb:AgentCallbacks) this.cb = cb;

    public function feed(data:String):Bool {
        if (data == "[DONE]") {
            finish();
            return false;
        }
        var o:Dynamic = try Json.parse(data) catch (e:Dynamic) {
            fail("SSE parse: " + Std.string(e));
            return false;
        };
        if (o.error != null) {
            fail(Provider.errorMessage(data, data));
            return false;
        }
        if (o.usage != null) {
            var u:Dynamic = o.usage;
            usage.inTok = int(u.prompt_tokens);
            usage.outTok = int(u.completion_tokens);
            if (u.prompt_tokens_details != null) usage.cacheRead = int(u.prompt_tokens_details.cached_tokens);
        }
        var choices:Array<Dynamic> = o.choices;
        if (choices == null || choices.length == 0) return true;
        var ch:Dynamic = choices[0];
        var delta:Dynamic = ch.delta;
        if (delta != null) {
            var text:String = delta.content;
            if (text != null && text.length > 0) cb.onChunk(text);
            var tcs:Array<Dynamic> = delta.tool_calls;
            if (tcs != null) for (tc in tcs) {
                var idx:Int = tc.index != null ? tc.index : 0;
                var call = calls.get(idx);
                if (call == null) {
                    var fn:Dynamic = Reflect.field(tc, "function");
                    call = { id: tc.id, name: fn != null ? fn.name : null, args: new StringBuf() };
                    calls.set(idx, call);
                    order.push(idx);
                    cb.onToolStart(call.id, call.name);
                }
                var fn:Dynamic = Reflect.field(tc, "function");
                if (fn != null && fn.arguments != null) call.args.add(fn.arguments);
            }
        }
        var fr:String = ch.finish_reason;
        if (fr != null) stopReason = switch (fr) {
            case "tool_calls": "tool_use";
            case "length": "max_tokens";
            default: "end_turn";
        };
        return true;
    }

    public function finish():Void {
        for (idx in order) {
            var c = calls.get(idx);
            var args = c.args.toString();
            cb.onToolStop(c.id, c.name, args.length > 0 ? args : "{}");
        }
        calls.clear();
        order = [];
        cb.onStop(stopReason, usage);
    }

    function fail(msg:String) {
        failed = true;
        cb.onError(msg);
    }

    static inline function int(v:Dynamic):Int return v == null ? 0 : Std.int(v);
}

private class AnthropicDecoder implements SseDecoder {
    public var failed(default, null) = false;
    var cb:AgentCallbacks;
    var stopReason = "end_turn";
    var usage:Usage = { inTok: 0, outTok: 0, cacheRead: 0 };
    // Open tool_use blocks keyed by content-block index.
    var tools = new Map<Int, { id:String, name:String, json:StringBuf }>();

    public function new(cb:AgentCallbacks) this.cb = cb;

    public function feed(data:String):Bool {
        var o:Dynamic = try Json.parse(data) catch (e:Dynamic) {
            fail("SSE parse: " + Std.string(e));
            return false;
        };
        var idx:Int = o.index != null ? o.index : 0;
        switch ((o.type : String)) {
            case "message_start":
                if (o.message != null) readUsage(o.message.usage);
            case "content_block_start":
                var blk:Dynamic = o.content_block;
                if (blk != null && blk.type == "tool_use") {
                    tools.set(idx, { id: blk.id, name: blk.name, json: new StringBuf() });
                    cb.onToolStart(blk.id, blk.name);
                }
            case "content_block_delta":
                var d:Dynamic = o.delta;
                if (d == null) return true;
                switch ((d.type : String)) {
                    case "text_delta":
                        var t:String = d.text;
                        if (t != null && t.length > 0) cb.onChunk(t);
                    case "input_json_delta":
                        var t = tools.get(idx);
                        if (t != null && d.partial_json != null) t.json.add(d.partial_json);
                    default:
                }
            case "content_block_stop":
                var t = tools.get(idx);
                if (t != null) {
                    var json = t.json.toString();
                    cb.onToolStop(t.id, t.name, json.length > 0 ? json : "{}");
                    tools.remove(idx);
                }
            case "message_delta":
                readUsage(o.usage);
                if (o.delta != null && o.delta.stop_reason != null) stopReason = o.delta.stop_reason;
            case "message_stop":
                cb.onStop(stopReason, usage);
                return false;
            case "error":
                fail(Provider.errorMessage(data, data));
                return false;
            default:
        }
        return true;
    }

    public function finish():Void cb.onStop(stopReason, usage);

    function readUsage(u:Dynamic) {
        if (u == null) return;
        if (u.input_tokens != null) usage.inTok = u.input_tokens;
        if (u.output_tokens != null) usage.outTok = u.output_tokens;
        if (u.cache_read_input_tokens != null) usage.cacheRead = u.cache_read_input_tokens;
    }

    function fail(msg:String) {
        failed = true;
        cb.onError(msg);
    }
}
