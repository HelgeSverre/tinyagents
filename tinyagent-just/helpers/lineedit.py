#!/usr/bin/env python3
"""Raw-mode UTF-8 one-line prompt editor helper for tinyagent-just (Axiom-4 deviation)."""
import fcntl
import json
import os
import select
import signal
import struct
import sys
import termios


def rune_width(ch: str) -> int:
    u = ord(ch)
    if (0x0300 <= u <= 0x036F) or (0x200B <= u <= 0x200F) or (0xFE00 <= u <= 0xFE0F):
        return 0
    if (
        (0x1100 <= u <= 0x115F)
        or (0x2E80 <= u <= 0x303E)
        or (0x3041 <= u <= 0x33FF)
        or (0x3400 <= u <= 0x4DBF)
        or (0x4E00 <= u <= 0x9FFF)
        or (0xA000 <= u <= 0xA4CF)
        or (0xAC00 <= u <= 0xD7A3)
        or (0xF900 <= u <= 0xFAFF)
        or (0xFE30 <= u <= 0xFE4F)
        or (0xFF00 <= u <= 0xFF60)
        or (0xFFE0 <= u <= 0xFFE6)
        or (0x1F300 <= u <= 0x1F64F)
        or (0x1F900 <= u <= 0x1F9FF)
        or (0x20000 <= u <= 0x3FFFD)
    ):
        return 2
    return 1


def slice_width(buf: list[str], a: int, b: int) -> int:
    return sum(rune_width(c) for c in buf[a:b])


def get_cols() -> int:
    try:
        packed = fcntl.ioctl(1, termios.TIOCGWINSZ, b"\x00" * 8)
        rows, cols, _, _ = struct.unpack("HHHH", packed)
        return cols if cols > 0 else 80
    except OSError:
        return 80


def write_out(s: str) -> None:
    data = s.encode("utf-8", errors="replace")
    off = 0
    while off < len(data):
        try:
            n = os.write(1, data[off:])
            if n <= 0:
                return
            off += n
        except InterruptedError:
            continue
        except OSError:
            return


def read_byte(timeout_ms: int | None = None) -> int | None:
    while True:
        if timeout_ms is not None:
            try:
                r, _, _ = select.select([0], [], [], timeout_ms / 1000.0)
            except InterruptedError:
                continue
            if not r:
                return None
        try:
            b = os.read(0, 1)
        except InterruptedError:
            continue
        except OSError:
            return -1
        if not b:
            return -1
        return b[0]


def main() -> int:
    status_line = sys.argv[1]
    hist_path = sys.argv[2]
    out_path = sys.argv[3]
    use_color = os.isatty(1) and not os.environ.get("NO_COLOR", "")

    history: list[str] = []
    if os.path.exists(hist_path):
        try:
            history = json.loads(open(hist_path, encoding="utf-8").read())
        except Exception:
            history = []

    saved = termios.tcgetattr(0)
    paste_on = False

    def restore() -> None:
        nonlocal paste_on
        if paste_on:
            write_out("\x1b[?2004l")
            paste_on = False
        try:
            termios.tcsetattr(0, termios.TCSANOW, saved)
        except termios.error:
            pass

    def on_term(signum, _frame):
        restore()
        os._exit(128 + signum)

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGHUP, on_term)

    raw = termios.tcgetattr(0)
    raw[0] &= ~(termios.IXON | termios.ICRNL | termios.BRKINT)
    raw[1] |= termios.OPOST
    raw[3] &= ~(termios.ICANON | termios.ECHO | termios.ISIG | termios.IEXTEN)
    raw[6][termios.VMIN] = 1
    raw[6][termios.VTIME] = 0
    termios.tcsetattr(0, termios.TCSANOW, raw)
    write_out("\x1b[?2004h")
    paste_on = True

    prompt = "\x1b[1m>\x1b[0m " if use_color else "> "
    buf: list[str] = []
    pos = 0
    hist_idx = len(history)
    draft = ""

    def redraw() -> None:
        cols = get_cols()
        p = 2
        start = 0
        while start < pos and p + slice_width(buf, start, pos) >= cols:
            start += 1
        end = len(buf)
        while end > start and p + slice_width(buf, start, end) > cols:
            end -= 1
        col = p + slice_width(buf, start, pos)
        out = "\r" + prompt + "".join(buf[start:end]) + "\x1b[0K\r"
        if col > 0:
            out += f"\x1b[{col}C"
        write_out(out)

    def redraw_full(suffix: str = "") -> None:
        write_out("\r" + prompt + "".join(buf) + "\x1b[0K" + suffix + "\r\n")

    def read_utf8(first: int) -> str | None:
        if first < 0x80:
            return chr(first)
        if 0xC0 <= first < 0xE0:
            need = 2
        elif 0xE0 <= first < 0xF0:
            need = 3
        elif 0xF0 <= first < 0xF8:
            need = 4
        else:
            return None
        seq = bytearray([first])
        for _ in range(need - 1):
            nb = read_byte()
            if nb is None or nb < 0:
                return None
            seq.append(nb)
        try:
            return seq.decode("utf-8")
        except UnicodeDecodeError:
            return None

    def read_paste() -> None:
        nonlocal pos
        end_seq = b"\x1b[201~"
        matched = 0
        pending = bytearray()
        utf_buf = bytearray()
        utf_need = 0

        def flush_b(b: int) -> None:
            nonlocal pos, utf_need
            if utf_need > 0:
                utf_buf.append(b)
                if len(utf_buf) == utf_need:
                    try:
                        ch = utf_buf.decode("utf-8")
                        if ch and ord(ch) >= 0x20 and ord(ch) != 0x7F:
                            buf.insert(pos, ch)
                            pos += 1
                    except UnicodeDecodeError:
                        pass
                    utf_buf.clear()
                    utf_need = 0
                return
            if b in (13, 10, 9):
                buf.insert(pos, " ")
                pos += 1
            elif 0x20 <= b < 0x7F:
                buf.insert(pos, chr(b))
                pos += 1
            elif 0xC0 <= b < 0xF8:
                utf_buf.clear()
                utf_buf.append(b)
                utf_need = 2 if b < 0xE0 else (3 if b < 0xF0 else 4)

        while True:
            b = read_byte()
            if b is None or b < 0:
                return
            if b == end_seq[matched]:
                pending.append(b)
                matched += 1
                if matched == len(end_seq):
                    return
            else:
                if matched > 0:
                    for pb in pending:
                        flush_b(pb)
                    pending.clear()
                    matched = 0
                if b == end_seq[0]:
                    pending.append(b)
                    matched = 1
                else:
                    flush_b(b)

    try:
        redraw()
        while True:
            b = read_byte()
            if b is None or b < 0:
                restore()
                return 10
            if b in (13, 10):
                redraw_full()
                line = "".join(buf)
                with open(out_path, "w", encoding="utf-8") as f:
                    f.write(line)
                restore()
                return 0
            elif b == 3:  # Ctrl-C
                redraw_full("^C")
                buf.clear()
                pos = 0
                hist_idx = len(history)
                draft = ""
                redraw()
            elif b == 4:  # Ctrl-D
                if not buf:
                    write_out("\r\n")
                    restore()
                    return 10
                if pos < len(buf):
                    buf.pop(pos)
                    redraw()
            elif b in (127, 8):
                if pos > 0:
                    pos -= 1
                    buf.pop(pos)
                    redraw()
            elif b == 1:
                pos = 0; redraw()
            elif b == 5:
                pos = len(buf); redraw()
            elif b == 2:
                if pos > 0: pos -= 1; redraw()
            elif b == 6:
                if pos < len(buf): pos += 1; redraw()
            elif b == 21:
                if pos > 0: del buf[:pos]; pos = 0; redraw()
            elif b == 11:
                if pos < len(buf): del buf[pos:]; redraw()
            elif b == 23:
                if pos > 0:
                    np = pos
                    while np > 0 and buf[np - 1] == " ": np -= 1
                    while np > 0 and buf[np - 1] != " ": np -= 1
                    del buf[np:pos]; pos = np; redraw()
            elif b == 16:
                if hist_idx > 0:
                    if hist_idx == len(history): draft = "".join(buf)
                    hist_idx -= 1; buf = list(history[hist_idx]); pos = len(buf); redraw()
            elif b == 14:
                if hist_idx < len(history):
                    hist_idx += 1
                    buf = list(draft if hist_idx == len(history) else history[hist_idx])
                    pos = len(buf); redraw()
            elif b == 12:
                write_out("\x1b[H\x1b[2J")
                if use_color:
                    write_out(f"\x1b[90m{status_line}\x1b[0m\r\n")
                else:
                    write_out(f"{status_line}\r\n")
                redraw()
            elif b == 9:
                pass
            elif b == 27:
                nb = read_byte(50)
                if nb is None or nb < 0:
                    continue
                if nb == ord("["):
                    seq = bytearray()
                    while True:
                        cb = read_byte(50)
                        if cb is None or cb < 0:
                            break
                        seq.append(cb)
                        if 0x40 <= cb <= 0x7E:
                            break
                    cs = seq.decode("latin-1")
                    if cs == "D":
                        if pos > 0: pos -= 1; redraw()
                    elif cs == "C":
                        if pos < len(buf): pos += 1; redraw()
                    elif cs == "A":
                        if hist_idx > 0:
                            if hist_idx == len(history): draft = "".join(buf)
                            hist_idx -= 1; buf = list(history[hist_idx]); pos = len(buf); redraw()
                    elif cs == "B":
                        if hist_idx < len(history):
                            hist_idx += 1
                            buf = list(draft if hist_idx == len(history) else history[hist_idx])
                            pos = len(buf); redraw()
                    elif cs in ("H", "1~", "7~"):
                        pos = 0; redraw()
                    elif cs in ("F", "4~", "8~"):
                        pos = len(buf); redraw()
                    elif cs == "3~":
                        if pos < len(buf): buf.pop(pos); redraw()
                    elif cs == "1;5D":
                        while pos > 0 and buf[pos - 1] == " ": pos -= 1
                        while pos > 0 and buf[pos - 1] != " ": pos -= 1
                        redraw()
                    elif cs == "1;5C":
                        while pos < len(buf) and buf[pos] == " ": pos += 1
                        while pos < len(buf) and buf[pos] != " ": pos += 1
                        redraw()
                    elif cs == "200~":
                        read_paste(); redraw()
                elif nb == ord("O"):
                    cb = read_byte(50)
                    if cb == ord("D") and pos > 0: pos -= 1; redraw()
                    elif cb == ord("C") and pos < len(buf): pos += 1; redraw()
                    elif cb == ord("A") and hist_idx > 0:
                        if hist_idx == len(history): draft = "".join(buf)
                        hist_idx -= 1; buf = list(history[hist_idx]); pos = len(buf); redraw()
                    elif cb == ord("B") and hist_idx < len(history):
                        hist_idx += 1
                        buf = list(draft if hist_idx == len(history) else history[hist_idx])
                        pos = len(buf); redraw()
                    elif cb == ord("H"): pos = 0; redraw()
                    elif cb == ord("F"): pos = len(buf); redraw()
                elif nb == ord("b"):
                    while pos > 0 and buf[pos - 1] == " ": pos -= 1
                    while pos > 0 and buf[pos - 1] != " ": pos -= 1
                    redraw()
                elif nb == ord("f"):
                    while pos < len(buf) and buf[pos] == " ": pos += 1
                    while pos < len(buf) and buf[pos] != " ": pos += 1
                    redraw()
            elif b >= 0x20:
                ch = read_utf8(b)
                if ch and ord(ch) >= 0x20 and ord(ch) != 0x7F:
                    buf.insert(pos, ch)
                    pos += 1
                    redraw()
    finally:
        restore()


if __name__ == "__main__":
    sys.exit(main())
