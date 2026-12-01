#!/usr/bin/env python3
"""Small atomic operations invoked by Just recipes (ULID, JSONL append, file/task tools, formatting)."""
import datetime
import glob
import json
import os
import shutil
import subprocess
import sys
import time
import uuid

CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


def ulid() -> str:
    v = (int(time.time() * 1000) << 80) | int.from_bytes(os.urandom(10), "big")
    return "".join(CROCKFORD[(v >> (5 * (25 - i))) & 31] for i in range(26))


def now_ts() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def fmt_count(n: int) -> str:
    if n < 1000:
        return str(n)
    if n < 1_000_000:
        t = (n + 50) // 100
        if t >= 10_000:
            m = (n + 50_000) // 100_000
            return f"{m // 10}M" if m % 10 == 0 else f"{m // 10}.{m % 10}M"
        return f"{t // 10}k" if t % 10 == 0 else f"{t // 10}.{t % 10}k"
    m = (n + 50_000) // 100_000
    return f"{m // 10}M" if m % 10 == 0 else f"{m // 10}.{m % 10}M"


def count_lines_spec(s: str) -> int:
    if not s:
        return 0
    return s.count("\n") + (0 if s.endswith("\n") else 1)


def fl80(s: str) -> str:
    line = (s.splitlines()[0] if s else "").replace("\r", " ")
    return line[:79] + "…" if len(line) > 80 else line


def append_jsonl(sfile: str, obj: dict) -> None:
    os.makedirs(os.path.dirname(sfile), mode=0o700, exist_ok=True)
    fd = os.open(sfile, os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o600)
    os.write(fd, (json.dumps(obj, separators=(",", ":")) + "\n").encode("utf-8"))
    os.close(fd)


def cmd_ulid(_args: list[str]) -> int:
    print(ulid())
    return 0


def cmd_render_prompt(args: list[str]) -> int:
    agent, model, cwd, branch, sfile, cat_path, out_path = args
    tmpl = os.environ.get("TA_PROMPT_TMPL", "")
    cat = json.loads(open(cat_path, encoding="utf-8").read())
    tools_md = "\n".join(f"- `{t['name']}`: {t['description']}" for t in cat if agent in t["agents"])
    task_md = "none"
    if sfile:
        tdir = sfile[:-6] if sfile.endswith(".jsonl") else sfile
        if os.path.isdir(tdir):
            files = sorted(glob.glob(os.path.join(tdir, "tasks-*.json")))
            if files:
                try:
                    tl = json.loads(open(files[-1], encoding="utf-8").read())
                    marks = {"done": "x", "in_progress": "~", "skipped": "-", "pending": " "}
                    task_md = "\n".join(
                        f"- [{marks.get(it.get('status', 'pending'), ' ')}] {it['id']} {it['text']}"
                        for it in tl.get("items", [])
                    )
                except Exception:
                    pass
    today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    s = (
        tmpl.replace("{{pwd}}", cwd)
        .replace("{{git_branch}}", branch if branch else "no git branch")
        .replace("{{date}}", today)
        .replace("{{model}}", model)
        .replace("{{tools}}", tools_md)
        .replace("{{task}}", task_md)
        .replace("{{observations}}", "")
    )
    open(out_path, "w", encoding="utf-8").write(s)
    return 0


def cmd_status_line(args: list[str]) -> int:
    cwd, agent, model, sfile, win_s, color_s, out_path = args
    win = int(win_s)
    use_color = color_s == "1"
    used = 0
    if sfile and os.path.isfile(sfile):
        for line in open(sfile, encoding="utf-8", errors="replace"):
            line = line.strip()
            if not line:
                continue
            try:
                e = json.loads(line)
            except Exception:
                continue
            if (
                e.get("type") == "message"
                and e.get("role") == "assistant"
                and e.get("agent") == agent
                and isinstance(e.get("usage"), dict)
            ):
                used = int(e["usage"].get("in", 0) or 0) + int(e["usage"].get("out", 0) or 0)
    home = os.environ.get("HOME", "").rstrip("/")
    short = cwd
    if home and cwd == home:
        short = "~"
    elif home and cwd.startswith(home + "/"):
        short = "~" + cwd[len(home) :]
    st = f"{short} · {agent} · {model} · {fmt_count(used)}/{fmt_count(win)}"
    open(out_path, "w", encoding="utf-8").write(st)
    if use_color:
        sys.stdout.write(f"\x1b[90m{st}\x1b[0m\n")
    else:
        sys.stdout.write(f"{st}\n")
    sys.stdout.flush()
    return 0


def cmd_log_user(args: list[str]) -> int:
    sfile, agent, model, cwd, branch, ppath = args
    if not os.path.exists(sfile):
        os.makedirs(os.path.dirname(sfile), mode=0o700, exist_ok=True)
        append_jsonl(
            sfile,
            {
                "type": "session_start",
                "id": ulid(),
                "ts": now_ts(),
                "cwd": cwd,
                "git_branch": branch or None,
                "agent": agent,
                "model": model,
            },
        )
    txt = open(ppath, encoding="utf-8").read()
    append_jsonl(
        sfile,
        {
            "type": "message",
            "id": ulid(),
            "ts": now_ts(),
            "role": "user",
            "agent": agent,
            "content": [{"type": "text", "text": txt}],
        },
    )
    return 0


def cmd_log_assistant(args: list[str]) -> int:
    sfile, agent, spath, lt_path = args
    d = json.loads(open(spath, encoding="utf-8").read())
    if d.get("status") == "cancelled":
        if d.get("text"):
            append_jsonl(
                sfile,
                {
                    "type": "message",
                    "id": ulid(),
                    "ts": now_ts(),
                    "role": "assistant",
                    "agent": agent,
                    "content": [{"type": "text", "text": d["text"]}],
                    "stop_reason": "cancelled",
                },
            )
        return 0
    blks = []
    if d.get("text"):
        blks.append({"type": "text", "text": d["text"]})
        open(lt_path, "w", encoding="utf-8").write(d["text"])
    for c in d.get("tool_calls", []):
        blks.append({"type": "tool_use", "id": c["call_id"], "name": c["name"], "input": c["input"]})
    if blks:
        ent = {"type": "message", "id": ulid(), "ts": now_ts(), "role": "assistant", "agent": agent, "content": blks}
        if d.get("usage"):
            ent["usage"] = d["usage"]
        ent["stop_reason"] = d["stop_reason"]
        append_jsonl(sfile, ent)
    return 0


def cmd_log_tool_use(args: list[str]) -> int:
    sfile, agent, cid, tname, ipath = args
    inp = json.loads(open(ipath, encoding="utf-8").read())
    append_jsonl(
        sfile,
        {"type": "tool_use", "id": ulid(), "ts": now_ts(), "agent": agent, "call_id": cid, "name": tname, "input": inp},
    )
    return 0


def cmd_log_tool_result(args: list[str]) -> int:
    sfile, agent, cid, opath = args
    r = json.loads(open(opath, encoding="utf-8").read())
    append_jsonl(
        sfile,
        {
            "type": "tool_result",
            "id": ulid(),
            "ts": now_ts(),
            "agent": agent,
            "call_id": cid,
            "is_error": bool(r.get("is_error", False)),
            "content": str(r.get("content", "")),
            "truncated": bool(r.get("truncated", False)),
            "original_bytes": int(r.get("original_bytes", 0)),
        },
    )
    return 0


def cmd_log_delegate_start(args: list[str]) -> int:
    sfile, caller, target, cid = args
    brief = os.environ.get("brief", "")
    append_jsonl(
        sfile,
        {
            "type": "delegate_start",
            "id": ulid(),
            "ts": now_ts(),
            "from": caller,
            "to": target,
            "parent_call_id": cid,
            "brief": brief,
        },
    )
    append_jsonl(
        sfile,
        {
            "type": "message",
            "id": ulid(),
            "ts": now_ts(),
            "role": "user",
            "agent": target,
            "content": [{"type": "text", "text": brief}],
        },
    )
    return 0


def cmd_log_delegate_end(args: list[str]) -> int:
    sfile, caller, target, cid, lt_path, opath, uc = args
    summary = open(lt_path, encoding="utf-8").read() if os.path.exists(lt_path) else ""
    append_jsonl(
        sfile,
        {
            "type": "delegate_end",
            "id": ulid(),
            "ts": now_ts(),
            "from": caller,
            "to": target,
            "parent_call_id": cid,
            "summary": summary,
        },
    )
    n = len(summary.encode("utf-8"))
    if uc == "1":
        sys.stdout.write(f"  \x1b[35m∘ delegate → {n} chars\x1b[0m\n")
    else:
        sys.stdout.write(f"  ∘ delegate → {n} chars\n")
    sys.stdout.flush()
    open(opath, "w", encoding="utf-8").write(
        json.dumps({"content": summary, "is_error": False, "truncated": False, "original_bytes": n, "summary_hint": "", "cancelled": False})
    )
    return 0


def cmd_print_tool_call(args: list[str]) -> int:
    tname, ipath, uc = args
    inp = json.loads(open(ipath, encoding="utf-8").read())
    if tname == "bash":
        raw = str(inp.get("command", ""))
    elif tname in ("read", "write"):
        raw = str(inp.get("path", ""))
    elif tname == "grep":
        raw = str(inp.get("pattern", ""))
        if inp.get("path"):
            raw += f" in {inp['path']}"
    elif tname == "read_history":
        if inp.get("expand_index") is not None:
            raw = f"expand {inp['expand_index']}"
        else:
            raw = f"{inp.get('offset', 0)}+{inp.get('limit', 20)}"
    elif tname == "task_create":
        raw = str(inp.get("title", ""))
    elif tname == "task_update":
        raw = f"{inp.get('id', '')} {inp.get('status') or 'text'}"
    else:
        raw = ""
    raw = raw.replace("\r", " ").replace("\n", " ")
    if len(raw) > 80:
        raw = raw[:79] + "…"
    if uc == "1":
        sys.stdout.write(f"  \x1b[33m⊙ {tname}({raw})\x1b[0m\n")
    else:
        sys.stdout.write(f"  ⊙ {tname}({raw})\n")
    sys.stdout.flush()
    return 0


def cmd_print_tool_result(args: list[str]) -> int:
    tname, opath, uc = args
    r = json.loads(open(opath, encoding="utf-8").read())
    c = r.get("content", "")
    err_style = False
    if r.get("cancelled") or c == "[cancelled by user]":
        sum_s = "cancelled"
    elif r.get("summary_hint"):
        sum_s = r["summary_hint"]
    elif tname == "bash":
        sum_s = fl80(c) if c.startswith("killed after ") else f"exit=0 · {count_lines_spec(c)} lines"
    elif r.get("is_error"):
        sum_s = f"error: {fl80(c)}"
        err_style = True
    elif tname == "read":
        sum_s = f"{count_lines_spec(c)} lines"
    elif tname == "write":
        try:
            n = json.loads(c).get("bytes_written", r.get("original_bytes", 0))
        except Exception:
            n = r.get("original_bytes", 0)
        sum_s = f"{n} bytes"
    elif tname == "grep":
        n = count_lines_spec(c)
        sum_s = "no matches" if (n == 0 or not c.strip()) else f"{n} matches"
    elif tname == "read_history":
        sum_s = "1 entries" if c.lstrip().startswith("{") else f"{count_lines_spec(c)} entries"
    else:
        sum_s = "ok"
    if uc == "1":
        sys.stdout.write(f"    \x1b[{'31' if err_style else '90'}m→ {sum_s}\x1b[0m\n")
    else:
        sys.stdout.write(f"    → {sum_s}\n")
    sys.stdout.flush()
    return 0


def cmd_debug_curl(args: list[str]) -> int:
    prov, url, body_path, ec_path = args
    key = os.environ.get("ANTHROPIC_API_KEY", "") if prov == "anthropic" else os.environ.get("OPENAI_API_KEY", "")
    cq = lambda s: '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'
    lines = [f"url = {cq(url)}", 'header = "Content-Type: application/json"', 'header = "Expect:"']
    if prov == "anthropic":
        lines += [f"header = {cq('x-api-key: ' + key)}", 'header = "anthropic-version: 2023-06-01"']
    else:
        lines += [f"header = {cq('Authorization: Bearer ' + key)}"]
    lines.append(f"data-binary = {cq('@' + body_path)}")
    p = subprocess.run(
        ["curl", "-sS", "-i", "--connect-timeout", "30", "-K", "-"],
        input=("\n".join(lines) + "\n").encode("utf-8"),
        capture_output=True,
    )
    if p.returncode != 0:
        os.write(3, f"error: {p.stderr.decode(errors='replace').strip() or 'curl failed'}\n".encode())
        open(ec_path, "w").write("1")
        return 1
    rem = p.stdout
    st = 0
    while True:
        i1 = rem.find(b"\r\n\r\n")
        i2 = rem.find(b"\n\n")
        if i1 >= 0 and (i2 < 0 or i1 < i2):
            h, b = i1, i1 + 4
        elif i2 >= 0:
            h, b = i2, i2 + 2
        else:
            break
        parts = rem[:h].split(b"\n", 1)[0].decode("latin-1").split()
        st = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0
        rem = rem[b:]
        if 100 <= st < 200:
            continue
        break
    if st < 200 or st >= 300:
        os.write(3, f"error: HTTP {st}: {rem.decode(errors='replace')[:200]}\n".encode())
        open(ec_path, "w").write("1")
        return 1
    os.write(3, rem + (b"" if rem.endswith(b"\n") else b"\n"))
    open(ec_path, "w").write("0")
    return 0


def cmd_tool_grep(args: list[str]) -> int:
    runner, ppath, opath = args
    pat = os.environ.get("pattern", "")
    path = os.environ.get("path", "")
    glob_pat = os.environ.get("glob_pat", "")
    ci = os.environ.get("case_insensitive", "false") == "true"
    if not pat:
        open(opath, "w").write(json.dumps({"content": "missing required parameter: pattern", "is_error": True, "truncated": False, "original_bytes": 0, "summary_hint": "", "cancelled": False}))
        return 0
    argv = ["rg", "--line-number", "--no-heading", "--color=never"]
    if ci:
        argv.append("-i")
    if glob_pat:
        argv += ["-g", glob_pat]
    argv += ["--", pat]
    if path:
        argv.append(path)
    subprocess.run([runner, "60", ppath] + argv)
    r = json.loads(open(ppath, encoding="utf-8").read())
    if r.get("spawn_error") or r.get("exit_code") == 127:
        argv = ["grep", "-R", "-n"]
        if ci:
            argv.append("-i")
        if glob_pat:
            argv.append(f"--include={glob_pat}")
        argv += ["--", pat, path or "."]
        subprocess.run([runner, "60", ppath] + argv)
        r = json.loads(open(ppath, encoding="utf-8").read())
    if r.get("cancelled"):
        out = {"content": "[cancelled by user]", "is_error": True, "truncated": False, "original_bytes": 0, "summary_hint": "cancelled", "cancelled": True}
    elif r.get("timed_out"):
        out = {"content": "grep timed out", "is_error": True, "truncated": False, "original_bytes": 0, "summary_hint": "", "cancelled": False}
    elif r.get("exit_code", 0) >= 2:
        out = {"content": r.get("body", "").strip() or f"grep failed with exit {r['exit_code']}", "is_error": True, "truncated": False, "original_bytes": 0, "summary_hint": "", "cancelled": False}
    else:
        out = {"content": r.get("body", ""), "is_error": False, "truncated": r.get("truncated", False), "original_bytes": r.get("original_bytes", 0), "summary_hint": "", "cancelled": False}
    open(opath, "w", encoding="utf-8").write(json.dumps(out))
    return 0


def cmd_tool_read(args: list[str]) -> int:
    (opath,) = args
    path = os.environ.get("path", "")
    try:
        off = max(0, int(os.environ.get("offset", "0") or "0"))
    except ValueError:
        off = 0
    try:
        lim = int(os.environ.get("limit", "2000") or "2000")
    except ValueError:
        lim = 2000
    if lim <= 0:
        lim = 2000
    emit = lambda c, err=False, tr=False, ob=0: open(opath, "w", encoding="utf-8").write(
        json.dumps({"content": c, "is_error": err, "truncated": tr, "original_bytes": ob, "summary_hint": "", "cancelled": False})
    )
    if not path:
        emit("missing required parameter: path", True); return 0
    if os.path.isdir(path):
        emit(f"cannot read directory: {path}", True); return 0
    try:
        data = open(path, "rb").read()
    except OSError:
        emit(f"failed to read {path}", True); return 0
    if b"\x00" in data[:8192]:
        emit(f"cannot read binary file: {path}", True); return 0
    lines = data.decode("utf-8", errors="replace").splitlines(keepends=True)
    emit("".join(lines[off : off + lim]), False, off + lim < len(lines), len(data))
    return 0


def cmd_tool_write(args: list[str]) -> int:
    (opath,) = args
    path = os.environ.get("path", "")
    has_content = os.environ.get("has_content", "1") == "1"
    content = os.environ.get("content", "")
    emit = lambda c, err=False, ob=0: open(opath, "w", encoding="utf-8").write(
        json.dumps({"content": c, "is_error": err, "truncated": False, "original_bytes": ob, "summary_hint": "", "cancelled": False})
    )
    if not path:
        emit("missing required parameter: path", True); return 0
    if not has_content:
        emit("missing required parameter: content", True); return 0
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    b = content.encode("utf-8")
    try:
        with open(path, "wb") as f:
            f.write(b)
    except OSError:
        emit(f"failed to write {path}", True); return 0
    emit(json.dumps({"bytes_written": len(b)}, separators=(",", ":")), False, len(b))
    return 0


def cmd_tool_task_create(args: list[str]) -> int:
    sfile, sid, opath = args
    title = os.environ.get("title", "")
    items_raw = os.environ.get("items_json", "")
    emit = lambda c, err=False: open(opath, "w", encoding="utf-8").write(
        json.dumps({"content": c, "is_error": err, "truncated": False, "original_bytes": len(c.encode()), "summary_hint": "", "cancelled": False})
    )
    if not title:
        emit("missing required parameter: title", True); return 0
    try:
        items = json.loads(items_raw)
    except Exception:
        items = None
    if not isinstance(items, list):
        emit("missing required parameter: items", True); return 0
    tdir = sfile[:-6] if sfile.endswith(".jsonl") else sfile
    os.makedirs(tdir, mode=0o700, exist_ok=True)
    for old in glob.glob(os.path.join(tdir, "tasks-*.json")):
        arch = os.path.join(tdir, "archive")
        os.makedirs(arch, mode=0o700, exist_ok=True)
        shutil.move(old, os.path.join(arch, os.path.basename(old)))
    uid = str(uuid.uuid4())
    now = now_ts()
    tl = {
        "id": uid,
        "session_id": sid,
        "created_at": now,
        "updated_at": now,
        "title": title,
        "items": [{"id": f"t{i + 1}", "status": "pending", "text": str(t)} for i, t in enumerate(items)],
    }
    fd = os.open(os.path.join(tdir, f"tasks-{uid}.json"), os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
    os.write(fd, (json.dumps(tl, indent=2) + "\n").encode("utf-8"))
    os.close(fd)
    emit("\n".join(f"- [ ] {it['id']} {it['text']}" for it in tl["items"]))
    return 0


def cmd_tool_task_update(args: list[str]) -> int:
    sfile, opath = args
    tid = os.environ.get("id", "")
    status = os.environ.get("status", "")
    text = os.environ.get("text", "")
    emit = lambda c, err=False: open(opath, "w", encoding="utf-8").write(
        json.dumps({"content": c, "is_error": err, "truncated": False, "original_bytes": len(c.encode()), "summary_hint": "", "cancelled": False})
    )
    if not tid:
        emit("missing required parameter: id", True); return 0
    tdir = sfile[:-6] if sfile.endswith(".jsonl") else sfile
    files = sorted(glob.glob(os.path.join(tdir, "tasks-*.json"))) if os.path.isdir(tdir) else []
    if not files:
        emit("no active task list", True); return 0
    tl = json.loads(open(files[-1], encoding="utf-8").read())
    item = next((it for it in tl.get("items", []) if it["id"] == tid), None)
    if not item:
        emit(f"task not found: {tid}", True); return 0
    if status:
        if status not in ("pending", "in_progress", "done", "skipped"):
            emit(f"invalid status: {status}", True); return 0
        item["status"] = status
    if text:
        item["text"] = text
    tl["updated_at"] = now_ts()
    open(files[-1], "w", encoding="utf-8").write(json.dumps(tl, indent=2) + "\n")
    marks = {"done": "x", "in_progress": "~", "skipped": "-", "pending": " "}
    emit("\n".join(f"- [{marks.get(it['status'], ' ')}] {it['id']} {it['text']}" for it in tl["items"]))
    return 0


def cmd_resolve_resume(args: list[str]) -> int:
    spec = args[0]
    sdir = os.path.join(os.environ.get("HOME", "/"), ".tinyagent", "sessions")
    if not os.path.isdir(sdir):
        return 1
    files = [f for f in os.listdir(sdir) if f.endswith(".jsonl") and os.path.isfile(os.path.join(sdir, f))]
    if not files:
        return 1
    chosen = None
    if spec == "last":
        files.sort(key=lambda f: (os.stat(os.path.join(sdir, f)).st_mtime_ns, f), reverse=True)
        chosen = files[0]
    else:
        clean = spec[:-6] if spec.endswith(".jsonl") else spec
        if f"{clean}.jsonl" in files:
            chosen = f"{clean}.jsonl"
        else:
            matches = [f for f in files if f.startswith(clean)]
            if len(matches) == 1:
                chosen = matches[0]
    if not chosen:
        return 1
    path = os.path.join(sdir, chosen)
    meta = {"path": path, "id": chosen[:-6], "agent": "coder", "cwd": "", "git_branch": ""}
    for line in open(path, encoding="utf-8", errors="replace"):
        line = line.strip()
        if not line:
            continue
        try:
            e = json.loads(line)
        except Exception:
            continue
        if e.get("type") == "session_start":
            meta["agent"] = e.get("agent") or "coder"
            meta["cwd"] = e.get("cwd") or ""
            meta["git_branch"] = e.get("git_branch") or ""
            break
    print(json.dumps(meta))
    return 0


CMDS = {
    "ulid": cmd_ulid,
    "render_prompt": cmd_render_prompt,
    "status_line": cmd_status_line,
    "log_user": cmd_log_user,
    "log_assistant": cmd_log_assistant,
    "log_tool_use": cmd_log_tool_use,
    "log_tool_result": cmd_log_tool_result,
    "log_delegate_start": cmd_log_delegate_start,
    "log_delegate_end": cmd_log_delegate_end,
    "print_tool_call": cmd_print_tool_call,
    "print_tool_result": cmd_print_tool_result,
    "debug_curl": cmd_debug_curl,
    "tool_grep": cmd_tool_grep,
    "tool_read": cmd_tool_read,
    "tool_write": cmd_tool_write,
    "tool_task_create": cmd_tool_task_create,
    "tool_task_update": cmd_tool_task_update,
    "resolve_resume": cmd_resolve_resume,
}


if __name__ == "__main__":
    fn = CMDS.get(sys.argv[1])
    if not fn:
        sys.exit(2)
    sys.exit(fn(sys.argv[2:]))
