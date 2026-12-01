package tinyagent

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

Tool_Ctx :: struct {
	session: ^Session,
	agent:   Agent_Kind,
}

Tool_Proc :: #type proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result

Tool_Def :: struct {
	name:         string,
	description:  string,
	input_schema: string,
	run:          Tool_Proc,
}

// Data-oriented static tool table (no interfaces/vtable boilerplate)
ALL_TOOLS := [?]Tool_Def{
	{
		name         = "bash",
		description  = "Run a shell command with bash -c. Returns stdout+stderr and exit status.",
		input_schema = `{"type":"object","properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout_s":{"type":"integer","description":"Timeout in seconds (default 120)"}},"required":["command"]}`,
		run          = tool_bash,
	},
	{
		name         = "grep",
		description  = "Search files using ripgrep (rg), respecting .gitignore.",
		input_schema = `{"type":"object","properties":{"pattern":{"type":"string","description":"Regex pattern to search for"},"path":{"type":"string","description":"Optional file or directory path"},"glob":{"type":"string","description":"Optional glob filter"},"case_insensitive":{"type":"boolean","description":"Case-insensitive search"}},"required":["pattern"]}`,
		run          = tool_grep,
	},
	{
		name         = "read",
		description  = "Read a text file with optional line offset and limit (default 2000 lines). Rejects binary files.",
		input_schema = `{"type":"object","properties":{"path":{"type":"string","description":"File path to read"},"offset":{"type":"integer","description":"Line offset to start reading from (0-based)"},"limit":{"type":"integer","description":"Maximum number of lines to read (default 2000)"}},"required":["path"]}`,
		run          = tool_read,
	},
	{
		name         = "write",
		description  = "Write content to a file, creating parent directories and overwriting if it exists.",
		input_schema = `{"type":"object","properties":{"path":{"type":"string","description":"File path to write"},"content":{"type":"string","description":"Full file contents"}},"required":["path","content"]}`,
		run          = tool_write,
	},
	{
		name         = "read_history",
		description  = "Read rendered summaries of earlier session log entries, or expand a single entry by index.",
		input_schema = `{"type":"object","properties":{"offset":{"type":"integer","description":"0-based entry index to start scanning from (default 0)"},"limit":{"type":"integer","description":"Max entries to return (default 20)"},"types":{"type":"array","items":{"type":"string"},"description":"Filter by entry types"},"role":{"type":"string","description":"Filter message entries by role"},"query":{"type":"string","description":"Case-insensitive substring filter"},"expand_index":{"type":"integer","description":"Return full JSON of this single 0-based entry index"}}}`,
		run          = tool_read_history,
	},
	{
		name         = "task_create",
		description  = "Create a new active task list for this session, archiving any existing active task list.",
		input_schema = `{"type":"object","properties":{"title":{"type":"string","description":"Task list title"},"items":{"type":"array","items":{"type":"string"},"description":"Task item descriptions"}},"required":["title","items"]}`,
		run          = tool_task_create,
	},
	{
		name         = "task_update",
		description  = "Update the status or text of an item in the active task list.",
		input_schema = `{"type":"object","properties":{"id":{"type":"string","description":"Task item id (e.g. t1)"},"status":{"type":"string","enum":["pending","in_progress","done","skipped"],"description":"New status"},"text":{"type":"string","description":"New text"}},"required":["id"]}`,
		run          = tool_task_update,
	},
	{
		name         = "task_list",
		description  = "Return the active task list formatted as markdown.",
		input_schema = `{"type":"object","properties":{}}`,
		run          = tool_task_list,
	},
	{
		name         = "task_get_active",
		description  = "Return the active task list JSON verbatim, or null if none exists.",
		input_schema = `{"type":"object","properties":{}}`,
		run          = tool_task_get_active,
	},
	{
		name         = "delegate",
		description  = "Delegate a task to a specialist sub-agent (explorer or planner) and return its final summary.",
		input_schema = `{"type":"object","properties":{"agent":{"type":"string","enum":["explorer","planner"],"description":"Target specialist agent"},"brief":{"type":"string","description":"Clear brief describing what the sub-agent should do"}},"required":["agent","brief"]}`,
		run          = nil, // intercepted in agent loop
	},
}

agent_allows_tool :: proc(agent: Agent_Kind, name: string) -> bool {
	switch agent {
	case .Explorer:
		return name == "bash" || name == "grep" || name == "read" || name == "read_history"
	case .Planner:
		return name == "grep" || name == "read" || name == "read_history" ||
			name == "task_create" || name == "task_update" || name == "task_list" ||
			name == "task_get_active" || name == "delegate"
	case .Coder:
		return true
	}
	return false
}

tools_for_agent :: proc(agent: Agent_Kind, allocator := context.allocator) -> []Tool_Def {
	list := make([dynamic]Tool_Def, allocator)
	for td in ALL_TOOLS {
		if agent_allows_tool(agent, td.name) {
			append(&list, td)
		}
	}
	return list[:]
}

find_tool_def :: proc(agent: Agent_Kind, name: string) -> (Tool_Def, bool) {
	for td in ALL_TOOLS {
		if td.name == name && agent_allows_tool(agent, name) {
			return td, true
		}
	}
	return {}, false
}

format_tools_markdown :: proc(agent: Agent_Kind, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for td in ALL_TOOLS {
		if agent_allows_tool(agent, td.name) {
			fmt.sbprintf(&b, "- `%s`: %s\n", td.name, td.description)
		}
	}
	return strings.trim_right(strings.to_string(b), "\n")
}

// ── Transcript summaries ─────────────────────────────────────────────────────

format_tool_arg_summary :: proc(tool_name, input_json: string, allocator := context.allocator) -> string {
	val, err := json.parse_string(input_json, parse_integers = true, allocator = context.temp_allocator)
	if err != nil {
		return ""
	}
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return ""
	}

	raw := ""
	switch tool_name {
	case "bash":
		raw, _ = json_get_string(obj, "command")
	case "read", "write":
		raw, _ = json_get_string(obj, "path")
	case "grep":
		pat, _ := json_get_string(obj, "pattern")
		if p, ok := json_get_string(obj, "path"); ok && len(p) > 0 {
			raw = fmt.tprintf("%s in %s", pat, p)
		} else {
			raw = pat
		}
	case "read_history":
		if ei, ok := json_get_int(obj, "expand_index"); ok {
			raw = fmt.tprintf("expand %d", ei)
		} else {
			off, _ := json_get_int(obj, "offset")
			lim, has_lim := json_get_int(obj, "limit")
			if !has_lim || lim <= 0 { lim = 20 }
			raw = fmt.tprintf("%d+%d", off, lim)
		}
	case "task_create":
		raw, _ = json_get_string(obj, "title")
	case "task_update":
		id, _ := json_get_string(obj, "id")
		if st, ok := json_get_string(obj, "status"); ok && len(st) > 0 {
			raw = fmt.tprintf("%s %s", id, st)
		} else {
			raw = fmt.tprintf("%s text", id)
		}
	case "task_list", "task_get_active":
		raw = ""
	case:
		raw = ""
	}
	return truncate_chars(raw, 80, true, allocator)
}

format_tool_result_summary :: proc(tool_name: string, res: Tool_Result, allocator := context.allocator) -> (summary: string, is_error_style: bool) {
	if res.cancelled || res.content == "[cancelled by user]" {
		return strings.clone("cancelled", allocator), false
	}
	if len(res.summary_hint) > 0 {
		return strings.clone(res.summary_hint, allocator), false
	}
	if tool_name == "bash" {
		if strings.has_prefix(res.content, "killed after ") {
			return strings.clone(first_line_truncated(res.content, 80, context.temp_allocator), allocator), false
		}
		// Extract exit=N from last line (for replay from JSONL)
		exit_str := "exit=0"
		body := res.content
		if idx := strings.last_index(res.content, "\nexit="); idx >= 0 {
			exit_str = res.content[idx + 1:]
			body = res.content[:idx + 1]
		} else if strings.has_prefix(res.content, "exit=") {
			exit_str = res.content
			body = ""
		}
		lines := count_lines_spec(body)
		return fmt.aprintf("%s · %d lines", strings.trim_space(exit_str), lines, allocator = allocator), false
	}
	if res.is_error {
		return fmt.aprintf("error: %s", first_line_truncated(res.content, 80, context.temp_allocator), allocator = allocator), true
	}

	switch tool_name {
	case "read":
		return fmt.aprintf("%d lines", count_lines_spec(res.content), allocator = allocator), false
	case "write":
		// Parse {"bytes_written": N}
		if val, err := json.parse_string(res.content, parse_integers = true, allocator = context.temp_allocator); err == nil {
			if obj, ok := val.(json.Object); ok {
				if n, ok2 := json_get_int(obj, "bytes_written"); ok2 {
					return fmt.aprintf("%d bytes", n, allocator = allocator), false
				}
			}
		}
		return fmt.aprintf("%d bytes", res.original_bytes, allocator = allocator), false
	case "grep":
		n := count_lines_spec(res.content)
		if n == 0 || strings.trim_space(res.content) == "" {
			return strings.clone("no matches", allocator), false
		}
		return fmt.aprintf("%d matches", n, allocator = allocator), false
	case "read_history":
		if strings.has_prefix(strings.trim_space(res.content), "{") {
			return strings.clone("1 entries", allocator), false
		}
		n := count_lines_spec(res.content)
		return fmt.aprintf("%d entries", n, allocator = allocator), false
	case "task_create", "task_update", "task_list", "task_get_active":
		return strings.clone("ok", allocator), false
	}
	return strings.clone("ok", allocator), false
}

// ── Subprocess execution helper (process group, /dev/null stdin, merged pipe) ─

MAX_TOOL_BYTES :: 100 * 1024
MAX_TOOL_LINES :: 2000

truncate_output :: proc(raw: []byte, allocator := context.allocator) -> (text: string, truncated: bool, orig_bytes: int) {
	orig_bytes = len(raw)
	s := string(raw)
	// Walk bytes counting lines and capping at MAX_TOOL_BYTES and MAX_TOOL_LINES
	byte_limit := len(s)
	if byte_limit > MAX_TOOL_BYTES {
		byte_limit = MAX_TOOL_BYTES
		truncated = true
	}
	lines := 0
	cut := byte_limit
	for i := 0; i < byte_limit; i += 1 {
		if s[i] == '\n' {
			lines += 1
			if lines >= MAX_TOOL_LINES {
				cut = i + 1
				if cut < len(s) {
					truncated = true
				}
				break
			}
		}
	}
	if truncated {
		return fmt.aprintf("%s\n[output truncated: %d bytes total]", s[:cut], orig_bytes, allocator = allocator), true, orig_bytes
	}
	return strings.clone(s, allocator), false, orig_bytes
}

Subproc_Result :: struct {
	output:      []byte,
	exit_code:   int,
	timed_out:   bool,
	cancelled:   bool,
	spawn_error: bool,
	err_msg:     string,
}

run_subproc_merged :: proc(argv: []cstring, timeout_s: int, allocator := context.allocator) -> Subproc_Result {
	out_pipe: [2]posix.FD
	if posix.pipe(&out_pipe) != .OK {
		return Subproc_Result{spawn_error = true, err_msg = "pipe() failed"}
	}

	child := posix.fork()
	if child < 0 {
		posix.close(out_pipe[0]); posix.close(out_pipe[1])
		return Subproc_Result{spawn_error = true, err_msg = "fork() failed"}
	}

	if child == 0 {
		// Own process group
		posix.setpgid(0, 0)
		posix.signal(.SIGINT, transmute(proc "c" (posix.Signal))posix.SIG_DFL)

		devnull := posix.open("/dev/null", {})
		if devnull >= 0 {
			posix.dup2(devnull, posix.STDIN_FILENO)
			if devnull != posix.STDIN_FILENO {
				posix.close(devnull)
			}
		}

		posix.dup2(out_pipe[1], posix.STDOUT_FILENO)
		posix.dup2(out_pipe[1], posix.STDERR_FILENO)
		posix.close(out_pipe[0])
		posix.close(out_pipe[1])

		posix.execvp(argv[0], raw_data(argv))
		posix._exit(127)
	}

	// Parent
	posix.setpgid(child, child)
	posix.close(out_pipe[1])
	g_active_child_pg = child
	defer {
		g_active_child_pg = 0
		posix.close(out_pipe[0])
	}

	kill_group :: proc(pgid: posix.pid_t, grace_ms: int) {
		posix.kill(-pgid, .SIGTERM)
		steps := grace_ms / 50
		if steps < 1 { steps = 1 }
		for i := 0; i < steps; i += 1 {
			st: c.int
			r := posix.waitpid(pgid, &st, {.NOHANG})
			if r == pgid || r < 0 {
				return
			}
			time.sleep(50 * time.Millisecond)
		}
		posix.kill(-pgid, .SIGKILL)
		st: c.int
		posix.waitpid(pgid, &st, {})
	}

	start := time.now()
	limit := time.Duration(timeout_s) * time.Second
	out_buf := make([dynamic]byte, allocator)
	chunk: [8192]byte

	for {
		if g_interrupted {
			kill_group(child, 500)
			return Subproc_Result{output = out_buf[:], cancelled = true}
		}
		if timeout_s > 0 && time.since(start) >= limit {
			kill_group(child, 2000)
			return Subproc_Result{output = out_buf[:], timed_out = true}
		}

		pfd := posix.pollfd{fd = out_pipe[0], events = {.IN}}
		rc := posix.poll(&pfd, 1, 50)
		if g_interrupted {
			kill_group(child, 500)
			return Subproc_Result{output = out_buf[:], cancelled = true}
		}
		if rc < 0 {
			if posix.errno() == .EINTR { continue }
			break
		}
		if rc == 0 {
			continue
		}

		n := posix.read(out_pipe[0], &chunk[0], len(chunk))
		if n < 0 {
			if posix.errno() == .EINTR { continue }
			break
		}
		if n == 0 {
			break
		}
		// Keep reading to avoid pipe backpressure, cap memory at 16 MB
		if len(out_buf) < 16 * 1024 * 1024 {
			append(&out_buf, ..chunk[:n])
		}
	}

	status: c.int
	for {
		r := posix.waitpid(child, &status, {})
		if r < 0 && posix.errno() == .EINTR {
			continue
		}
		break
	}

	exit_code := 1
	if posix.WIFEXITED(status) {
		exit_code = int(posix.WEXITSTATUS(status))
	} else if posix.WIFSIGNALED(status) {
		exit_code = 128 + int(posix.WTERMSIG(status))
	}

	return Subproc_Result{
		output    = out_buf[:],
		exit_code = exit_code,
	}
}

// ── Tool implementations ─────────────────────────────────────────────────────

tool_bash :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	cmd, ok := json_get_string(input, "command")
	if !ok || len(cmd) == 0 {
		return Tool_Result{content = "missing required parameter: command", is_error = true}
	}
	timeout_s, has_to := json_get_int(input, "timeout_s")
	if !has_to || timeout_s <= 0 {
		timeout_s = 120
	}

	c_cmd := strings.clone_to_cstring(cmd, context.temp_allocator)
	argv := [?]cstring{"bash", "-c", c_cmd, nil}
	sr := run_subproc_merged(argv[:], timeout_s, context.temp_allocator)

	if sr.spawn_error {
		return Tool_Result{content = sr.err_msg, is_error = true}
	}
	if sr.cancelled {
		return Tool_Result{content = "[cancelled by user]", is_error = true, cancelled = true}
	}
	if sr.timed_out {
		msg := fmt.aprintf("killed after %ds timeout", timeout_s)
		return Tool_Result{content = msg, is_error = true, summary_hint = msg}
	}

	body, trunc, orig := truncate_output(sr.output, context.temp_allocator)
	lines := count_lines_spec(string(sr.output))
	content := ""
	if len(body) == 0 {
		content = fmt.aprintf("exit=%d", sr.exit_code)
	} else if body[len(body) - 1] == '\n' {
		content = fmt.aprintf("%sexit=%d", body, sr.exit_code)
	} else {
		content = fmt.aprintf("%s\nexit=%d", body, sr.exit_code)
	}
	summary := fmt.aprintf("exit=%d · %d lines", sr.exit_code, lines)
	return Tool_Result{
		content        = content,
		is_error       = false, // non-zero exit is NOT an error per spec
		truncated      = trunc,
		original_bytes = orig,
		summary_hint   = summary,
	}
}

tool_grep :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	pattern, ok := json_get_string(input, "pattern")
	if !ok || len(pattern) == 0 {
		return Tool_Result{content = "missing required parameter: pattern", is_error = true}
	}
	path_arg, has_path := json_get_string(input, "path")
	glob_arg, has_glob := json_get_string(input, "glob")
	ci, _ := json_get_bool(input, "case_insensitive")

	// Try rg first
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, "rg", "--line-number", "--no-heading", "--color=never")
	if ci { append(&argv, "-i") }
	if has_glob && len(glob_arg) > 0 {
		append(&argv, "-g", strings.clone_to_cstring(glob_arg, context.temp_allocator))
	}
	append(&argv, "--", strings.clone_to_cstring(pattern, context.temp_allocator))
	if has_path && len(path_arg) > 0 {
		append(&argv, strings.clone_to_cstring(path_arg, context.temp_allocator))
	}
	append(&argv, nil)

	sr := run_subproc_merged(argv[:], 60, context.temp_allocator)
	if sr.exit_code == 127 {
		// Fall back to grep -R
		clear(&argv)
		append(&argv, "grep", "-R", "-n")
		if ci { append(&argv, "-i") }
		if has_glob && len(glob_arg) > 0 {
			append(&argv, strings.clone_to_cstring(fmt.tprintf("--include=%s", glob_arg), context.temp_allocator))
		}
		append(&argv, "--", strings.clone_to_cstring(pattern, context.temp_allocator))
		if has_path && len(path_arg) > 0 {
			append(&argv, strings.clone_to_cstring(path_arg, context.temp_allocator))
		} else {
			append(&argv, ".")
		}
		append(&argv, nil)
		sr = run_subproc_merged(argv[:], 60, context.temp_allocator)
	}

	if sr.cancelled {
		return Tool_Result{content = "[cancelled by user]", is_error = true, cancelled = true}
	}
	if sr.timed_out {
		return Tool_Result{content = "grep timed out", is_error = true}
	}
	if sr.exit_code >= 2 {
		msg := strings.trim_space(string(sr.output))
		if len(msg) == 0 { msg = fmt.tprintf("grep failed with exit %d", sr.exit_code) }
		return Tool_Result{content = strings.clone(msg), is_error = true}
	}

	body, trunc, orig := truncate_output(sr.output)
	return Tool_Result{
		content        = body,
		is_error       = false,
		truncated      = trunc,
		original_bytes = orig,
	}
}

tool_read :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	path, ok := json_get_string(input, "path")
	if !ok || len(path) == 0 {
		return Tool_Result{content = "missing required parameter: path", is_error = true}
	}
	offset, _ := json_get_int(input, "offset")
	if offset < 0 { offset = 0 }
	limit, has_lim := json_get_int(input, "limit")
	if !has_lim || limit <= 0 { limit = 2000 }

	if os.is_dir(path) {
		return Tool_Result{content = fmt.aprintf("cannot read directory: %s", path), is_error = true}
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return Tool_Result{content = fmt.aprintf("failed to read %s", path), is_error = true}
	}

	// Reject binary files (NUL byte in first 8KB)
	check_len := min(len(data), 8192)
	for i := 0; i < check_len; i += 1 {
		if data[i] == 0 {
			return Tool_Result{content = fmt.aprintf("cannot read binary file: %s", path), is_error = true}
		}
	}

	s := string(data)
	orig := len(data)
	if len(s) == 0 {
		return Tool_Result{content = "", is_error = false, original_bytes = 0}
	}

	// Split preserving lines cleanly without inventing an extra trailing line
	raw_lines := strings.split(s, "\n", context.temp_allocator)
	had_trailing_nl := s[len(s) - 1] == '\n'
	if had_trailing_nl && len(raw_lines) > 0 {
		raw_lines = raw_lines[:len(raw_lines) - 1]
	}

	if offset >= len(raw_lines) {
		return Tool_Result{content = "", is_error = false, original_bytes = orig}
	}
	end := min(offset + limit, len(raw_lines))
	trunc := end < len(raw_lines)

	b := strings.builder_make()
	for i := offset; i < end; i += 1 {
		strings.write_string(&b, raw_lines[i])
		if i < end - 1 || had_trailing_nl {
			strings.write_byte(&b, '\n')
		}
	}
	return Tool_Result{
		content        = strings.to_string(b),
		is_error       = false,
		truncated      = trunc,
		original_bytes = orig,
	}
}

tool_write :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	path, ok := json_get_string(input, "path")
	if !ok || len(path) == 0 {
		return Tool_Result{content = "missing required parameter: path", is_error = true}
	}
	content, ok_c := json_get_string(input, "content")
	if !ok_c {
		return Tool_Result{content = "missing required parameter: content", is_error = true}
	}

	parent := os.dir(path)
	if len(parent) > 0 && parent != "." && parent != "/" && !os.is_dir(parent) {
		if merr := os.make_directory_all(parent); merr != nil {
			return Tool_Result{content = fmt.aprintf("failed to create directory %s", parent), is_error = true}
		}
	}

	if werr := os.write_entire_file(path, content); werr != nil {
		return Tool_Result{content = fmt.aprintf("failed to write %s", path), is_error = true}
	}
	n := len(content)
	return Tool_Result{
		content        = fmt.aprintf("%s%d%s", `{"bytes_written":`, n, "}"),
		is_error       = false,
		original_bytes = n,
	}
}

@(private="file")
entry_type_string :: proc(k: Entry_Kind) -> string {
	switch k {
	case .Session_Start:  return "session_start"
	case .Message:        return "message"
	case .Tool_Use:       return "tool_use"
	case .Tool_Result:    return "tool_result"
	case .Delegate_Start: return "delegate_start"
	case .Delegate_End:   return "delegate_end"
	}
	return "unknown"
}

@(private="file")
render_history_line :: proc(idx: int, e: Log_Entry, tool_names: map[string]string, allocator := context.allocator) -> string {
	who := "-"
	preview := ""
	switch e.kind {
	case .Session_Start:
		who = "-"
		preview = fmt.tprintf("cwd=%s agent=%s model=%s", e.cwd, e.agent, e.model)
	case .Message:
		who = fmt.tprintf("%s/%s", e.agent, e.role)
		pb := strings.builder_make(context.temp_allocator)
		for blk in e.content {
			switch v in blk {
			case Content_Text:
				if strings.builder_len(pb) > 0 { strings.write_byte(&pb, ' ') }
				strings.write_string(&pb, v.text)
			case Content_Tool_Use:
				if strings.builder_len(pb) > 0 { strings.write_byte(&pb, ' ') }
				fmt.sbprintf(&pb, "[tool_use %s]", v.name)
			case Content_Tool_Result:
				if strings.builder_len(pb) > 0 { strings.write_byte(&pb, ' ') }
				strings.write_string(&pb, v.content)
			case Content_Thinking:
			}
		}
		preview = strings.to_string(pb)
	case .Tool_Use:
		who = fmt.tprintf("%s/%s", e.agent, e.tool_name)
		preview = e.input_json
	case .Tool_Result:
		tn := tool_names[e.call_id]
		if len(tn) == 0 { tn = "tool" }
		who = fmt.tprintf("%s/%s", e.agent, tn)
		preview = e.result_content
	case .Delegate_Start:
		who = fmt.tprintf("%s→%s", e.from_agent, e.to_agent)
		preview = e.brief
	case .Delegate_End:
		who = fmt.tprintf("%s→%s", e.from_agent, e.to_agent)
		preview = e.summary
	}
	short_prev := truncate_chars(preview, 200, true, context.temp_allocator)
	return fmt.aprintf("[%d] %s %s %s: %s", idx, e.ts, entry_type_string(e.kind), who, short_prev, allocator = allocator)
}

tool_read_history :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	s := ctx.session
	if ei, has_ei := json_get_int(input, "expand_index"); has_ei {
		if ei < 0 || ei >= len(s.entries) {
			return Tool_Result{content = fmt.aprintf("expand_index %d out of range (0..%d)", ei, len(s.entries) - 1), is_error = true}
		}
		raw := strings.clone(s.entries[ei].raw_line)
		return Tool_Result{content = raw, is_error = false, original_bytes = len(raw)}
	}

	offset, _ := json_get_int(input, "offset")
	if offset < 0 { offset = 0 }
	limit, has_lim := json_get_int(input, "limit")
	if !has_lim || limit <= 0 { limit = 20 }

	role_filter, _ := json_get_string(input, "role")
	query_filter, _ := json_get_string(input, "query")
	query_lower := strings.to_lower(query_filter, context.temp_allocator)

	type_filters := make([dynamic]string, context.temp_allocator)
	if arr, has_t := json_get_array(input, "types"); has_t {
		for tv in arr {
			if ts, ok := tv.(json.String); ok {
				append(&type_filters, ts)
			}
		}
	}

	// Build call_id -> tool_name map across entire log
	tool_names := make(map[string]string, context.temp_allocator)
	for e in s.entries {
		if e.kind == .Tool_Use && len(e.call_id) > 0 {
			tool_names[e.call_id] = e.tool_name
		}
	}

	b := strings.builder_make()
	matched := 0
	for i := offset; i < len(s.entries) && matched < limit; i += 1 {
		e := s.entries[i]
		if len(type_filters) > 0 {
			tname := entry_type_string(e.kind)
			found := false
			for tf in type_filters {
				if tf == tname { found = true; break }
			}
			if !found { continue }
		}
		if len(role_filter) > 0 {
			if e.kind != .Message || e.role != role_filter {
				continue
			}
		}
		rendered := render_history_line(i, e, tool_names, context.temp_allocator)
		if len(query_lower) > 0 {
			if !strings.contains(strings.to_lower(rendered, context.temp_allocator), query_lower) {
				continue
			}
		}
		if matched > 0 { strings.write_byte(&b, '\n') }
		strings.write_string(&b, rendered)
		matched += 1
	}

	out := strings.to_string(b)
	return Tool_Result{content = out, is_error = false, original_bytes = len(out)}
}

// ── Task list tools ──────────────────────────────────────────────────────────

session_task_dir :: proc(s: ^Session, allocator := context.allocator) -> string {
	sdir := sessions_dir(context.temp_allocator)
	return fmt.aprintf("%s/%s", sdir, s.id, allocator = allocator)
}

find_active_task_file :: proc(s: ^Session, allocator := context.allocator) -> (path: string, found: bool) {
	tdir := session_task_dir(s, context.temp_allocator)
	if !os.is_dir(tdir) {
		return "", false
	}
	fis, err := os.read_all_directory_by_path(tdir, context.temp_allocator)
	if err != nil {
		return "", false
	}
	best := ""
	for fi in fis {
		if fi.type == .Regular && strings.has_prefix(fi.name, "tasks-") && strings.has_suffix(fi.name, ".json") {
			best = fi.name
		}
	}
	if len(best) == 0 {
		return "", false
	}
	return fmt.aprintf("%s/%s", tdir, best, allocator = allocator), true
}

serialize_task_list :: proc(tl: Task_List, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n  \"id\": ")
	write_json_string(&b, tl.id)
	strings.write_string(&b, ",\n  \"session_id\": ")
	write_json_string(&b, tl.session_id)
	strings.write_string(&b, ",\n  \"created_at\": ")
	write_json_string(&b, tl.created_at)
	strings.write_string(&b, ",\n  \"updated_at\": ")
	write_json_string(&b, tl.updated_at)
	strings.write_string(&b, ",\n  \"title\": ")
	write_json_string(&b, tl.title)
	strings.write_string(&b, ",\n  \"items\": [\n")
	for item, i in tl.items {
		strings.write_string(&b, "    { \"id\": ")
		write_json_string(&b, item.id)
		strings.write_string(&b, ", \"status\": ")
		write_json_string(&b, task_status_name(item.status))
		strings.write_string(&b, ", \"text\": ")
		write_json_string(&b, item.text)
		strings.write_string(&b, i + 1 < len(tl.items) ? " },\n" : " }\n")
	}
	strings.write_string(&b, "  ]\n}\n")
	return strings.to_string(b)
}

parse_task_list :: proc(data: string, allocator := context.allocator) -> (tl: Task_List, ok: bool) {
	val, err := json.parse_string(data, parse_integers = true, allocator = context.temp_allocator)
	if err != nil { return {}, false }
	obj, is_obj := val.(json.Object)
	if !is_obj { return {}, false }

	id, _         := json_get_string(obj, "id")
	session_id, _ := json_get_string(obj, "session_id")
	created_at, _ := json_get_string(obj, "created_at")
	updated_at, _ := json_get_string(obj, "updated_at")
	title, _      := json_get_string(obj, "title")

	tl = Task_List{
		id         = strings.clone(id, allocator),
		session_id = strings.clone(session_id, allocator),
		created_at = strings.clone(created_at, allocator),
		updated_at = strings.clone(updated_at, allocator),
		title      = strings.clone(title, allocator),
		items      = make([dynamic]Task_Item, allocator),
	}
	if arr, has := json_get_array(obj, "items"); has {
		for iv in arr {
			io, is_io := iv.(json.Object)
			if !is_io { continue }
			iid, _ := json_get_string(io, "id")
			ist, _ := json_get_string(io, "status")
			itx, _ := json_get_string(io, "text")
			st, _ := parse_task_status(ist)
			append(&tl.items, Task_Item{
				id     = strings.clone(iid, allocator),
				status = st,
				text   = strings.clone(itx, allocator),
			})
		}
	}
	return tl, true
}

format_task_list_markdown :: proc(tl: Task_List, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for item, i in tl.items {
		if i > 0 { strings.write_byte(&b, '\n') }
		mark := " "
		switch item.status {
		case .Pending:     mark = " "
		case .In_Progress: mark = "~"
		case .Done:        mark = "x"
		case .Skipped:     mark = "-"
		}
		fmt.sbprintf(&b, "- [%s] %s %s", mark, item.id, item.text)
	}
	return strings.to_string(b)
}

get_active_task_markdown :: proc(s: ^Session, allocator := context.allocator) -> string {
	path, found := find_active_task_file(s, context.temp_allocator)
	if !found {
		return strings.clone("none", allocator)
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return strings.clone("none", allocator)
	}
	tl, ok := parse_task_list(string(data), context.temp_allocator)
	if !ok {
		return strings.clone("none", allocator)
	}
	return format_task_list_markdown(tl, allocator)
}

tool_task_create :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	title, ok := json_get_string(input, "title")
	if !ok || len(title) == 0 {
		return Tool_Result{content = "missing required parameter: title", is_error = true}
	}
	items_arr, ok_i := json_get_array(input, "items")
	if !ok_i {
		return Tool_Result{content = "missing required parameter: items", is_error = true}
	}

	tdir := session_task_dir(ctx.session, context.temp_allocator)
	ensure_private_dir(tdir)

	// Archive any existing active task file unchanged
	if old_path, found := find_active_task_file(ctx.session, context.temp_allocator); found {
		arch_dir := fmt.tprintf("%s/archive", tdir)
		ensure_private_dir(arch_dir)
		fname := os.base(old_path)
		dst := fmt.tprintf("%s/%s", arch_dir, fname)
		os.rename(old_path, dst)
	}

	now := now_rfc3339_ms(context.temp_allocator)
	uid := generate_uuid(context.temp_allocator)
	tl := Task_List{
		id         = uid,
		session_id = ctx.session.id,
		created_at = now,
		updated_at = now,
		title      = title,
		items      = make([dynamic]Task_Item, context.temp_allocator),
	}
	for iv, idx in items_arr {
		if txt, is_s := iv.(json.String); is_s {
			append(&tl.items, Task_Item{
				id     = fmt.tprintf("t%d", idx + 1),
				status = .Pending,
				text   = txt,
			})
		}
	}

	new_path := fmt.tprintf("%s/tasks-%s.json", tdir, uid)
	raw := serialize_task_list(tl, context.temp_allocator)
	if werr := os.write_entire_file(new_path, raw, {.Read_User, .Write_User}); werr != nil {
		return Tool_Result{content = fmt.aprintf("failed to write task file: %s", new_path), is_error = true}
	}
	md := format_task_list_markdown(tl)
	return Tool_Result{content = md, is_error = false, original_bytes = len(md)}
}

tool_task_update :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	id, ok := json_get_string(input, "id")
	if !ok || len(id) == 0 {
		return Tool_Result{content = "missing required parameter: id", is_error = true}
	}
	path, found := find_active_task_file(ctx.session, context.temp_allocator)
	if !found {
		return Tool_Result{content = "no active task list", is_error = true}
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return Tool_Result{content = "failed to read active task list", is_error = true}
	}
	tl, pok := parse_task_list(string(data), context.temp_allocator)
	if !pok {
		return Tool_Result{content = "corrupt active task list", is_error = true}
	}

	item_idx := -1
	for item, i in tl.items {
		if item.id == id {
			item_idx = i
			break
		}
	}
	if item_idx < 0 {
		return Tool_Result{content = fmt.aprintf("task not found: %s", id), is_error = true}
	}

	if st_str, has_st := json_get_string(input, "status"); has_st && len(st_str) > 0 {
		st, valid := parse_task_status(st_str)
		if !valid {
			return Tool_Result{content = fmt.aprintf("invalid status: %s", st_str), is_error = true}
		}
		tl.items[item_idx].status = st
	}
	if tx_str, has_tx := json_get_string(input, "text"); has_tx && len(tx_str) > 0 {
		tl.items[item_idx].text = tx_str
	}
	tl.updated_at = now_rfc3339_ms(context.temp_allocator)

	raw := serialize_task_list(tl, context.temp_allocator)
	if werr := os.write_entire_file(path, raw, {.Read_User, .Write_User}); werr != nil {
		return Tool_Result{content = "failed to save task list", is_error = true}
	}
	md := format_task_list_markdown(tl)
	return Tool_Result{content = md, is_error = false, original_bytes = len(md)}
}

tool_task_list :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	path, found := find_active_task_file(ctx.session, context.temp_allocator)
	if !found {
		return Tool_Result{content = "no active task list", is_error = false}
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return Tool_Result{content = "failed to read active task list", is_error = true}
	}
	tl, pok := parse_task_list(string(data), context.temp_allocator)
	if !pok {
		return Tool_Result{content = "corrupt active task list", is_error = true}
	}
	md := format_task_list_markdown(tl)
	return Tool_Result{content = md, is_error = false, original_bytes = len(md)}
}

tool_task_get_active :: proc(ctx: ^Tool_Ctx, input: json.Object) -> Tool_Result {
	path, found := find_active_task_file(ctx.session, context.temp_allocator)
	if !found {
		return Tool_Result{content = "null", is_error = false, original_bytes = 4}
	}
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return Tool_Result{content = "failed to read active task list", is_error = true}
	}
	s := string(data)
	return Tool_Result{content = s, is_error = false, original_bytes = len(s)}
}
