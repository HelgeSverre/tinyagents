// Hand-rolled ANSI TUI: inline scrollback + fixed 4-line footer.
//
// SPEC §"TUI pattern" recipe:
//   1. save cursor
//   2. move to (rows - footer_height, 0)
//   3. for each footer line: clear + write
//   4. restore cursor
//
// We deliberately do NOT use the alternate screen buffer — scrollback is
// the source of truth for the conversation. Step 1 renders a hardcoded
// status; real values are wired in later steps.
//
// Step 3 concurrency: the streaming reader thread and the input thread
// both touch Tui state. We wrap every public method that mutates state
// or emits ANSI in a single process-wide Mutex. The Tui is effectively a
// monitor. This is simpler than a dedicated render thread with a queue
// (actor model) and the contention window is microseconds per call, so
// the perf cost is invisible.

import haxe.io.Eof;
import sys.io.Process;
import sys.thread.Mutex;

class Tui {
    // ---- ANSI primitives ---------------------------------------------------
    public static inline var ESC = "\x1B";
    // DECSC / DECRC — better supported than the SCO SCOSC/SCORC variants.
    public static inline var SAVE_CURSOR    = "\x1B7";
    public static inline var RESTORE_CURSOR = "\x1B8";
    public static inline var CLEAR_LINE     = "\x1B[2K";
    public static inline var HIDE_CURSOR    = "\x1B[?25l";
    public static inline var SHOW_CURSOR    = "\x1B[?25h";
    public static inline var RESET_SCROLL   = "\x1B[r";

    // Footer reserves the bottom 4 rows (3 content + 1 margin per SPEC).
    public static inline var FOOTER_HEIGHT = 4;

    // ---- State -------------------------------------------------------------
    public var rows(default, null):Int;
    public var cols(default, null):Int;
    public var buffer(default, null):String = "";

    // Hardcoded status fields for step 1. Step 2+ will wire real values.
    public var cwd:String;
    public var agent:String  = "coder";
    public var model:String  = "claude-opus-4-5";
    public var tokensUsed:Int   = 0;
    public var tokensBudget:Int = 1000000;
    public var activity:String = "idle";

    var rawModeEntered:Bool = false;

    // Single monitor-style mutex. Any method that writes to stdout or
    // mutates Tui state acquires it. Cheap (uncontended most of the
    // time) and keeps reasoning about thread safety trivial.
    var lock:Mutex;

    // Mid-line streaming state: when a content_block_delta lands we want
    // tokens to flow inline in scrollback, not start a new line each time.
    // We only end the current line at message_stop or when the user sends
    // a new input line.
    var streamingLineOpen:Bool = false;

    public function new() {
        this.cwd = try Sys.getCwd() catch (_:Dynamic) ".";
        var size = queryTermSize();
        this.rows = size.rows;
        this.cols = size.cols;
        this.lock = new Mutex();
    }

    // ---- Lifecycle ---------------------------------------------------------

    // Enter raw mode by shelling out to stty. Portable across macOS + Linux.
    // `-icanon` disables line buffering; `-echo` stops the terminal from
    // echoing typed characters (we render the input buffer ourselves).
    // Also carve out a scroll region from row 1 to just above the footer so
    // scrollback emissions don't stomp the footer when the cursor is at the
    // bottom of the screen.
    public function enterRawMode():Void {
        lock.acquire();
        try {
            Sys.command("stty -icanon -echo < /dev/tty");
            rawModeEntered = true;
            var top = 1;
            var bottom = rows - FOOTER_HEIGHT;
            if (bottom < top) bottom = top;
            Sys.stdout().writeString(ESC + "[" + top + ";" + bottom + "r");
            // Park the cursor at the bottom of the scroll region so the first
            // emitLine writes just above the footer.
            Sys.stdout().writeString(gotoRC(bottom, 1));
            Sys.stdout().flush();
        } catch (e:Dynamic) { lock.release(); throw e; }
        lock.release();
    }

    // Always call this on exit — including via uncaught exception — or the
    // user's terminal is left mute + unbuffered.
    public function restore():Void {
        lock.acquire();
        try {
            // Reset scroll region first so the final newline + cursor move
            // doesn't get clipped.
            Sys.stdout().writeString(RESET_SCROLL);
            Sys.stdout().writeString(gotoRC(rows, 1));
            Sys.stdout().writeString(SHOW_CURSOR);
            Sys.stdout().writeString("\n");
            Sys.stdout().flush();
            if (rawModeEntered) {
                Sys.command("stty sane < /dev/tty");
                rawModeEntered = false;
            }
        } catch (e:Dynamic) { lock.release(); throw e; }
        lock.release();
    }

    // ---- Terminal size -----------------------------------------------------

    // Uses `stty size` which prints "<rows> <cols>". Falls back to 24x80 if
    // stty is unavailable or the output is unparsable. We revisit this with
    // a SIGWINCH handler at step 3; polling-on-redraw is enough for step 1.
    public static function queryTermSize():{rows:Int, cols:Int} {
        try {
            var p = new Process("sh", ["-c", "stty size < /dev/tty"]);
            var line = p.stdout.readLine();
            p.close();
            var parts = StringTools.trim(line).split(" ");
            if (parts.length >= 2) {
                var r = Std.parseInt(parts[0]);
                var c = Std.parseInt(parts[1]);
                if (r != null && c != null && r > 0 && c > 0) {
                    return { rows: r, cols: c };
                }
            }
        } catch (_:Dynamic) {}
        return { rows: 24, cols: 80 };
    }

    public function refreshSize():Void {
        var s = queryTermSize();
        rows = s.rows;
        cols = s.cols;
    }

    // ---- Rendering ---------------------------------------------------------

    // Print the welcome banner into scrollback before drawing the footer.
    public function welcome():Void {
        emitLine("[coder] tinyagent-haxe \u00B7 claude-opus-4-5 \u00B7 step 1 scaffold");
    }

    // Print a finished input line into scrollback (above the footer).
    // Saves the cursor, moves to the last row of the scroll region, writes
    // the line with a newline (scroll region absorbs the scroll so the
    // footer stays put), then restores the cursor.
    public function emitLine(s:String):Void {
        lock.acquire();
        try {
            // If a streaming line was mid-write, close it with a newline
            // before starting a fresh line.
            if (streamingLineOpen) {
                var bot = rows - FOOTER_HEIGHT;
                if (bot < 1) bot = 1;
                Sys.stdout().writeString(SAVE_CURSOR + gotoRC(bot, 1) + "\n" + RESTORE_CURSOR);
                streamingLineOpen = false;
            }
            var bottom = rows - FOOTER_HEIGHT;
            if (bottom < 1) bottom = 1;
            var out = SAVE_CURSOR + gotoRC(bottom, 1) + s + "\n" + RESTORE_CURSOR;
            Sys.stdout().writeString(out);
            Sys.stdout().flush();
        } catch (e:Dynamic) { lock.release(); throw e; }
        lock.release();
    }

    // Step 3: append a streaming token to the current scrollback line.
    // Unlike emitLine, this does NOT write a trailing newline — tokens
    // flow inline until the stream ends (or an emitLine/endStream call
    // closes the line). Multi-line deltas ('\n' inside text) are handled
    // naturally because the scroll region absorbs each embedded newline.
    //
    // Routing: same save-cursor → goto → write → restore recipe as
    // emitLine, so the footer stays pinned.
    public function appendChunk(text:String):Void {
        if (text == null || text.length == 0) return;
        lock.acquire();
        try {
            var bottom = rows - FOOTER_HEIGHT;
            if (bottom < 1) bottom = 1;
            // If this is the first chunk after a fresh user line, park
            // the cursor at the bottom row; otherwise the previous write
            // already left it there. We always save/restore around the
            // write so a concurrent drawFooter() can't pull the cursor
            // into the footer region.
            var out = SAVE_CURSOR + gotoRC(bottom, 1) + text + RESTORE_CURSOR;
            Sys.stdout().writeString(out);
            Sys.stdout().flush();
            streamingLineOpen = true;
        } catch (e:Dynamic) { lock.release(); throw e; }
        lock.release();
    }

    // Step 3: close the current streaming line. Called on message_stop
    // or stream cancel. Idempotent — no-op if no line is open.
    public function endStream():Void {
        lock.acquire();
        try {
            if (streamingLineOpen) {
                var bottom = rows - FOOTER_HEIGHT;
                if (bottom < 1) bottom = 1;
                Sys.stdout().writeString(SAVE_CURSOR + gotoRC(bottom, 1) + "\n" + RESTORE_CURSOR);
                Sys.stdout().flush();
                streamingLineOpen = false;
            }
        } catch (e:Dynamic) { lock.release(); throw e; }
        lock.release();
    }

    // Step 3: atomic setter for the status-line activity field, so the
    // render thread's drawFooter() sees a consistent value.
    public function setActivity(a:String):Void {
        lock.acquire();
        activity = a;
        lock.release();
    }

    // Step 3: bump tokensUsed atomically from the reader thread.
    public function addTokens(n:Int):Void {
        lock.acquire();
        tokensUsed += n;
        lock.release();
    }

    // Redraw the fixed footer: status, input buffer, hint, plus a margin row.
    // Save cursor → move to footer top → clear+write each line → restore.
    public function drawFooter():Void {
        lock.acquire();
        try {
            drawFooterLocked();
        } catch (e:Dynamic) { lock.release(); throw e; }
        lock.release();
    }

    // Caller MUST hold `lock`. Exists so internal methods that already
    // hold the mutex can redraw without re-acquiring (Mutex in sys.thread
    // is non-reentrant on hxcpp — re-acquiring from the same thread
    // deadlocks).
    function drawFooterLocked():Void {
        var top = rows - FOOTER_HEIGHT + 1;
        var buf = new StringBuf();

        buf.add(SAVE_CURSOR);
        buf.add(HIDE_CURSOR);

        // Line 1 — status
        buf.add(gotoRC(top, 1));
        buf.add(CLEAR_LINE);
        buf.add(truncate(statusLine(), cols));

        // Line 2 — input prompt
        buf.add(gotoRC(top + 1, 1));
        buf.add(CLEAR_LINE);
        buf.add("> ");
        buf.add(truncate(buffer, cols - 2));

        // Line 3 — hint
        buf.add(gotoRC(top + 2, 1));
        buf.add(CLEAR_LINE);
        buf.add(truncate("Esc cancel \u00B7 Ctrl-D exit \u00B7 / commands", cols));

        // Line 4 — margin / spacer
        buf.add(gotoRC(top + 3, 1));
        buf.add(CLEAR_LINE);

        buf.add(SHOW_CURSOR);
        buf.add(RESTORE_CURSOR);

        Sys.stdout().writeString(buf.toString());
        Sys.stdout().flush();
    }

    // ---- Helpers -----------------------------------------------------------

    static inline function gotoRC(r:Int, c:Int):String {
        return ESC + "[" + r + ";" + c + "H";
    }

    function statusLine():String {
        // Format: "coder · claude-opus-4-5 · 0/1M · idle"
        var used = formatTokens(tokensUsed);
        var budget = formatTokens(tokensBudget);
        return agent + " \u00B7 " + model + " \u00B7 " + used + "/" + budget + " \u00B7 " + activity;
    }

    static function formatTokens(n:Int):String {
        if (n >= 1000000) {
            var m = n / 1000000;
            return Std.string(m) + "M";
        } else if (n >= 1000) {
            var k = n / 1000;
            return Std.string(k) + "k";
        }
        return Std.string(n);
    }

    // Simple right-truncate with an ellipsis; cheap — doesn't handle wide
    // CJK glyphs. Good enough for step 1's ASCII status line.
    static function truncate(s:String, width:Int):String {
        if (width <= 0) return "";
        if (s.length <= width) return s;
        if (width <= 1) return s.substr(0, width);
        return s.substr(0, width - 1) + "\u2026";
    }

    // ---- Input buffer ops --------------------------------------------------

    public function appendChar(ch:String):Void {
        lock.acquire();
        buffer += ch;
        lock.release();
    }

    public function backspace():Void {
        lock.acquire();
        if (buffer.length > 0) buffer = buffer.substr(0, buffer.length - 1);
        lock.release();
    }

    public function clearBuffer():Void {
        lock.acquire();
        buffer = "";
        lock.release();
    }

    // ---- Key handling ------------------------------------------------------

    // Blocking read of one byte from stdin. Returns -1 on EOF (so the caller
    // can treat it as Ctrl-D / shutdown). Throws are propagated from the Sys
    // layer; everything else bubbles up to Main's try/finally for teardown.
    public static function readByte():Int {
        return try {
            Sys.stdin().readByte();
        } catch (_:Eof) {
            -1;
        }
    }
}
