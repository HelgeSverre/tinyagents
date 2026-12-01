const std = @import("std");
const c = @import("c.zig");
const types = @import("types.zig");
const render = @import("render.zig");
const session_mod = @import("session.zig");
const tools_mod = @import("tools.zig");
const provider = @import("provider.zig");

const MAX_ROUNDS: usize = 50;

pub const LoopResult = struct {
    outcome: types.TurnOutcome,
    final_text: []u8 = &.{},
    error_msg: ?[]u8 = null,

    pub fn deinit(self: *LoopResult, alloc: std.mem.Allocator) void {
        if (self.final_text.len > 0) alloc.free(self.final_text);
        if (self.error_msg) |m| alloc.free(m);
    }
};

fn replaceAll(alloc: std.mem.Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, alloc, input, needle, replacement);
}

pub fn renderSystemPrompt(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    git_branch: ?[]const u8,
    task_md: []const u8,
    cfg: *const types.Config,
    kind: types.AgentKind,
    manifest: ?[]const u8,
) ![]u8 {
    var date_buf: [16]u8 = undefined;
    const today = c.todayYmd(&date_buf);
    const branch = git_branch orelse "no git branch";
    const tools_str = try tools_mod.formatToolsForPrompt(alloc, kind);
    defer alloc.free(tools_str);
    const task_val = if (std.mem.eql(u8, task_md, "no active task list")) "none" else task_md;

    var cur = try alloc.dupe(u8, kind.promptTemplate());
    const pairs = [_]struct { []const u8, []const u8 }{
        .{ "{{pwd}}", cwd },
        .{ "{{git_branch}}", branch },
        .{ "{{date}}", today },
        .{ "{{model}}", cfg.forAgent(kind).model },
        .{ "{{tools}}", tools_str },
        .{ "{{task}}", task_val },
        .{ "{{observations}}", "" },
    };
    for (pairs) |pair| {
        const next = try replaceAll(alloc, cur, pair[0], pair[1]);
        alloc.free(cur);
        cur = next;
    }

    if (manifest) |m| {
        const with_m = try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ cur, m });
        alloc.free(cur);
        return with_m;
    }
    return cur;
}

const StreamPrinter = struct {
    agent: types.AgentKind,
    printed_prefix: bool = false,
    ends_with_nl: bool = true,

    fn onText(ctx: *anyopaque, chunk: []const u8) void {
        const self: *StreamPrinter = @ptrCast(@alignCast(ctx));
        if (chunk.len == 0) return;
        if (!self.printed_prefix) {
            render.printAgentPrefix(self.agent);
            self.printed_prefix = true;
        }
        c.writeStdout(chunk);
        self.ends_with_nl = (chunk[chunk.len - 1] == '\n');
    }

    fn finishLine(self: *StreamPrinter) void {
        if (self.printed_prefix and !self.ends_with_nl) {
            c.writeStdout("\n");
            self.ends_with_nl = true;
        }
    }
};

pub fn runAgentLoop(
    alloc: std.mem.Allocator,
    sess: *session_mod.Session,
    cfg: *const types.Config,
    agent_kind: types.AgentKind,
    is_subagent: bool,
) anyerror!LoopResult {
    const agent_cfg = cfg.forAgent(agent_kind);
    const tool_defs = tools_mod.toolsForAgent(agent_kind);

    var round: usize = 0;
    while (round < MAX_ROUNDS) : (round += 1) {
        if (c.g_cancelled.load(.acquire)) {
            if (!is_subagent) render.printCancelled();
            return .{ .outcome = .cancelled };
        }

        var req = try sess.buildRequest(agent_kind, cfg.context_window);
        defer req.deinit(alloc);

        const task_md = try sess.taskListMarkdown();
        defer alloc.free(task_md);

        const sys_prompt = try renderSystemPrompt(
            alloc,
            sess.cwd,
            sess.git_branch,
            task_md,
            cfg,
            agent_kind,
            req.manifest,
        );
        defer alloc.free(sys_prompt);

        var printer = StreamPrinter{ .agent = agent_kind };
        const text_cb = provider.TextCallback{
            .ctx = &printer,
            .on_text = StreamPrinter.onText,
        };

        var sr = try provider.streamRequest(
            alloc,
            cfg,
            agent_cfg,
            sys_prompt,
            req.items.items,
            tool_defs,
            text_cb,
        );
        defer sr.deinit(alloc);

        printer.finishLine();

        if (sr.cancelled) {
            if (sr.text.len > 0) {
                try sess.appendAssistantMessage(agent_kind, sr.text, &.{}, null, "cancelled");
            }
            if (!is_subagent) render.printCancelled();
            return .{ .outcome = .cancelled };
        }

        if (sr.error_msg) |em| {
            // Never log an assistant message on provider error
            if (!is_subagent) render.printError(em);
            return .{
                .outcome = .provider_error,
                .error_msg = try alloc.dupe(u8, em),
            };
        }

        if (!is_subagent and sr.has_usage) {
            sess.last_usage = sr.usage.total();
        }

        // Build borrowed ToolCall slice for logging
        var tcs = try alloc.alloc(types.ToolCall, sr.tool_calls.items.len);
        defer alloc.free(tcs);
        for (sr.tool_calls.items, 0..) |tc, i| {
            tcs[i] = .{
                .call_id = tc.call_id,
                .name = tc.name,
                .input_json = tc.input_json,
            };
        }

        if (sr.text.len > 0 or tcs.len > 0) {
            const usage_opt: ?types.Usage = if (sr.has_usage) sr.usage else null;
            const stop_str = if (tcs.len > 0) "tool_use" else sr.stop_reason;
            try sess.appendAssistantMessage(agent_kind, sr.text, tcs, usage_opt, stop_str);
        }

        if (tcs.len == 0) {
            const outcome: types.TurnOutcome = if (std.mem.eql(u8, sr.stop_reason, "max_tokens"))
                .max_tokens
            else
                .end_turn;
            return .{
                .outcome = outcome,
                .final_text = try alloc.dupe(u8, sr.text),
            };
        }

        // Execute tool calls sequentially
        for (tcs) |tc| {
            try sess.appendToolUse(agent_kind, tc);

            if (std.mem.eql(u8, tc.name, "delegate")) {
                const del_outcome = try handleDelegate(alloc, sess, cfg, agent_kind, tc);
                if (del_outcome.abort_outcome) |ao| {
                    return .{
                        .outcome = ao,
                        .error_msg = del_outcome.error_msg,
                    };
                }
                continue;
            }

            const arg_sum = try render.summarizeToolArg(alloc, tc.name, tc.input_json);
            defer alloc.free(arg_sum);
            render.printToolCall(tc.name, arg_sum);

            var res = try tools_mod.execute(alloc, sess, tc.name, tc.input_json);
            defer res.deinit(alloc);

            const was_cancelled = c.g_cancelled.load(.acquire);
            const rs = try render.summarizeToolResult(alloc, tc.name, res, was_cancelled);
            defer alloc.free(rs.text);
            render.printToolResult(rs.text, rs.is_error_style);

            try sess.appendToolResult(agent_kind, tc.call_id, res);

            if (was_cancelled) {
                if (!is_subagent) render.printCancelled();
                return .{ .outcome = .cancelled };
            }
        }
    }

    if (!is_subagent) {
        render.printError("stopped after 50 model round-trips");
    }
    return .{ .outcome = .loop_cap };
}

const DelegateOutcome = struct {
    abort_outcome: ?types.TurnOutcome = null,
    error_msg: ?[]u8 = null,
};

fn handleDelegate(
    alloc: std.mem.Allocator,
    sess: *session_mod.Session,
    cfg: *const types.Config,
    caller: types.AgentKind,
    tc: types.ToolCall,
) !DelegateOutcome {
    var target_name: []const u8 = "";
    var brief: []const u8 = "";

    const p = std.json.parseFromSlice(std.json.Value, alloc, tc.input_json, .{}) catch null;
    defer if (p) |parsed| parsed.deinit();
    if (p) |parsed| {
        if (parsed.value == .object) {
            target_name = render.getStr(parsed.value.object, "agent") orelse "";
            brief = render.getStr(parsed.value.object, "brief") orelse "";
        }
    }

    render.printDelegateStart(alloc, target_name, brief);

    const target_opt = types.AgentKind.fromStr(target_name);
    if (target_opt == null) {
        const msg = try std.fmt.allocPrint(alloc, "unknown agent: {s}", .{target_name});
        defer alloc.free(msg);
        const line = try std.fmt.allocPrint(alloc, "error: {s}", .{msg});
        defer alloc.free(line);
        render.printToolResult(line, true);
        var res = types.ToolResult{
            .content = try alloc.dupe(u8, msg),
            .is_error = true,
            .original_bytes = msg.len,
        };
        defer res.deinit(alloc);
        try sess.appendToolResult(caller, tc.call_id, res);
        return .{};
    }

    const target = target_opt.?;
    if (target == caller) {
        const msg = try std.fmt.allocPrint(alloc, "cannot delegate to self ({s})", .{caller.name()});
        defer alloc.free(msg);
        const line = try std.fmt.allocPrint(alloc, "error: {s}", .{msg});
        defer alloc.free(line);
        render.printToolResult(line, true);
        var res = types.ToolResult{
            .content = try alloc.dupe(u8, msg),
            .is_error = true,
            .original_bytes = msg.len,
        };
        defer res.deinit(alloc);
        try sess.appendToolResult(caller, tc.call_id, res);
        return .{};
    }

    try sess.appendDelegateStart(caller, target, tc.call_id, brief);
    try sess.appendUserMessage(target, brief);

    var sub_res = try runAgentLoop(alloc, sess, cfg, target, true);
    defer sub_res.deinit(alloc);

    switch (sub_res.outcome) {
        .cancelled => {
            render.printDelegateCancelled();
            var res = types.ToolResult{
                .content = try alloc.dupe(u8, "[cancelled by user]"),
                .is_error = true,
                .original_bytes = 0,
            };
            defer res.deinit(alloc);
            try sess.appendToolResult(caller, tc.call_id, res);
            return .{ .abort_outcome = .cancelled };
        },
        .provider_error => {
            const em = sub_res.error_msg orelse "provider error";
            render.printDelegateError(em);
            var res = types.ToolResult{
                .content = try alloc.dupe(u8, em),
                .is_error = true,
                .original_bytes = em.len,
            };
            defer res.deinit(alloc);
            try sess.appendToolResult(caller, tc.call_id, res);
            return .{
                .abort_outcome = .provider_error,
                .error_msg = try alloc.dupe(u8, em),
            };
        },
        .loop_cap => {
            const msg = "stopped after 50 model round-trips";
            render.printDelegateError(msg);
            try sess.appendDelegateEnd(caller, target, tc.call_id, msg);
            var res = types.ToolResult{
                .content = try alloc.dupe(u8, msg),
                .is_error = true,
                .original_bytes = msg.len,
            };
            defer res.deinit(alloc);
            try sess.appendToolResult(caller, tc.call_id, res);
            return .{};
        },
        .end_turn, .max_tokens => {
            render.printDelegateEnd(sub_res.final_text.len);
            try sess.appendDelegateEnd(caller, target, tc.call_id, sub_res.final_text);
            var res = types.ToolResult{
                .content = try alloc.dupe(u8, sub_res.final_text),
                .is_error = false,
                .original_bytes = sub_res.final_text.len,
            };
            defer res.deinit(alloc);
            try sess.appendToolResult(caller, tc.call_id, res);
            return .{};
        },
    }
}
