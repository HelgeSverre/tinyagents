const std = @import("std");
const c = @import("c.zig");
const render = @import("render.zig");

pub const StatusCallback = struct {
    ctx: *anyopaque,
    print_fn: *const fn (*anyopaque) void,
};

pub const ReadResult = union(enum) {
    line: []u8,
    eof,
};

pub fn displayWidth(cp: u21) usize {
    if ((cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x200B and cp <= 0x200F) or
        (cp >= 0xFE00 and cp <= 0xFE0F))
    {
        return 0;
    }
    if ((cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2E80 and cp <= 0x303E) or
        (cp >= 0x3041 and cp <= 0x33FF) or
        (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0x4E00 and cp <= 0x9FFF) or
        (cp >= 0xA000 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE30 and cp <= 0xFE4F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1F64F) or
        (cp >= 0x1F900 and cp <= 0x1F9FF) or
        (cp >= 0x20000 and cp <= 0x3FFFD))
    {
        return 2;
    }
    return 1;
}

fn widthRange(buf: []const u21, a: usize, b: usize) usize {
    var w: usize = 0;
    for (buf[a..b]) |cp| {
        w += displayWidth(cp);
    }
    return w;
}

fn encodeCodepoints(alloc: std.mem.Allocator, cps: []const u21) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var tmp: [4]u8 = undefined;
    for (cps) |cp| {
        const len = std.unicode.utf8Encode(cp, &tmp) catch continue;
        try out.appendSlice(alloc, tmp[0..len]);
    }
    return out.toOwnedSlice(alloc);
}

fn decodeCodepoints(alloc: std.mem.Allocator, s: []const u8, out: *std.ArrayList(u21)) !void {
    out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            i += 1;
            continue;
        };
        try out.append(alloc, cp);
        i += len;
    }
}

pub const Editor = struct {
    alloc: std.mem.Allocator,
    history: std.ArrayList([]u8),
    is_tty: bool,

    pub fn init(alloc: std.mem.Allocator) Editor {
        return .{
            .alloc = alloc,
            .history = .empty,
            .is_tty = c.isTty(0) and c.isTty(1),
        };
    }

    pub fn deinit(self: *Editor) void {
        for (self.history.items) |item| {
            self.alloc.free(item);
        }
        self.history.deinit(self.alloc);
    }

    pub fn addHistory(self: *Editor, line: []const u8) void {
        if (line.len == 0) return;
        if (self.history.items.len > 0) {
            if (std.mem.eql(u8, self.history.items[self.history.items.len - 1], line)) {
                return;
            }
        }
        const copy = self.alloc.dupe(u8, line) catch return;
        self.history.append(self.alloc, copy) catch {
            self.alloc.free(copy);
        };
    }

    pub fn readLine(self: *Editor, status_cb: StatusCallback) !ReadResult {
        if (!self.is_tty) {
            return self.readPlainLine();
        }
        return self.readTtyLine(status_cb);
    }

    fn readPlainLine(self: *Editor) !ReadResult {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.alloc);
        var b: u8 = 0;
        while (true) {
            const n = c.raw.read(0, &b, 1);
            if (n < 0) {
                if (c.getErrno() == c.raw.EINTR) continue;
                if (out.items.len == 0) return .eof;
                break;
            }
            if (n == 0) {
                if (out.items.len == 0) return .eof;
                break;
            }
            if (b == '\n') break;
            if (b == '\r') continue;
            try out.append(self.alloc, b);
        }
        return .{ .line = try out.toOwnedSlice(self.alloc) };
    }

    fn readByteBlocking() ?u8 {
        var b: u8 = 0;
        while (true) {
            const n = c.raw.read(0, &b, 1);
            if (n < 0) {
                if (c.getErrno() == c.raw.EINTR) continue;
                return null;
            }
            if (n == 0) return null;
            return b;
        }
    }

    fn readByteTimeout(timeout_ms: c_int) ?u8 {
        var pfd = c.raw.struct_pollfd{
            .fd = 0,
            .events = c.raw.POLLIN,
            .revents = 0,
        };
        while (true) {
            const rc = c.raw.poll(&pfd, 1, timeout_ms);
            if (rc < 0) {
                if (c.getErrno() == c.raw.EINTR) continue;
                return null;
            }
            if (rc == 0) return null;
            return readByteBlocking();
        }
    }

    fn redraw(self: *Editor, buf: []const u21, pos: usize) void {
        const cols = c.termCols();
        const P: usize = 2;

        var start: usize = 0;
        while (start < pos and P + widthRange(buf, start, pos) >= cols) : (start += 1) {}
        var end: usize = buf.len;
        while (end > start and P + widthRange(buf, start, end) > cols) : (end -= 1) {}

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.alloc);

        out.append(self.alloc, '\r') catch return;
        if (render.useColor()) {
            out.appendSlice(self.alloc, "\x1b[1m> \x1b[0m") catch return;
        } else {
            out.appendSlice(self.alloc, "> ") catch return;
        }
        var tmp: [4]u8 = undefined;
        for (buf[start..end]) |cp| {
            const len = std.unicode.utf8Encode(cp, &tmp) catch continue;
            out.appendSlice(self.alloc, tmp[0..len]) catch return;
        }
        out.appendSlice(self.alloc, "\x1b[0K") catch return;

        const cursor_col = P + widthRange(buf, start, pos);
        var cbuf: [32]u8 = undefined;
        const move = if (cursor_col == 0)
            "\r"
        else
            (std.fmt.bufPrint(&cbuf, "\r\x1b[{d}C", .{cursor_col}) catch "\r");
        out.appendSlice(self.alloc, move) catch return;

        c.writeStdout(out.items);
    }

    fn redrawFull(self: *Editor, buf: []const u21, suffix: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.alloc);

        out.append(self.alloc, '\r') catch return;
        if (render.useColor()) {
            out.appendSlice(self.alloc, "\x1b[1m> \x1b[0m") catch return;
        } else {
            out.appendSlice(self.alloc, "> ") catch return;
        }
        var tmp: [4]u8 = undefined;
        for (buf) |cp| {
            const len = std.unicode.utf8Encode(cp, &tmp) catch continue;
            out.appendSlice(self.alloc, tmp[0..len]) catch return;
        }
        out.appendSlice(self.alloc, "\x1b[0K") catch return;
        out.appendSlice(self.alloc, suffix) catch return;
        out.appendSlice(self.alloc, "\r\n") catch return;
        c.writeStdout(out.items);
    }

    fn readTtyLine(self: *Editor, status_cb: StatusCallback) !ReadResult {
        var buf: std.ArrayList(u21) = .empty;
        defer buf.deinit(self.alloc);
        var draft: std.ArrayList(u21) = .empty;
        defer draft.deinit(self.alloc);

        var pos: usize = 0;
        var hist_idx: ?usize = null;

        self.redraw(buf.items, pos);

        while (true) {
            const b = readByteBlocking() orelse {
                c.writeStdout("\r\n");
                return .eof;
            };

            switch (b) {
                0x0D, 0x0A => { // Enter
                    self.redrawFull(buf.items, "");
                    const encoded = try encodeCodepoints(self.alloc, buf.items);
                    return .{ .line = encoded };
                },
                0x03 => { // Ctrl-C
                    self.redrawFull(buf.items, "^C");
                    buf.clearRetainingCapacity();
                    pos = 0;
                    hist_idx = null;
                    self.redraw(buf.items, pos);
                },
                0x04 => { // Ctrl-D
                    if (buf.items.len == 0) {
                        c.writeStdout("\r\n");
                        return .eof;
                    }
                    if (pos < buf.items.len) {
                        _ = buf.orderedRemove(pos);
                    }
                    self.redraw(buf.items, pos);
                },
                0x7F, 0x08 => { // Backspace / Ctrl-H
                    if (pos > 0) {
                        pos -= 1;
                        _ = buf.orderedRemove(pos);
                        self.redraw(buf.items, pos);
                    }
                },
                0x01 => { // Ctrl-A (Home)
                    pos = 0;
                    self.redraw(buf.items, pos);
                },
                0x05 => { // Ctrl-E (End)
                    pos = buf.items.len;
                    self.redraw(buf.items, pos);
                },
                0x02 => { // Ctrl-B (Left)
                    if (pos > 0) {
                        pos -= 1;
                        self.redraw(buf.items, pos);
                    }
                },
                0x06 => { // Ctrl-F (Right)
                    if (pos < buf.items.len) {
                        pos += 1;
                        self.redraw(buf.items, pos);
                    }
                },
                0x15 => { // Ctrl-U (kill to start)
                    if (pos > 0) {
                        const rest_len = buf.items.len - pos;
                        std.mem.copyForwards(u21, buf.items[0..rest_len], buf.items[pos..]);
                        buf.items.len = rest_len;
                        pos = 0;
                        self.redraw(buf.items, pos);
                    }
                },
                0x0B => { // Ctrl-K (kill to end)
                    if (pos < buf.items.len) {
                        buf.items.len = pos;
                        self.redraw(buf.items, pos);
                    }
                },
                0x17 => { // Ctrl-W (delete word before cursor)
                    if (pos > 0) {
                        var new_pos = pos;
                        while (new_pos > 0 and buf.items[new_pos - 1] == ' ') : (new_pos -= 1) {}
                        while (new_pos > 0 and buf.items[new_pos - 1] != ' ') : (new_pos -= 1) {}
                        const del_count = pos - new_pos;
                        if (del_count > 0) {
                            const tail = buf.items.len - pos;
                            std.mem.copyForwards(u21, buf.items[new_pos .. new_pos + tail], buf.items[pos..]);
                            buf.items.len -= del_count;
                            pos = new_pos;
                            self.redraw(buf.items, pos);
                        }
                    }
                },
                0x10 => { // Ctrl-P (Up)
                    self.historyPrev(&buf, &draft, &pos, &hist_idx);
                    self.redraw(buf.items, pos);
                },
                0x0E => { // Ctrl-N (Down)
                    self.historyNext(&buf, &draft, &pos, &hist_idx);
                    self.redraw(buf.items, pos);
                },
                0x0C => { // Ctrl-L
                    c.writeStdout("\x1b[H\x1b[2J");
                    status_cb.print_fn(status_cb.ctx);
                    self.redraw(buf.items, pos);
                },
                0x09 => { // Tab: ignored
                },
                0x1B => { // ESC
                    self.handleEscape(&buf, &draft, &pos, &hist_idx);
                    self.redraw(buf.items, pos);
                },
                else => {
                    if (b < 0x20) {
                        // Other control byte: ignored
                        continue;
                    }
                    // Decode UTF-8
                    const seq_len = std.unicode.utf8ByteSequenceLength(b) catch continue;
                    var utf8_buf: [4]u8 = undefined;
                    utf8_buf[0] = b;
                    var ok = true;
                    for (1..seq_len) |k| {
                        if (readByteBlocking()) |nb| {
                            utf8_buf[k] = nb;
                        } else {
                            ok = false;
                            break;
                        }
                    }
                    if (!ok) continue;
                    const cp = std.unicode.utf8Decode(utf8_buf[0..seq_len]) catch continue;
                    if (cp >= 0x20 and cp != 0x7F) {
                        try buf.insert(self.alloc, pos, cp);
                        pos += 1;
                        self.redraw(buf.items, pos);
                    }
                },
            }
        }
    }

    fn historyPrev(self: *Editor, buf: *std.ArrayList(u21), draft: *std.ArrayList(u21), pos: *usize, hist_idx: *?usize) void {
        if (self.history.items.len == 0) return;
        if (hist_idx.* == null) {
            draft.clearRetainingCapacity();
            draft.appendSlice(self.alloc, buf.items) catch return;
            hist_idx.* = self.history.items.len - 1;
        } else if (hist_idx.*.? > 0) {
            hist_idx.* = hist_idx.*.? - 1;
        } else {
            return;
        }
        decodeCodepoints(self.alloc, self.history.items[hist_idx.*.?], buf) catch return;
        pos.* = buf.items.len;
    }

    fn historyNext(self: *Editor, buf: *std.ArrayList(u21), draft: *std.ArrayList(u21), pos: *usize, hist_idx: *?usize) void {
        const idx = hist_idx.* orelse return;
        if (idx + 1 < self.history.items.len) {
            hist_idx.* = idx + 1;
            decodeCodepoints(self.alloc, self.history.items[hist_idx.*.?], buf) catch return;
            pos.* = buf.items.len;
        } else {
            hist_idx.* = null;
            buf.clearRetainingCapacity();
            buf.appendSlice(self.alloc, draft.items) catch return;
            pos.* = buf.items.len;
        }
    }

    fn moveWordLeft(buf: []const u21, pos: *usize) void {
        var p = pos.*;
        while (p > 0 and buf[p - 1] == ' ') : (p -= 1) {}
        while (p > 0 and buf[p - 1] != ' ') : (p -= 1) {}
        pos.* = p;
    }

    fn moveWordRight(buf: []const u21, pos: *usize) void {
        var p = pos.*;
        while (p < buf.len and buf[p] == ' ') : (p += 1) {}
        while (p < buf.len and buf[p] != ' ') : (p += 1) {}
        pos.* = p;
    }

    fn handleEscape(self: *Editor, buf: *std.ArrayList(u21), draft: *std.ArrayList(u21), pos: *usize, hist_idx: *?usize) void {
        const next = readByteTimeout(50) orelse return; // Lone ESC ignored
        switch (next) {
            '[' => {
                // CSI sequence: read until 0x40..0x7E
                var seq: [64]u8 = undefined;
                var n: usize = 0;
                while (true) {
                    const ch = readByteTimeout(50) orelse break;
                    if (n < seq.len) {
                        seq[n] = ch;
                        n += 1;
                    }
                    if (ch >= 0x40 and ch <= 0x7E) break;
                }
                const s = seq[0..n];
                if (std.mem.eql(u8, s, "D")) {
                    if (pos.* > 0) pos.* -= 1;
                } else if (std.mem.eql(u8, s, "C")) {
                    if (pos.* < buf.items.len) pos.* += 1;
                } else if (std.mem.eql(u8, s, "A")) {
                    self.historyPrev(buf, draft, pos, hist_idx);
                } else if (std.mem.eql(u8, s, "B")) {
                    self.historyNext(buf, draft, pos, hist_idx);
                } else if (std.mem.eql(u8, s, "H") or std.mem.eql(u8, s, "1~") or std.mem.eql(u8, s, "7~")) {
                    pos.* = 0;
                } else if (std.mem.eql(u8, s, "F") or std.mem.eql(u8, s, "4~") or std.mem.eql(u8, s, "8~")) {
                    pos.* = buf.items.len;
                } else if (std.mem.eql(u8, s, "3~")) {
                    if (pos.* < buf.items.len) {
                        _ = buf.orderedRemove(pos.*);
                    }
                } else if (std.mem.eql(u8, s, "1;5D")) {
                    moveWordLeft(buf.items, pos);
                } else if (std.mem.eql(u8, s, "1;5C")) {
                    moveWordRight(buf.items, pos);
                } else if (std.mem.eql(u8, s, "200~")) {
                    self.handleBracketedPaste(buf, pos);
                }
                // Any other CSI sequence is ignored
            },
            'O' => {
                // SS3 sequence
                const ch = readByteTimeout(50) orelse return;
                switch (ch) {
                    'D' => if (pos.* > 0) {
                        pos.* -= 1;
                    },
                    'C' => if (pos.* < buf.items.len) {
                        pos.* += 1;
                    },
                    'A' => self.historyPrev(buf, draft, pos, hist_idx),
                    'B' => self.historyNext(buf, draft, pos, hist_idx),
                    'H' => pos.* = 0,
                    'F' => pos.* = buf.items.len,
                    else => {},
                }
            },
            'b' => moveWordLeft(buf.items, pos),
            'f' => moveWordRight(buf.items, pos),
            ']' => {
                // OSC sequence: consume until BEL or ESC \
                var prev: u8 = 0;
                while (true) {
                    const ch = readByteTimeout(50) orelse break;
                    if (ch == 0x07) break;
                    if (prev == 0x1B and ch == '\\') break;
                    prev = ch;
                }
            },
            else => {},
        }
    }

    fn handleBracketedPaste(self: *Editor, buf: *std.ArrayList(u21), pos: *usize) void {
        // Read bytes until \x1b[201~
        const end_marker = "\x1b[201~";
        var raw_paste: std.ArrayList(u8) = .empty;
        defer raw_paste.deinit(self.alloc);

        while (true) {
            const b = readByteBlocking() orelse break;
            raw_paste.append(self.alloc, b) catch break;
            if (raw_paste.items.len >= end_marker.len and
                std.mem.endsWith(u8, raw_paste.items, end_marker))
            {
                raw_paste.items.len -= end_marker.len;
                break;
            }
        }

        // Decode UTF-8 and insert; CR, LF, Tab -> single space; other controls dropped
        const data = raw_paste.items;
        var i: usize = 0;
        while (i < data.len) {
            const b = data[i];
            if (b == '\r' or b == '\n' or b == '\t') {
                buf.insert(self.alloc, pos.*, ' ') catch break;
                pos.* += 1;
                i += 1;
                continue;
            }
            if (b < 0x20 or b == 0x7F) {
                i += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(b) catch {
                i += 1;
                continue;
            };
            if (i + len > data.len) break;
            const cp = std.unicode.utf8Decode(data[i .. i + len]) catch {
                i += 1;
                continue;
            };
            if (cp >= 0x20 and cp != 0x7F) {
                buf.insert(self.alloc, pos.*, cp) catch break;
                pos.* += 1;
            }
            i += len;
        }
    }
};
