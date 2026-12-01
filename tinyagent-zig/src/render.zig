const std = @import("std");
const c = @import("c.zig");
const types = @import("types.zig");

pub fn useColor() bool {
    if (!c.isTty(1)) return false;
    return c.getEnv("NO_COLOR") == null;
}

/// Format token count per SPEC:
/// < 1000: integer
/// < 1_000_000: thousands with 1 decimal and 'k', drop '.0'
/// >= 1_000_000: millions with 1 decimal and 'M', drop '.0'
/// Round half up.
pub fn formatTokens(n: i64, buf: *[32]u8) []const u8 {
    const v: u64 = if (n < 0) 0 else @intCast(n);
    if (v < 1000) {
        return std.fmt.bufPrint(buf, "{d}", .{v}) catch "0";
    }
    if (v < 1_000_000) {
        const tenths = (v * 10 + 500) / 1000;
        if (tenths >= 10000) {
            return std.fmt.bufPrint(buf, "1M", .{}) catch "1M";
        }
        const whole = tenths / 10;
        const frac = tenths % 10;
        if (frac == 0) {
            return std.fmt.bufPrint(buf, "{d}k", .{whole}) catch "0k";
        }
        return std.fmt.bufPrint(buf, "{d}.{d}k", .{ whole, frac }) catch "0k";
    }
    const tenths = (v * 10 + 500_000) / 1_000_000;
    const whole = tenths / 10;
    const frac = tenths % 10;
    if (frac == 0) {
        return std.fmt.bufPrint(buf, "{d}M", .{whole}) catch "1M";
    }
    return std.fmt.bufPrint(buf, "{d}.{d}M", .{ whole, frac }) catch "1M";
}

pub fn formatCwd(alloc: std.mem.Allocator, cwd: []const u8, home: []const u8) ![]u8 {
    if (home.len > 0 and std.mem.startsWith(u8, cwd, home)) {
        if (cwd.len == home.len) {
            return alloc.dupe(u8, "~");
        }
        if (cwd[home.len] == '/') {
            return std.fmt.allocPrint(alloc, "~{s}", .{cwd[home.len..]});
        }
    }
    return alloc.dupe(u8, cwd);
}

pub fn printStatusLine(alloc: std.mem.Allocator, cwd: []const u8, home: []const u8, agent: types.AgentKind, model: []const u8, used: i64, budget: i64) void {
    const disp_cwd = formatCwd(alloc, cwd, home) catch cwd;
    defer if (disp_cwd.ptr != cwd.ptr) alloc.free(disp_cwd);
    var ubuf: [32]u8 = undefined;
    var bbuf: [32]u8 = undefined;
    const us = formatTokens(used, &ubuf);
    const bs = formatTokens(budget, &bbuf);
    if (useColor()) {
        c.printStdout("\x1b[90m{s} · {s} · {s} · {s}/{s}\x1b[0m\n", .{ disp_cwd, agent.name(), model, us, bs });
    } else {
        c.printStdout("{s} · {s} · {s} · {s}/{s}\n", .{ disp_cwd, agent.name(), model, us, bs });
    }
}

pub fn printPromptPrefix() void {
    if (useColor()) {
        c.writeStdout("\x1b[1m> \x1b[0m");
    } else {
        c.writeStdout("> ");
    }
}

pub fn printAgentPrefix(agent: types.AgentKind) void {
    if (useColor()) {
        const sgr = switch (agent) {
            .coder => "1;36",
            .planner => "1;33",
            .explorer => "1;35",
        };
        c.printStdout("\x1b[{s}m[{s}]\x1b[0m ", .{ sgr, agent.name() });
    } else {
        c.printStdout("[{s}] ", .{agent.name()});
    }
}

pub fn printToolCall(tool_name: []const u8, arg_summary: []const u8) void {
    if (useColor()) {
        c.printStdout("  \x1b[33m⊙ {s}({s})\x1b[0m\n", .{ tool_name, arg_summary });
    } else {
        c.printStdout("  ⊙ {s}({s})\n", .{ tool_name, arg_summary });
    }
}

pub fn printToolResult(summary: []const u8, is_error_style: bool) void {
    if (useColor()) {
        const sgr = if (is_error_style) "31" else "90";
        c.printStdout("    \x1b[{s}m→ {s}\x1b[0m\n", .{ sgr, summary });
    } else {
        c.printStdout("    → {s}\n", .{summary});
    }
}

pub fn printDelegateStart(alloc: std.mem.Allocator, agent_name: []const u8, brief: []const u8) void {
    const short = truncateChars(alloc, brief, 60) catch "";
    defer if (short.len > 0) alloc.free(short);
    if (useColor()) {
        c.printStdout("  \x1b[35m∘ delegate({s}, \"{s}\")\x1b[0m\n", .{ agent_name, short });
    } else {
        c.printStdout("  ∘ delegate({s}, \"{s}\")\n", .{ agent_name, short });
    }
}

pub fn printDelegateEnd(chars: usize) void {
    if (useColor()) {
        c.printStdout("  \x1b[35m∘ delegate → {d} chars\x1b[0m\n", .{chars});
    } else {
        c.printStdout("  ∘ delegate → {d} chars\n", .{chars});
    }
}

pub fn printDelegateCancelled() void {
    if (useColor()) {
        c.writeStdout("  \x1b[35m∘ delegate → cancelled\x1b[0m\n");
    } else {
        c.writeStdout("  ∘ delegate → cancelled\n");
    }
}

pub fn printDelegateError(msg: []const u8) void {
    if (useColor()) {
        c.printStdout("  \x1b[35m∘ delegate → error: {s}\x1b[0m\n", .{msg});
    } else {
        c.printStdout("  ∘ delegate → error: {s}\n", .{msg});
    }
}

pub fn printError(msg: []const u8) void {
    if (useColor()) {
        c.printStdout("\x1b[31merror: {s}\x1b[0m\n", .{msg});
    } else {
        c.printStdout("error: {s}\n", .{msg});
    }
}

pub fn printCancelled() void {
    if (useColor()) {
        c.writeStdout("\x1b[33m[cancelled]\x1b[0m\n");
    } else {
        c.writeStdout("[cancelled]\n");
    }
}

/// Replace newlines/CR with spaces, truncate to max_chars UTF-8 codepoints (using … if > max_chars).
pub fn truncateChars(alloc: std.mem.Allocator, s: []const u8, max_chars: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var cp_count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        const ch = s[i..end];
        cp_count += 1;
        i = end;
        _ = ch;
    }

    const need_ellipsis = cp_count > max_chars and max_chars > 0;
    const limit = if (need_ellipsis) max_chars - 1 else max_chars;

    var written: usize = 0;
    i = 0;
    while (i < s.len and written < limit) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        if (s[i] == '\n' or s[i] == '\r') {
            try out.append(alloc, ' ');
        } else {
            try out.appendSlice(alloc, s[i..end]);
        }
        written += 1;
        i = end;
    }
    if (need_ellipsis) {
        try out.appendSlice(alloc, "…");
    }
    return out.toOwnedSlice(alloc);
}

pub fn firstLineTrunc(alloc: std.mem.Allocator, s: []const u8, max_chars: usize) ![]u8 {
    const nl = std.mem.indexOfAny(u8, s, "\r\n") orelse s.len;
    return truncateChars(alloc, s[0..nl], max_chars);
}

pub fn countLines(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 0;
    for (s) |ch| {
        if (ch == '\n') n += 1;
    }
    if (s[s.len - 1] != '\n') n += 1;
    return n;
}

pub fn summarizeToolArg(alloc: std.mem.Allocator, tool_name: []const u8, input_json: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, input_json, .{}) catch {
        return truncateChars(alloc, input_json, 80);
    };
    defer parsed.deinit();
    if (parsed.value != .object) return alloc.dupe(u8, "");
    const obj = parsed.value.object;

    if (std.mem.eql(u8, tool_name, "bash")) {
        const cmd = getStr(obj, "command") orelse "";
        return truncateChars(alloc, cmd, 80);
    } else if (std.mem.eql(u8, tool_name, "read") or std.mem.eql(u8, tool_name, "write")) {
        const p = getStr(obj, "path") orelse "";
        return truncateChars(alloc, p, 80);
    } else if (std.mem.eql(u8, tool_name, "grep")) {
        const pat = getStr(obj, "pattern") orelse "";
        if (getStr(obj, "path")) |p| {
            if (p.len > 0) {
                const full = try std.fmt.allocPrint(alloc, "{s} in {s}", .{ pat, p });
                defer alloc.free(full);
                return truncateChars(alloc, full, 80);
            }
        }
        return truncateChars(alloc, pat, 80);
    } else if (std.mem.eql(u8, tool_name, "read_history")) {
        if (getInt(obj, "expand_index")) |idx| {
            return std.fmt.allocPrint(alloc, "expand {d}", .{idx});
        }
        const off = getInt(obj, "offset") orelse 0;
        const lim = getInt(obj, "limit") orelse 20;
        return std.fmt.allocPrint(alloc, "{d}+{d}", .{ off, lim });
    } else if (std.mem.eql(u8, tool_name, "task_create")) {
        const title = getStr(obj, "title") orelse "";
        return truncateChars(alloc, title, 80);
    } else if (std.mem.eql(u8, tool_name, "task_update")) {
        const id = getStr(obj, "id") orelse "";
        const what = getStr(obj, "status") orelse "text";
        const full = try std.fmt.allocPrint(alloc, "{s} {s}", .{ id, what });
        defer alloc.free(full);
        return truncateChars(alloc, full, 80);
    } else if (std.mem.eql(u8, tool_name, "task_list") or std.mem.eql(u8, tool_name, "task_get_active")) {
        return alloc.dupe(u8, "");
    }
    return alloc.dupe(u8, "");
}

pub const ResultSummary = struct {
    text: []u8,
    is_error_style: bool,
};

pub fn summarizeToolResult(alloc: std.mem.Allocator, tool_name: []const u8, res: types.ToolResult, cancelled: bool) !ResultSummary {
    if (cancelled) {
        return .{ .text = try alloc.dupe(u8, "cancelled"), .is_error_style = false };
    }
    if (std.mem.eql(u8, tool_name, "bash")) {
        // Check for timeout message
        if (std.mem.indexOf(u8, res.content, "killed after ")) |idx| {
            const line = try firstLineTrunc(alloc, res.content[idx..], 80);
            return .{ .text = line, .is_error_style = false };
        }
        if (res.is_error and std.mem.indexOf(u8, res.content, "exit=") == null) {
            const first = try firstLineTrunc(alloc, res.content, 80);
            defer alloc.free(first);
            return .{ .text = try std.fmt.allocPrint(alloc, "error: {s}", .{first}), .is_error_style = true };
        }
        // Extract exit=<n> from end of content and count output lines
        var exit_code: i64 = 0;
        var body = res.content;
        if (std.mem.lastIndexOf(u8, res.content, "exit=")) |pos| {
            const after = std.mem.trim(u8, res.content[pos + 5 ..], " \t\r\n");
            exit_code = std.fmt.parseInt(i64, after, 10) catch 0;
            body = res.content[0..pos];
            // Strip trailing newline separator added before exit=<n>
            if (body.len > 0 and body[body.len - 1] == '\n') {
                // Keep body as is if it had real lines; our bash tool puts "\nexit=<n>" or "exit=<n>"
                // Wait: countLines("x\n") == 1. If bash outputs "x\n" and we append "exit=0", body is "x\n" -> 1 line.
            }
        }
        const lines = countLines(body);
        return .{
            .text = try std.fmt.allocPrint(alloc, "exit={d} · {d} lines", .{ exit_code, lines }),
            .is_error_style = false,
        };
    }

    if (res.is_error) {
        const first = try firstLineTrunc(alloc, res.content, 80);
        defer alloc.free(first);
        return .{ .text = try std.fmt.allocPrint(alloc, "error: {s}", .{first}), .is_error_style = true };
    }

    if (std.mem.eql(u8, tool_name, "read")) {
        const lines = countLines(res.content);
        return .{ .text = try std.fmt.allocPrint(alloc, "{d} lines", .{lines}), .is_error_style = false };
    } else if (std.mem.eql(u8, tool_name, "write")) {
        // Parse {"bytes_written": N}
        var bytes: usize = 0;
        if (std.json.parseFromSlice(std.json.Value, alloc, res.content, .{})) |p| {
            defer p.deinit();
            if (p.value == .object) {
                if (getInt(p.value.object, "bytes_written")) |b| {
                    if (b >= 0) bytes = @intCast(b);
                }
            }
        } else |_| {}
        return .{ .text = try std.fmt.allocPrint(alloc, "{d} bytes", .{bytes}), .is_error_style = false };
    } else if (std.mem.eql(u8, tool_name, "grep")) {
        const trimmed = std.mem.trim(u8, res.content, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "no matches")) {
            return .{ .text = try alloc.dupe(u8, "no matches"), .is_error_style = false };
        }
        const lines = countLines(res.content);
        return .{ .text = try std.fmt.allocPrint(alloc, "{d} matches", .{lines}), .is_error_style = false };
    } else if (std.mem.eql(u8, tool_name, "read_history")) {
        const trimmed = std.mem.trim(u8, res.content, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "no matching entries")) {
            return .{ .text = try alloc.dupe(u8, "0 entries"), .is_error_style = false };
        }
        // If expand_index returned JSON object, it's 1 entry
        if (trimmed[0] == '{') {
            return .{ .text = try alloc.dupe(u8, "1 entries"), .is_error_style = false };
        }
        const lines = countLines(res.content);
        return .{ .text = try std.fmt.allocPrint(alloc, "{d} entries", .{lines}), .is_error_style = false };
    } else if (std.mem.startsWith(u8, tool_name, "task_")) {
        return .{ .text = try alloc.dupe(u8, "ok"), .is_error_style = false };
    }
    return .{ .text = try alloc.dupe(u8, "ok"), .is_error_style = false };
}

pub fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

pub fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}
