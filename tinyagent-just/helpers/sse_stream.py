#!/usr/bin/env python3
"""Streaming curl -K - SSE runner with poll() idle timeout and SIGINT cancel for tinyagent-just."""
import json
import os
import select
import signal
import subprocess
import sys
import time


def curl_quote(s: str) -> str:
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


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


def agent_prefix(agent: str, use_color: bool) -> str:
    if not use_color:
        return f"[{agent}] "
    code = {"coder": "1;36", "planner": "1;33", "explorer": "1;35"}.get(agent, "1;36")
    return f"\x1b[{code}m[{agent}]\x1b[0m "


def find_header_end(buf: bytes) -> tuple[int, int] | None:
    i1 = buf.find(b"\r\n\r\n")
    i2 = buf.find(b"\n\n")
    if i1 >= 0 and (i2 < 0 or i1 < i2):
        return i1, i1 + 4
    if i2 >= 0:
        return i2, i2 + 2
    return None


def parse_http_status(hdr: bytes) -> int:
    line = hdr.split(b"\n", 1)[0].decode("latin-1").strip()
    parts = line.split()
    if len(parts) >= 2:
        try:
            return int(parts[1])
        except ValueError:
            return 0
    return 0


def extract_error(status: int, body: bytes) -> str:
    s = body.decode("utf-8", errors="replace").strip()
    if s:
        try:
            obj = json.loads(s)
            if isinstance(obj, dict):
                err = obj.get("error")
                if isinstance(err, dict) and err.get("message"):
                    return str(err["message"])
                if obj.get("message"):
                    return str(obj["message"])
        except Exception:
            pass
        first = s.splitlines()[0][:200]
        return f"HTTP {status}: {first}"
    return f"HTTP {status}"


def main() -> int:
    provider = sys.argv[1]
    agent = sys.argv[2]
    url = sys.argv[3]
    body_path = sys.argv[4]
    idle_s = int(sys.argv[5])
    out_path = sys.argv[6]
    use_color = os.isatty(1) and not os.environ.get("NO_COLOR", "")

    key = os.environ.get("ANTHROPIC_API_KEY", "") if provider == "anthropic" else os.environ.get("OPENAI_API_KEY", "")
    cfg_lines = [
        f"url = {curl_quote(url)}",
        'header = "Content-Type: application/json"',
        'header = "Expect:"',
    ]
    if provider == "anthropic":
        cfg_lines.append(f"header = {curl_quote('x-api-key: ' + key)}")
        cfg_lines.append('header = "anthropic-version: 2023-06-01"')
    else:
        cfg_lines.append(f"header = {curl_quote('Authorization: Bearer ' + key)}")
    cfg_lines.append(f"data-binary = {curl_quote('@' + body_path)}")
    cfg_bytes = ("\n".join(cfg_lines) + "\n").encode("utf-8")

    interrupted = False

    def on_sigint(_sig, _frame):
        nonlocal interrupted
        interrupted = True

    signal.signal(signal.SIGINT, on_sigint)

    proc = subprocess.Popen(
        ["curl", "-sS", "-N", "-i", "--connect-timeout", "30", "-K", "-"],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None
    try:
        proc.stdin.write(cfg_bytes)
        proc.stdin.close()
    except OSError:
        pass

    def kill_proc() -> None:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        for _ in range(10):
            if proc.poll() is not None:
                return
            time.sleep(0.02)
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=1)
        except Exception:
            pass

    fd = proc.stdout.fileno()
    in_headers = True
    http_status = 0
    raw_buf = bytearray()
    err_body = bytearray()
    cur_event = ""
    data_lines: list[str] = []

    text_parts: list[str] = []
    prefix_printed = False
    ended_nl = False
    calls_order: list[str] = []
    calls_map: dict[str, dict] = {}
    cid_by_idx: dict[int, str] = {}
    stop_reason = "end_turn"
    usage: dict | None = None
    done_seen = False
    status = "ok"
    error_msg = ""

    def emit_text(txt: str) -> None:
        nonlocal prefix_printed, ended_nl
        if not txt:
            return
        if not prefix_printed:
            write_out(agent_prefix(agent, use_color))
            prefix_printed = True
        write_out(txt)
        text_parts.append(txt)
        ended_nl = txt.endswith("\n")

    def handle_frame(ev: str, data_str: str) -> None:
        nonlocal stop_reason, usage, done_seen, status, error_msg
        trimmed = data_str.strip()
        if not trimmed:
            return
        if provider == "openai":
            if trimmed == "[DONE]":
                done_seen = True
                return
            try:
                obj = json.loads(trimmed)
            except Exception:
                return
            if not isinstance(obj, dict):
                return
            if isinstance(obj.get("error"), dict) and obj["error"].get("message"):
                status = "error"
                error_msg = str(obj["error"]["message"])
                return
            if isinstance(obj.get("usage"), dict):
                u = obj["usage"]
                if usage is None:
                    usage = {"in": 0, "out": 0, "cache_read": 0}
                if "prompt_tokens" in u and u["prompt_tokens"] is not None:
                    usage["in"] = int(u["prompt_tokens"])
                if "completion_tokens" in u and u["completion_tokens"] is not None:
                    usage["out"] = int(u["completion_tokens"])
                det = u.get("prompt_tokens_details")
                if isinstance(det, dict) and det.get("cached_tokens") is not None:
                    usage["cache_read"] = int(det["cached_tokens"])
            choices = obj.get("choices")
            if isinstance(choices, list) and choices:
                c0 = choices[0]
                if isinstance(c0, dict):
                    fr = c0.get("finish_reason")
                    if fr:
                        stop_reason = {"stop": "end_turn", "tool_calls": "tool_use", "length": "max_tokens"}.get(fr, "end_turn")
                    delta = c0.get("delta")
                    if isinstance(delta, dict):
                        if delta.get("content"):
                            emit_text(str(delta["content"]))
                        tcs = delta.get("tool_calls")
                        if isinstance(tcs, list):
                            for tc in tcs:
                                if not isinstance(tc, dict):
                                    continue
                                idx = int(tc.get("index", 0))
                                fn = tc.get("function") if isinstance(tc.get("function"), dict) else {}
                                if tc.get("id"):
                                    cid = str(tc["id"])
                                    cid_by_idx[idx] = cid
                                    if cid not in calls_map:
                                        calls_order.append(cid)
                                        calls_map[cid] = {"call_id": cid, "name": str(fn.get("name", "")), "args": ""}
                                if fn.get("arguments"):
                                    cid = cid_by_idx.get(idx)
                                    if cid and cid in calls_map:
                                        calls_map[cid]["args"] += str(fn["arguments"])
        else:
            try:
                obj = json.loads(trimmed)
            except Exception:
                return
            if not isinstance(obj, dict):
                return
            ev_name = ev or str(obj.get("type", ""))
            if ev_name == "error":
                err = obj.get("error")
                status = "error"
                error_msg = str(err.get("message")) if isinstance(err, dict) and err.get("message") else "anthropic stream error"
            elif ev_name == "message_start":
                msg = obj.get("message")
                if isinstance(msg, dict) and isinstance(msg.get("usage"), dict):
                    u = msg["usage"]
                    usage = {
                        "in": int(u.get("input_tokens", 0) or 0),
                        "out": int(u.get("output_tokens", 0) or 0),
                        "cache_read": int(u.get("cache_read_input_tokens", 0) or 0),
                    }
            elif ev_name == "content_block_start":
                idx = int(obj.get("index", 0))
                cb = obj.get("content_block")
                if isinstance(cb, dict):
                    if cb.get("type") == "tool_use":
                        cid = str(cb.get("id", ""))
                        cid_by_idx[idx] = cid
                        if cid not in calls_map:
                            calls_order.append(cid)
                            calls_map[cid] = {"call_id": cid, "name": str(cb.get("name", "")), "args": ""}
                    elif cb.get("type") == "text" and cb.get("text"):
                        emit_text(str(cb["text"]))
            elif ev_name == "content_block_delta":
                idx = int(obj.get("index", 0))
                delta = obj.get("delta")
                if isinstance(delta, dict):
                    dt = delta.get("type")
                    if dt == "text_delta" and delta.get("text"):
                        emit_text(str(delta["text"]))
                    elif dt == "input_json_delta" and delta.get("partial_json"):
                        cid = cid_by_idx.get(idx)
                        if cid and cid in calls_map:
                            calls_map[cid]["args"] += str(delta["partial_json"])
            elif ev_name == "message_delta":
                delta = obj.get("delta")
                if isinstance(delta, dict) and delta.get("stop_reason"):
                    stop_reason = str(delta["stop_reason"])
                u = obj.get("usage")
                if isinstance(u, dict):
                    if usage is None:
                        usage = {"in": 0, "out": 0, "cache_read": 0}
                    if "output_tokens" in u and u["output_tokens"] is not None:
                        usage["out"] = int(u["output_tokens"])
                    if "input_tokens" in u and u["input_tokens"] is not None:
                        usage["in"] = int(u["input_tokens"])
            elif ev_name == "message_stop":
                done_seen = True

    def drain_lines() -> None:
        nonlocal cur_event
        while True:
            nl = raw_buf.find(b"\n")
            if nl < 0:
                break
            line = bytes(raw_buf[:nl]).rstrip(b"\r").decode("utf-8", errors="replace")
            del raw_buf[: nl + 1]
            if not line:
                if data_lines:
                    handle_frame(cur_event, "\n".join(data_lines))
                    data_lines.clear()
                cur_event = ""
                if status != "ok" or done_seen:
                    return
            elif line.startswith("event:"):
                cur_event = line[6:].strip()
            elif line.startswith("data:"):
                v = line[5:]
                if v.startswith(" "):
                    v = v[1:]
                data_lines.append(v)

    last_data = time.monotonic()
    while True:
        if interrupted:
            kill_proc()
            status = "cancelled"
            break
        try:
            r, _, _ = select.select([fd], [], [], 0.1)
        except InterruptedError:
            continue
        if interrupted:
            kill_proc()
            status = "cancelled"
            break
        if not r:
            if time.monotonic() - last_data >= idle_s:
                kill_proc()
                status = "error"
                error_msg = f"no data from {provider} for {idle_s}s"
                break
            continue
        try:
            chunk = os.read(fd, 8192)
        except InterruptedError:
            continue
        except OSError:
            break
        if not chunk:
            break
        last_data = time.monotonic()
        raw_buf.extend(chunk)
        if in_headers:
            while in_headers:
                found = find_header_end(bytes(raw_buf))
                if found is None:
                    break
                hend, bstart = found
                st = parse_http_status(bytes(raw_buf[:hend]))
                del raw_buf[:bstart]
                http_status = st
                if 100 <= st < 200:
                    continue
                in_headers = False
        if not in_headers:
            if http_status < 200 or http_status >= 300:
                err_body.extend(raw_buf)
                raw_buf.clear()
            else:
                drain_lines()
                if status != "ok" or done_seen:
                    if status != "ok":
                        kill_proc()
                    break

    if status == "ok" and not in_headers and 200 <= http_status < 300 and not done_seen:
        if raw_buf:
            raw_buf.append(10)
            drain_lines()
        if data_lines:
            handle_frame(cur_event, "\n".join(data_lines))

    if prefix_printed and not ended_nl:
        write_out("\n")

    err_text = proc.stderr.read().decode("utf-8", errors="replace").strip()
    rc = proc.wait() if status == "ok" else 0

    if status == "ok":
        if interrupted:
            status = "cancelled"
        elif not in_headers and (http_status < 200 or http_status >= 300):
            status = "error"
            error_msg = extract_error(http_status, bytes(err_body))
        elif in_headers or (rc != 0 and not done_seen):
            status = "error"
            error_msg = err_text or f"transport error (curl exit {rc})"

    tool_calls = []
    for cid in calls_order:
        c = calls_map[cid]
        raw_a = c["args"].strip() or "{}"
        try:
            parsed = json.loads(raw_a)
            if not isinstance(parsed, dict):
                parsed = {}
        except Exception:
            parsed = {}
        tool_calls.append({"call_id": cid, "name": c["name"], "input": parsed})

    result = {
        "status": status,
        "error": error_msg,
        "stop_reason": "tool_use" if tool_calls else stop_reason,
        "text": "".join(text_parts),
        "usage": usage,
        "tool_calls": tool_calls,
    }
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(result, f)
    return 0


if __name__ == "__main__":
    sys.exit(main())
