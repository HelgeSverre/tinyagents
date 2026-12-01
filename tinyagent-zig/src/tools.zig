const std = @import("std");
const c = @import("c.zig");
const types = @import("types.zig");
const render = @import("render.zig");
const session_mod = @import("session.zig");

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    input_schema: []const u8,
};

pub const TOOL_BASH = ToolDef{
    .name = "bash",
    .description = "Run a bash command in the working directory. Returns stdout+stderr and exit status.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to execute\"},\"timeout_s\":{\"type\":\"integer\",\"description\":\"Timeout in seconds (default 120)\"}},\"required\":[\"command\"]}",
};

pub const TOOL_GREP = ToolDef{
    .name = "grep",
    .description = "Search files for a regex pattern using ripgrep (respects .gitignore).",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\",\"description\":\"Regex pattern to search for\"},\"path\":{\"type\":\"string\",\"description\":\"Directory or file path to search\"},\"glob\":{\"type\":\"string\",\"description\":\"Glob filter (e.g. *.zig)\"},\"case_insensitive\":{\"type\":\"boolean\",\"description\":\"Case-insensitive search\"}},\"required\":[\"pattern\"]}",
};

pub const TOOL_READ = ToolDef{
    .name = "read",
    .description = "Read a text file with optional line offset and limit.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path to read\"},\"offset\":{\"type\":\"integer\",\"description\":\"Starting 1-based line number\"},\"limit\":{\"type\":\"integer\",\"description\":\"Maximum lines to return (default 2000)\"}},\"required\":[\"path\"]}",
};

pub const TOOL_WRITE = ToolDef{
    .name = "write",
    .description = "Write content to a file, creating parent directories and overwriting if it exists.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"File path to write\"},\"content\":{\"type\":\"string\",\"description\":\"Content to write\"}},\"required\":[\"path\",\"content\"]}",
};

pub const TOOL_READ_HISTORY = ToolDef{
    .name = "read_history",
    .description = "Read rendered summaries of session history entries, or expand one entry by index.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"offset\":{\"type\":\"integer\",\"description\":\"Starting 0-based entry index (default 0)\"},\"limit\":{\"type\":\"integer\",\"description\":\"Maximum entries to return (default 20)\"},\"types\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Filter by entry types\"},\"role\":{\"type\":\"string\",\"description\":\"Filter by message role\"},\"query\":{\"type\":\"string\",\"description\":\"Case-insensitive substring filter\"},\"expand_index\":{\"type\":\"integer\",\"description\":\"Return full JSON of a single entry index\"}}}",
};

pub const TOOL_TASK_CREATE = ToolDef{
    .name = "task_create",
    .description = "Create a new active task list for this session, archiving any prior one.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\",\"description\":\"Task list title\"},\"items\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"List of task item descriptions\"}},\"required\":[\"title\",\"items\"]}",
};

pub const TOOL_TASK_UPDATE = ToolDef{
    .name = "task_update",
    .description = "Update a task item's status (pending, in_progress, done, skipped) or text.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\",\"description\":\"Task item id (e.g. t1)\"},\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"done\",\"skipped\"]},\"text\":{\"type\":\"string\",\"description\":\"Updated task text\"}},\"required\":[\"id\"]}",
};

pub const TOOL_TASK_LIST = ToolDef{
    .name = "task_list",
    .description = "Return the active task list formatted as markdown.",
    .input_schema = "{\"type\":\"object\",\"properties\":{}}",
};

pub const TOOL_TASK_GET_ACTIVE = ToolDef{
    .name = "task_get_active",
    .description = "Return the active task list JSON verbatim, or null.",
    .input_schema = "{\"type\":\"object\",\"properties\":{}}",
};

pub const TOOL_DELEGATE = ToolDef{
    .name = "delegate",
    .description = "Delegate a task to a specialist sub-agent (explorer or planner) and return its summary.",
    .input_schema = "{\"type\":\"object\",\"properties\":{\"agent\":{\"type\":\"string\",\"enum\":[\"explorer\",\"planner\"],\"description\":\"Target specialist agent\"},\"brief\":{\"type\":\"string\",\"description\":\"Task brief for the sub-agent\"}},\"required\":[\"agent\",\"brief\"]}",
};

const EXPLORER_TOOLS = [_]ToolDef{
    TOOL_BASH,
    TOOL_GREP,
    TOOL_READ,
    TOOL_READ_HISTORY,
};

const PLANNER_TOOLS = [_]ToolDef{
    TOOL_GREP,
    TOOL_READ,
    TOOL_READ_HISTORY,
    TOOL_TASK_CREATE,
    TOOL_TASK_UPDATE,
    TOOL_TASK_LIST,
    TOOL_TASK_GET_ACTIVE,
    TOOL_DELEGATE,
};

const CODER_TOOLS = [_]ToolDef{
    TOOL_BASH,
    TOOL_GREP,
    TOOL_READ,
    TOOL_WRITE,
    TOOL_READ_HISTORY,
    TOOL_TASK_CREATE,
    TOOL_TASK_UPDATE,
    TOOL_TASK_LIST,
    TOOL_TASK_GET_ACTIVE,
    TOOL_DELEGATE,
};

pub fn toolsForAgent(kind: types.AgentKind) []const ToolDef {
    return switch (kind) {
        .explorer => &EXPLORER_TOOLS,
        .planner => &PLANNER_TOOLS,
        .coder => &CODER_TOOLS,
    };
}

pub fn formatToolsForPrompt(alloc: std.mem.Allocator, kind: types.AgentKind) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (toolsForAgent(kind), 0..) |t, i| {
        if (i > 0) try out.append(alloc, '\n');
        const line = try std.fmt.allocPrint(alloc, "- `{s}`: {s}", .{ t.name, t.description });
        defer alloc.free(line);
        try out.appendSlice(alloc, line);
    }
    return out.toOwnedSlice(alloc);
}

pub fn execute(
    alloc: std.mem.Allocator,
    sess: *session_mod.Session,
    name: []const u8,
    input_json: []const u8,
) !types.ToolResult {
    if (std.mem.eql(u8, name, "bash")) return runBash(alloc, input_json);
    if (std.mem.eql(u8, name, "grep")) return runGrep(alloc, input_json);
    if (std.mem.eql(u8, name, "read")) return runRead(alloc, input_json);
    if (std.mem.eql(u8, name, "write")) return runWrite(alloc, input_json);
    if (std.mem.eql(u8, name, "read_history")) return sess.readHistoryTool(input_json);
    if (std.mem.eql(u8, name, "task_create")) return sess.taskCreate(input_json);
    if (std.mem.eql(u8, name, "task_update")) return sess.taskUpdate(input_json);
    if (std.mem.eql(u8, name, "task_list")) {
        const md = try sess.taskListMarkdown();
        return .{ .content = md, .is_error = false, .original_bytes = md.len };
    }
    if (std.mem.eql(u8, name, "task_get_active")) {
        const js = try sess.taskGetActiveJson();
        return .{ .content = js, .is_error = false, .original_bytes = js.len };
    }
    return .{
        .content = try std.fmt.allocPrint(alloc, "unknown tool: {s}", .{name}),
        .is_error = true,
    };
}

const MAX_OUTPUT_BYTES: usize = 100 * 1024;
const MAX_OUTPUT_LINES: usize = 2000;

fn truncateOutput(alloc: std.mem.Allocator, raw_out: []const u8) !struct { data: []u8, truncated: bool } {
    var trunc = false;
    var end = raw_out.len;
    if (end > MAX_OUTPUT_BYTES) {
        end = MAX_OUTPUT_BYTES;
        trunc = true;
    }
    var lines: usize = 0;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        if (raw_out[i] == '\n') {
            lines += 1;
            if (lines >= MAX_OUTPUT_LINES) {
                end = i + 1;
                trunc = true;
                break;
            }
        }
    }
    if (!trunc) {
        return .{ .data = try alloc.dupe(u8, raw_out), .truncated = false };
    }
    const msg = try std.fmt.allocPrint(alloc, "{s}\n[output truncated: {d} bytes total]", .{ raw_out[0..end], raw_out.len });
    return .{ .data = msg, .truncated = true };
}

fn killProcessGroup(pgid: c.raw.pid_t) void {
    if (pgid <= 0) return;
    _ = c.raw.kill(-pgid, c.raw.SIGTERM);
    const deadline = c.nowMillis() + 2000;
    var status: c_int = 0;
    while (c.nowMillis() < deadline) {
        const w = c.raw.waitpid(pgid, &status, c.raw.WNOHANG);
        if (w > 0 or w < 0) return;
        _ = c.raw.usleep(20_000);
    }
    _ = c.raw.kill(-pgid, c.raw.SIGKILL);
    _ = c.raw.waitpid(pgid, &status, 0);
}

const ProcResult = struct {
    output: []u8,
    exit_code: i32,
    timed_out: bool,
    cancelled: bool,
    spawn_failed: bool,
};

fn runSubprocess(alloc: std.mem.Allocator, argv: []const ?[*:0]const u8, timeout_s: i64) !ProcResult {
    var pipefd: [2]c_int = undefined;
    if (c.raw.pipe(&pipefd) != 0) {
        return .{ .output = try alloc.dupe(u8, "pipe failed"), .exit_code = -1, .timed_out = false, .cancelled = false, .spawn_failed = true };
    }

    const pid = c.raw.fork();
    if (pid < 0) {
        _ = c.raw.close(pipefd[0]);
        _ = c.raw.close(pipefd[1]);
        return .{ .output = try alloc.dupe(u8, "fork failed"), .exit_code = -1, .timed_out = false, .cancelled = false, .spawn_failed = true };
    }

    if (pid == 0) {
        // Child: new process group, stdin = /dev/null, stdout+stderr = pipe write end
        _ = c.raw.setpgid(0, 0);
        const devnull = c.raw.open("/dev/null", c.raw.O_RDONLY);
        if (devnull >= 0) {
            _ = c.raw.dup2(devnull, 0);
            if (devnull > 2) _ = c.raw.close(devnull);
        }
        _ = c.raw.dup2(pipefd[1], 1);
        _ = c.raw.dup2(pipefd[1], 2);
        _ = c.raw.close(pipefd[0]);
        _ = c.raw.close(pipefd[1]);

        _ = c.raw.execvp(argv[0].?, @ptrCast(@constCast(argv.ptr)));
        c.raw._exit(127);
    }

    // Parent
    _ = c.raw.setpgid(pid, pid);
    _ = c.raw.close(pipefd[1]);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const start_ms = c.nowMillis();
    const timeout_ms: u64 = if (timeout_s > 0) @intCast(timeout_s * 1000) else 120_000;
    var timed_out = false;
    var cancelled = false;
    var buf: [8192]u8 = undefined;

    while (true) {
        if (c.g_cancelled.load(.acquire)) {
            cancelled = true;
            killProcessGroup(pid);
            break;
        }
        const elapsed = c.nowMillis() - start_ms;
        if (elapsed >= timeout_ms) {
            timed_out = true;
            killProcessGroup(pid);
            break;
        }

        var pfd = c.raw.struct_pollfd{
            .fd = pipefd[0],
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
            const n = c.raw.read(pipefd[0], &buf, buf.len);
            if (n < 0) {
                if (c.getErrno() == c.raw.EINTR) continue;
                break;
            }
            if (n == 0) break;
            const un: usize = @intCast(n);
            // Cap raw capture at 2MB to avoid OOM on runaway commands
            if (out.items.len < 2 * 1024 * 1024) {
                const take = @min(un, 2 * 1024 * 1024 - out.items.len);
                try out.appendSlice(alloc, buf[0..take]);
            }
        } else if ((pfd.revents & (c.raw.POLLERR | c.raw.POLLNVAL)) != 0) {
            break;
        }
    }

    _ = c.raw.close(pipefd[0]);

    var exit_code: i32 = 0;
    if (!timed_out and !cancelled) {
        var status: c_int = 0;
        while (true) {
            const w = c.raw.waitpid(pid, &status, 0);
            if (w < 0 and c.getErrno() == c.raw.EINTR) {
                if (c.g_cancelled.load(.acquire)) {
                    cancelled = true;
                    killProcessGroup(pid);
                    break;
                }
                continue;
            }
            break;
        }
        if (!cancelled) {
            // WIFEXITED: (status & 0x7f) == 0, WEXITSTATUS: (status >> 8) & 0xff
            if ((status & 0x7f) == 0) {
                exit_code = (status >> 8) & 0xff;
            } else {
                exit_code = 128 + (status & 0x7f);
            }
        }
    }

    return .{
        .output = try out.toOwnedSlice(alloc),
        .exit_code = exit_code,
        .timed_out = timed_out,
        .cancelled = cancelled,
        .spawn_failed = false,
    };
}

fn runBash(alloc: std.mem.Allocator, input_json: []const u8) !types.ToolResult {
    const p = std.json.parseFromSlice(std.json.Value, alloc, input_json, .{}) catch {
        return .{ .content = try alloc.dupe(u8, "invalid JSON arguments"), .is_error = true };
    };
    defer p.deinit();
    if (p.value != .object) {
        return .{ .content = try alloc.dupe(u8, "arguments must be an object"), .is_error = true };
    }
    const obj = p.value.object;
    const cmd = render.getStr(obj, "command") orelse {
        return .{ .content = try alloc.dupe(u8, "missing command"), .is_error = true };
    };
    const timeout_s = render.getInt(obj, "timeout_s") orelse 120;

    const cmd_z = try alloc.dupeZ(u8, cmd);
    defer alloc.free(cmd_z);
    const argv = [_]?[*:0]const u8{ "bash", "-c", cmd_z.ptr, null };

    const pr = try runSubprocess(alloc, &argv, timeout_s);
    defer alloc.free(pr.output);

    if (pr.spawn_failed) {
        return .{ .content = try alloc.dupe(u8, pr.output), .is_error = true, .original_bytes = pr.output.len };
    }
    if (pr.cancelled) {
        return .{ .content = try alloc.dupe(u8, "[cancelled by user]"), .is_error = true, .original_bytes = 0 };
    }
    if (pr.timed_out) {
        const msg = try std.fmt.allocPrint(alloc, "killed after {d}s timeout", .{timeout_s});
        return .{ .content = msg, .is_error = true, .original_bytes = pr.output.len };
    }

    const tr = try truncateOutput(alloc, pr.output);
    defer alloc.free(tr.data);

    const content = if (tr.data.len == 0)
        try std.fmt.allocPrint(alloc, "exit={d}", .{pr.exit_code})
    else if (tr.data[tr.data.len - 1] == '\n')
        try std.fmt.allocPrint(alloc, "{s}exit={d}", .{ tr.data, pr.exit_code })
    else
        try std.fmt.allocPrint(alloc, "{s}\nexit={d}", .{ tr.data, pr.exit_code });

    return .{
        .content = content,
        .is_error = false, // SPEC: non-zero exit is NOT an error
        .truncated = tr.truncated,
        .original_bytes = pr.output.len,
    };
}

fn runGrep(alloc: std.mem.Allocator, input_json: []const u8) !types.ToolResult {
    const p = std.json.parseFromSlice(std.json.Value, alloc, input_json, .{}) catch {
        return .{ .content = try alloc.dupe(u8, "invalid JSON arguments"), .is_error = true };
    };
    defer p.deinit();
    if (p.value != .object) {
        return .{ .content = try alloc.dupe(u8, "arguments must be an object"), .is_error = true };
    }
    const obj = p.value.object;
    const pattern = render.getStr(obj, "pattern") orelse {
        return .{ .content = try alloc.dupe(u8, "missing pattern"), .is_error = true };
    };
    const path = render.getStr(obj, "path");
    const glob_pat = render.getStr(obj, "glob");
    const case_i = render.getBool(obj, "case_insensitive") orelse false;

    const pat_z = try alloc.dupeZ(u8, pattern);
    defer alloc.free(pat_z);
    const path_z = if (path) |pa| (if (pa.len > 0) try alloc.dupeZ(u8, pa) else null) else null;
    defer if (path_z) |pz| alloc.free(pz);
    const glob_z = if (glob_pat) |gp| (if (gp.len > 0) try alloc.dupeZ(u8, gp) else null) else null;
    defer if (glob_z) |gz| alloc.free(gz);

    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, "rg");
    try argv.append(alloc, "--no-heading");
    try argv.append(alloc, "-n");
    try argv.append(alloc, "--color=never");
    if (case_i) try argv.append(alloc, "-i");
    if (glob_z) |gz| {
        try argv.append(alloc, "-g");
        try argv.append(alloc, gz.ptr);
    }
    try argv.append(alloc, "--");
    try argv.append(alloc, pat_z.ptr);
    if (path_z) |pz| try argv.append(alloc, pz.ptr);
    try argv.append(alloc, null);

    var pr = try runSubprocess(alloc, argv.items, 60);
    if (pr.exit_code == 127) {
        // Fallback to grep -Rn
        alloc.free(pr.output);
        argv.clearRetainingCapacity();
        try argv.append(alloc, "grep");
        try argv.append(alloc, "-Rn");
        if (case_i) try argv.append(alloc, "-i");
        if (glob_z) |gz| {
            const inc = try std.fmt.allocPrint(alloc, "--include={s}", .{gz});
            defer alloc.free(inc);
            // Fall through without include if simple
        }
        try argv.append(alloc, "--");
        try argv.append(alloc, pat_z.ptr);
        try argv.append(alloc, if (path_z) |pz| pz.ptr else ".");
        try argv.append(alloc, null);
        pr = try runSubprocess(alloc, argv.items, 60);
    }
    defer alloc.free(pr.output);

    if (pr.cancelled) {
        return .{ .content = try alloc.dupe(u8, "[cancelled by user]"), .is_error = true };
    }
    if (pr.timed_out) {
        return .{ .content = try alloc.dupe(u8, "grep timed out"), .is_error = true };
    }
    if (pr.exit_code == 1 and pr.output.len == 0) {
        return .{ .content = try alloc.dupe(u8, "no matches"), .is_error = false, .original_bytes = 0 };
    }
    if (pr.exit_code > 1) {
        const msg = if (pr.output.len > 0) try alloc.dupe(u8, pr.output) else try std.fmt.allocPrint(alloc, "grep exited with {d}", .{pr.exit_code});
        return .{ .content = msg, .is_error = true, .original_bytes = pr.output.len };
    }
    const tr = try truncateOutput(alloc, pr.output);
    return .{
        .content = tr.data,
        .is_error = false,
        .truncated = tr.truncated,
        .original_bytes = pr.output.len,
    };
}

fn runRead(alloc: std.mem.Allocator, input_json: []const u8) !types.ToolResult {
    const p = std.json.parseFromSlice(std.json.Value, alloc, input_json, .{}) catch {
        return .{ .content = try alloc.dupe(u8, "invalid JSON arguments"), .is_error = true };
    };
    defer p.deinit();
    if (p.value != .object) {
        return .{ .content = try alloc.dupe(u8, "arguments must be an object"), .is_error = true };
    }
    const obj = p.value.object;
    const path = render.getStr(obj, "path") orelse {
        return .{ .content = try alloc.dupe(u8, "missing path"), .is_error = true };
    };
    const offset_i = render.getInt(obj, "offset") orelse 1;
    const limit_i = render.getInt(obj, "limit") orelse 2000;
    const start_line: usize = if (offset_i <= 1) 1 else @intCast(offset_i);
    const max_lines: usize = if (limit_i <= 0) 2000 else @intCast(limit_i);

    const data = c.readFileAlloc(alloc, path, 32 * 1024 * 1024) catch {
        return .{
            .content = try std.fmt.allocPrint(alloc, "failed to read file: {s}", .{path}),
            .is_error = true,
        };
    };
    defer alloc.free(data);

    // Reject binary files (NUL byte in first 8KB)
    const probe_len = @min(data.len, 8192);
    if (std.mem.indexOfScalar(u8, data[0..probe_len], 0) != null) {
        return .{
            .content = try std.fmt.allocPrint(alloc, "binary file cannot be read: {s}", .{path}),
            .is_error = true,
        };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var line_no: usize = 1;
    var kept: usize = 0;
    var truncated = false;
    var i: usize = 0;
    while (i < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, i, '\n');
        const next_i = if (nl) |pos| pos + 1 else data.len;
        if (line_no >= start_line) {
            if (kept < max_lines) {
                try out.appendSlice(alloc, data[i..next_i]);
                kept += 1;
            } else {
                truncated = true;
                break;
            }
        }
        line_no += 1;
        i = next_i;
    }

    const owned = try out.toOwnedSlice(alloc);
    return .{
        .content = owned,
        .is_error = false,
        .truncated = truncated,
        .original_bytes = data.len,
    };
}

fn runWrite(alloc: std.mem.Allocator, input_json: []const u8) !types.ToolResult {
    const p = std.json.parseFromSlice(std.json.Value, alloc, input_json, .{}) catch {
        return .{ .content = try alloc.dupe(u8, "invalid JSON arguments"), .is_error = true };
    };
    defer p.deinit();
    if (p.value != .object) {
        return .{ .content = try alloc.dupe(u8, "arguments must be an object"), .is_error = true };
    }
    const obj = p.value.object;
    const path = render.getStr(obj, "path") orelse {
        return .{ .content = try alloc.dupe(u8, "missing path"), .is_error = true };
    };
    const content = render.getStr(obj, "content") orelse {
        return .{ .content = try alloc.dupe(u8, "missing content"), .is_error = true };
    };

    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            c.mkdirP(alloc, parent, 0o755) catch {
                return .{
                    .content = try std.fmt.allocPrint(alloc, "failed to create directory: {s}", .{parent}),
                    .is_error = true,
                };
            };
        }
    }

    c.writeFileMode(alloc, path, content, 0o644) catch {
        return .{
            .content = try std.fmt.allocPrint(alloc, "failed to write file: {s}", .{path}),
            .is_error = true,
        };
    };

    const res_json = try std.fmt.allocPrint(alloc, "{{\"bytes_written\":{d}}}", .{content.len});
    return .{
        .content = res_json,
        .is_error = false,
        .original_bytes = content.len,
    };
}
