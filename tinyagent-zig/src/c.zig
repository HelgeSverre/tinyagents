const std = @import("std");

pub const raw = @cImport({
    @cInclude("unistd.h");
    @cInclude("termios.h");
    @cInclude("sys/ioctl.h");
    @cInclude("poll.h");
    @cInclude("signal.h");
    @cInclude("stdlib.h");
    @cInclude("stdio.h");
    @cInclude("fcntl.h");
    @cInclude("sys/wait.h");
    @cInclude("sys/stat.h");
    @cInclude("sys/time.h");
    @cInclude("time.h");
    @cInclude("errno.h");
    @cInclude("dirent.h");
    @cInclude("pwd.h");
});

pub var g_cancelled: std.atomic.Value(bool) = .init(false);
pub var g_in_turn: std.atomic.Value(bool) = .init(false);
pub var g_tty_interactive: std.atomic.Value(bool) = .init(false);
pub var g_termios_saved: bool = false;
pub var g_orig_termios: raw.struct_termios = std.mem.zeroes(raw.struct_termios);

pub fn getErrno() c_int {
    return std.c._errno().*;
}

pub fn writeAllFd(fd: c_int, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const n = raw.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (getErrno() == raw.EINTR) continue;
            return;
        }
        if (n == 0) return;
        off += @intCast(n);
    }
}

pub fn writeStdout(data: []const u8) void {
    writeAllFd(1, data);
}

pub fn writeStderr(data: []const u8) void {
    writeAllFd(2, data);
}

pub fn printStdout(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch {
        // Fallback for large strings
        var aw: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer aw.deinit();
        aw.writer.print(fmt, args) catch return;
        writeStdout(aw.written());
        return;
    };
    writeStdout(s);
}

pub fn printStderr(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch {
        var aw: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer aw.deinit();
        aw.writer.print(fmt, args) catch return;
        writeStderr(aw.written());
        return;
    };
    writeStderr(s);
}

pub fn isTty(fd: c_int) bool {
    return raw.isatty(fd) != 0;
}

pub fn getEnvRaw(name: [:0]const u8) ?[]const u8 {
    const ptr = raw.getenv(name.ptr);
    if (ptr == null) return null;
    return std.mem.span(ptr);
}

/// Returns null if unset OR empty (per SPEC).
pub fn getEnv(name: [:0]const u8) ?[]const u8 {
    const val = getEnvRaw(name) orelse return null;
    if (val.len == 0) return null;
    return val;
}

pub fn getHome(alloc: std.mem.Allocator) ![]u8 {
    if (getEnv("HOME")) |h| {
        return alloc.dupe(u8, h);
    }
    const pw = raw.getpwuid(raw.getuid());
    if (pw != null and pw.*.pw_dir != null) {
        return alloc.dupe(u8, std.mem.span(pw.*.pw_dir));
    }
    return alloc.dupe(u8, "/tmp");
}

pub fn getCwd(alloc: std.mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const ptr = raw.getcwd(&buf, buf.len);
    if (ptr == null) return alloc.dupe(u8, ".");
    return alloc.dupe(u8, std.mem.span(ptr));
}

pub fn chdirPath(alloc: std.mem.Allocator, path: []const u8) bool {
    const z = alloc.dupeZ(u8, path) catch return false;
    defer alloc.free(z);
    return raw.chdir(z.ptr) == 0;
}

pub fn pathExists(alloc: std.mem.Allocator, path: []const u8) bool {
    const z = alloc.dupeZ(u8, path) catch return false;
    defer alloc.free(z);
    var st: raw.struct_stat = undefined;
    return raw.stat(z.ptr, &st) == 0;
}

pub fn isDir(alloc: std.mem.Allocator, path: []const u8) bool {
    const z = alloc.dupeZ(u8, path) catch return false;
    defer alloc.free(z);
    var st: raw.struct_stat = undefined;
    if (raw.stat(z.ptr, &st) != 0) return false;
    return (st.st_mode & raw.S_IFMT) == raw.S_IFDIR;
}

pub fn mkdirP(alloc: std.mem.Allocator, path: []const u8, mode: raw.mode_t) !void {
    if (path.len == 0) return;
    var buf = try alloc.alloc(u8, path.len + 1);
    defer alloc.free(buf);
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;

    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            const rc = raw.mkdir(@ptrCast(buf.ptr), mode);
            if (rc != 0) {
                const err = getErrno();
                if (err != raw.EEXIST) {
                    return error.MkdirFailed;
                }
            }
            buf[i] = saved;
        }
    }
}

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    const z = try alloc.dupeZ(u8, path);
    defer alloc.free(z);
    const fd = raw.open(z.ptr, raw.O_RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = raw.close(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = raw.read(fd, &chunk, chunk.len);
        if (n < 0) {
            if (getErrno() == raw.EINTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        const un: usize = @intCast(n);
        if (out.items.len + un > max_bytes) return error.FileTooBig;
        try out.appendSlice(alloc, chunk[0..un]);
    }
    return out.toOwnedSlice(alloc);
}

pub fn writeFileMode(alloc: std.mem.Allocator, path: []const u8, data: []const u8, mode: raw.mode_t) !void {
    const z = try alloc.dupeZ(u8, path);
    defer alloc.free(z);
    const fd = raw.open(z.ptr, raw.O_CREAT | raw.O_WRONLY | raw.O_TRUNC, mode);
    if (fd < 0) return error.OpenFailed;
    defer _ = raw.close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const n = raw.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (getErrno() == raw.EINTR) continue;
            return error.WriteFailed;
        }
        off += @intCast(n);
    }
}

pub fn appendFile0600(alloc: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const z = try alloc.dupeZ(u8, path);
    defer alloc.free(z);
    const fd = raw.open(z.ptr, raw.O_CREAT | raw.O_WRONLY | raw.O_APPEND, @as(raw.mode_t, 0o600));
    if (fd < 0) return error.OpenFailed;
    defer _ = raw.close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const n = raw.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (getErrno() == raw.EINTR) continue;
            return error.WriteFailed;
        }
        off += @intCast(n);
    }
}

pub fn unlinkPath(alloc: std.mem.Allocator, path: []const u8) void {
    const z = alloc.dupeZ(u8, path) catch return;
    defer alloc.free(z);
    _ = raw.unlink(z.ptr);
}

pub fn renamePath(alloc: std.mem.Allocator, old_path: []const u8, new_path: []const u8) !void {
    const oz = try alloc.dupeZ(u8, old_path);
    defer alloc.free(oz);
    const nz = try alloc.dupeZ(u8, new_path);
    defer alloc.free(nz);
    if (raw.rename(oz.ptr, nz.ptr) != 0) return error.RenameFailed;
}

pub fn nowMillis() u64 {
    var tv: raw.struct_timeval = undefined;
    _ = raw.gettimeofday(&tv, null);
    const sec: u64 = @intCast(tv.tv_sec);
    const usec: u64 = @intCast(tv.tv_usec);
    return sec * 1000 + usec / 1000;
}

pub fn nowRfc3339(buf: *[32]u8) []const u8 {
    var tv: raw.struct_timeval = undefined;
    _ = raw.gettimeofday(&tv, null);
    var t: raw.time_t = tv.tv_sec;
    var tm: raw.struct_tm = undefined;
    _ = raw.gmtime_r(&t, &tm);
    const ms: u32 = @intCast(@divTrunc(tv.tv_usec, 1000));
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u32, @intCast(tm.tm_year + 1900)),
        @as(u32, @intCast(tm.tm_mon + 1)),
        @as(u32, @intCast(tm.tm_mday)),
        @as(u32, @intCast(tm.tm_hour)),
        @as(u32, @intCast(tm.tm_min)),
        @as(u32, @intCast(tm.tm_sec)),
        ms,
    }) catch "1970-01-01T00:00:00.000Z";
}

pub fn todayYmd(buf: *[16]u8) []const u8 {
    var tv: raw.struct_timeval = undefined;
    _ = raw.gettimeofday(&tv, null);
    var t: raw.time_t = tv.tv_sec;
    var tm: raw.struct_tm = undefined;
    _ = raw.gmtime_r(&t, &tm);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        @as(u32, @intCast(tm.tm_year + 1900)),
        @as(u32, @intCast(tm.tm_mon + 1)),
        @as(u32, @intCast(tm.tm_mday)),
    }) catch "1970-01-01";
}

const CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

pub fn newUlid(buf: *[26]u8) []const u8 {
    var ts = nowMillis();
    var i: usize = 10;
    while (i > 0) {
        i -= 1;
        buf[i] = CROCKFORD[@intCast(ts & 31)];
        ts >>= 5;
    }
    var rnd: [10]u8 = undefined;
    raw.arc4random_buf(&rnd, rnd.len);
    // Encode 80 bits into 16 base32 chars
    var bit_buf: u16 = 0;
    var bits: u4 = 0;
    var r_idx: usize = 0;
    for (10..26) |j| {
        if (bits < 5) {
            bit_buf = (bit_buf << 8) | rnd[r_idx];
            r_idx += 1;
            bits += 8;
        }
        bits -= 5;
        const val: u5 = @intCast((bit_buf >> bits) & 31);
        buf[j] = CROCKFORD[val];
    }
    return buf[0..26];
}

pub fn newUuid(buf: *[36]u8) []const u8 {
    var rnd: [16]u8 = undefined;
    raw.arc4random_buf(&rnd, rnd.len);
    rnd[6] = (rnd[6] & 0x0f) | 0x40;
    rnd[8] = (rnd[8] & 0x3f) | 0x80;
    return std.fmt.bufPrint(buf, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        rnd[0], rnd[1], rnd[2],  rnd[3],
        rnd[4], rnd[5], rnd[6],  rnd[7],
        rnd[8], rnd[9], rnd[10], rnd[11],
        rnd[12], rnd[13], rnd[14], rnd[15],
    }) catch "00000000-0000-4000-8000-000000000000";
}

/// Detect current git branch by walking up parent dirs for .git/HEAD.
/// Returns null if not inside a git repo.
pub fn gitBranch(alloc: std.mem.Allocator, cwd: []const u8) ?[]u8 {
    var dir = cwd;
    while (true) {
        const head_path = std.fmt.allocPrint(alloc, "{s}/.git/HEAD", .{dir}) catch return null;
        defer alloc.free(head_path);
        if (readFileAlloc(alloc, head_path, 4096)) |data| {
            defer alloc.free(data);
            const trimmed = std.mem.trim(u8, data, " \t\r\n");
            if (std.mem.startsWith(u8, trimmed, "ref: refs/heads/")) {
                return alloc.dupe(u8, trimmed["ref: refs/heads/".len..]) catch null;
            }
            if (trimmed.len >= 7) {
                return alloc.dupe(u8, trimmed[0..@min(trimmed.len, 12)]) catch null;
            }
            return null;
        } else |_| {}
        if (std.mem.lastIndexOfScalar(u8, dir, '/')) |slash| {
            if (slash == 0) break;
            dir = dir[0..slash];
        } else break;
    }
    return null;
}

pub fn saveTermios() void {
    if (isTty(0) and isTty(1)) {
        if (raw.tcgetattr(0, &g_orig_termios) == 0) {
            g_termios_saved = true;
        }
    }
}

pub fn restoreTermiosExact() void {
    if (g_termios_saved) {
        _ = raw.tcsetattr(0, raw.TCSANOW, &g_orig_termios);
        writeStdout("\x1b[?2004l");
    }
}

pub fn setTermiosCookedNoEchoctl() void {
    if (g_termios_saved) {
        var t = g_orig_termios;
        t.c_lflag &= ~@as(raw.tcflag_t, raw.ECHOCTL);
        _ = raw.tcsetattr(0, raw.TCSANOW, &t);
        writeStdout("\x1b[?2004l");
    }
}

pub fn setTermiosRaw() void {
    if (g_termios_saved) {
        var t = g_orig_termios;
        t.c_iflag &= ~@as(raw.tcflag_t, raw.IXON | raw.ICRNL | raw.BRKINT);
        t.c_lflag &= ~@as(raw.tcflag_t, raw.ICANON | raw.ECHO | raw.ISIG | raw.IEXTEN);
        t.c_oflag |= @as(raw.tcflag_t, raw.OPOST);
        t.c_cc[raw.VMIN] = 1;
        t.c_cc[raw.VTIME] = 0;
        _ = raw.tcsetattr(0, raw.TCSANOW, &t);
        writeStdout("\x1b[?2004h");
    }
}

pub fn termCols() usize {
    var ws: raw.struct_winsize = undefined;
    if (raw.ioctl(1, raw.TIOCGWINSZ, &ws) == 0 and ws.ws_col > 0) {
        return @intCast(ws.ws_col);
    }
    if (getEnv("COLUMNS")) |s| {
        if (std.fmt.parseInt(usize, s, 10)) |v| {
            if (v > 0) return v;
        } else |_| {}
    }
    return 80;
}

fn onSigInt(_: std.c.SIG) callconv(.c) void {
    if (g_in_turn.load(.acquire)) {
        g_cancelled.store(true, .release);
    } else if (!g_tty_interactive.load(.acquire)) {
        // Non-TTY idle read: exit 0
        raw._exit(0);
    }
}

fn onSigTerm(sig: std.c.SIG) callconv(.c) void {
    if (g_termios_saved) {
        _ = raw.tcsetattr(0, raw.TCSANOW, &g_orig_termios);
        const seq = "\x1b[?2004l";
        _ = raw.write(1, seq.ptr, seq.len);
    }
    raw._exit(128 + @as(c_int, @intCast(@intFromEnum(sig))));
}

pub fn installSignals() void {
    // Check if SIGINT is ignored when stdin is a TTY
    var old_int: std.c.Sigaction = std.mem.zeroes(std.c.Sigaction);
    if (std.c.sigaction(std.c.SIG.INT, null, &old_int) == 0) {
        if (isTty(0) and old_int.handler.handler == std.c.SIG.IGN) {
            writeStderr("warning: SIGINT is ignored; Ctrl-C may not cancel turns\n");
        }
    }

    var empty_mask: std.c.sigset_t = std.mem.zeroes(std.c.sigset_t);
    _ = std.c.sigemptyset(&empty_mask);

    var sa_int: std.c.Sigaction = .{
        .handler = .{ .handler = onSigInt },
        .mask = empty_mask,
        .flags = 0, // No SA_RESTART so blocking poll/read returns EINTR
    };
    _ = std.c.sigaction(std.c.SIG.INT, &sa_int, null);

    var sa_term: std.c.Sigaction = .{
        .handler = .{ .handler = onSigTerm },
        .mask = empty_mask,
        .flags = 0,
    };
    _ = std.c.sigaction(std.c.SIG.TERM, &sa_term, null);
    _ = std.c.sigaction(std.c.SIG.HUP, &sa_term, null);

    // Ignore SIGPIPE so broken pipes don't crash us
    var sa_pipe: std.c.Sigaction = .{
        .handler = .{ .handler = std.c.SIG.IGN },
        .mask = empty_mask,
        .flags = 0,
    };
    _ = std.c.sigaction(std.c.SIG.PIPE, &sa_pipe, null);
}
