#!/usr/bin/env python3
"""Process-group subprocess runner with timeout and SIGINT cleanup for tinyagent-jake."""
import json
import os
import select
import signal
import subprocess
import sys
import time

MAX_BYTES = 100 * 1024
MAX_LINES = 2000


def count_lines_spec(s: str) -> int:
    if not s:
        return 0
    return s.count("\n") + (0 if s.endswith("\n") else 1)


def truncate_output(raw: bytes) -> tuple[str, bool, int]:
    orig = len(raw)
    trunc = orig > MAX_BYTES
    cut = raw[:MAX_BYTES]
    text = cut.decode("utf-8", errors="replace")
    lines = text.splitlines(keepends=True)
    if len(lines) > MAX_LINES:
        text = "".join(lines[:MAX_LINES])
        trunc = True
    if trunc:
        text = f"{text}\n[output truncated: {orig} bytes total]"
    return text, trunc, orig


def main() -> int:
    timeout_s = int(sys.argv[1])
    out_path = sys.argv[2]
    argv = sys.argv[3:]

    interrupted = False

    def on_sigint(_sig, _frame):
        nonlocal interrupted
        interrupted = True

    signal.signal(signal.SIGINT, on_sigint)

    try:
        proc = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
    except OSError as e:
        with open(out_path, "w", encoding="utf-8") as f:
            json.dump({"spawn_error": True, "error": str(e)}, f)
        return 0

    assert proc.stdout is not None
    fd = proc.stdout.fileno()
    buf = bytearray()
    start = time.monotonic()
    timed_out = False
    cancelled = False

    def kill_group(grace_s: float) -> None:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        deadline = time.monotonic() + grace_s
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                return
            time.sleep(0.05)
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=1)
        except Exception:
            pass

    while True:
        if interrupted:
            kill_group(0.5)
            cancelled = True
            break
        if timeout_s > 0 and time.monotonic() - start >= timeout_s:
            kill_group(2.0)
            timed_out = True
            break
        try:
            r, _, _ = select.select([fd], [], [], 0.05)
        except InterruptedError:
            continue
        if interrupted:
            kill_group(0.5)
            cancelled = True
            break
        if not r:
            continue
        try:
            chunk = os.read(fd, 8192)
        except InterruptedError:
            continue
        except OSError:
            break
        if not chunk:
            break
        if len(buf) < 16 * 1024 * 1024:
            buf.extend(chunk)

    exit_code = 0 if (timed_out or cancelled) else proc.wait()
    raw = bytes(buf)
    body, trunc, orig = truncate_output(raw)
    line_count = count_lines_spec(raw.decode("utf-8", errors="replace"))

    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(
            {
                "spawn_error": False,
                "exit_code": exit_code,
                "timed_out": timed_out,
                "cancelled": cancelled,
                "body": body,
                "truncated": trunc,
                "original_bytes": orig,
                "line_count": line_count,
            },
            f,
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
