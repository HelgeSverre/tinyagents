const std = @import("std");
const c = @import("c.zig");
const types = @import("types.zig");
const render = @import("render.zig");

pub const Session = struct {
    alloc: std.mem.Allocator,
    id: [26]u8,
    path: []u8,
    dir_path: []u8, // sessions/<ulid> (for tasks)
    sessions_dir: []const u8,
    cwd: []u8,
    git_branch: ?[]u8,
    agent: types.AgentKind,
    model: []u8,
    started: bool,
    entries: std.ArrayList([]u8),
    last_usage: i64,

    pub fn initNew(
        alloc: std.mem.Allocator,
        sessions_dir: []const u8,
        cwd: []const u8,
        agent: types.AgentKind,
        model: []const u8,
    ) !Session {
        var id_buf: [26]u8 = undefined;
        _ = c.newUlid(&id_buf);
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}.jsonl", .{ sessions_dir, id_buf });
        errdefer alloc.free(path);
        const dir_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions_dir, id_buf });
        errdefer alloc.free(dir_path);
        const cwd_copy = try alloc.dupe(u8, cwd);
        errdefer alloc.free(cwd_copy);
        const model_copy = try alloc.dupe(u8, model);
        errdefer alloc.free(model_copy);
        const branch = c.gitBranch(alloc, cwd);

        return .{
            .alloc = alloc,
            .id = id_buf,
            .path = path,
            .dir_path = dir_path,
            .sessions_dir = sessions_dir,
            .cwd = cwd_copy,
            .git_branch = branch,
            .agent = agent,
            .model = model_copy,
            .started = false,
            .entries = .empty,
            .last_usage = 0,
        };
    }

    pub fn loadResume(
        alloc: std.mem.Allocator,
        sessions_dir: []const u8,
        resume_arg: []const u8,
    ) !Session {
        const file_path = try findSessionFile(alloc, sessions_dir, resume_arg);
        errdefer alloc.free(file_path);

        const base = std.fs.path.basename(file_path);
        const stem = if (std.mem.endsWith(u8, base, ".jsonl")) base[0 .. base.len - 6] else base;
        var id_buf: [26]u8 = [_]u8{'0'} ** 26;
        const copy_len = @min(stem.len, 26);
        @memcpy(id_buf[0..copy_len], stem[0..copy_len]);

        const dir_path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions_dir, stem });
        errdefer alloc.free(dir_path);

        const raw_data = c.readFileAlloc(alloc, file_path, 128 * 1024 * 1024) catch return error.SessionNotFound;
        defer alloc.free(raw_data);

        var entries: std.ArrayList([]u8) = .empty;
        errdefer {
            for (entries.items) |e| alloc.free(e);
            entries.deinit(alloc);
        }

        var cwd_val: ?[]u8 = null;
        var branch_val: ?[]u8 = null;
        var agent_val: types.AgentKind = .coder;
        var model_val: ?[]u8 = null;
        var last_usage: i64 = 0;

        var it = std.mem.splitScalar(u8, raw_data, '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (trimmed.len == 0) continue;
            const owned = try alloc.dupe(u8, trimmed);
            try entries.append(alloc, owned);

            if (std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{})) |p| {
                defer p.deinit();
                if (p.value == .object) {
                    const obj = p.value.object;
                    const typ = render.getStr(obj, "type") orelse "";
                    if (std.mem.eql(u8, typ, "session_start")) {
                        if (render.getStr(obj, "cwd")) |s| {
                            if (cwd_val) |old| alloc.free(old);
                            cwd_val = try alloc.dupe(u8, s);
                        }
                        if (render.getStr(obj, "git_branch")) |s| {
                            if (branch_val) |old| alloc.free(old);
                            branch_val = try alloc.dupe(u8, s);
                        }
                        if (render.getStr(obj, "agent")) |s| {
                            agent_val = types.AgentKind.fromStr(s) orelse .coder;
                        }
                        if (render.getStr(obj, "model")) |s| {
                            if (model_val) |old| alloc.free(old);
                            model_val = try alloc.dupe(u8, s);
                        }
                    } else if (std.mem.eql(u8, typ, "message")) {
                        const role = render.getStr(obj, "role") orelse "";
                        const ag = render.getStr(obj, "agent") orelse "coder";
                        if (std.mem.eql(u8, role, "assistant") and std.mem.eql(u8, ag, agent_val.name())) {
                            if (obj.get("usage")) |u| {
                                if (u == .object) {
                                    const in_t = render.getInt(u.object, "in") orelse 0;
                                    const out_t = render.getInt(u.object, "out") orelse 0;
                                    last_usage = in_t + out_t;
                                }
                            }
                        }
                    }
                }
            } else |_| {}
        }

        const cwd_final = cwd_val orelse try c.getCwd(alloc);
        const model_final = model_val orelse try alloc.dupe(u8, "gpt-6-luna");

        return .{
            .alloc = alloc,
            .id = id_buf,
            .path = file_path,
            .dir_path = dir_path,
            .sessions_dir = sessions_dir,
            .cwd = cwd_final,
            .git_branch = branch_val,
            .agent = agent_val,
            .model = model_final,
            .started = true,
            .entries = entries,
            .last_usage = last_usage,
        };
    }

    pub fn deinit(self: *Session) void {
        self.alloc.free(self.path);
        self.alloc.free(self.dir_path);
        self.alloc.free(self.cwd);
        if (self.git_branch) |b| self.alloc.free(b);
        self.alloc.free(self.model);
        for (self.entries.items) |e| self.alloc.free(e);
        self.entries.deinit(self.alloc);
    }

    pub fn ensureStarted(self: *Session) !void {
        if (self.started) return;
        try c.mkdirP(self.alloc, self.sessions_dir, 0o700);
        // Also ensure parent ~/.tinyagent is 0700
        if (std.fs.path.dirname(self.sessions_dir)) |parent| {
            const pz = try self.alloc.dupeZ(u8, parent);
            defer self.alloc.free(pz);
            _ = c.raw.chmod(pz.ptr, 0o700);
        }
        const sz = try self.alloc.dupeZ(u8, self.sessions_dir);
        defer self.alloc.free(sz);
        _ = c.raw.chmod(sz.ptr, 0o700);

        var id_buf: [26]u8 = undefined;
        var ts_buf: [32]u8 = undefined;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        try w.print("{{\"type\":\"session_start\",\"id\":{f},\"ts\":{f},\"cwd\":{f},\"git_branch\":", .{
            std.json.fmt(c.newUlid(&id_buf), .{}),
            std.json.fmt(c.nowRfc3339(&ts_buf), .{}),
            std.json.fmt(self.cwd, .{}),
        });
        if (self.git_branch) |b| {
            try w.print("{f}", .{std.json.fmt(b, .{})});
        } else {
            try w.writeAll("null");
        }
        try w.print(",\"agent\":{f},\"model\":{f}}}", .{
            std.json.fmt(self.agent.name(), .{}),
            std.json.fmt(self.model, .{}),
        });
        self.started = true;
        try self.appendRawLine(aw.written());
    }

    fn appendRawLine(self: *Session, json_line: []const u8) !void {
        const line_with_nl = try std.fmt.allocPrint(self.alloc, "{s}\n", .{json_line});
        defer self.alloc.free(line_with_nl);
        try c.appendFile0600(self.alloc, self.path, line_with_nl);
        const copy = try self.alloc.dupe(u8, json_line);
        try self.entries.append(self.alloc, copy);
    }

    pub fn appendUserMessage(self: *Session, agent: types.AgentKind, text: []const u8) !void {
        try self.ensureStarted();
        var id_buf: [26]u8 = undefined;
        var ts_buf: [32]u8 = undefined;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        try aw.writer.print(
            "{{\"type\":\"message\",\"id\":{f},\"ts\":{f},\"role\":\"user\",\"agent\":{f},\"content\":[{{\"type\":\"text\",\"text\":{f}}}]}}",
            .{
                std.json.fmt(c.newUlid(&id_buf), .{}),
                std.json.fmt(c.nowRfc3339(&ts_buf), .{}),
                std.json.fmt(agent.name(), .{}),
                std.json.fmt(text, .{}),
            },
        );
        try self.appendRawLine(aw.written());
    }

    pub fn appendAssistantMessage(
        self: *Session,
        agent: types.AgentKind,
        text: []const u8,
        tool_calls: []const types.ToolCall,
        usage: ?types.Usage,
        stop_reason: []const u8,
    ) !void {
        try self.ensureStarted();
        var id_buf: [26]u8 = undefined;
        var ts_buf: [32]u8 = undefined;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        try w.print(
            "{{\"type\":\"message\",\"id\":{f},\"ts\":{f},\"role\":\"assistant\",\"agent\":{f},\"content\":[",
            .{
                std.json.fmt(c.newUlid(&id_buf), .{}),
                std.json.fmt(c.nowRfc3339(&ts_buf), .{}),
                std.json.fmt(agent.name(), .{}),
            },
        );
        var first = true;
        if (text.len > 0) {
            try w.print("{{\"type\":\"text\",\"text\":{f}}}", .{std.json.fmt(text, .{})});
            first = false;
        }
        for (tool_calls) |tc| {
            if (!first) try w.writeByte(',');
            first = false;
            const input_raw = if (isValidJsonObject(self.alloc, tc.input_json)) tc.input_json else "{}";
            try w.print("{{\"type\":\"tool_use\",\"id\":{f},\"name\":{f},\"input\":{s}}}", .{
                std.json.fmt(tc.call_id, .{}),
                std.json.fmt(tc.name, .{}),
                input_raw,
            });
        }
        try w.writeByte(']');
        if (usage) |u| {
            try w.print(",\"usage\":{{\"in\":{d},\"out\":{d},\"cache_read\":{d}}}", .{
                u.in_tokens,
                u.out_tokens,
                u.cache_read,
            });
        }
        try w.print(",\"stop_reason\":{f}}}", .{std.json.fmt(stop_reason, .{})});
        try self.appendRawLine(aw.written());
    }

    pub fn appendToolUse(self: *Session, agent: types.AgentKind, tc: types.ToolCall) !void {
        try self.ensureStarted();
        var id_buf: [26]u8 = undefined;
        var ts_buf: [32]u8 = undefined;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const input_raw = if (isValidJsonObject(self.alloc, tc.input_json)) tc.input_json else "{}";
        try aw.writer.print(
            "{{\"type\":\"tool_use\",\"id\":{f},\"ts\":{f},\"agent\":{f},\"call_id\":{f},\"name\":{f},\"input\":{s}}}",
            .{
                std.json.fmt(c.newUlid(&id_buf), .{}),
                std.json.fmt(c.nowRfc3339(&ts_buf), .{}),
                std.json.fmt(agent.name(), .{}),
                std.json.fmt(tc.call_id, .{}),
                std.json.fmt(tc.name, .{}),
                input_raw,
            },
        );
        try self.appendRawLine(aw.written());
    }

    pub fn appendToolResult(self: *Session, agent: types.AgentKind, call_id: []const u8, res: types.ToolResult) !void {
        try self.ensureStarted();
        var id_buf: [26]u8 = undefined;
        var ts_buf: [32]u8 = undefined;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        try aw.writer.print(
            "{{\"type\":\"tool_result\",\"id\":{f},\"ts\":{f},\"agent\":{f},\"call_id\":{f},\"is_error\":{s},\"content\":{f},\"truncated\":{s},\"original_bytes\":{d}}}",
            .{
                std.json.fmt(c.newUlid(&id_buf), .{}),
                std.json.fmt(c.nowRfc3339(&ts_buf), .{}),
                std.json.fmt(agent.name(), .{}),
                std.json.fmt(call_id, .{}),
                if (res.is_error) "true" else "false",
                std.json.fmt(res.content, .{}),
                if (res.truncated) "true" else "false",
                res.original_bytes,
            },
        );
        try self.appendRawLine(aw.written());
    }

    pub fn appendDelegateStart(self: *Session, from: types.AgentKind, to: types.AgentKind, parent_call_id: []const u8, brief: []const u8) !void {
        try self.ensureStarted();
        var id_buf: [26]u8 = undefined;
        var ts_buf: [32]u8 = undefined;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        try aw.writer.print(
            "{{\"type\":\"delegate_start\",\"id\":{f},\"ts\":{f},\"from\":{f},\"to\":{f},\"parent_call_id\":{f},\"brief\":{f}}}",
            .{
                std.json.fmt(c.newUlid(&id_buf), .{}),
                std.json.fmt(c.nowRfc3339(&ts_buf), .{}),
                std.json.fmt(from.name(), .{}),
                std.json.fmt(to.name(), .{}),
                std.json.fmt(parent_call_id, .{}),
                std.json.fmt(brief, .{}),
            },
        );
        try self.appendRawLine(aw.written());
    }

    pub fn appendDelegateEnd(self: *Session, from: types.AgentKind, to: types.AgentKind, parent_call_id: []const u8, summary: []const u8) !void {
        try self.ensureStarted();
        var id_buf: [26]u8 = undefined;
        var ts_buf: [32]u8 = undefined;
        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        try aw.writer.print(
            "{{\"type\":\"delegate_end\",\"id\":{f},\"ts\":{f},\"from\":{f},\"to\":{f},\"parent_call_id\":{f},\"summary\":{f}}}",
            .{
                std.json.fmt(c.newUlid(&id_buf), .{}),
                std.json.fmt(c.nowRfc3339(&ts_buf), .{}),
                std.json.fmt(from.name(), .{}),
                std.json.fmt(to.name(), .{}),
                std.json.fmt(parent_call_id, .{}),
                std.json.fmt(summary, .{}),
            },
        );
        try self.appendRawLine(aw.written());
    }

    /// Replay a resumed session's entries into the scrollback transcript.
    pub fn replayTranscript(self: *Session) void {
        var tool_names: std.StringHashMap([]u8) = .init(self.alloc);
        defer {
            var it = tool_names.iterator();
            while (it.next()) |kv| {
                self.alloc.free(kv.key_ptr.*);
                self.alloc.free(kv.value_ptr.*);
            }
            tool_names.deinit();
        }

        for (self.entries.items) |line| {
            const p = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch continue;
            defer p.deinit();
            if (p.value != .object) continue;
            const obj = p.value.object;
            const typ = render.getStr(obj, "type") orelse continue;

            if (std.mem.eql(u8, typ, "message")) {
                const role = render.getStr(obj, "role") orelse continue;
                const ag_str = render.getStr(obj, "agent") orelse "coder";
                const ag = types.AgentKind.fromStr(ag_str) orelse .coder;
                const content = obj.get("content") orelse continue;
                if (content != .array) continue;

                if (std.mem.eql(u8, role, "user")) {
                    if (ag == self.agent) {
                        for (content.array.items) |blk| {
                            if (blk == .object) {
                                if (render.getStr(blk.object, "text")) |t| {
                                    render.printPromptPrefix();
                                    c.writeStdout(t);
                                    c.writeStdout("\n");
                                }
                            }
                        }
                    }
                } else if (std.mem.eql(u8, role, "assistant")) {
                    for (content.array.items) |blk| {
                        if (blk == .object) {
                            const btype = render.getStr(blk.object, "type") orelse "";
                            if (std.mem.eql(u8, btype, "text")) {
                                if (render.getStr(blk.object, "text")) |t| {
                                    if (t.len > 0) {
                                        render.printAgentPrefix(ag);
                                        c.writeStdout(t);
                                        if (t[t.len - 1] != '\n') c.writeStdout("\n");
                                    }
                                }
                            }
                        }
                    }
                    const stop = render.getStr(obj, "stop_reason") orelse "";
                    if (std.mem.eql(u8, stop, "cancelled")) {
                        render.printCancelled();
                    }
                }
            } else if (std.mem.eql(u8, typ, "tool_use")) {
                const call_id = render.getStr(obj, "call_id") orelse continue;
                const name = render.getStr(obj, "name") orelse continue;
                const k = self.alloc.dupe(u8, call_id) catch continue;
                const v = self.alloc.dupe(u8, name) catch {
                    self.alloc.free(k);
                    continue;
                };
                if (tool_names.fetchPut(k, v) catch null) |old| {
                    self.alloc.free(old.key);
                    self.alloc.free(old.value);
                }
                if (!std.mem.eql(u8, name, "delegate")) {
                    var aw: std.Io.Writer.Allocating = .init(self.alloc);
                    defer aw.deinit();
                    if (obj.get("input")) |inp| {
                        aw.writer.print("{f}", .{std.json.fmt(inp, .{})}) catch {};
                    }
                    const arg_sum = render.summarizeToolArg(self.alloc, name, aw.written()) catch continue;
                    defer self.alloc.free(arg_sum);
                    render.printToolCall(name, arg_sum);
                }
            } else if (std.mem.eql(u8, typ, "tool_result")) {
                const call_id = render.getStr(obj, "call_id") orelse continue;
                const name = tool_names.get(call_id) orelse "";
                if (std.mem.eql(u8, name, "delegate")) continue;
                const content_s = render.getStr(obj, "content") orelse "";
                const is_err = render.getBool(obj, "is_error") orelse false;
                const is_canc = is_err and std.mem.eql(u8, content_s, "[cancelled by user]");
                const fake_res = types.ToolResult{
                    .content = @constCast(content_s),
                    .is_error = is_err,
                    .truncated = false,
                    .original_bytes = content_s.len,
                };
                const rs = render.summarizeToolResult(self.alloc, name, fake_res, is_canc) catch continue;
                defer self.alloc.free(rs.text);
                render.printToolResult(rs.text, rs.is_error_style);
            } else if (std.mem.eql(u8, typ, "delegate_start")) {
                const to = render.getStr(obj, "to") orelse "";
                const brief = render.getStr(obj, "brief") orelse "";
                render.printDelegateStart(self.alloc, to, brief);
            } else if (std.mem.eql(u8, typ, "delegate_end")) {
                const summary = render.getStr(obj, "summary") orelse "";
                render.printDelegateEnd(summary.len);
            }
        }
    }

    // ── Request building, repair & safe buffer ───────────────────────────────

    pub const ReqItemKind = enum { user_text, assistant, tool_result };

    pub const ReqItem = struct {
        kind: ReqItemKind,
        jsonl_index: usize,
        tokens: i64,
        text: []u8 = &.{}, // user_text or assistant text
        tool_calls: std.ArrayList(OwnedToolCall) = .empty,
        call_id: []u8 = &.{},
        is_error: bool = false,

        pub fn deinit(self: *ReqItem, alloc: std.mem.Allocator) void {
            if (self.text.len > 0) alloc.free(self.text);
            for (self.tool_calls.items) |*tc| tc.deinit(alloc);
            self.tool_calls.deinit(alloc);
            if (self.call_id.len > 0) alloc.free(self.call_id);
        }
    };

    pub const OwnedToolCall = struct {
        call_id: []u8,
        name: []u8,
        input_json: []u8,

        pub fn deinit(self: *OwnedToolCall, alloc: std.mem.Allocator) void {
            alloc.free(self.call_id);
            alloc.free(self.name);
            alloc.free(self.input_json);
        }
    };

    pub const BuiltRequest = struct {
        items: std.ArrayList(ReqItem),
        manifest: []u8,

        pub fn deinit(self: *BuiltRequest, alloc: std.mem.Allocator) void {
            for (self.items.items) |*it| it.deinit(alloc);
            self.items.deinit(alloc);
            alloc.free(self.manifest);
        }
    };

    pub fn buildRequest(self: *Session, active_agent: types.AgentKind, context_window: i64) !BuiltRequest {
        const budget: i64 = @divTrunc(context_window * 30, 100);
        var raw_items: std.ArrayList(ReqItem) = .empty;
        errdefer {
            for (raw_items.items) |*it| it.deinit(self.alloc);
            raw_items.deinit(self.alloc);
        }

        // Step 1: Filter entries for active_agent, dropping anything between delegate_start..delegate_end for this caller.
        var delegate_depth: usize = 0;
        for (self.entries.items, 0..) |line, idx| {
            const p = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch continue;
            defer p.deinit();
            if (p.value != .object) continue;
            const obj = p.value.object;
            const typ = render.getStr(obj, "type") orelse continue;

            if (std.mem.eql(u8, typ, "delegate_start")) {
                const from = render.getStr(obj, "from") orelse "";
                if (std.mem.eql(u8, from, active_agent.name())) {
                    delegate_depth += 1;
                }
                continue;
            }
            if (std.mem.eql(u8, typ, "delegate_end")) {
                const from = render.getStr(obj, "from") orelse "";
                if (std.mem.eql(u8, from, active_agent.name()) and delegate_depth > 0) {
                    delegate_depth -= 1;
                }
                continue;
            }
            if (delegate_depth > 0) continue;

            const ag = render.getStr(obj, "agent") orelse continue;
            if (!std.mem.eql(u8, ag, active_agent.name())) continue;

            const tokens: i64 = @intCast((line.len + 3) / 4);

            if (std.mem.eql(u8, typ, "message")) {
                const role = render.getStr(obj, "role") orelse continue;
                const content = obj.get("content") orelse continue;
                if (content != .array) continue;

                if (std.mem.eql(u8, role, "user")) {
                    var txt: std.ArrayList(u8) = .empty;
                    errdefer txt.deinit(self.alloc);
                    for (content.array.items) |blk| {
                        if (blk == .object) {
                            if (render.getStr(blk.object, "text")) |t| {
                                try txt.appendSlice(self.alloc, t);
                            }
                        }
                    }
                    try raw_items.append(self.alloc, .{
                        .kind = .user_text,
                        .jsonl_index = idx,
                        .tokens = tokens,
                        .text = try txt.toOwnedSlice(self.alloc),
                    });
                } else if (std.mem.eql(u8, role, "assistant")) {
                    var txt: std.ArrayList(u8) = .empty;
                    errdefer txt.deinit(self.alloc);
                    var tcs: std.ArrayList(OwnedToolCall) = .empty;
                    errdefer {
                        for (tcs.items) |*tc| tc.deinit(self.alloc);
                        tcs.deinit(self.alloc);
                    }
                    for (content.array.items) |blk| {
                        if (blk != .object) continue;
                        const btype = render.getStr(blk.object, "type") orelse "";
                        if (std.mem.eql(u8, btype, "text")) {
                            if (render.getStr(blk.object, "text")) |t| {
                                try txt.appendSlice(self.alloc, t);
                            }
                        } else if (std.mem.eql(u8, btype, "tool_use")) {
                            const cid = render.getStr(blk.object, "id") orelse continue;
                            const name = render.getStr(blk.object, "name") orelse continue;
                            var aw: std.Io.Writer.Allocating = .init(self.alloc);
                            defer aw.deinit();
                            if (blk.object.get("input")) |inp| {
                                try aw.writer.print("{f}", .{std.json.fmt(inp, .{})});
                            } else {
                                try aw.writer.writeAll("{}");
                            }
                            try tcs.append(self.alloc, .{
                                .call_id = try self.alloc.dupe(u8, cid),
                                .name = try self.alloc.dupe(u8, name),
                                .input_json = try self.alloc.dupe(u8, aw.written()),
                            });
                        }
                    }
                    if (txt.items.len > 0 or tcs.items.len > 0) {
                        try raw_items.append(self.alloc, .{
                            .kind = .assistant,
                            .jsonl_index = idx,
                            .tokens = tokens,
                            .text = try txt.toOwnedSlice(self.alloc),
                            .tool_calls = tcs,
                        });
                    } else {
                        txt.deinit(self.alloc);
                        tcs.deinit(self.alloc);
                    }
                }
            } else if (std.mem.eql(u8, typ, "tool_result")) {
                const cid = render.getStr(obj, "call_id") orelse continue;
                const content_s = render.getStr(obj, "content") orelse "";
                const is_err = render.getBool(obj, "is_error") orelse false;
                try raw_items.append(self.alloc, .{
                    .kind = .tool_result,
                    .jsonl_index = idx,
                    .tokens = tokens,
                    .text = try self.alloc.dupe(u8, content_s),
                    .call_id = try self.alloc.dupe(u8, cid),
                    .is_error = is_err,
                });
            }
        }

        // Step 2: Safe buffer — walk newest-first until token budget.
        // Always keep at least the newest user turn (and everything after it if it's the current turn).
        var cut_idx: usize = raw_items.items.len;
        var running_tokens: i64 = 0;
        var i: usize = raw_items.items.len;
        while (i > 0) {
            i -= 1;
            const t = raw_items.items[i].tokens;
            if (running_tokens + t <= budget) {
                running_tokens += t;
                cut_idx = i;
            } else {
                break;
            }
        }
        // Ensure newest user turn is always kept
        var last_user_idx: ?usize = null;
        var j: usize = raw_items.items.len;
        while (j > 0) {
            j -= 1;
            if (raw_items.items[j].kind == .user_text) {
                last_user_idx = j;
                break;
            }
        }
        if (last_user_idx) |lui| {
            if (cut_idx > lui) cut_idx = lui;
        }

        // Rule 0: Start at a user turn (drop leading non-user items)
        while (cut_idx < raw_items.items.len and raw_items.items[cut_idx].kind != .user_text) {
            cut_idx += 1;
        }

        const dropped_any = cut_idx > 0;
        const first_kept_jsonl: usize = if (cut_idx < raw_items.items.len) raw_items.items[cut_idx].jsonl_index else 0;
        const last_jsonl: usize = if (self.entries.items.len > 0) self.entries.items.len - 1 else 0;

        // Free dropped items
        for (raw_items.items[0..cut_idx]) |*it| it.deinit(self.alloc);

        // Step 3: Repair kept slice (Rules 2, 3, 4)
        // Collect all valid tool_use call_ids (deduped) and all tool_result call_ids (deduped).
        var seen_use: std.StringHashMap(void) = .init(self.alloc);
        defer seen_use.deinit();
        var seen_res: std.StringHashMap(void) = .init(self.alloc);
        defer seen_res.deinit();

        // First pass: record which call_ids have results
        var has_result: std.StringHashMap(void) = .init(self.alloc);
        defer has_result.deinit();
        for (raw_items.items[cut_idx..]) |*it| {
            if (it.kind == .tool_result) {
                try has_result.put(it.call_id, {});
            }
        }

        var repaired: std.ArrayList(ReqItem) = .empty;
        errdefer {
            for (repaired.items) |*it| it.deinit(self.alloc);
            repaired.deinit(self.alloc);
        }

        for (raw_items.items[cut_idx..]) |*it| {
            switch (it.kind) {
                .user_text => {
                    try repaired.append(self.alloc, it.*);
                    it.* = .{ .kind = .user_text, .jsonl_index = 0, .tokens = 0 };
                },
                .assistant => {
                    // Dedupe tool_calls within assistant message
                    var kept_tcs: std.ArrayList(OwnedToolCall) = .empty;
                    var missing_cids: std.ArrayList([]const u8) = .empty;
                    defer missing_cids.deinit(self.alloc);

                    for (it.tool_calls.items) |*tc| {
                        if (seen_use.contains(tc.call_id)) {
                            tc.deinit(self.alloc);
                        } else {
                            try seen_use.put(tc.call_id, {});
                            try kept_tcs.append(self.alloc, tc.*);
                            if (!has_result.contains(tc.call_id)) {
                                try missing_cids.append(self.alloc, tc.call_id);
                            }
                        }
                    }
                    it.tool_calls.deinit(self.alloc);
                    it.tool_calls = kept_tcs;

                    try repaired.append(self.alloc, it.*);
                    it.* = .{ .kind = .assistant, .jsonl_index = 0, .tokens = 0 };

                    // Rule 2: synthetic tool_result for any tool_use with no matching result
                    for (missing_cids.items) |cid| {
                        try seen_res.put(cid, {});
                        try repaired.append(self.alloc, .{
                            .kind = .tool_result,
                            .jsonl_index = 0,
                            .tokens = 0,
                            .text = try self.alloc.dupe(u8, "[tool call interrupted: no result recorded]"),
                            .call_id = try self.alloc.dupe(u8, cid),
                            .is_error = true,
                        });
                    }
                },
                .tool_result => {
                    // Rule 3 & 4: drop if no matching tool_use in request or duplicate call_id
                    if (!seen_use.contains(it.call_id) or seen_res.contains(it.call_id)) {
                        it.deinit(self.alloc);
                    } else {
                        try seen_res.put(it.call_id, {});
                        try repaired.append(self.alloc, it.*);
                        it.* = .{ .kind = .tool_result, .jsonl_index = 0, .tokens = 0 };
                    }
                },
            }
        }
        raw_items.deinit(self.alloc);

        const manifest = if (!dropped_any or first_kept_jsonl == 0)
            try std.fmt.allocPrint(self.alloc, "History: entries 0..{d} are all in context.", .{last_jsonl})
        else
            try std.fmt.allocPrint(
                self.alloc,
                "History: entries 0..{d} are not in context; call read_history to fetch them. Entries {d}..{d} follow.",
                .{ first_kept_jsonl - 1, first_kept_jsonl, last_jsonl },
            );

        return .{
            .items = repaired,
            .manifest = manifest,
        };
    }

    // ── read_history tool ────────────────────────────────────────────────────

    pub fn readHistoryTool(self: *Session, input_json: []const u8) !types.ToolResult {
        const p = std.json.parseFromSlice(std.json.Value, self.alloc, input_json, .{}) catch {
            return .{ .content = try self.alloc.dupe(u8, "invalid JSON arguments"), .is_error = true };
        };
        defer p.deinit();
        if (p.value != .object) {
            return .{ .content = try self.alloc.dupe(u8, "arguments must be an object"), .is_error = true };
        }
        const obj = p.value.object;

        if (render.getInt(obj, "expand_index")) |idx| {
            if (idx < 0 or @as(usize, @intCast(idx)) >= self.entries.items.len) {
                return .{
                    .content = try std.fmt.allocPrint(self.alloc, "index {d} out of range (0..{d})", .{ idx, self.entries.items.len }),
                    .is_error = true,
                };
            }
            const raw_entry = self.entries.items[@intCast(idx)];
            return .{
                .content = try self.alloc.dupe(u8, raw_entry),
                .is_error = false,
                .original_bytes = raw_entry.len,
            };
        }

        const offset_i = render.getInt(obj, "offset") orelse 0;
        const limit_i = render.getInt(obj, "limit") orelse 20;
        const offset: usize = if (offset_i < 0) 0 else @intCast(offset_i);
        const limit: usize = if (limit_i <= 0) 20 else @intCast(limit_i);
        const role_filter = render.getStr(obj, "role");
        const query_filter = render.getStr(obj, "query");

        var type_filters: std.ArrayList([]const u8) = .empty;
        defer type_filters.deinit(self.alloc);
        if (obj.get("types")) |tv| {
            if (tv == .array) {
                for (tv.array.items) |elem| {
                    if (elem == .string) try type_filters.append(self.alloc, elem.string);
                }
            }
        }

        // Map call_id -> tool_name for tool_result <who>
        var tool_names: std.StringHashMap([]u8) = .init(self.alloc);
        defer {
            var it = tool_names.iterator();
            while (it.next()) |kv| {
                self.alloc.free(kv.key_ptr.*);
                self.alloc.free(kv.value_ptr.*);
            }
            tool_names.deinit();
        }
        for (self.entries.items) |line| {
            const ep = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch continue;
            defer ep.deinit();
            if (ep.value != .object) continue;
            const eobj = ep.value.object;
            if (std.mem.eql(u8, render.getStr(eobj, "type") orelse "", "tool_use")) {
                const cid = render.getStr(eobj, "call_id") orelse continue;
                const nm = render.getStr(eobj, "name") orelse continue;
                const k = self.alloc.dupe(u8, cid) catch continue;
                const v = self.alloc.dupe(u8, nm) catch {
                    self.alloc.free(k);
                    continue;
                };
                if (tool_names.fetchPut(k, v) catch null) |old| {
                    self.alloc.free(old.key);
                    self.alloc.free(old.value);
                }
            }
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.alloc);
        var matched: usize = 0;

        var idx: usize = offset;
        while (idx < self.entries.items.len and matched < limit) : (idx += 1) {
            const line = self.entries.items[idx];
            const ep = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch continue;
            defer ep.deinit();
            if (ep.value != .object) continue;
            const eobj = ep.value.object;
            const typ = render.getStr(eobj, "type") orelse "";
            const ts = render.getStr(eobj, "ts") orelse "";

            if (type_filters.items.len > 0) {
                var ok_type = false;
                for (type_filters.items) |tf| {
                    if (std.mem.eql(u8, typ, tf)) {
                        ok_type = true;
                        break;
                    }
                }
                if (!ok_type) continue;
            }
            if (role_filter) |rf| {
                const erole = render.getStr(eobj, "role") orelse "";
                if (!std.mem.eql(u8, erole, rf)) continue;
            }

            const who = try self.formatWho(eobj, typ, &tool_names);
            defer self.alloc.free(who);
            const preview_raw = try self.extractPreview(eobj, typ);
            defer self.alloc.free(preview_raw);
            const preview = try render.truncateChars(self.alloc, preview_raw, 200);
            defer self.alloc.free(preview);

            const rendered = try std.fmt.allocPrint(self.alloc, "[{d}] {s} {s} {s}: {s}", .{ idx, ts, typ, who, preview });
            defer self.alloc.free(rendered);

            if (query_filter) |qf| {
                if (qf.len > 0 and !containsCaseInsensitive(rendered, qf)) continue;
            }

            if (out.items.len > 0) try out.append(self.alloc, '\n');
            try out.appendSlice(self.alloc, rendered);
            matched += 1;
        }

        if (matched == 0) {
            out.deinit(self.alloc);
            return .{ .content = try self.alloc.dupe(u8, "no matching entries"), .is_error = false, .original_bytes = 0 };
        }
        const owned = try out.toOwnedSlice(self.alloc);
        return .{ .content = owned, .is_error = false, .original_bytes = owned.len };
    }

    fn formatWho(self: *Session, obj: std.json.ObjectMap, typ: []const u8, tool_names: *const std.StringHashMap([]u8)) ![]u8 {
        if (std.mem.eql(u8, typ, "session_start")) return self.alloc.dupe(u8, "-");
        if (std.mem.eql(u8, typ, "message")) {
            const ag = render.getStr(obj, "agent") orelse "coder";
            const role = render.getStr(obj, "role") orelse "?";
            return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ ag, role });
        }
        if (std.mem.eql(u8, typ, "tool_use")) {
            const ag = render.getStr(obj, "agent") orelse "coder";
            const nm = render.getStr(obj, "name") orelse "?";
            return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ ag, nm });
        }
        if (std.mem.eql(u8, typ, "tool_result")) {
            const ag = render.getStr(obj, "agent") orelse "coder";
            const cid = render.getStr(obj, "call_id") orelse "?";
            const nm = tool_names.get(cid) orelse cid;
            return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ ag, nm });
        }
        if (std.mem.eql(u8, typ, "delegate_start") or std.mem.eql(u8, typ, "delegate_end")) {
            const from = render.getStr(obj, "from") orelse "?";
            const to = render.getStr(obj, "to") orelse "?";
            return std.fmt.allocPrint(self.alloc, "{s}→{s}", .{ from, to });
        }
        return self.alloc.dupe(u8, "-");
    }

    fn extractPreview(self: *Session, obj: std.json.ObjectMap, typ: []const u8) ![]u8 {
        if (std.mem.eql(u8, typ, "session_start")) {
            const cwd = render.getStr(obj, "cwd") orelse "";
            const ag = render.getStr(obj, "agent") orelse "";
            const model = render.getStr(obj, "model") orelse "";
            return std.fmt.allocPrint(self.alloc, "cwd={s} agent={s} model={s}", .{ cwd, ag, model });
        }
        if (std.mem.eql(u8, typ, "message")) {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(self.alloc);
            if (obj.get("content")) |cv| {
                if (cv == .array) {
                    for (cv.array.items) |blk| {
                        if (blk != .object) continue;
                        const bt = render.getStr(blk.object, "type") orelse "";
                        if (std.mem.eql(u8, bt, "text")) {
                            if (render.getStr(blk.object, "text")) |t| {
                                if (buf.items.len > 0) try buf.append(self.alloc, ' ');
                                try buf.appendSlice(self.alloc, t);
                            }
                        } else if (std.mem.eql(u8, bt, "tool_use")) {
                            const nm = render.getStr(blk.object, "name") orelse "";
                            if (buf.items.len > 0) try buf.append(self.alloc, ' ');
                            try buf.appendSlice(self.alloc, "[tool_use:");
                            try buf.appendSlice(self.alloc, nm);
                            try buf.append(self.alloc, ']');
                        }
                    }
                }
            }
            return buf.toOwnedSlice(self.alloc);
        }
        if (std.mem.eql(u8, typ, "tool_use")) {
            var aw: std.Io.Writer.Allocating = .init(self.alloc);
            defer aw.deinit();
            if (obj.get("input")) |inp| {
                try aw.writer.print("{f}", .{std.json.fmt(inp, .{})});
            }
            return self.alloc.dupe(u8, aw.written());
        }
        if (std.mem.eql(u8, typ, "tool_result")) {
            return self.alloc.dupe(u8, render.getStr(obj, "content") orelse "");
        }
        if (std.mem.eql(u8, typ, "delegate_start")) {
            return self.alloc.dupe(u8, render.getStr(obj, "brief") orelse "");
        }
        if (std.mem.eql(u8, typ, "delegate_end")) {
            return self.alloc.dupe(u8, render.getStr(obj, "summary") orelse "");
        }
        return self.alloc.dupe(u8, "");
    }

    // ── Tasks ────────────────────────────────────────────────────────────────

    fn findActiveTaskFile(self: *Session) ?[]u8 {
        const z = self.alloc.dupeZ(u8, self.dir_path) catch return null;
        defer self.alloc.free(z);
        const dir = c.raw.opendir(z.ptr);
        if (dir == null) return null;
        defer _ = c.raw.closedir(dir);

        var best: ?[]u8 = null;
        while (c.raw.readdir(dir)) |ent| {
            const name_ptr: [*:0]const u8 = @ptrCast(&ent.*.d_name);
            const name = std.mem.span(name_ptr);
            if (std.mem.startsWith(u8, name, "tasks-") and std.mem.endsWith(u8, name, ".json")) {
                if (best) |old| self.alloc.free(old);
                best = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.dir_path, name }) catch return null;
            }
        }
        return best;
    }

    pub fn taskListMarkdown(self: *Session) ![]u8 {
        const path = self.findActiveTaskFile() orelse return self.alloc.dupe(u8, "no active task list");
        defer self.alloc.free(path);
        const data = c.readFileAlloc(self.alloc, path, 2 * 1024 * 1024) catch return self.alloc.dupe(u8, "no active task list");
        defer self.alloc.free(data);

        const p = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch return self.alloc.dupe(u8, "no active task list");
        defer p.deinit();
        if (p.value != .object) return self.alloc.dupe(u8, "no active task list");
        const items_val = p.value.object.get("items") orelse return self.alloc.dupe(u8, "no active task list");
        if (items_val != .array) return self.alloc.dupe(u8, "no active task list");

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.alloc);
        for (items_val.array.items) |it| {
            if (it != .object) continue;
            const id = render.getStr(it.object, "id") orelse "";
            const status = render.getStr(it.object, "status") orelse "pending";
            const text = render.getStr(it.object, "text") orelse "";
            const mark: []const u8 = if (std.mem.eql(u8, status, "done"))
                "x"
            else if (std.mem.eql(u8, status, "in_progress"))
                "~"
            else if (std.mem.eql(u8, status, "skipped"))
                "-"
            else
                " ";
            if (out.items.len > 0) try out.append(self.alloc, '\n');
            const line = try std.fmt.allocPrint(self.alloc, "- [{s}] {s} {s}", .{ mark, id, text });
            defer self.alloc.free(line);
            try out.appendSlice(self.alloc, line);
        }
        return out.toOwnedSlice(self.alloc);
    }

    pub fn taskGetActiveJson(self: *Session) ![]u8 {
        const path = self.findActiveTaskFile() orelse return self.alloc.dupe(u8, "null");
        defer self.alloc.free(path);
        return c.readFileAlloc(self.alloc, path, 2 * 1024 * 1024) catch self.alloc.dupe(u8, "null");
    }

    pub fn taskCreate(self: *Session, input_json: []const u8) !types.ToolResult {
        const p = std.json.parseFromSlice(std.json.Value, self.alloc, input_json, .{}) catch {
            return .{ .content = try self.alloc.dupe(u8, "invalid JSON arguments"), .is_error = true };
        };
        defer p.deinit();
        if (p.value != .object) {
            return .{ .content = try self.alloc.dupe(u8, "arguments must be an object"), .is_error = true };
        }
        const obj = p.value.object;
        const title = render.getStr(obj, "title") orelse "";
        const items_val = obj.get("items") orelse {
            return .{ .content = try self.alloc.dupe(u8, "missing items array"), .is_error = true };
        };
        if (items_val != .array) {
            return .{ .content = try self.alloc.dupe(u8, "items must be an array"), .is_error = true };
        }

        try c.mkdirP(self.alloc, self.dir_path, 0o700);
        // Archive existing active task file if present
        if (self.findActiveTaskFile()) |old_path| {
            defer self.alloc.free(old_path);
            const arch_dir = try std.fmt.allocPrint(self.alloc, "{s}/archive", .{self.dir_path});
            defer self.alloc.free(arch_dir);
            try c.mkdirP(self.alloc, arch_dir, 0o700);
            const base = std.fs.path.basename(old_path);
            const dest = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ arch_dir, base });
            defer self.alloc.free(dest);
            c.renamePath(self.alloc, old_path, dest) catch {};
        }

        var uuid_buf: [36]u8 = undefined;
        const uuid = c.newUuid(&uuid_buf);
        var ts_buf: [32]u8 = undefined;
        const now = c.nowRfc3339(&ts_buf);

        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        try w.print(
            "{{\"id\":{f},\"session_id\":{f},\"created_at\":{f},\"updated_at\":{f},\"title\":{f},\"items\":[",
            .{
                std.json.fmt(uuid, .{}),
                std.json.fmt(self.id[0..], .{}),
                std.json.fmt(now, .{}),
                std.json.fmt(now, .{}),
                std.json.fmt(title, .{}),
            },
        );
        for (items_val.array.items, 0..) |it, idx| {
            if (idx > 0) try w.writeByte(',');
            const text: []const u8 = switch (it) {
                .string => |s| s,
                .object => |io| render.getStr(io, "text") orelse "",
                else => "",
            };
            var tid_buf: [16]u8 = undefined;
            const tid = std.fmt.bufPrint(&tid_buf, "t{d}", .{idx + 1}) catch "t1";
            try w.print("{{\"id\":{f},\"status\":\"pending\",\"text\":{f}}}", .{
                std.json.fmt(tid, .{}),
                std.json.fmt(text, .{}),
            });
        }
        try w.writeAll("]}");

        const file_path = try std.fmt.allocPrint(self.alloc, "{s}/tasks-{s}.json", .{ self.dir_path, uuid });
        defer self.alloc.free(file_path);
        try c.writeFileMode(self.alloc, file_path, aw.written(), 0o600);

        const out = try self.alloc.dupe(u8, aw.written());
        return .{ .content = out, .is_error = false, .original_bytes = out.len };
    }

    pub fn taskUpdate(self: *Session, input_json: []const u8) !types.ToolResult {
        const p = std.json.parseFromSlice(std.json.Value, self.alloc, input_json, .{}) catch {
            return .{ .content = try self.alloc.dupe(u8, "invalid JSON arguments"), .is_error = true };
        };
        defer p.deinit();
        if (p.value != .object) {
            return .{ .content = try self.alloc.dupe(u8, "arguments must be an object"), .is_error = true };
        }
        const obj = p.value.object;
        const target_id = render.getStr(obj, "id") orelse {
            return .{ .content = try self.alloc.dupe(u8, "missing id"), .is_error = true };
        };
        const new_status = render.getStr(obj, "status");
        const new_text = render.getStr(obj, "text");

        if (new_status) |st| {
            if (!std.mem.eql(u8, st, "pending") and
                !std.mem.eql(u8, st, "in_progress") and
                !std.mem.eql(u8, st, "done") and
                !std.mem.eql(u8, st, "skipped"))
            {
                return .{
                    .content = try std.fmt.allocPrint(self.alloc, "invalid status '{s}'", .{st}),
                    .is_error = true,
                };
            }
        }

        const path = self.findActiveTaskFile() orelse {
            return .{ .content = try self.alloc.dupe(u8, "no active task list"), .is_error = true };
        };
        defer self.alloc.free(path);

        const data = c.readFileAlloc(self.alloc, path, 2 * 1024 * 1024) catch {
            return .{ .content = try self.alloc.dupe(u8, "failed to read task file"), .is_error = true };
        };
        defer self.alloc.free(data);

        const tp = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch {
            return .{ .content = try self.alloc.dupe(u8, "corrupt task file"), .is_error = true };
        };
        defer tp.deinit();
        if (tp.value != .object) {
            return .{ .content = try self.alloc.dupe(u8, "corrupt task file"), .is_error = true };
        }
        const tobj = tp.value.object;
        const items_val = tobj.get("items") orelse {
            return .{ .content = try self.alloc.dupe(u8, "corrupt task file"), .is_error = true };
        };
        if (items_val != .array) {
            return .{ .content = try self.alloc.dupe(u8, "corrupt task file"), .is_error = true };
        }

        var found = false;
        var ts_buf: [32]u8 = undefined;
        const now = c.nowRfc3339(&ts_buf);

        var aw: std.Io.Writer.Allocating = .init(self.alloc);
        defer aw.deinit();
        const w = &aw.writer;
        try w.print(
            "{{\"id\":{f},\"session_id\":{f},\"created_at\":{f},\"updated_at\":{f},\"title\":{f},\"items\":[",
            .{
                std.json.fmt(render.getStr(tobj, "id") orelse "", .{}),
                std.json.fmt(render.getStr(tobj, "session_id") orelse "", .{}),
                std.json.fmt(render.getStr(tobj, "created_at") orelse "", .{}),
                std.json.fmt(now, .{}),
                std.json.fmt(render.getStr(tobj, "title") orelse "", .{}),
            },
        );
        for (items_val.array.items, 0..) |it, idx| {
            if (idx > 0) try w.writeByte(',');
            if (it != .object) continue;
            const id = render.getStr(it.object, "id") orelse "";
            var status = render.getStr(it.object, "status") orelse "pending";
            var text = render.getStr(it.object, "text") orelse "";
            if (std.mem.eql(u8, id, target_id)) {
                found = true;
                if (new_status) |st| status = st;
                if (new_text) |tx| text = tx;
            }
            try w.print("{{\"id\":{f},\"status\":{f},\"text\":{f}}}", .{
                std.json.fmt(id, .{}),
                std.json.fmt(status, .{}),
                std.json.fmt(text, .{}),
            });
        }
        try w.writeAll("]}");

        if (!found) {
            return .{
                .content = try std.fmt.allocPrint(self.alloc, "task item '{s}' not found", .{target_id}),
                .is_error = true,
            };
        }

        try c.writeFileMode(self.alloc, path, aw.written(), 0o600);
        const out = try self.alloc.dupe(u8, aw.written());
        return .{ .content = out, .is_error = false, .original_bytes = out.len };
    }
};

fn isValidJsonObject(alloc: std.mem.Allocator, s: []const u8) bool {
    const p = std.json.parseFromSlice(std.json.Value, alloc, s, .{}) catch return false;
    defer p.deinit();
    return p.value == .object;
}

fn containsCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

fn findSessionFile(alloc: std.mem.Allocator, sessions_dir: []const u8, resume_arg: []const u8) ![]u8 {
    // Direct path check
    if (std.mem.endsWith(u8, resume_arg, ".jsonl") and c.pathExists(alloc, resume_arg)) {
        return alloc.dupe(u8, resume_arg);
    }

    const z = try alloc.dupeZ(u8, sessions_dir);
    defer alloc.free(z);
    const dir = c.raw.opendir(z.ptr);
    if (dir == null) return error.SessionNotFound;
    defer _ = c.raw.closedir(dir);

    var best_name: ?[]u8 = null;
    errdefer if (best_name) |b| alloc.free(b);

    while (c.raw.readdir(dir)) |ent| {
        const name_ptr: [*:0]const u8 = @ptrCast(&ent.*.d_name);
        const name = std.mem.span(name_ptr);
        if (!std.mem.endsWith(u8, name, ".jsonl")) continue;

        if (std.mem.eql(u8, resume_arg, "last")) {
            if (best_name == null or std.mem.order(u8, name, best_name.?) == .gt) {
                if (best_name) |old| alloc.free(old);
                best_name = try alloc.dupe(u8, name);
            }
        } else {
            const stem = name[0 .. name.len - 6];
            if (std.mem.eql(u8, stem, resume_arg) or std.mem.eql(u8, name, resume_arg)) {
                if (best_name) |old| alloc.free(old);
                best_name = try alloc.dupe(u8, name);
                break;
            }
            if (std.mem.startsWith(u8, stem, resume_arg)) {
                if (best_name == null or std.mem.order(u8, name, best_name.?) == .gt) {
                    if (best_name) |old| alloc.free(old);
                    best_name = try alloc.dupe(u8, name);
                }
            }
        }
    }

    const chosen = best_name orelse return error.SessionNotFound;
    defer alloc.free(chosen);
    return std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions_dir, chosen });
}
