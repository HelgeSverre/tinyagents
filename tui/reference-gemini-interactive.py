#!/usr/bin/env python3
"""Interactive Gemini-style tinyagent TUI reference.

Stdlib-only. This is intentionally not curses: it uses the terminal's main
buffer, reserves the bottom footer rows with a scroll region, and writes the
transcript as normal stdout.
"""

from __future__ import annotations

import argparse
import os
import select
import shutil
import signal
import sys
import termios
import textwrap
import time
import tty


ESC = "\x1b"
RESET = f"{ESC}[0m"
BOLD = f"{ESC}[1m"
DIM = f"{ESC}[2m"
REV = f"{ESC}[7m"
BLUE = f"{ESC}[38;5;75m"
CYAN = f"{ESC}[38;5;81m"
GREEN = f"{ESC}[38;5;77m"
AMBER = f"{ESC}[38;5;221m"
ROSE = f"{ESC}[38;5;203m"
VIOLET = f"{ESC}[38;5;141m"
MUTED = f"{ESC}[38;5;245m"

FOOTER_HEIGHT = 4
SPINNER = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧"]


def strip_ansi_len(text: str) -> int:
    length = 0
    i = 0
    while i < len(text):
        if text[i] == "\x1b":
            i += 1
            while i < len(text) and text[i] not in "mABCDEFGHJKSTfhlrsu":
                i += 1
            i += 1
        else:
            length += 1
            i += 1
    return length


def visual_truncate(text: str, width: int) -> str:
    if width <= 0:
        return ""
    if strip_ansi_len(text) <= width:
        return text
    plain = ""
    in_escape = False
    for ch in text:
        if ch == "\x1b":
            in_escape = True
            continue
        if in_escape:
            if ch.isalpha():
                in_escape = False
            continue
        plain += ch
    if width <= 1:
        return "…"
    return plain[: width - 1] + "…"


class Terminal:
    def __init__(self) -> None:
        size = shutil.get_terminal_size((100, 30))
        self.cols = max(60, size.columns)
        self.rows = max(18, size.lines)
        self.scroll_end = self.rows - FOOTER_HEIGHT
        self.footer_top = self.scroll_end + 1

    def refresh_size(self) -> bool:
        size = shutil.get_terminal_size((self.cols, self.rows))
        cols = max(60, size.columns)
        rows = max(18, size.lines)
        if cols == self.cols and rows == self.rows:
            return False
        self.cols = cols
        self.rows = rows
        self.scroll_end = self.rows - FOOTER_HEIGHT
        self.footer_top = self.scroll_end + 1
        return True

    def write(self, text: str) -> None:
        sys.stdout.write(text)
        sys.stdout.flush()

    def at(self, row: int, col: int) -> str:
        return f"{ESC}[{row};{col}H"

    def setup(self) -> None:
        self.write(f"{ESC}[?25l{ESC}[2J{ESC}[1;{self.scroll_end}r{self.at(1, 1)}")

    def reset_scroll_region(self) -> None:
        self.write(f"{ESC}[1;{self.scroll_end}r")

    def teardown(self) -> None:
        self.write(f"{ESC}[r{self.at(self.rows, 1)}{ESC}[?25h{RESET}\n")


class GeminiReference:
    def __init__(self, fast: bool = False) -> None:
        self.term = Terminal()
        self.cwd = os.getcwd().replace(os.path.expanduser("~"), "~", 1)
        self.input = ""
        self.activity = "idle"
        self.agent = "tiny"
        self.model = "gpt-5.4-codex"
        self.context = "18.9k/400k"
        self.spinner_index = 0
        self.running = True
        self.collapsed = True
        self.fast = fast
        self.last_spinner = 0.0
        self.activity_started: float | None = None
        self.resize_requested = False
        self.footer_dirty = True

    def frame(self) -> str:
        if self.activity == "idle":
            return "●"
        return SPINNER[self.spinner_index % len(SPINNER)]

    def activity_text(self) -> str:
        if self.activity == "idle":
            return f"{MUTED}● idle{RESET}"
        started = self.activity_started or time.monotonic()
        elapsed = time.monotonic() - started
        if elapsed < 60:
            duration = f"{elapsed:.1f}s"
        else:
            minutes = int(elapsed // 60)
            seconds = int(elapsed % 60)
            duration = f"{minutes}m {seconds:02d}s"
        return f"{CYAN}{self.frame()} {self.activity} ({duration} • esc to interrupt){RESET}"

    def redraw_footer(self) -> None:
        self.term.refresh_size()
        status = (
            f"{self.cwd} · {self.agent} · {self.model} · {self.context} · "
            f"{self.activity_text()}"
        )
        prompt = f"{BOLD}{BLUE}›{RESET} {self.input}{REV} {RESET}"
        hints = "Enter submit · Esc cancel · Ctrl-D exit · /help /playback /states /expand"

        self.term.write(f"{ESC}7{ESC}[?25l")
        for idx, content in enumerate(
            [status, prompt, f"{MUTED}{hints}{RESET}", ""], start=self.term.footer_top
        ):
            self.term.write(self.term.at(idx, 1) + f"{ESC}[2K")
            self.term.write(visual_truncate(content, self.term.cols))
        self.term.write(f"{ESC}[?25h{ESC}8")
        self.footer_dirty = False

    def emit_raw(self, text: str = "") -> None:
        self.term.write(self.term.at(self.term.scroll_end, 1) + f"{ESC}[2K{text}\n")

    def emit(self, text: str = "", indent: str = "") -> None:
        width = max(24, self.term.cols - strip_ansi_len(indent))
        if not text:
            self.emit_raw("")
            return
        if "\x1b" in text or text.startswith("    ") or text.startswith("|"):
            self.emit_raw(indent + text)
            return
        for line in text.splitlines():
            wrapped = textwrap.wrap(line, width=width) or [""]
            for idx, part in enumerate(wrapped):
                self.emit_raw((indent if idx == 0 else " " * strip_ansi_len(indent)) + part)

    def wait(self, seconds: float) -> None:
        if self.fast:
            return
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            self.tick()
            time.sleep(0.04)

    def tick(self) -> None:
        if self.resize_requested or self.term.refresh_size():
            self.resize_requested = False
            self.term.reset_scroll_region()
            self.footer_dirty = True
            self.redraw_footer()
        if self.activity != "idle" and time.monotonic() - self.last_spinner > 0.12:
            self.spinner_index += 1
            self.last_spinner = time.monotonic()
            self.redraw_footer()

    def working(self, activity: str, seconds: float = 0.7) -> None:
        self.activity = activity
        self.activity_started = time.monotonic()
        self.spinner_index = 0
        self.last_spinner = 0.0
        self.redraw_footer()
        self.wait(seconds)
        self.activity = "idle"
        self.activity_started = None
        self.redraw_footer()

    def stream(self, text: str, prefix: str = "") -> None:
        self.activity = "streaming"
        self.activity_started = time.monotonic()
        self.spinner_index = 0
        self.last_spinner = 0.0
        self.redraw_footer()
        self.term.write(self.term.at(self.term.scroll_end, 1) + f"{ESC}[2K")
        if prefix:
            self.term.write(prefix)
        for ch in text:
            self.term.write(ch)
            if not self.fast:
                time.sleep(0.012)
            self.tick()
        self.term.write("\n")
        self.activity = "idle"
        self.activity_started = None
        self.redraw_footer()

    def intro(self) -> None:
        self.emit(f"{BOLD}{BLUE}tinyagent{RESET} {MUTED}/ interactive Gemini TUI reference{RESET}")
        self.emit(f"{MUTED}This is a behavioral prototype: type, submit, run commands, expand output, resize the terminal.{RESET}")
        self.emit()
        self.emit(f"{BLUE}tiny{RESET} Type {AMBER}/help{RESET} for controls or {AMBER}/playback{RESET} for the Claude Code origin story.")
        self.emit()

    def help(self) -> None:
        self.emit(f"{BOLD}{BLUE}commands{RESET}")
        rows = [
            ("/playback", "animated trimmed Claude Code origin conversation"),
            ("/states", "render all tool/delegation/task states"),
            ("/explore", "show Codex-style read/search transcript grouping"),
            ("/write", "show Codex-style edited-files summary with hunks"),
            ("/tool", "simulate a successful tool call with output"),
            ("/error", "simulate a failing tool call"),
            ("/expand", "expand collapsed bash output"),
            ("/collapse", "collapse bash output"),
            ("/thinking", "show thinking/working spinner behavior"),
            ("/clear", "clear visible transcript region"),
            ("/quit", "exit cleanly"),
        ]
        for command, desc in rows:
            self.emit(f"  {AMBER}{command:<10}{RESET} {MUTED}{desc}{RESET}")
        self.emit()

    def render_states(self) -> None:
        self.emit(f"{BOLD}{BLUE}state matrix{RESET}")
        lines = [
            f"  {CYAN}○ pending{RESET} {AMBER}◆ bash{RESET} {MUTED}command=\"npm test\"{RESET}",
            f"  {CYAN}⠋ thinking{RESET} {MUTED}model is deciding before text appears{RESET}",
            f"  {AMBER}● running{RESET} {AMBER}◆ bash{RESET} {MUTED}npm test -- session 00:02{RESET}",
            f"  {GREEN}✓ success{RESET} {AMBER}◆ read{RESET} {MUTED}README.md, 120 lines{RESET}",
            f"  {ROSE}✕ error{RESET} {AMBER}◆ bash{RESET} {MUTED}exit 1, see output{RESET}",
            f"  {MUTED}… collapsed{RESET} {AMBER}◆ bash{RESET} {MUTED}184 lines hidden{RESET}",
            f"  {BLUE}+ expanded{RESET} {AMBER}◆ read_history{RESET} {MUTED}entry [117] full text{RESET}",
            f"{MUTED}• Explored{RESET}",
            f"  {MUTED}└ Read{RESET} README.md",
            f"    {MUTED}Search{RESET} write|tool|delegate in tui",
            f"{MUTED}• Edited{RESET} 2 files {GREEN}(+9 -4){RESET}",
            f"  {MUTED}└{RESET} tui/reference-gemini-interactive.py {GREEN}(+7 -2){RESET}",
            f"  {VIOLET}◆ delegate{RESET} {MUTED}explorer \"map session files\"{RESET}",
            f"  {GREEN}✓ explorer{RESET} writer, reader, CLI, tests are the surface",
        ]
        for line in lines:
            self.emit(line)
        self.emit()

    def render_tool(self) -> None:
        self.emit(f"  {AMBER}◆ bash{RESET} {MUTED}npm test -- session{RESET}")
        self.working("running: bash(npm test)", 0.9)
        self.emit(f"  {GREEN}✓ bash{RESET} 6 tests passed in 1.8s")
        if self.collapsed:
            self.emit(f"  {MUTED}… output collapsed{RESET} 94 lines hidden {BLUE}[type /expand]{RESET}")
        else:
            self.expand()
        self.emit()

    def render_error(self) -> None:
        self.emit(f"  {AMBER}◆ bash{RESET} {MUTED}npm test -- session{RESET}")
        self.working("running: bash(npm test)", 0.8)
        self.emit(f"  {ROSE}✕ bash{RESET} exit 1 after 2.4s")
        self.emit(f"  {MUTED}↳{RESET} FAIL session/resume.test.ts")
        self.emit(f"  {MUTED}↳{RESET} expected 4 entries, received 3")
        self.emit()

    def render_explore(self) -> None:
        self.emit(f"{MUTED}• Explored{RESET}")
        self.emit(f"  {MUTED}└ Read{RESET} README.md")
        self.emit(f"    {MUTED}Search{RESET} write|tool|delegate in tui")
        self.emit(f"  {MUTED}└ Read{RESET} SPECIFICATION.md")
        self.emit(f"    {MUTED}Search{RESET} session|history|TUI in SPECIFICATION.md")
        self.emit()

    def render_write(self) -> None:
        self.emit(f"  {AMBER}◆ write{RESET} {MUTED}tui/reference-gemini-interactive.py{RESET}")
        self.working("writing tui/reference-gemini-interactive.py", 0.7)
        self.emit(f"{MUTED}• Edited{RESET} 3 files {GREEN}(+18 -9){RESET}")
        self.emit(f"  {MUTED}└{RESET} tui/reference-gemini-interactive.py {GREEN}(+10 -4){RESET}")
        self.emit(f"    {MUTED}251{RESET}  (\"/states\", \"render all tool/delegation/task states\"),")
        self.emit(f"    {ROSE}252 -(\"/tool\", \"simulate a successful tool call with output\"),{RESET}")
        self.emit(f"    {GREEN}252 +(\"/write\", \"show edited-files summary with hunks\"),{RESET}")
        self.emit(f"    {MUTED}253{RESET}  (\"/tool\", \"simulate a successful tool call with output\"),")
        self.emit(f"  {MUTED}└{RESET} tui/design-guide.html {GREEN}(+6 -3){RESET}")
        self.emit(f"    {MUTED}218{RESET}  <span class=\"dim\">• Edited</span> 3 files <span class=\"green\">(+18 -9)</span>")
        self.emit(f"    {GREEN}219 +<span class=\"dim\">└</span> tui/reference-gemini-interactive.py <span class=\"green\">(+10 -4)</span>{RESET}")
        self.emit(f"  {MUTED}└{RESET} tui/README.md {GREEN}(+2 -2){RESET}")
        self.emit()

    def expand(self) -> None:
        self.collapsed = False
        self.emit(f"  {BLUE}+ expanded output{RESET}")
        for line in [
            "PASS session/writer.test.ts",
            "PASS session/resume.test.ts",
            "coverage: writer 93%, reader 89%, resume 91%",
        ]:
            self.emit(f"    {line}")
        self.emit()

    def collapse(self) -> None:
        self.collapsed = True
        self.emit(f"  {MUTED}… output collapsed{RESET} 94 lines hidden")
        self.emit()

    def thinking(self) -> None:
        self.emit(f"{BLUE}tiny{RESET} {CYAN}{SPINNER[0]} thinking{RESET} {MUTED}stable spinner prefix; no transcript rewrite{RESET}")
        self.working("thinking", 1.2)
        self.stream("I found the narrowest path: keep transcript writes append-only and redraw only the footer.", f"{BLUE}tiny{RESET} ")
        self.emit()

    def playback(self) -> None:
        self.emit(f"{BOLD}{BLUE}Claude Code initial-session playback{RESET}")
        self.emit(f"{MUTED}Trimmed and sanitized from ~/.claude/projects/-Users-helge-code-tinyagent/...{RESET}")
        self.emit()
        self.emit(f"{MUTED}›{RESET} i wanna try to make a very minimal, fast, purposely slim AI coding agent tool.")
        self.emit("  Features: bash, grep, read, write, explorer/planner/tiny agents, YOLO mode, JSONL sessions,")
        self.emit("  task list tools, safe-buffer history via read_history, and an inline TUI with fixed bottom chrome.")
        self.emit("  Look at pi-mono, kilo, claude-journal, and maybe Gleam. Ask questions and push back.")
        self.emit()
        self.stream(
            "I'll explore the research directory and claude-journal in parallel, then come back with clarifying questions.",
            f"{BLUE}tiny{RESET} ",
        )
        for label, detail in [
            ("Explore pi-mono architecture", "Done · 38 tool uses · 73.9k tokens · 3m 40s"),
            ("Explore kilo and other agent tools", "Done · 33 tool uses · 73.6k tokens · 1m 49s"),
            ("Explore claude-journal memory patterns", "Done · 16 tool uses · 54.6k tokens · 44s"),
            ("Plan language and architecture options", "Done · 6 tool uses · 32.7k tokens · 2m 48s"),
        ]:
            self.emit(f"  {VIOLET}◆ {label}{RESET}")
            self.working(label, 0.7)
            self.emit(f"  {GREEN}✓ {label}{RESET} {MUTED}{detail}{RESET}")
        self.emit()
        self.stream(
            "The plan agent pushed back on Gleam. The spec should stay language-agnostic, with implementations as exhibits.",
            f"{BLUE}tiny{RESET} ",
        )
        self.emit(f"  {AMBER}◆ write{RESET} {MUTED}SPECIFICATION.md README.md implementation stubs{RESET}")
        self.working("writing files", 0.9)
        self.emit(f"{MUTED}• Edited{RESET} 5 files {GREEN}(+214 -0){RESET}")
        for path, stat in [
            ("SPECIFICATION.md", "+82 -0"),
            ("README.md", "+54 -0"),
            ("tinyagent-ocaml/README.md", "+28 -0"),
            ("tinyagent-fsharp/README.md", "+25 -0"),
            ("tinyagent-nim/README.md", "+25 -0"),
        ]:
            self.emit(f"  {MUTED}└{RESET} {path} {GREEN}({stat}){RESET}")
        self.emit(f"    {MUTED}001{RESET}  # tinyagent")
        self.emit(f"    {GREEN}002 +A deliberately small coding agent spec with inline scrollback, JSONL sessions, and YOLO tools.{RESET}")
        self.emit()
        self.emit(f"{GREEN}✓ result{RESET} tinyagent became a spec-first experiment: three agents, YOLO, JSONL, read_history, inline TUI, single binaries.")
        self.emit()

    def clear(self) -> None:
        self.term.write(f"{ESC}[2J{ESC}[1;{self.term.scroll_end}r{self.term.at(1, 1)}")
        self.redraw_footer()

    def submit(self, text: str) -> None:
        self.emit(f"{MUTED}›{RESET} {text}")
        if text.startswith("/"):
            command = text.split()[0]
            actions = {
                "/help": self.help,
                "/playback": self.playback,
                "/states": self.render_states,
                "/explore": self.render_explore,
                "/write": self.render_write,
                "/tool": self.render_tool,
                "/error": self.render_error,
                "/expand": self.expand,
                "/collapse": self.collapse,
                "/thinking": self.thinking,
                "/clear": self.clear,
            }
            if command in ("/quit", "/exit"):
                self.running = False
            elif command in actions:
                actions[command]()
            else:
                self.emit(f"{ROSE}✕ unknown command{RESET} {MUTED}{command}; try /help{RESET}")
            return

        self.thinking()
        self.render_tool()

    def handle_key(self, ch: str) -> None:
        if ch in ("\x03", "\x04"):
            self.running = False
        elif ch == "\x1b":
            self.activity = "idle"
            self.activity_started = None
            self.footer_dirty = True
            self.emit(f"{ROSE}✕ cancelled{RESET} current activity")
        elif ch in ("\r", "\n"):
            text = self.input.strip()
            self.input = ""
            self.footer_dirty = True
            self.redraw_footer()
            if text:
                self.submit(text)
        elif ch in ("\x7f", "\b"):
            self.input = self.input[:-1]
            self.footer_dirty = True
        elif ch == "\t":
            self.input = "/help"
            self.footer_dirty = True
        elif ch >= " ":
            self.input += ch
            self.footer_dirty = True

    def run(self) -> None:
        old = termios.tcgetattr(sys.stdin)

        def on_resize(_signum: int, _frame: object) -> None:
            self.resize_requested = True

        signal.signal(signal.SIGWINCH, on_resize)
        try:
            tty.setcbreak(sys.stdin.fileno())
            self.term.setup()
            self.redraw_footer()
            self.intro()
            while self.running:
                self.tick()
                ready, _, _ = select.select([sys.stdin], [], [], 0.05)
                if ready:
                    self.handle_key(sys.stdin.read(1))
                if self.footer_dirty:
                    self.redraw_footer()
        finally:
            termios.tcsetattr(sys.stdin, termios.TCSADRAIN, old)
            self.term.teardown()


def main() -> int:
    parser = argparse.ArgumentParser(description="Run the interactive tinyagent TUI reference.")
    parser.add_argument("--fast", action="store_true", help="skip animation delays")
    args = parser.parse_args()
    if not sys.stdin.isatty() or not sys.stdout.isatty():
        print("reference-gemini-interactive.py needs an interactive terminal", file=sys.stderr)
        return 2
    GeminiReference(fast=args.fast).run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
