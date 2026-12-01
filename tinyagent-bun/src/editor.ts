// The prompt line editor (SPECIFICATION.md → Prompt line editor).
//
// The only raw-mode code in the program. Bun has no termios API, so the
// terminal state is saved with `stty -g` and every mode change is an explicit
// `stty` invocation. `readLine` enters raw mode, owns exactly one row while
// the user types, and hands the terminal back in cooked mode before it
// returns — so a turn always runs cooked and SIGINT works there as usual.

import fs from "node:fs";

import { charWidth } from "./core";
import { bold, type Out } from "./transcript";

const PROMPT = "> ";
const PROMPT_WIDTH = 2;
const PASTE_END = [0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]; // ESC [ 2 0 1 ~

type Key =
  | { t: "insert"; text: string }
  | { t: "backspace" }
  | { t: "delete" }
  | { t: "ctrl-d" }
  | { t: "eof" }
  | { t: "left" }
  | { t: "right" }
  | { t: "word-left" }
  | { t: "word-right" }
  | { t: "home" }
  | { t: "end" }
  | { t: "kill-start" }
  | { t: "kill-end" }
  | { t: "kill-word" }
  | { t: "hist-prev" }
  | { t: "hist-next" }
  | { t: "clear" }
  | { t: "interrupt" }
  | { t: "submit" }
  | { t: "ignore" };

const key = (t: Key["t"]): Key => ({ t }) as Key;
const IGNORE = key("ignore");

export type ReadResult = { kind: "line"; line: string } | { kind: "eof" };

// ── terminal modes ──────────────────────────────────────────────────────────

function stty(args: string[]): string {
  try {
    return Bun.spawnSync(["stty", ...args], {
      stdin: "inherit",
      stdout: "pipe",
      stderr: "pipe",
    }).stdout.toString();
  } catch {
    return "";
  }
}

const RAW_FLAGS = [
  "-icanon",
  "-echo",
  "-isig",
  "-iexten",
  "-ixon",
  "-icrnl",
  "-brkint",
  "opost",
  "min",
  "1",
  "time",
  "0",
];

export class Terminal {
  private saved: string | null = null;
  private rawActive = false;

  /** Save the settings found at startup. Returns false when stdin is not a TTY. */
  save(): boolean {
    const value = stty(["-g"]).trim();
    if (!value) return false;
    this.saved = value;
    return true;
  }

  get isSaved(): boolean {
    return this.saved !== null;
  }

  enterRaw(): void {
    if (!this.saved) return;
    stty([this.saved, ...RAW_FLAGS]);
    process.stdout.write("\u001b[?2004h");
    this.rawActive = true;
  }

  /** Cooked for the turn: the saved settings with ECHOCTL cleared, so the
   *  kernel's `^C` echo never lands after streamed text. */
  leaveRaw(): void {
    if (!this.saved) return;
    if (this.rawActive) {
      process.stdout.write("\u001b[?2004l");
      this.rawActive = false;
    }
    stty([this.saved, "-echoctl"]);
  }

  /** The saved settings, exactly. Every exit path ends here. */
  restore(): void {
    if (!this.saved) return;
    if (this.rawActive) {
      process.stdout.write("\u001b[?2004l");
      this.rawActive = false;
    }
    stty([this.saved]);
  }

  /** The 50 ms lone-ESC window: a non-blocking read plus a local deadline.
   *  (macOS reports VTIME in 100 ms units, so VMIN/VTIME alone cannot express
   *  the spec's 50 ms; VMIN=0/VTIME=0 polls and we time the gap ourselves.) */
  enterTimed(): void {
    stty(["min", "0", "time", "0"]);
  }

  enterBlocking(): void {
    stty(["min", "1", "time", "0"]);
  }

  columns(): number {
    try {
      const [cols] = process.stdout.getWindowSize();
      if (cols && cols > 0) return cols;
    } catch {
      /* not a tty */
    }
    return 80;
  }
}

// ── input: bytes → keys ─────────────────────────────────────────────────────

class ByteReader {
  private queue: number[] = [];
  private timedMode = false;

  private read(): "data" | "empty" | "eof" {
    if (this.queue.length > 0) return "data";
    const buffer = Buffer.allocUnsafe(4096);
    let n: number;
    try {
      n = fs.readSync(0, buffer, 0, buffer.length, null);
    } catch {
      return this.timedMode ? "empty" : "eof";
    }
    if (n > 0) {
      for (let i = 0; i < n; i++) this.queue.push(buffer[i]);
      return "data";
    }
    return this.timedMode ? "empty" : "eof";
  }

  /** Enter the 50 ms per-byte window (a polling read). */
  beginTimed(): void {
    this.timedMode = true;
  }

  endTimed(): void {
    this.timedMode = false;
  }

  /** Next byte, or null when none arrives within 50 ms. */
  timed(): number | null {
    const deadline = Date.now() + 50;
    for (;;) {
      if (this.read() === "data") return this.queue.shift()!;
      if (Date.now() >= deadline) return null;
      Bun.sleepSync(1);
    }
  }

  /** Next byte, waiting for it; null at end of input. */
  blocking(): number | null {
    for (;;) {
      const state = this.read();
      if (state === "eof") return null;
      if (state === "data") return this.queue.shift()!;
    }
  }
}

function endsWith(bytes: number[], suffix: number[]): boolean {
  if (bytes.length < suffix.length) return false;
  const offset = bytes.length - suffix.length;
  for (let i = 0; i < suffix.length; i++) if (bytes[offset + i] !== suffix[i]) return false;
  return true;
}

function readPaste(reader: ByteReader): Key {
  const bytes: number[] = [];
  for (;;) {
    const b = reader.timed();
    if (b === null) break;
    bytes.push(b);
    if (endsWith(bytes, PASTE_END)) {
      bytes.length -= PASTE_END.length;
      break;
    }
  }
  const raw = Buffer.from(bytes).toString("utf8");
  let text = "";
  for (const ch of raw) {
    const cp = ch.codePointAt(0)!;
    if (cp === 0x09 || cp === 0x0a || cp === 0x0d) text += " ";
    else if (cp < 0x20 || cp === 0x7f) continue;
    else text += ch;
  }
  return { t: "insert", text };
}

function decodeUtf8(lead: number, reader: ByteReader): Key {
  let need: number;
  let cp: number;
  if (lead >= 0xc2 && lead <= 0xdf) {
    need = 1;
    cp = lead & 0x1f;
  } else if (lead >= 0xe0 && lead <= 0xef) {
    need = 2;
    cp = lead & 0x0f;
  } else if (lead >= 0xf0 && lead <= 0xf4) {
    need = 3;
    cp = lead & 0x07;
  } else {
    return IGNORE;
  }
  for (let i = 0; i < need; i++) {
    const b = reader.blocking();
    if (b === null || b < 0x80 || b > 0xbf) return IGNORE;
    cp = (cp << 6) | (b & 0x3f);
  }
  return { t: "insert", text: String.fromCodePoint(cp) };
}

function csiKey(params: string, final: string, reader: ByteReader): Key {
  switch (final) {
    case "A":
      return params === "" ? key("hist-prev") : IGNORE;
    case "B":
      return params === "" ? key("hist-next") : IGNORE;
    case "C":
      return params === "" ? key("right") : params === "1;5" ? key("word-right") : IGNORE;
    case "D":
      return params === "" ? key("left") : params === "1;5" ? key("word-left") : IGNORE;
    case "H":
      return params === "" ? key("home") : IGNORE;
    case "F":
      return params === "" ? key("end") : IGNORE;
    case "~":
      switch (params) {
        case "3":
          return key("delete");
        case "1":
        case "7":
          return key("home");
        case "4":
        case "8":
          return key("end");
        case "200":
          return readPaste(reader);
        default:
          return IGNORE;
      }
    default:
      return IGNORE;
  }
}

function readEscape(reader: ByteReader): Key {
  const next = reader.timed();
  if (next === null) return IGNORE; // lone ESC
  if (next === 0x5b) {
    let params = "";
    for (;;) {
      const c = reader.timed();
      if (c === null) return IGNORE;
      if (c >= 0x40 && c <= 0x7e) return csiKey(params, String.fromCharCode(c), reader);
      if (c < 0x20 || c > 0x3f) return IGNORE;
      params += String.fromCharCode(c);
    }
  }
  if (next === 0x4f) {
    const c = reader.timed();
    switch (c) {
      case 0x41:
        return key("hist-prev");
      case 0x42:
        return key("hist-next");
      case 0x43:
        return key("right");
      case 0x44:
        return key("left");
      case 0x48:
        return key("home");
      case 0x46:
        return key("end");
      default:
        return IGNORE;
    }
  }
  if (next === 0x62) return key("word-left");
  if (next === 0x66) return key("word-right");
  return IGNORE;
}

function nextKey(reader: ByteReader, term: Terminal): Key {
  const b = reader.blocking();
  if (b === null) return key("eof");
  if (b === 0x1b) {
    term.enterTimed();
    reader.beginTimed();
    try {
      return readEscape(reader);
    } finally {
      reader.endTimed();
      term.enterBlocking();
    }
  }
  switch (b) {
    case 0x7f:
    case 0x08:
      return key("backspace");
    case 0x01:
      return key("home");
    case 0x02:
      return key("left");
    case 0x03:
      return key("interrupt");
    case 0x04:
      return key("ctrl-d");
    case 0x05:
      return key("end");
    case 0x06:
      return key("right");
    case 0x0a:
    case 0x0d:
      return key("submit");
    case 0x0b:
      return key("kill-end");
    case 0x0c:
      return key("clear");
    case 0x0e:
      return key("hist-next");
    case 0x10:
      return key("hist-prev");
    case 0x15:
      return key("kill-start");
    case 0x17:
      return key("kill-word");
    case 0x00:
    case 0x07:
    case 0x09:
    case 0x0f:
    case 0x11:
    case 0x12:
    case 0x13:
    case 0x14:
    case 0x16:
    case 0x18:
    case 0x19:
    case 0x1a:
    case 0x1c:
    case 0x1d:
    case 0x1e:
    case 0x1f:
      return IGNORE; // Tab and every other unlisted control byte
    default:
      if (b >= 0x20 && b <= 0x7e) return { t: "insert", text: String.fromCharCode(b) };
      return decodeUtf8(b, reader);
  }
}

// ── the editor ──────────────────────────────────────────────────────────────

function fromCodePoints(cps: number[]): string {
  let out = "";
  for (const cp of cps) out += String.fromCodePoint(cp);
  return out;
}

export class Editor {
  private history: string[] = [];
  private buf: number[] = [];
  private pos = 0;
  private histIdx = 0;
  private draft: number[] = [];

  constructor(
    private readonly term: Terminal,
    private readonly out: Out,
    private readonly status: () => string,
  ) {}

  private width(from: number, to: number): number {
    let w = 0;
    for (let i = from; i < to; i++) w += charWidth(this.buf[i]);
    return w;
  }

  private render(): void {
    const cols = this.term.columns();
    let start = 0;
    while (start < this.pos && PROMPT_WIDTH + this.width(start, this.pos) >= cols) start++;
    let end = this.buf.length;
    while (end > start && PROMPT_WIDTH + this.width(start, end) > cols) end--;
    const col = PROMPT_WIDTH + this.width(start, this.pos);
    const visible = fromCodePoints(this.buf.slice(start, end));
    this.out.write("\r" + bold(PROMPT) + visible + "\u001b[0K\r\u001b[" + col + "C");
  }

  /** The whole buffer, unscrolled (it may wrap): on submit and Ctrl-C. */
  private renderFull(): void {
    this.out.write("\r" + bold(PROMPT) + fromCodePoints(this.buf) + "\u001b[0K");
  }

  private reset(): void {
    this.buf = [];
    this.pos = 0;
    this.draft = [];
    this.histIdx = this.history.length;
  }

  private cut(from: number, to: number): void {
    this.buf.splice(from, to - from);
    this.pos = from;
  }

  private insert(text: string): void {
    const cps = Array.from(text, (ch) => ch.codePointAt(0)!);
    if (cps.length === 0) return;
    // Spread in an array literal (not a call) so a large paste cannot exhaust
    // the argument limit.
    this.buf = [...this.buf.slice(0, this.pos), ...cps, ...this.buf.slice(this.pos)];
    this.pos += cps.length;
  }

  private wordLeft(): number {
    let p = this.pos;
    while (p > 0 && this.buf[p - 1] === 0x20) p--;
    while (p > 0 && this.buf[p - 1] !== 0x20) p--;
    return p;
  }

  private wordRight(): number {
    let p = this.pos;
    while (p < this.buf.length && this.buf[p] === 0x20) p++;
    while (p < this.buf.length && this.buf[p] !== 0x20) p++;
    return p;
  }

  private recall(index: number): void {
    if (index < 0 || index > this.history.length || index === this.histIdx) return;
    if (this.histIdx === this.history.length) this.draft = [...this.buf];
    this.histIdx = index;
    this.buf =
      index === this.history.length
        ? [...this.draft]
        : Array.from(this.history[index], (ch) => ch.codePointAt(0)!);
    this.pos = this.buf.length;
  }

  /** Edits one line in raw mode. Returns with the terminal cooked again. */
  readLine(): ReadResult {
    this.term.enterRaw();
    const reader = new ByteReader();
    this.reset();
    this.render();
    try {
      for (;;) {
        const k = nextKey(reader, this.term);
        switch (k.t) {
          case "insert":
            this.insert(k.text);
            break;
          case "backspace":
            if (this.pos > 0) this.cut(this.pos - 1, this.pos);
            break;
          case "delete":
            if (this.pos < this.buf.length) this.cut(this.pos, this.pos + 1);
            break;
          case "ctrl-d":
          case "eof":
            if (this.buf.length === 0 || k.t === "eof") {
              this.out.write("\r\n");
              return { kind: "eof" };
            }
            if (this.pos < this.buf.length) this.cut(this.pos, this.pos + 1);
            break;
          case "left":
            this.pos = Math.max(0, this.pos - 1);
            break;
          case "right":
            this.pos = Math.min(this.buf.length, this.pos + 1);
            break;
          case "word-left":
            this.pos = this.wordLeft();
            break;
          case "word-right":
            this.pos = this.wordRight();
            break;
          case "home":
            this.pos = 0;
            break;
          case "end":
            this.pos = this.buf.length;
            break;
          case "kill-start":
            this.cut(0, this.pos);
            break;
          case "kill-end":
            this.buf.length = this.pos;
            break;
          case "kill-word":
            this.cut(this.wordLeft(), this.pos);
            break;
          case "hist-prev":
            this.recall(this.histIdx - 1);
            break;
          case "hist-next":
            this.recall(this.histIdx + 1);
            break;
          case "clear":
            this.out.write("\u001b[H\u001b[2J" + this.status() + "\r\n");
            break;
          case "interrupt":
            this.renderFull();
            this.out.write("^C\r\n");
            this.reset();
            break;
          case "submit": {
            this.renderFull();
            this.out.write("\r\n");
            const line = fromCodePoints(this.buf).replace(/^ +| +$/g, "");
            if (line.length > 0 && this.history[this.history.length - 1] !== line) {
              this.history.push(line);
            }
            return { kind: "line", line };
          }
          case "ignore":
            break;
        }
        this.render();
      }
    } finally {
      this.term.leaveRaw();
    }
  }
}
