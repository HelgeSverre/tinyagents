const std = @import("std");
const c = @import("c.zig");
const types = @import("types.zig");
const render = @import("render.zig");
const editor_mod = @import("editor.zig");
const session_mod = @import("session.zig");
const tools_mod = @import("tools.zig");
const provider = @import("provider.zig");
const agent_mod = @import("agent.zig");

const USAGE =
    \\Usage: tinyagent-zig [options]
    \\
    \\Options:
    \\  --agent <explorer|planner|coder>  Agent to run (default: coder)
    \\  --resume <id|last>                Resume an existing session
    \\  --prompt <text>                   Run one headless turn and exit
    \\  --debug-prompt <text>             Send one non-streaming request and dump raw JSON to stderr
    \\  -h, --help                        Show this help
    \\
;

const StatusCtx = struct {
    alloc: std.mem.Allocator,
    sess: *session_mod.Session,
    cfg: *const types.Config,

    fn print(ptr: *anyopaque) void {
        const self: *StatusCtx = @ptrCast(@alignCast(ptr));
        render.printStatusLine(
            self.alloc,
            self.sess.cwd,
            self.cfg.home_dir,
            self.sess.agent,
            self.cfg.forAgent(self.sess.agent).model,
            self.sess.last_usage,
            self.cfg.context_window,
        );
    }
};

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;

    var agent_flag: ?types.AgentKind = null;
    var resume_flag: ?[]u8 = null;
    defer if (resume_flag) |r| alloc.free(r);
    var prompt_flag: ?[]u8 = null;
    defer if (prompt_flag) |p| alloc.free(p);
    var debug_prompt_flag: ?[]u8 = null;
    defer if (debug_prompt_flag) |p| alloc.free(p);

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args_it.deinit();
    _ = args_it.next(); // argv[0]

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            c.writeStdout(USAGE);
            c.raw._exit(0);
        } else if (std.mem.eql(u8, arg, "--agent")) {
            const val = args_it.next() orelse {
                c.writeStderr("error: --agent requires a value\n");
                c.raw._exit(2);
            };
            agent_flag = types.AgentKind.fromStr(val) orelse {
                c.printStderr("error: unknown agent '{s}' (expected explorer, planner, or coder)\n", .{val});
                c.raw._exit(2);
            };
        } else if (std.mem.eql(u8, arg, "--resume")) {
            const val = args_it.next() orelse {
                c.writeStderr("error: --resume requires a value\n");
                c.raw._exit(2);
            };
            if (resume_flag) |old| alloc.free(old);
            resume_flag = try alloc.dupe(u8, val);
        } else if (std.mem.eql(u8, arg, "--prompt")) {
            const val = args_it.next() orelse {
                c.writeStderr("error: --prompt requires a value\n");
                c.raw._exit(2);
            };
            if (prompt_flag) |old| alloc.free(old);
            prompt_flag = try alloc.dupe(u8, val);
        } else if (std.mem.eql(u8, arg, "--debug-prompt")) {
            const val = args_it.next() orelse {
                c.writeStderr("error: --debug-prompt requires a value\n");
                c.raw._exit(2);
            };
            if (debug_prompt_flag) |old| alloc.free(old);
            debug_prompt_flag = try alloc.dupe(u8, val);
        } else {
            c.printStderr("error: unknown option '{s}'\n", .{arg});
            c.raw._exit(2);
        }
    }

    var cfg = types.loadConfig(alloc) catch {
        c.raw._exit(2);
    };
    defer cfg.deinit(alloc);

    // ── --debug-prompt ───────────────────────────────────────────────────────
    if (debug_prompt_flag) |text| {
        if (cfg.checkKeys()) |err_msg| {
            c.printStderr("{s}\n", .{err_msg});
            c.raw._exit(2);
        }
        const cwd = try c.getCwd(alloc);
        defer alloc.free(cwd);
        const branch = c.gitBranch(alloc, cwd);
        defer if (branch) |b| alloc.free(b);

        const sys_prompt = try agent_mod.renderSystemPrompt(
            alloc,
            cwd,
            branch,
            "none",
            &cfg,
            .coder,
            null,
        );
        defer alloc.free(sys_prompt);

        const res = provider.debugPrompt(
            alloc,
            &cfg,
            cfg.coder,
            sys_prompt,
            text,
            tools_mod.toolsForAgent(.coder),
        ) catch |err| {
            c.printStderr("error: {s}\n", .{@errorName(err)});
            c.raw._exit(1);
        };
        defer alloc.free(res.body);
        c.writeStderr(res.body);
        if (res.body.len == 0 or res.body[res.body.len - 1] != '\n') {
            c.writeStderr("\n");
        }
        c.raw._exit(if (res.ok) 0 else 1);
    }

    // ── Session init / resume ────────────────────────────────────────────────
    var sess: session_mod.Session = undefined;
    var resumed = false;
    if (resume_flag) |r_arg| {
        sess = session_mod.Session.loadResume(alloc, cfg.sessions_dir, r_arg) catch {
            c.printStderr("error: session '{s}' not found\n", .{r_arg});
            c.raw._exit(2);
        };
        resumed = true;
        if (agent_flag) |af| {
            if (af != sess.agent) {
                c.printStderr("error: cannot change agent from '{s}' to '{s}' when resuming\n", .{
                    sess.agent.name(),
                    af.name(),
                });
                sess.deinit();
                c.raw._exit(2);
            }
        }
        if (c.isDir(alloc, sess.cwd)) {
            _ = c.chdirPath(alloc, sess.cwd);
        } else {
            c.printStderr("warning: session cwd '{s}' no longer exists; staying in current directory\n", .{sess.cwd});
        }
    } else {
        const chosen_agent = agent_flag orelse .coder;
        const cwd = try c.getCwd(alloc);
        defer alloc.free(cwd);
        sess = try session_mod.Session.initNew(
            alloc,
            cfg.sessions_dir,
            cwd,
            chosen_agent,
            cfg.forAgent(chosen_agent).model,
        );
    }
    defer sess.deinit();

    // ── --prompt (headless single turn) ──────────────────────────────────────
    if (prompt_flag) |text| {
        if (cfg.checkKeys()) |err_msg| {
            c.printStderr("{s}\n", .{err_msg});
            c.raw._exit(2);
        }
        c.installSignals();
        c.g_in_turn.store(true, .release);
        c.g_cancelled.store(false, .release);

        try sess.appendUserMessage(sess.agent, text);
        var res = try agent_mod.runAgentLoop(alloc, &sess, &cfg, sess.agent, false);
        defer res.deinit(alloc);
        c.g_in_turn.store(false, .release);

        c.printStderr("session: {s}\n", .{sess.path});
        c.raw._exit(if (res.outcome == .end_turn) 0 else 1);
    }

    // ── Interactive REPL ─────────────────────────────────────────────────────
    c.saveTermios();
    defer c.restoreTermiosExact();
    c.installSignals();

    const is_tty = c.isTty(0) and c.isTty(1);
    c.g_tty_interactive.store(is_tty, .release);

    var status_ctx = StatusCtx{
        .alloc = alloc,
        .sess = &sess,
        .cfg = &cfg,
    };
    const status_cb = editor_mod.StatusCallback{
        .ctx = &status_ctx,
        .print_fn = StatusCtx.print,
    };

    StatusCtx.print(&status_ctx);
    if (resumed) {
        sess.replayTranscript();
    }

    var editor = editor_mod.Editor.init(alloc);
    defer editor.deinit();

    if (is_tty) c.setTermiosRaw();

    while (true) {
        const read_res = try editor.readLine(status_cb);
        const line = switch (read_res) {
            .eof => break,
            .line => |l| l,
        };
        defer alloc.free(line);

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;

        editor.addHistory(trimmed);

        if (trimmed[0] == '/') {
            if (std.mem.eql(u8, trimmed, "/help")) {
                c.writeStdout("/help\n/exit\n/quit\n");
            } else if (std.mem.eql(u8, trimmed, "/exit") or std.mem.eql(u8, trimmed, "/quit")) {
                break;
            } else {
                c.printStdout("unknown command: {s}  (try /help)\n", .{trimmed});
            }
            continue;
        }

        // Key check on first submit, before writing anything to session file
        if (cfg.checkKeys()) |err_msg| {
            c.restoreTermiosExact();
            c.printStderr("{s}\n", .{err_msg});
            c.raw._exit(2);
        }

        if (is_tty) c.setTermiosCookedNoEchoctl();
        c.g_cancelled.store(false, .release);
        c.g_in_turn.store(true, .release);

        try sess.appendUserMessage(sess.agent, trimmed);
        var res = try agent_mod.runAgentLoop(alloc, &sess, &cfg, sess.agent, false);
        res.deinit(alloc);

        c.g_in_turn.store(false, .release);
        StatusCtx.print(&status_ctx);
        if (is_tty) c.setTermiosRaw();
    }
}
