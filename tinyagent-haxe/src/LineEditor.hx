// The prompt line editor (SPEC §Terminal interaction → Prompt line editor).
//
// Active only when stdin and stdout are both terminals. It owns one row:
// raw mode while the user types, one redraw per key (carriage return,
// prompt, the visible slice, ESC[0K, cursor), horizontal scrolling instead
// of wrapping. The terminal is put back in cooked mode before `read`
// returns, so the turn runs with ordinary line discipline and SIGINT.
//
// Input is decoded in two steps: `KeyReader` turns bytes (UTF-8, escape
// sequences, bracketed paste) into `EditKey` values, and `LineEditor.apply`
// pattern-matches those against the buffer.
//
// Class names checked against the case-insensitive header trap (SPEC →
// Platform notes): no SDK header is called lineeditor.h, editkey.h or
// keyreader.h.

enum EditKey {
    Insert(text:Array<Int>);  // typed codepoint or pasted text
    DeleteBack;
    DeleteForward;
    EndOfInput;               // Ctrl-D: exit on an empty line, else delete forward
    Left;
    Right;
    WordLeft;
    WordRight;
    Home;
    End;
    KillToStart;
    KillToEnd;
    KillWordBack;
    HistoryPrev;
    HistoryNext;
    ClearScreen;
    Discard;                  // Ctrl-C
    Submit;
    Ignore;
    Hangup;                   // stdin closed
}

enum EditResult {
    Line(text:String);
    Eof;
}

class LineEditor {
    static inline var PROMPT = "> ";
    static inline var PROMPT_WIDTH = 2;
    static inline var SPACE = 0x20;

    final history:Array<Array<Int>> = [];
    final paint:(code:String, s:String) -> String;
    final statusLine:() -> String;

    var buf:Array<Int> = [];
    var pos = 0;

    public function new(paint:(code:String, s:String) -> String, statusLine:() -> String) {
        this.paint = paint;
        this.statusLine = statusLine;
    }

    public static function available():Bool
        return Posix.isTty(0) && Posix.isTty(1) && Posix.saveTerminal();

    // Reads one line. The terminal is raw only inside this call.
    public function read():EditResult {
        buf = [];
        pos = 0;
        var histIndex = history.length;
        var draft:Array<Int> = [];
        Posix.rawTerminal();
        write("\x1b[?2004h");
        redraw();
        var result:Null<EditResult> = null;
        while (result == null) {
            switch (KeyReader.next()) {
                case Insert(text):
                    buf = buf.slice(0, pos).concat(text).concat(buf.slice(pos));
                    pos += text.length;
                case DeleteBack:
                    if (pos > 0) buf.splice(--pos, 1);
                case DeleteForward:
                    if (pos < buf.length) buf.splice(pos, 1);
                case EndOfInput if (buf.length == 0):
                    write("\r\n");
                    result = Eof;
                case EndOfInput:
                    if (pos < buf.length) buf.splice(pos, 1);
                case Hangup:
                    write("\r\n");
                    result = Eof;
                case Left:
                    if (pos > 0) pos--;
                case Right:
                    if (pos < buf.length) pos++;
                case WordLeft:
                    pos = wordStartBefore(pos);
                case WordRight:
                    while (pos < buf.length && buf[pos] == SPACE) pos++;
                    while (pos < buf.length && buf[pos] != SPACE) pos++;
                case Home:
                    pos = 0;
                case End:
                    pos = buf.length;
                case KillToStart:
                    buf = buf.slice(pos);
                    pos = 0;
                case KillToEnd:
                    buf = buf.slice(0, pos);
                case KillWordBack:
                    var from = wordStartBefore(pos);
                    buf.splice(from, pos - from);
                    pos = from;
                case HistoryPrev if (histIndex > 0):
                    if (histIndex == history.length) draft = buf.copy();
                    histIndex--;
                    buf = history[histIndex].copy();
                    pos = buf.length;
                case HistoryNext if (histIndex < history.length):
                    histIndex++;
                    buf = histIndex == history.length ? draft : history[histIndex].copy();
                    pos = buf.length;
                case HistoryPrev | HistoryNext | Ignore:
                case ClearScreen:
                    write("\x1b[H\x1b[2J" + paint("90", statusLine()) + "\r\n");
                case Discard:
                    write("\r" + paint("1", PROMPT) + text(buf) + "\x1b[0K^C\r\n");
                    buf = [];
                    pos = 0;
                    histIndex = history.length;
                case Submit:
                    write("\r" + paint("1", PROMPT) + text(buf) + "\x1b[0K\r\n");
                    remember(buf);
                    result = Line(text(buf));
            }
            if (result == null) redraw();
        }
        write("\x1b[?2004l");
        Posix.turnTerminal();
        return result;
    }

    // Back over spaces, then over the word before them.
    function wordStartBefore(i:Int):Int {
        while (i > 0 && buf[i - 1] == SPACE) i--;
        while (i > 0 && buf[i - 1] != SPACE) i--;
        return i;
    }

    // Every submitted non-blank line, minus repeats of the previous entry.
    function remember(line:Array<Int>):Void {
        if (StringTools.trim(text(line)) == "") return;
        var last = history.length > 0 ? history[history.length - 1] : null;
        if (last != null && text(last) == text(line)) return;
        history.push(line.copy());
    }

    // SPEC horizontal-scroll algorithm.
    function redraw():Void {
        var cols = Posix.terminalColumns();
        var start = 0;
        while (PROMPT_WIDTH + width(start, pos) >= cols && start < pos) start++;
        var end = buf.length;
        while (PROMPT_WIDTH + width(start, end) > cols && end > pos) end--;
        var col = PROMPT_WIDTH + width(start, pos);
        write("\r" + paint("1", PROMPT) + text(buf.slice(start, end)) + "\x1b[0K\r" + (col > 0 ? "\x1b[" + col + "C" : ""));
    }

    function width(from:Int, to:Int):Int {
        var w = 0;
        for (i in from...to) w += DisplayWidth.of(buf[i]);
        return w;
    }

    static function text(cps:Array<Int>):String {
        var b = new StringBuf();
        for (c in cps) b.addChar(c);
        return b.toString();
    }

    static function write(s:String):Void {
        Sys.stdout().writeString(s);
        Sys.stdout().flush();
    }
}

// SPEC §Prompt line editor → Display width.
class DisplayWidth {
    static final WIDE = [
        [0x1100, 0x115F], [0x2E80, 0x303E], [0x3041, 0x33FF], [0x3400, 0x4DBF],
        [0x4E00, 0x9FFF], [0xA000, 0xA4CF], [0xAC00, 0xD7A3], [0xF900, 0xFAFF],
        [0xFE30, 0xFE4F], [0xFF00, 0xFF60], [0xFFE0, 0xFFE6], [0x1F300, 0x1F64F],
        [0x1F900, 0x1F9FF], [0x20000, 0x3FFFD]
    ];
    static final ZERO = [[0x0300, 0x036F], [0x200B, 0x200F], [0xFE00, 0xFE0F]];

    public static function of(cp:Int):Int {
        for (r in ZERO) if (cp >= r[0] && cp <= r[1]) return 0;
        for (r in WIDE) if (cp >= r[0] && cp <= r[1]) return 2;
        return 1;
    }
}

// Bytes from stdin → one `EditKey`. Unlisted control bytes and escape
// sequences are consumed whole and become `Ignore`.
class KeyReader {
    static inline var ESC = 0x1b;
    static inline var LONE_ESC_MS = 50;

    public static function next():EditKey {
        var b = Posix.readByte(-1);
        return switch (b) {
            case -1 | -2: Hangup;
            case ESC: escape();
            case 0x7F | 0x08: DeleteBack;
            case 0x04: EndOfInput;
            case 0x02: Left;
            case 0x06: Right;
            case 0x01: Home;
            case 0x05: End;
            case 0x15: KillToStart;
            case 0x0B: KillToEnd;
            case 0x17: KillWordBack;
            case 0x10: HistoryPrev;
            case 0x0E: HistoryNext;
            case 0x0C: ClearScreen;
            case 0x03: Discard;
            case 0x0D | 0x0A: Submit;
            case c if (c < 0x20): Ignore; // Tab and the rest
            case c:
                var cp = utf8(c);
                cp != null && cp >= 0x20 && cp != 0x7F ? Insert([cp]) : Ignore;
        }
    }

    // After ESC: CSI (`ESC[` params final), SS3 (`ESCO` x), Alt-b/f, or a
    // lone ESC when nothing follows within 50 ms.
    static function escape():EditKey {
        var b = Posix.readByte(LONE_ESC_MS);
        return switch (b) {
            case -2 | -1: Ignore;
            case "[".code:
                var seq = csi();
                switch (seq) {
                    case "D": Left;
                    case "C": Right;
                    case "1;5D": WordLeft;
                    case "1;5C": WordRight;
                    case "H" | "1~" | "7~": Home;
                    case "F" | "4~" | "8~": End;
                    case "A": HistoryPrev;
                    case "B": HistoryNext;
                    case "3~": DeleteForward;
                    case "200~": paste();
                    default: Ignore;
                }
            case "O".code:
                switch (Posix.readByte(-1)) {
                    case "D".code: Left;
                    case "C".code: Right;
                    case "H".code: Home;
                    case "F".code: End;
                    case "A".code: HistoryPrev;
                    case "B".code: HistoryNext;
                    default: Ignore;
                }
            case "b".code: WordLeft;
            case "f".code: WordRight;
            default: Ignore;
        }
    }

    // Parameter and intermediate bytes up to and including the final byte
    // (0x40–0x7E), as a string such as "1;5D".
    static function csi():String {
        var s = new StringBuf();
        while (true) {
            var b = Posix.readByte(-1);
            if (b < 0) return "";
            s.addChar(b);
            if (b >= 0x40 && b <= 0x7E) return s.toString();
        }
    }

    // Bracketed paste up to ESC[201~: CR, LF and Tab become a space each,
    // other control characters are dropped.
    static function paste():EditKey {
        var bytes = new haxe.io.BytesBuffer();
        final end = [ESC, "[".code, "2".code, "0".code, "1".code, "~".code];
        var pending:Array<Int> = [];
        while (true) {
            var b = Posix.readByte(-1);
            if (b < 0) break;
            pending.push(b);
            if (pending[pending.length - 1] != end[pending.length - 1]) {
                var restart = b == ESC;
                if (restart) pending.pop();
                for (p in pending) bytes.addByte(p);
                pending = restart ? [ESC] : [];
            } else if (pending.length == end.length) {
                break;
            }
        }
        var out:Array<Int> = [];
        var s = bytes.getBytes().toString();
        for (cp in new haxe.iterators.StringIteratorUnicode(s)) {
            if (cp == 0x0D || cp == 0x0A || cp == 0x09) out.push(0x20);
            else if (cp >= 0x20 && cp != 0x7F) out.push(cp);
        }
        return out.length > 0 ? Insert(out) : Ignore;
    }

    // A UTF-8 lead byte plus its continuation bytes (waiting for them);
    // null for an invalid sequence.
    static function utf8(lead:Int):Null<Int> {
        var extra:Int;
        var cp:Int;
        if (lead < 0x80) return lead;
        else if (lead & 0xE0 == 0xC0) { extra = 1; cp = lead & 0x1F; }
        else if (lead & 0xF0 == 0xE0) { extra = 2; cp = lead & 0x0F; }
        else if (lead & 0xF8 == 0xF0) { extra = 3; cp = lead & 0x07; }
        else return null;
        for (_ in 0...extra) {
            var b = Posix.readByte(-1);
            if (b < 0 || b & 0xC0 != 0x80) return null;
            cp = (cp << 6) | (b & 0x3F);
        }
        return cp;
    }
}
