const std = @import("std");
const c = @import("c.zig");
const types = @import("types.zig");
const render = @import("render.zig");
const session_mod = @import("session.zig");
const tools_mod = @import("tools.zig");

pub const StreamToolCall = struct {
    index: usize,
    call_id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    args: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *StreamToolCall, alloc: std.mem.Allocator) void {
        self.call_id.deinit(alloc);
        self.name.deinit(alloc);
        self.args.deinit(alloc);
    }
};

pub const StreamResult = struct {
    text: []u8 = &.{},
    tool_calls: std.ArrayList(session_mod.Session.OwnedToolCall) = .empty,
    usage: types.Usage = .{},
    has_usage: bool = false,
    stop_reason: []u8 = &.{},
    cancelled: bool = false,
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *StreamResult, alloc: std.mem.Allocator) void {
        if (self.text.len > 0) alloc.free(self.text);
        for (self.tool_calls.items) |*tc| tc.deinit(alloc);
        self.tool_calls.deinit(alloc);
        if (self.stop_reason.len > 0) alloc.free(self.stop_reason);
        if (self.error_msg) |m| alloc.free(m);
    }
};

pub const TextCallback = struct {
    ctx: *anyopaque,
    on_text: *const fn (*anyopaque, []const u8) void,
};

fn buildOpenAiBody(
    alloc: std.mem.Allocator,
    cfg: *const types.Config,
    model: []const u8,
    system_prompt: []const u8,
    items: []const session_mod.Session.ReqItem,
    tool_defs: []const tools_mod.ToolDef,
    streaming: bool,
    max_tokens: i64,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.print("{{\"model\":{f},\"stream\":{s},", .{
        std.json.fmt(model, .{}),
        if (streaming) "true" else "false",
    });
    if (streaming) {
        try w.writeAll("\"stream_options\":{\"include_usage\":true},");
    }
    try w.print("\"max_completion_tokens\":{d},", .{max_tokens});
    if (cfg.openai_reasoning_effort) |eff| {
        try w.print("\"reasoning_effort\":{f},", .{std.json.fmt(eff, .{})});
    }

    // Messages
    try w.print("\"messages\":[{{\"role\":\"system\",\"content\":{f}}}", .{
        std.json.fmt(system_prompt, .{}),
    });

    for (items) |it| {
        switch (it.kind) {
            .user_text => {
                try w.print(",{{\"role\":\"user\",\"content\":{f}}}", .{std.json.fmt(it.text, .{})});
            },
            .assistant => {
                try w.writeAll(",{\"role\":\"assistant\",\"content\":");
                if (it.text.len > 0) {
                    try w.print("{f}", .{std.json.fmt(it.text, .{})});
                } else {
                    try w.writeAll("null");
                }
                if (it.tool_calls.items.len > 0) {
                    try w.writeAll(",\"tool_calls\":[");
                    for (it.tool_calls.items, 0..) |tc, idx| {
                        if (idx > 0) try w.writeByte(',');
                        try w.print(
                            "{{\"id\":{f},\"type\":\"function\",\"function\":{{\"name\":{f},\"arguments\":{f}}}}}",
                            .{
                                std.json.fmt(tc.call_id, .{}),
                                std.json.fmt(tc.name, .{}),
                                std.json.fmt(tc.input_json, .{}),
                            },
                        );
                    }
                    try w.writeByte(']');
                }
                try w.writeByte('}');
            },
            .tool_result => {
                try w.print(",{{\"role\":\"tool\",\"tool_call_id\":{f},\"content\":", .{
                    std.json.fmt(it.call_id, .{}),
                });
                if (it.is_error) {
                    const prefixed = try std.fmt.allocPrint(alloc, "Error: {s}", .{it.text});
                    defer alloc.free(prefixed);
                    try w.print("{f}", .{std.json.fmt(prefixed, .{})});
                } else {
                    try w.print("{f}", .{std.json.fmt(it.text, .{})});
                }
                try w.writeByte('}');
            },
        }
    }
    try w.writeByte(']');

    // Tools
    if (tool_defs.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (tool_defs, 0..) |td, idx| {
            if (idx > 0) try w.writeByte(',');
            try w.print(
                "{{\"type\":\"function\",\"function\":{{\"name\":{f},\"description\":{f},\"parameters\":{s}}}}}",
                .{
                    std.json.fmt(td.name, .{}),
                    std.json.fmt(td.description, .{}),
                    td.input_schema,
                },
            );
        }
        try w.writeByte(']');
    }

    try w.writeByte('}');
    return aw.toOwnedSlice();
}

fn buildAnthropicBody(
    alloc: std.mem.Allocator,
    model: []const u8,
    system_prompt: []const u8,
    items: []const session_mod.Session.ReqItem,
    tool_defs: []const tools_mod.ToolDef,
    streaming: bool,
    max_tokens: i64,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.print("{{\"model\":{f},\"max_tokens\":{d},\"stream\":{s},\"system\":{f},\"messages\":[", .{
        std.json.fmt(model, .{}),
        max_tokens,
        if (streaming) "true" else "false",
        std.json.fmt(system_prompt, .{}),
    });

    // Rule 5: merge consecutive same-role messages; tool_result blocks go before text in user messages.
    var msg_count: usize = 0;
    var i: usize = 0;
    while (i < items.len) {
        const is_user = (items[i].kind == .user_text or items[i].kind == .tool_result);
        var j = i + 1;
        while (j < items.len) {
            const next_is_user = (items[j].kind == .user_text or items[j].kind == .tool_result);
            if (next_is_user != is_user) break;
            j += 1;
        }

        if (msg_count > 0) try w.writeByte(',');
        msg_count += 1;

        if (is_user) {
            try w.writeAll("{\"role\":\"user\",\"content\":[");
            var first = true;
            // First emit all tool_results in this run
            for (items[i..j]) |it| {
                if (it.kind != .tool_result) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try w.print(
                    "{{\"type\":\"tool_result\",\"tool_use_id\":{f},\"content\":{f},\"is_error\":{s}}}",
                    .{
                        std.json.fmt(it.call_id, .{}),
                        std.json.fmt(it.text, .{}),
                        if (it.is_error) "true" else "false",
                    },
                );
            }
            // Then emit all user texts in this run
            for (items[i..j]) |it| {
                if (it.kind != .user_text) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("{{\"type\":\"text\",\"text\":{f}}}", .{std.json.fmt(it.text, .{})});
            }
            try w.writeAll("]}");
        } else {
            try w.writeAll("{\"role\":\"assistant\",\"content\":[");
            var first = true;
            for (items[i..j]) |it| {
                if (it.text.len > 0) {
                    if (!first) try w.writeByte(',');
                    first = false;
                    try w.print("{{\"type\":\"text\",\"text\":{f}}}", .{std.json.fmt(it.text, .{})});
                }
                for (it.tool_calls.items) |tc| {
                    if (!first) try w.writeByte(',');
                    first = false;
                    const inp = if (tc.input_json.len > 0) tc.input_json else "{}";
                    try w.print("{{\"type\":\"tool_use\",\"id\":{f},\"name\":{f},\"input\":{s}}}", .{
                        std.json.fmt(tc.call_id, .{}),
                        std.json.fmt(tc.name, .{}),
                        inp,
                    });
                }
            }
            try w.writeAll("]}");
        }
        i = j;
    }

    try w.writeByte(']');

    if (tool_defs.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (tool_defs, 0..) |td, idx| {
            if (idx > 0) try w.writeByte(',');
            try w.print(
                "{{\"name\":{f},\"description\":{f},\"input_schema\":{s}}}",
                .{
                    std.json.fmt(td.name, .{}),
                    std.json.fmt(td.description, .{}),
                    td.input_schema,
                },
            );
        }
        try w.writeByte(']');
    }

    try w.writeByte('}');
    return aw.toOwnedSlice();
}

fn writeCurlConfigString(w: anytype, key: []const u8, val: []const u8) !void {
    try w.writeAll(key);
    try w.writeAll(" = \"");
    for (val) |ch| {
        if (ch == '\\' or ch == '"') try w.writeByte('\\');
        if (ch == '\n' or ch == '\r') continue;
        try w.writeByte(ch);
    }
    try w.writeAll("\"\n");
}

fn createTempBodyFile(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    var tmpl = "/tmp/tinyagent-req-XXXXXX".*;
    const fd = c.raw.mkstemp(&tmpl);
    if (fd < 0) return error.TempFileFailed;
    _ = c.raw.fchmod(fd, 0o600);
    var off: usize = 0;
    while (off < body.len) {
        const n = c.raw.write(fd, body.ptr + off, body.len - off);
        if (n < 0) {
            if (c.getErrno() == c.raw.EINTR) continue;
            _ = c.raw.close(fd);
            _ = c.raw.unlink(&tmpl);
            return error.TempFileWriteFailed;
        }
        off += @intCast(n);
    }
    _ = c.raw.close(fd);
    return alloc.dupe(u8, &tmpl);
}

fn buildCurlConfig(
    alloc: std.mem.Allocator,
    prov: types.ProviderKind,
    cfg: *const types.Config,
    tmp_path: []const u8,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;

    const endpoint = switch (prov) {
        .openai => try std.fmt.allocPrint(alloc, "{s}/chat/completions", .{cfg.openai_base_url}),
        .anthropic => try std.fmt.allocPrint(alloc, "{s}/v1/messages", .{cfg.anthropic_base_url}),
    };
    defer alloc.free(endpoint);

    try writeCurlConfigString(w, "url", endpoint);
    try writeCurlConfigString(w, "request", "POST");
    try writeCurlConfigString(w, "header", "Content-Type: application/json");
    try writeCurlConfigString(w, "header", "Expect:");

    const key = cfg.apiKey(prov) orelse "";
    switch (prov) {
        .openai => {
            const auth = try std.fmt.allocPrint(alloc, "Authorization: Bearer {s}", .{key});
            defer alloc.free(auth);
            try writeCurlConfigString(w, "header", auth);
        },
        .anthropic => {
            const auth = try std.fmt.allocPrint(alloc, "x-api-key: {s}", .{key});
            defer alloc.free(auth);
            try writeCurlConfigString(w, "header", auth);
            try writeCurlConfigString(w, "header", "anthropic-version: 2023-06-01");
        },
    }

    const data_arg = try std.fmt.allocPrint(alloc, "@{s}", .{tmp_path});
    defer alloc.free(data_arg);
    try writeCurlConfigString(w, "data-binary", data_arg);

    return aw.toOwnedSlice();
}

const CurlProc = struct {
    pid: c.raw.pid_t,
    stdout_fd: c_int,
    stderr_fd: c_int,
    tmp_path: []u8,

    fn killAndClose(self: *CurlProc, alloc: std.mem.Allocator) void {
        if (self.stdout_fd >= 0) _ = c.raw.close(self.stdout_fd);
        if (self.stderr_fd >= 0) _ = c.raw.close(self.stderr_fd);
        self.stdout_fd = -1;
        self.stderr_fd = -1;
        if (self.pid > 0) {
            _ = c.raw.kill(-self.pid, c.raw.SIGTERM);
            var status: c_int = 0;
            const deadline = c.nowMillis() + 500;
            while (c.nowMillis() < deadline) {
                const w = c.raw.waitpid(self.pid, &status, c.raw.WNOHANG);
                if (w > 0 or w < 0) {
                    self.pid = 0;
                    break;
                }
                _ = c.raw.usleep(10_000);
            }
            if (self.pid > 0) {
                _ = c.raw.kill(-self.pid, c.raw.SIGKILL);
                _ = c.raw.waitpid(self.pid, &status, 0);
                self.pid = 0;
            }
        }
        c.unlinkPath(alloc, self.tmp_path);
        alloc.free(self.tmp_path);
    }

    fn finishAndReadStderr(self: *CurlProc, alloc: std.mem.Allocator) []u8 {
        var err_buf: std.ArrayList(u8) = .empty;
        if (self.stderr_fd >= 0) {
            var tmp: [1024]u8 = undefined;
            while (true) {
                const n = c.raw.read(self.stderr_fd, &tmp, tmp.len);
                if (n <= 0) break;
                err_buf.appendSlice(alloc, tmp[0..@intCast(n)]) catch break;
            }
            _ = c.raw.close(self.stderr_fd);
            self.stderr_fd = -1;
        }
        if (self.stdout_fd >= 0) {
            _ = c.raw.close(self.stdout_fd);
            self.stdout_fd = -1;
        }
        if (self.pid > 0) {
            var status: c_int = 0;
            _ = c.raw.waitpid(self.pid, &status, 0);
            self.pid = 0;
        }
        c.unlinkPath(alloc, self.tmp_path);
        alloc.free(self.tmp_path);
        return err_buf.toOwnedSlice(alloc) catch &.{};
    }
};

fn spawnCurl(
    alloc: std.mem.Allocator,
    prov: types.ProviderKind,
    cfg: *const types.Config,
    body: []const u8,
) !CurlProc {
    const tmp_path = try createTempBodyFile(alloc, body);
    errdefer {
        c.unlinkPath(alloc, tmp_path);
        alloc.free(tmp_path);
    }
    const curl_cfg = try buildCurlConfig(alloc, prov, cfg, tmp_path);
    defer alloc.free(curl_cfg);

    var in_pipe: [2]c_int = undefined;
    var out_pipe: [2]c_int = undefined;
    var err_pipe: [2]c_int = undefined;
    if (c.raw.pipe(&in_pipe) != 0) return error.PipeFailed;
    if (c.raw.pipe(&out_pipe) != 0) {
        _ = c.raw.close(in_pipe[0]);
        _ = c.raw.close(in_pipe[1]);
        return error.PipeFailed;
    }
    if (c.raw.pipe(&err_pipe) != 0) {
        _ = c.raw.close(in_pipe[0]);
        _ = c.raw.close(in_pipe[1]);
        _ = c.raw.close(out_pipe[0]);
        _ = c.raw.close(out_pipe[1]);
        return error.PipeFailed;
    }

    const pid = c.raw.fork();
    if (pid < 0) {
        _ = c.raw.close(in_pipe[0]);
        _ = c.raw.close(in_pipe[1]);
        _ = c.raw.close(out_pipe[0]);
        _ = c.raw.close(out_pipe[1]);
        _ = c.raw.close(err_pipe[0]);
        _ = c.raw.close(err_pipe[1]);
        return error.ForkFailed;
    }

    if (pid == 0) {
        _ = c.raw.setpgid(0, 0);
        _ = c.raw.dup2(in_pipe[0], 0);
        _ = c.raw.dup2(out_pipe[1], 1);
        _ = c.raw.dup2(err_pipe[1], 2);
        _ = c.raw.close(in_pipe[0]);
        _ = c.raw.close(in_pipe[1]);
        _ = c.raw.close(out_pipe[0]);
        _ = c.raw.close(out_pipe[1]);
        _ = c.raw.close(err_pipe[0]);
        _ = c.raw.close(err_pipe[1]);

        const argv = [_]?[*:0]const u8{
            "curl",
            "-sS",
            "-N",
            "-i",
            "--connect-timeout",
            "30",
            "-K",
            "-",
            null,
        };
        _ = c.raw.execvp("curl", @ptrCast(@constCast(&argv)));
        c.raw._exit(127);
    }

    _ = c.raw.setpgid(pid, pid);
    _ = c.raw.close(in_pipe[0]);
    _ = c.raw.close(out_pipe[1]);
    _ = c.raw.close(err_pipe[1]);

    // Write curl config to stdin and close so curl starts immediately
    c.writeAllFd(in_pipe[1], curl_cfg);
    _ = c.raw.close(in_pipe[1]);

    return .{
        .pid = pid,
        .stdout_fd = out_pipe[0],
        .stderr_fd = err_pipe[0],
        .tmp_path = tmp_path,
    };
}

fn parseHttpStatus(header_block: []const u8) i32 {
    // First line: HTTP/1.1 200 OK or HTTP/2 200
    const nl = std.mem.indexOfAny(u8, header_block, "\r\n") orelse header_block.len;
    const first_line = header_block[0..nl];
    var it = std.mem.tokenizeScalar(u8, first_line, ' ');
    _ = it.next(); // HTTP/1.1
    const code_str = it.next() orelse return 0;
    return std.fmt.parseInt(i32, code_str, 10) catch 0;
}

fn extractErrorMessage(alloc: std.mem.Allocator, body: []const u8, status: i32) ![]u8 {
    if (std.json.parseFromSlice(std.json.Value, alloc, body, .{})) |p| {
        defer p.deinit();
        if (p.value == .object) {
            if (p.value.object.get("error")) |ev| {
                if (ev == .object) {
                    if (render.getStr(ev.object, "message")) |m| {
                        return alloc.dupe(u8, m);
                    }
                } else if (ev == .string) {
                    return alloc.dupe(u8, ev.string);
                }
            }
            if (render.getStr(p.value.object, "message")) |m| {
                return alloc.dupe(u8, m);
            }
        }
    } else |_| {}
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > 0) {
        const first = try render.firstLineTrunc(alloc, trimmed, 200);
        defer alloc.free(first);
        return std.fmt.allocPrint(alloc, "HTTP {d}: {s}", .{ status, first });
    }
    return std.fmt.allocPrint(alloc, "HTTP {d}", .{status});
}

fn findHeaderEnd(buf: []const u8) ?struct { end: usize, sep_len: usize } {
    if (std.mem.indexOf(u8, buf, "\r\n\r\n")) |idx| {
        return .{ .end = idx, .sep_len = 4 };
    }
    if (std.mem.indexOf(u8, buf, "\n\n")) |idx| {
        return .{ .end = idx, .sep_len = 2 };
    }
    return null;
}

/// Non-streaming single request for --debug-prompt.
pub fn debugPrompt(
    alloc: std.mem.Allocator,
    cfg: *const types.Config,
    agent_cfg: types.AgentConfig,
    system_prompt: []const u8,
    user_text: []const u8,
    tool_defs: []const tools_mod.ToolDef,
) !struct { ok: bool, body: []u8 } {
    const req_items = [_]session_mod.Session.ReqItem{
        .{
            .kind = .user_text,
            .jsonl_index = 0,
            .tokens = 0,
            .text = @constCast(user_text),
        },
    };
    const body = switch (agent_cfg.provider) {
        .openai => try buildOpenAiBody(alloc, cfg, agent_cfg.model, system_prompt, &req_items, tool_defs, false, 1024),
        .anthropic => try buildAnthropicBody(alloc, agent_cfg.model, system_prompt, &req_items, tool_defs, false, 1024),
    };
    defer alloc.free(body);

    var proc = try spawnCurl(alloc, agent_cfg.provider, cfg, body);
    var resp: std.ArrayList(u8) = .empty;
    errdefer resp.deinit(alloc);

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.raw.read(proc.stdout_fd, &buf, buf.len);
        if (n < 0) {
            if (c.getErrno() == c.raw.EINTR) continue;
            break;
        }
        if (n == 0) break;
        try resp.appendSlice(alloc, buf[0..@intCast(n)]);
    }
    const stderr_txt = proc.finishAndReadStderr(alloc);
    defer alloc.free(stderr_txt);

    if (resp.items.len == 0) {
        resp.deinit(alloc);
        const msg = if (stderr_txt.len > 0) try alloc.dupe(u8, stderr_txt) else try alloc.dupe(u8, "empty response from provider");
        return .{ .ok = false, .body = msg };
    }

    // Strip HTTP headers (including any 100 Continue)
    var slice: []const u8 = resp.items;
    var status: i32 = 0;
    while (findHeaderEnd(slice)) |hend| {
        status = parseHttpStatus(slice[0..hend.end]);
        slice = slice[hend.end + hend.sep_len ..];
        if (status != 100) break;
    }

    const out_body = try alloc.dupe(u8, slice);
    resp.deinit(alloc);
    return .{ .ok = (status >= 200 and status < 300), .body = out_body };
}

/// Streaming turn request.
pub fn streamRequest(
    alloc: std.mem.Allocator,
    cfg: *const types.Config,
    agent_cfg: types.AgentConfig,
    system_prompt: []const u8,
    items: []const session_mod.Session.ReqItem,
    tool_defs: []const tools_mod.ToolDef,
    text_cb: TextCallback,
) !StreamResult {
    const body = switch (agent_cfg.provider) {
        .openai => try buildOpenAiBody(alloc, cfg, agent_cfg.model, system_prompt, items, tool_defs, true, 32000),
        .anthropic => try buildAnthropicBody(alloc, agent_cfg.model, system_prompt, items, tool_defs, true, 32000),
    };
    defer alloc.free(body);

    var proc = try spawnCurl(alloc, agent_cfg.provider, cfg, body);
    var res = StreamResult{};
    errdefer res.deinit(alloc);

    var raw_buf: std.ArrayList(u8) = .empty;
    defer raw_buf.deinit(alloc);
    var full_text: std.ArrayList(u8) = .empty;
    defer full_text.deinit(alloc);
    var stcs: std.ArrayList(StreamToolCall) = .empty;
    defer {
        for (stcs.items) |*tc| tc.deinit(alloc);
        stcs.deinit(alloc);
    }

    var headers_done = false;
    var http_status: i32 = 0;
    var sse_buf: std.ArrayList(u8) = .empty;
    defer sse_buf.deinit(alloc);
    var cur_event: std.ArrayList(u8) = .empty;
    defer cur_event.deinit(alloc);
    var sse_error: ?[]u8 = null;

    var last_rx_ms = c.nowMillis();
    const idle_ms: u64 = @intCast(cfg.idle_timeout_s * 1000);
    var chunk: [8192]u8 = undefined;

    while (true) {
        if (c.g_cancelled.load(.acquire)) {
            proc.killAndClose(alloc);
            res.cancelled = true;
            res.text = try full_text.toOwnedSlice(alloc);
            return res;
        }
        if (c.nowMillis() - last_rx_ms >= idle_ms) {
            proc.killAndClose(alloc);
            res.error_msg = try std.fmt.allocPrint(
                alloc,
                "no data from {s} for {d}s",
                .{ agent_cfg.provider.name(), cfg.idle_timeout_s },
            );
            return res;
        }

        var pfd = c.raw.struct_pollfd{
            .fd = proc.stdout_fd,
            .events = c.raw.POLLIN,
            .revents = 0,
        };
        const rc = c.raw.poll(&pfd, 1, 50);
        if (rc < 0) {
            if (c.getErrno() == c.raw.EINTR) continue;
            break;
        }
        if (rc == 0) continue;

        if ((pfd.revents & (c.raw.POLLIN | c.raw.POLLHUP)) != 0) {
            const n = c.raw.read(proc.stdout_fd, &chunk, chunk.len);
            if (n < 0) {
                if (c.getErrno() == c.raw.EINTR) continue;
                break;
            }
            if (n == 0) break;
            last_rx_ms = c.nowMillis();
            const data = chunk[0..@intCast(n)];

            if (!headers_done) {
                try raw_buf.appendSlice(alloc, data);
                while (findHeaderEnd(raw_buf.items)) |hend| {
                    http_status = parseHttpStatus(raw_buf.items[0..hend.end]);
                    const rest_start = hend.end + hend.sep_len;
                    const rest_len = raw_buf.items.len - rest_start;
                    std.mem.copyForwards(u8, raw_buf.items[0..rest_len], raw_buf.items[rest_start..]);
                    raw_buf.items.len = rest_len;
                    if (http_status != 100) {
                        headers_done = true;
                        break;
                    }
                }
                if (headers_done and http_status >= 200 and http_status < 300 and raw_buf.items.len > 0) {
                    try sse_buf.appendSlice(alloc, raw_buf.items);
                    raw_buf.clearRetainingCapacity();
                    try processSseLines(
                        alloc,
                        agent_cfg.provider,
                        &sse_buf,
                        &cur_event,
                        &full_text,
                        &stcs,
                        &res,
                        &sse_error,
                        text_cb,
                    );
                }
            } else if (http_status >= 200 and http_status < 300) {
                try sse_buf.appendSlice(alloc, data);
                try processSseLines(
                    alloc,
                    agent_cfg.provider,
                    &sse_buf,
                    &cur_event,
                    &full_text,
                    &stcs,
                    &res,
                    &sse_error,
                    text_cb,
                );
            } else {
                // Non-2xx body accumulation
                try raw_buf.appendSlice(alloc, data);
            }
        } else if ((pfd.revents & (c.raw.POLLERR | c.raw.POLLNVAL)) != 0) {
            break;
        }
    }

    const stderr_txt = proc.finishAndReadStderr(alloc);
    defer alloc.free(stderr_txt);

    if (c.g_cancelled.load(.acquire)) {
        res.cancelled = true;
        res.text = try full_text.toOwnedSlice(alloc);
        return res;
    }

    if (!headers_done) {
        const msg = std.mem.trim(u8, stderr_txt, " \t\r\n");
        res.error_msg = if (msg.len > 0)
            try alloc.dupe(u8, msg)
        else
            try alloc.dupe(u8, "connection closed without HTTP response");
        return res;
    }

    if (http_status < 200 or http_status >= 300) {
        res.error_msg = try extractErrorMessage(alloc, raw_buf.items, http_status);
        return res;
    }

    // Flush any remaining line in sse_buf
    if (sse_buf.items.len > 0) {
        try sse_buf.append(alloc, '\n');
        try processSseLines(
            alloc,
            agent_cfg.provider,
            &sse_buf,
            &cur_event,
            &full_text,
            &stcs,
            &res,
            &sse_error,
            text_cb,
        );
    }

    if (sse_error) |em| {
        res.error_msg = em;
        return res;
    }

    res.text = try full_text.toOwnedSlice(alloc);
    for (stcs.items) |*tc| {
        const args_slice = if (tc.args.items.len > 0) tc.args.items else "{}";
        try res.tool_calls.append(alloc, .{
            .call_id = try alloc.dupe(u8, tc.call_id.items),
            .name = try alloc.dupe(u8, tc.name.items),
            .input_json = try alloc.dupe(u8, args_slice),
        });
    }
    if (res.stop_reason.len == 0) {
        res.stop_reason = try alloc.dupe(u8, if (res.tool_calls.items.len > 0) "tool_use" else "end_turn");
    }
    return res;
}

fn findOrCreateTc(alloc: std.mem.Allocator, stcs: *std.ArrayList(StreamToolCall), idx: usize) !*StreamToolCall {
    for (stcs.items) |*tc| {
        if (tc.index == idx) return tc;
    }
    try stcs.append(alloc, .{ .index = idx });
    return &stcs.items[stcs.items.len - 1];
}

fn processSseLines(
    alloc: std.mem.Allocator,
    prov: types.ProviderKind,
    sse_buf: *std.ArrayList(u8),
    cur_event: *std.ArrayList(u8),
    full_text: *std.ArrayList(u8),
    stcs: *std.ArrayList(StreamToolCall),
    res: *StreamResult,
    sse_error: *?[]u8,
    text_cb: TextCallback,
) !void {
    while (std.mem.indexOfScalar(u8, sse_buf.items, '\n')) |nl| {
        const line = std.mem.trimEnd(u8, sse_buf.items[0..nl], "\r");
        // Process line
        if (line.len == 0) {
            cur_event.clearRetainingCapacity();
        } else if (std.mem.startsWith(u8, line, ":")) {
            // SSE comment: ignore
        } else if (std.mem.startsWith(u8, line, "event:")) {
            const ev = std.mem.trim(u8, line[6..], " \t");
            cur_event.clearRetainingCapacity();
            try cur_event.appendSlice(alloc, ev);
        } else if (std.mem.startsWith(u8, line, "data:")) {
            const payload = std.mem.trim(u8, line[5..], " \t");
            if (payload.len > 0 and !std.mem.eql(u8, payload, "[DONE]")) {
                switch (prov) {
                    .openai => try handleOpenAiEvent(alloc, payload, full_text, stcs, res, sse_error, text_cb),
                    .anthropic => try handleAnthropicEvent(alloc, cur_event.items, payload, full_text, stcs, res, sse_error, text_cb),
                }
            }
        }
        // Shift remaining bytes
        const rem = sse_buf.items.len - (nl + 1);
        std.mem.copyForwards(u8, sse_buf.items[0..rem], sse_buf.items[nl + 1 ..]);
        sse_buf.items.len = rem;
    }
}

fn handleOpenAiEvent(
    alloc: std.mem.Allocator,
    payload: []const u8,
    full_text: *std.ArrayList(u8),
    stcs: *std.ArrayList(StreamToolCall),
    res: *StreamResult,
    sse_error: *?[]u8,
    text_cb: TextCallback,
) !void {
    const p = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch return;
    defer p.deinit();
    if (p.value != .object) return;
    const obj = p.value.object;

    if (obj.get("error")) |ev| {
        if (ev == .object) {
            if (render.getStr(ev.object, "message")) |m| {
                if (sse_error.*) |old| alloc.free(old);
                sse_error.* = try alloc.dupe(u8, m);
                return;
            }
        }
    }

    if (obj.get("usage")) |uv| {
        if (uv == .object) {
            res.usage.in_tokens = render.getInt(uv.object, "prompt_tokens") orelse res.usage.in_tokens;
            res.usage.out_tokens = render.getInt(uv.object, "completion_tokens") orelse res.usage.out_tokens;
            if (uv.object.get("prompt_tokens_details")) |dv| {
                if (dv == .object) {
                    res.usage.cache_read = render.getInt(dv.object, "cached_tokens") orelse res.usage.cache_read;
                }
            }
            res.has_usage = true;
        }
    }

    const choices = obj.get("choices") orelse return;
    if (choices != .array or choices.array.items.len == 0) return;
    const ch0 = choices.array.items[0];
    if (ch0 != .object) return;

    if (ch0.object.get("delta")) |dv| {
        if (dv == .object) {
            if (render.getStr(dv.object, "content")) |txt| {
                if (txt.len > 0) {
                    try full_text.appendSlice(alloc, txt);
                    text_cb.on_text(text_cb.ctx, txt);
                }
            }
            if (dv.object.get("tool_calls")) |tcv| {
                if (tcv == .array) {
                    for (tcv.array.items) |tc_item| {
                        if (tc_item != .object) continue;
                        const idx: usize = @intCast(render.getInt(tc_item.object, "index") orelse 0);
                        const tc = try findOrCreateTc(alloc, stcs, idx);
                        if (render.getStr(tc_item.object, "id")) |id| {
                            if (id.len > 0) {
                                tc.call_id.clearRetainingCapacity();
                                try tc.call_id.appendSlice(alloc, id);
                            }
                        }
                        if (tc_item.object.get("function")) |fv| {
                            if (fv == .object) {
                                if (render.getStr(fv.object, "name")) |nm| {
                                    if (nm.len > 0) {
                                        tc.name.clearRetainingCapacity();
                                        try tc.name.appendSlice(alloc, nm);
                                    }
                                }
                                if (render.getStr(fv.object, "arguments")) |arg_frag| {
                                    try tc.args.appendSlice(alloc, arg_frag);
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (render.getStr(ch0.object, "finish_reason")) |fr| {
        const mapped = if (std.mem.eql(u8, fr, "stop"))
            "end_turn"
        else if (std.mem.eql(u8, fr, "tool_calls"))
            "tool_use"
        else if (std.mem.eql(u8, fr, "length"))
            "max_tokens"
        else
            "end_turn";
        if (res.stop_reason.len > 0) alloc.free(res.stop_reason);
        res.stop_reason = try alloc.dupe(u8, mapped);
    }
}

fn handleAnthropicEvent(
    alloc: std.mem.Allocator,
    event_name: []const u8,
    payload: []const u8,
    full_text: *std.ArrayList(u8),
    stcs: *std.ArrayList(StreamToolCall),
    res: *StreamResult,
    sse_error: *?[]u8,
    text_cb: TextCallback,
) !void {
    const p = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch return;
    defer p.deinit();
    if (p.value != .object) return;
    const obj = p.value.object;
    const typ = render.getStr(obj, "type") orelse event_name;

    if (std.mem.eql(u8, typ, "error")) {
        if (obj.get("error")) |ev| {
            if (ev == .object) {
                if (render.getStr(ev.object, "message")) |m| {
                    if (sse_error.*) |old| alloc.free(old);
                    sse_error.* = try alloc.dupe(u8, m);
                    return;
                }
            }
        }
    } else if (std.mem.eql(u8, typ, "message_start")) {
        if (obj.get("message")) |mv| {
            if (mv == .object) {
                if (mv.object.get("usage")) |uv| {
                    if (uv == .object) {
                        res.usage.in_tokens = render.getInt(uv.object, "input_tokens") orelse res.usage.in_tokens;
                        res.usage.cache_read = render.getInt(uv.object, "cache_read_input_tokens") orelse res.usage.cache_read;
                        res.has_usage = true;
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, typ, "content_block_start")) {
        const idx: usize = @intCast(render.getInt(obj, "index") orelse 0);
        if (obj.get("content_block")) |cb| {
            if (cb == .object) {
                const btype = render.getStr(cb.object, "type") orelse "";
                if (std.mem.eql(u8, btype, "tool_use")) {
                    const tc = try findOrCreateTc(alloc, stcs, idx);
                    if (render.getStr(cb.object, "id")) |id| {
                        tc.call_id.clearRetainingCapacity();
                        try tc.call_id.appendSlice(alloc, id);
                    }
                    if (render.getStr(cb.object, "name")) |nm| {
                        tc.name.clearRetainingCapacity();
                        try tc.name.appendSlice(alloc, nm);
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, typ, "content_block_delta")) {
        const idx: usize = @intCast(render.getInt(obj, "index") orelse 0);
        if (obj.get("delta")) |dv| {
            if (dv == .object) {
                const dtype = render.getStr(dv.object, "type") orelse "";
                if (std.mem.eql(u8, dtype, "text_delta")) {
                    if (render.getStr(dv.object, "text")) |txt| {
                        if (txt.len > 0) {
                            try full_text.appendSlice(alloc, txt);
                            text_cb.on_text(text_cb.ctx, txt);
                        }
                    }
                } else if (std.mem.eql(u8, dtype, "input_json_delta")) {
                    if (render.getStr(dv.object, "partial_json")) |frag| {
                        const tc = try findOrCreateTc(alloc, stcs, idx);
                        try tc.args.appendSlice(alloc, frag);
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, typ, "message_delta")) {
        if (obj.get("delta")) |dv| {
            if (dv == .object) {
                if (render.getStr(dv.object, "stop_reason")) |sr| {
                    if (res.stop_reason.len > 0) alloc.free(res.stop_reason);
                    res.stop_reason = try alloc.dupe(u8, sr);
                }
            }
        }
        if (obj.get("usage")) |uv| {
            if (uv == .object) {
                if (render.getInt(uv.object, "output_tokens")) |out_t| {
                    res.usage.out_tokens = out_t;
                    res.has_usage = true;
                }
            }
        }
    }
}
