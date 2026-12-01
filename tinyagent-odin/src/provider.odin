package tinyagent

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Normalized request message (provider-neutral, already repaired)
Req_Message :: struct {
	role:   string, // "user" | "assistant"
	blocks: [dynamic]Content_Block,
}

Stream_Status :: enum {
	OK,
	Cancelled,
	Idle_Timeout,
	Error,
}

Stream_Outcome :: struct {
	status:    Stream_Status,
	error_msg: string,
	stop:      Delta_Stop,
}

Delta_Callback :: #type proc(user_data: rawptr, delta: Delta)

// Write curl config escaping backslashes and quotes
@(private="file")
write_curl_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		if ch == '\\' || ch == '"' {
			strings.write_byte(b, '\\')
		}
		strings.write_byte(b, ch)
	}
	strings.write_byte(b, '"')
}

@(private="file")
build_openai_payload :: proc(
	cfg: ^Config,
	model: string,
	system_prompt: string,
	messages: []Req_Message,
	tools: []Tool_Def,
	stream: bool,
	max_tokens: int,
	allocator := context.allocator,
) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"model":`)
	write_json_string(&b, model)
	strings.write_string(&b, `,"stream":`)
	strings.write_string(&b, stream ? "true" : "false")
	if stream {
		strings.write_string(&b, `,"stream_options":{"include_usage":true}`)
	}
	fmt.sbprintf(&b, `,"max_completion_tokens":%d`, max_tokens)
	if len(cfg.reasoning_effort) > 0 {
		strings.write_string(&b, `,"reasoning_effort":`)
		write_json_string(&b, cfg.reasoning_effort)
	}

	strings.write_string(&b, `,"messages":[`)
	// System message
	strings.write_string(&b, `{"role":"system","content":`)
	write_json_string(&b, system_prompt)
	strings.write_byte(&b, '}')

	for msg in messages {
		if msg.role == "user" {
			// Emit any tool_result blocks as role: "tool", and text blocks as role: "user"
			text_buf := strings.builder_make(context.temp_allocator)
			for blk in msg.blocks {
				switch v in blk {
				case Content_Tool_Result:
					strings.write_string(&b, `,{"role":"tool","tool_call_id":`)
					write_json_string(&b, v.tool_use_id)
					strings.write_string(&b, `,"content":`)
					if v.is_error {
						err_txt := fmt.tprintf("Error: %s", v.content)
						write_json_string(&b, err_txt)
					} else {
						write_json_string(&b, v.content)
					}
					strings.write_byte(&b, '}')
				case Content_Text:
					strings.write_string(&text_buf, v.text)
				case Content_Tool_Use, Content_Thinking:
				}
			}
			user_txt := strings.to_string(text_buf)
			if len(user_txt) > 0 {
				strings.write_string(&b, `,{"role":"user","content":`)
				write_json_string(&b, user_txt)
				strings.write_byte(&b, '}')
			}
		} else if msg.role == "assistant" {
			text_buf := strings.builder_make(context.temp_allocator)
			tool_calls := make([dynamic]Content_Tool_Use, context.temp_allocator)
			for blk in msg.blocks {
				switch v in blk {
				case Content_Text:
					strings.write_string(&text_buf, v.text)
				case Content_Tool_Use:
					append(&tool_calls, v)
				case Content_Tool_Result, Content_Thinking:
				}
			}
			asst_txt := strings.to_string(text_buf)
			strings.write_string(&b, `,{"role":"assistant","content":`)
			if len(asst_txt) > 0 {
				write_json_string(&b, asst_txt)
			} else if len(tool_calls) > 0 {
				strings.write_string(&b, "null")
			} else {
				strings.write_string(&b, `""`)
			}
			if len(tool_calls) > 0 {
				strings.write_string(&b, `,"tool_calls":[`)
				for tc, i in tool_calls {
					if i > 0 { strings.write_byte(&b, ',') }
					strings.write_string(&b, `{"id":`)
					write_json_string(&b, tc.id)
					strings.write_string(&b, `,"type":"function","function":{"name":`)
					write_json_string(&b, tc.name)
					strings.write_string(&b, `,"arguments":`)
					args_json := len(tc.input_json) > 0 ? tc.input_json : "{}"
					write_json_string(&b, args_json)
					strings.write_string(&b, `}}`)
				}
				strings.write_byte(&b, ']')
			}
			strings.write_byte(&b, '}')
		}
	}
	strings.write_byte(&b, ']')

	if len(tools) > 0 {
		strings.write_string(&b, `,"tools":[`)
		for td, i in tools {
			if i > 0 { strings.write_byte(&b, ',') }
			strings.write_string(&b, `{"type":"function","function":{"name":`)
			write_json_string(&b, td.name)
			strings.write_string(&b, `,"description":`)
			write_json_string(&b, td.description)
			strings.write_string(&b, `,"parameters":`)
			strings.write_string(&b, td.input_schema)
			strings.write_string(&b, `}}`)
		}
		strings.write_byte(&b, ']')
	}

	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private="file")
build_anthropic_payload :: proc(
	model: string,
	system_prompt: string,
	messages: []Req_Message,
	tools: []Tool_Def,
	stream: bool,
	max_tokens: int,
	allocator := context.allocator,
) -> string {
	// Rule 5: merge consecutive same-role messages; tool_result blocks go before text in user messages.
	merged := make([dynamic]Req_Message, context.temp_allocator)
	for msg in messages {
		if len(msg.blocks) == 0 {
			continue
		}
		if len(merged) > 0 && merged[len(merged) - 1].role == msg.role {
			last := &merged[len(merged) - 1]
			for blk in msg.blocks {
				append(&last.blocks, blk)
			}
		} else {
			nm := Req_Message{
				role   = msg.role,
				blocks = make([dynamic]Content_Block, context.temp_allocator),
			}
			for blk in msg.blocks {
				append(&nm.blocks, blk)
			}
			append(&merged, nm)
		}
	}

	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"model":`)
	write_json_string(&b, model)
	fmt.sbprintf(&b, `,"max_tokens":%d`, max_tokens)
	strings.write_string(&b, `,"stream":`)
	strings.write_string(&b, stream ? "true" : "false")
	strings.write_string(&b, `,"system":`)
	write_json_string(&b, system_prompt)

	strings.write_string(&b, `,"messages":[`)
	for msg, mi in merged {
		if mi > 0 { strings.write_byte(&b, ',') }
		strings.write_string(&b, `{"role":`)
		write_json_string(&b, msg.role)
		strings.write_string(&b, `,"content":[`)

		// For user messages, place all tool_result blocks before text blocks.
		ordered := make([dynamic]Content_Block, context.temp_allocator)
		if msg.role == "user" {
			for blk in msg.blocks {
				if _, ok := blk.(Content_Tool_Result); ok {
					append(&ordered, blk)
				}
			}
			for blk in msg.blocks {
				if _, ok := blk.(Content_Tool_Result); !ok {
					append(&ordered, blk)
				}
			}
		} else {
			for blk in msg.blocks {
				append(&ordered, blk)
			}
		}

		first := true
		for blk in ordered {
			switch v in blk {
			case Content_Text:
				if len(v.text) == 0 { continue }
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"type":"text","text":`)
				write_json_string(&b, v.text)
				strings.write_byte(&b, '}')
			case Content_Tool_Use:
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"type":"tool_use","id":`)
				write_json_string(&b, v.id)
				strings.write_string(&b, `,"name":`)
				write_json_string(&b, v.name)
				strings.write_string(&b, `,"input":`)
				input_s := len(v.input_json) > 0 ? v.input_json : "{}"
				strings.write_string(&b, input_s)
				strings.write_byte(&b, '}')
			case Content_Tool_Result:
				if !first { strings.write_byte(&b, ',') }
				first = false
				strings.write_string(&b, `{"type":"tool_result","tool_use_id":`)
				write_json_string(&b, v.tool_use_id)
				strings.write_string(&b, `,"content":`)
				write_json_string(&b, v.content)
				strings.write_string(&b, `,"is_error":`)
				strings.write_string(&b, v.is_error ? "true" : "false")
				strings.write_byte(&b, '}')
			case Content_Thinking:
			}
		}
		strings.write_string(&b, `]}`)
	}
	strings.write_byte(&b, ']')

	if len(tools) > 0 {
		strings.write_string(&b, `,"tools":[`)
		for td, i in tools {
			if i > 0 { strings.write_byte(&b, ',') }
			strings.write_string(&b, `{"name":`)
			write_json_string(&b, td.name)
			strings.write_string(&b, `,"description":`)
			write_json_string(&b, td.description)
			strings.write_string(&b, `,"input_schema":`)
			strings.write_string(&b, td.input_schema)
			strings.write_byte(&b, '}')
		}
		strings.write_byte(&b, ']')
	}

	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private="file")
write_temp_body :: proc(payload: string) -> (path: string, ok: bool) {
	home := get_home_dir(context.temp_allocator)
	base_dir := fmt.tprintf("%s/.tinyagent", home)
	ensure_private_dir(base_dir)
	p := fmt.aprintf("%s/.req-%s.json", base_dir, generate_uuid(context.temp_allocator))
	f, err := os.open(p, {.Create, .Write, .Trunc}, {.Read_User, .Write_User})
	if err != nil {
		return "", false
	}
	_, werr := os.write_string(f, payload)
	os.close(f)
	if werr != nil {
		os.remove(p)
		return "", false
	}
	return p, true
}

@(private="file")
build_curl_config :: proc(cfg: ^Config, provider: Provider_Kind, body_path: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	url := ""
	switch provider {
	case .OpenAI:
		url = fmt.tprintf("%s/chat/completions", cfg.openai_base_url)
	case .Anthropic:
		url = fmt.tprintf("%s/v1/messages", cfg.anthropic_base_url)
	}
	strings.write_string(&b, "url = ")
	write_curl_quoted(&b, url)
	strings.write_byte(&b, '\n')

	strings.write_string(&b, `header = "Content-Type: application/json"` + "\n")
	strings.write_string(&b, `header = "Expect:"` + "\n")

	switch provider {
	case .OpenAI:
		strings.write_string(&b, "header = ")
		write_curl_quoted(&b, fmt.tprintf("Authorization: Bearer %s", cfg.openai_api_key))
		strings.write_byte(&b, '\n')
	case .Anthropic:
		strings.write_string(&b, "header = ")
		write_curl_quoted(&b, fmt.tprintf("x-api-key: %s", cfg.anthropic_api_key))
		strings.write_byte(&b, '\n')
		strings.write_string(&b, `header = "anthropic-version: 2023-06-01"` + "\n")
	}

	strings.write_string(&b, "data-binary = ")
	write_curl_quoted(&b, fmt.tprintf("@%s", body_path))
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}

@(private="file")
spawn_curl :: proc(curl_cfg: string) -> (pid: posix.pid_t, out_fd: posix.FD, err_fd: posix.FD, ok: bool) {
	in_pipe, out_pipe, err_pipe: [2]posix.FD
	if posix.pipe(&in_pipe) != .OK {
		return -1, -1, -1, false
	}
	if posix.pipe(&out_pipe) != .OK {
		posix.close(in_pipe[0]); posix.close(in_pipe[1])
		return -1, -1, -1, false
	}
	if posix.pipe(&err_pipe) != .OK {
		posix.close(in_pipe[0]); posix.close(in_pipe[1])
		posix.close(out_pipe[0]); posix.close(out_pipe[1])
		return -1, -1, -1, false
	}

	child := posix.fork()
	if child < 0 {
		posix.close(in_pipe[0]); posix.close(in_pipe[1])
		posix.close(out_pipe[0]); posix.close(out_pipe[1])
		posix.close(err_pipe[0]); posix.close(err_pipe[1])
		return -1, -1, -1, false
	}
	if child == 0 {
		// Child: own process group, reset SIGINT to default
		posix.setpgid(0, 0)
		posix.signal(.SIGINT, transmute(proc "c" (posix.Signal))posix.SIG_DFL)

		posix.dup2(in_pipe[0], posix.STDIN_FILENO)
		posix.dup2(out_pipe[1], posix.STDOUT_FILENO)
		posix.dup2(err_pipe[1], posix.STDERR_FILENO)

		posix.close(in_pipe[0]); posix.close(in_pipe[1])
		posix.close(out_pipe[0]); posix.close(out_pipe[1])
		posix.close(err_pipe[0]); posix.close(err_pipe[1])

		argv := [?]cstring{
			"curl",
			"-sS",
			"-N",
			"-i",
			"--connect-timeout",
			"30",
			"-K",
			"-",
			nil,
		}
		posix.execvp("curl", raw_data(argv[:]))
		posix._exit(127)
	}

	// Parent
	posix.setpgid(child, child)
	posix.close(in_pipe[0])
	posix.close(out_pipe[1])
	posix.close(err_pipe[1])

	// Write curl config to child's stdin and close so curl starts immediately
	data := transmute([]byte)curl_cfg
	off := 0
	for off < len(data) {
		rem := len(data) - off
		n := posix.write(in_pipe[1], raw_data(data[off:]), uint(rem))
		if n < 0 {
			if posix.errno() == .EINTR { continue }
			break
		}
		if n == 0 { break }
		off += int(n)
	}
	posix.close(in_pipe[1])

	return child, out_pipe[0], err_pipe[0], true
}

@(private="file")
kill_and_reap :: proc(pid: posix.pid_t) {
	if pid <= 0 {
		return
	}
	posix.kill(-pid, .SIGTERM)
	// Brief grace period then SIGKILL
	for i := 0; i < 10; i += 1 {
		status: c.int
		r := posix.waitpid(pid, &status, {.NOHANG})
		if r == pid || r < 0 {
			return
		}
		time.sleep(20 * time.Millisecond)
	}
	posix.kill(-pid, .SIGKILL)
	status: c.int
	posix.waitpid(pid, &status, {})
}

@(private="file")
reap_child :: proc(pid: posix.pid_t) -> int {
	if pid <= 0 {
		return 0
	}
	status: c.int
	for {
		r := posix.waitpid(pid, &status, {})
		if r < 0 {
			if posix.errno() == .EINTR { continue }
			return 1
		}
		break
	}
	if posix.WIFEXITED(status) {
		return int(posix.WEXITSTATUS(status))
	}
	return 1
}

@(private="file")
read_all_fd :: proc(fd: posix.FD, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	buf: [4096]byte
	for {
		n := posix.read(fd, &buf[0], len(buf))
		if n < 0 {
			if posix.errno() == .EINTR { continue }
			break
		}
		if n == 0 { break }
		strings.write_bytes(&b, buf[:n])
	}
	return strings.to_string(b)
}

@(private="file")
extract_http_error :: proc(status_code: int, body: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_space(body)
	if len(trimmed) > 0 {
		if val, err := json.parse_string(trimmed, parse_integers = true, allocator = context.temp_allocator); err == nil {
			if obj, is_obj := val.(json.Object); is_obj {
				if err_obj, has_err := json_get_object(obj, "error"); has_err {
					if msg, has_msg := json_get_string(err_obj, "message"); has_msg && len(msg) > 0 {
						return strings.clone(msg, allocator)
					}
				}
				if msg, has_msg := json_get_string(obj, "message"); has_msg && len(msg) > 0 {
					return strings.clone(msg, allocator)
				}
			}
		}
		return fmt.aprintf("HTTP %d: %s", status_code, first_line_truncated(trimmed, 200, context.temp_allocator), allocator = allocator)
	}
	return fmt.aprintf("HTTP %d", status_code, allocator = allocator)
}

@(private="file")
parse_http_status :: proc(header_block: string) -> int {
	first_line := header_block
	if idx := strings.index_any(header_block, "\r\n"); idx >= 0 {
		first_line = header_block[:idx]
	}
	// Format: HTTP/1.1 200 OK  or  HTTP/2 200
	sp := strings.index_byte(first_line, ' ')
	if sp < 0 { return 0 }
	rest := strings.trim_left_space(first_line[sp + 1:])
	sp2 := strings.index_byte(rest, ' ')
	code_str := sp2 >= 0 ? rest[:sp2] : rest
	if n, ok := strconv.parse_int(code_str); ok {
		return n
	}
	return 0
}

// Find end of an HTTP header block (\r\n\r\n or \n\n)
@(private="file")
find_header_end :: proc(data: []byte) -> (header_end: int, body_start: int, found: bool) {
	s := string(data)
	idx_crlf := strings.index(s, "\r\n\r\n")
	idx_lf   := strings.index(s, "\n\n")
	if idx_crlf >= 0 && (idx_lf < 0 || idx_crlf < idx_lf) {
		return idx_crlf, idx_crlf + 4, true
	}
	if idx_lf >= 0 {
		return idx_lf, idx_lf + 2, true
	}
	return 0, 0, false
}

// Non-streaming --debug-prompt request
provider_debug_prompt :: proc(
	cfg: ^Config,
	agent: Agent_Kind,
	system_prompt: string,
	user_text: string,
	tools: []Tool_Def,
) -> (raw_json: string, err_msg: string, ok: bool) {
	acfg := cfg.agents[agent]
	msgs := make([dynamic]Req_Message, context.temp_allocator)
	ublks := make([dynamic]Content_Block, context.temp_allocator)
	append(&ublks, Content_Text{text = user_text})
	append(&msgs, Req_Message{role = "user", blocks = ublks})

	payload := ""
	switch acfg.provider {
	case .OpenAI:
		payload = build_openai_payload(cfg, acfg.model, system_prompt, msgs[:], tools, false, 1024, context.temp_allocator)
	case .Anthropic:
		payload = build_anthropic_payload(acfg.model, system_prompt, msgs[:], tools, false, 1024, context.temp_allocator)
	}

	body_path, bok := write_temp_body(payload)
	if !bok {
		return "", "failed to write temp request body", false
	}
	defer os.remove(body_path)

	curl_cfg := build_curl_config(cfg, acfg.provider, body_path, context.temp_allocator)
	pid, out_fd, err_fd, sok := spawn_curl(curl_cfg)
	if !sok {
		return "", "failed to spawn curl", false
	}
	defer posix.close(out_fd)
	defer posix.close(err_fd)

	raw_out := read_all_fd(out_fd, context.temp_allocator)
	raw_err := read_all_fd(err_fd, context.temp_allocator)
	code := reap_child(pid)
	if code != 0 {
		msg := strings.trim_space(raw_err)
		if len(msg) == 0 { msg = fmt.tprintf("curl exited with %d", code) }
		return "", strings.clone(msg), false
	}

	// Strip HTTP headers (skipping any 1xx intermediate headers)
	rem := transmute([]byte)raw_out
	http_status := 0
	for {
		hend, bstart, found := find_header_end(rem)
		if !found {
			break
		}
		st := parse_http_status(string(rem[:hend]))
		rem = rem[bstart:]
		http_status = st
		if st >= 100 && st < 200 {
			continue
		}
		break
	}

	body := string(rem)
	if http_status < 200 || http_status >= 300 {
		return "", extract_http_error(http_status, body), false
	}
	return strings.clone(body), "", true
}

// Streaming SSE request for OpenAI or Anthropic
provider_stream :: proc(
	cfg: ^Config,
	provider: Provider_Kind,
	model: string,
	system_prompt: string,
	messages: []Req_Message,
	tools: []Tool_Def,
	user_data: rawptr,
	on_delta: Delta_Callback,
) -> Stream_Outcome {
	payload := ""
	switch provider {
	case .OpenAI:
		payload = build_openai_payload(cfg, model, system_prompt, messages, tools, true, 32000, context.temp_allocator)
	case .Anthropic:
		payload = build_anthropic_payload(model, system_prompt, messages, tools, true, 32000, context.temp_allocator)
	}

	body_path, bok := write_temp_body(payload)
	if !bok {
		return Stream_Outcome{status = .Error, error_msg = "failed to write temp request body"}
	}
	defer os.remove(body_path)

	curl_cfg := build_curl_config(cfg, provider, body_path, context.temp_allocator)
	pid, out_fd, err_fd, sok := spawn_curl(curl_cfg)
	if !sok {
		return Stream_Outcome{status = .Error, error_msg = "failed to spawn curl"}
	}
	g_active_child_pg = pid
	defer {
		g_active_child_pg = 0
		posix.close(out_fd)
		posix.close(err_fd)
	}

	// State for HTTP header parsing + SSE framing
	in_headers := true
	http_status := 0
	raw_buf := make([dynamic]byte)
	defer delete(raw_buf)
	err_body := make([dynamic]byte)
	defer delete(err_body)

	// SSE state
	cur_event := ""
	data_lines := make([dynamic]string)
	defer delete(data_lines)

	// Per-stream accumulator
	stop_reason := "end_turn"
	usage := Usage{}
	tool_id_by_idx := make(map[int]string)
	defer delete(tool_id_by_idx)
	stream_err := ""
	done_seen := false

	process_sse_frame :: proc(
		provider: Provider_Kind,
		event_name: string,
		data_str: string,
		stop_reason: ^string,
		usage: ^Usage,
		tool_id_by_idx: ^map[int]string,
		stream_err: ^string,
		done_seen: ^bool,
		user_data: rawptr,
		on_delta: Delta_Callback,
	) {
		trimmed := strings.trim_space(data_str)
		if len(trimmed) == 0 {
			return
		}
		if provider == .OpenAI {
			if trimmed == "[DONE]" {
				done_seen^ = true
				return
			}
			val, perr := json.parse_string(trimmed, parse_integers = true, allocator = context.temp_allocator)
			if perr != nil {
				return
			}
			obj, is_obj := val.(json.Object)
			if !is_obj { return }

			// Mid-stream error object
			if err_obj, has_err := json_get_object(obj, "error"); has_err {
				if msg, has_msg := json_get_string(err_obj, "message"); has_msg {
					stream_err^ = strings.clone(msg)
					return
				}
			}

			// Usage
			if uobj, has_u := json_get_object(obj, "usage"); has_u {
				if pt, ok := json_get_int(uobj, "prompt_tokens"); ok {
					usage.input = pt
					usage.present = true
				}
				if ct, ok := json_get_int(uobj, "completion_tokens"); ok {
					usage.output = ct
					usage.present = true
				}
				if details, ok := json_get_object(uobj, "prompt_tokens_details"); ok {
					if cached, ok2 := json_get_int(details, "cached_tokens"); ok2 {
						usage.cache_read = cached
					}
				}
			}

			// Choices
			if choices, has_c := json_get_array(obj, "choices"); has_c && len(choices) > 0 {
				if c0, is_o := choices[0].(json.Object); is_o {
					if fr, ok := json_get_string(c0, "finish_reason"); ok && len(fr) > 0 {
						switch fr {
						case "stop":       stop_reason^ = "end_turn"
						case "tool_calls": stop_reason^ = "tool_use"
						case "length":     stop_reason^ = "max_tokens"
						case:              stop_reason^ = "end_turn"
						}
					}
					if delta, has_d := json_get_object(c0, "delta"); has_d {
						if txt, ok := json_get_string(delta, "content"); ok && len(txt) > 0 {
							on_delta(user_data, Delta_Text{text = txt})
						}
						if tcs, has_tc := json_get_array(delta, "tool_calls"); has_tc {
							for tc_val in tcs {
								tc, tc_ok := tc_val.(json.Object)
								if !tc_ok { continue }
								idx, _ := json_get_int(tc, "index")
								if cid, has_id := json_get_string(tc, "id"); has_id && len(cid) > 0 {
									cid_copy := strings.clone(cid)
									tool_id_by_idx[idx] = cid_copy
									fn_name := ""
									if fn, has_fn := json_get_object(tc, "function"); has_fn {
										fn_name, _ = json_get_string(fn, "name")
									}
									on_delta(user_data, Delta_Tool_Use_Start{call_id = cid_copy, name = fn_name})
								}
								if fn, has_fn := json_get_object(tc, "function"); has_fn {
									if arg_chunk, has_a := json_get_string(fn, "arguments"); has_a && len(arg_chunk) > 0 {
										if cid, found := tool_id_by_idx[idx]; found {
											on_delta(user_data, Delta_Tool_Use_Input{call_id = cid, input_chunk = arg_chunk})
										}
									}
								}
							}
						}
					}
				}
			}
		} else {
			// Anthropic Messages SSE
			val, perr := json.parse_string(trimmed, parse_integers = true, allocator = context.temp_allocator)
			if perr != nil { return }
			obj, is_obj := val.(json.Object)
			if !is_obj { return }

			ev := event_name
			if len(ev) == 0 {
				if t, ok := json_get_string(obj, "type"); ok {
					ev = t
				}
			}

			switch ev {
			case "error":
				if err_obj, has_err := json_get_object(obj, "error"); has_err {
					if msg, has_msg := json_get_string(err_obj, "message"); has_msg {
						stream_err^ = strings.clone(msg)
						return
					}
				}
				stream_err^ = "anthropic stream error"
			case "message_start":
				if msg, has_m := json_get_object(obj, "message"); has_m {
					if uobj, has_u := json_get_object(msg, "usage"); has_u {
						if it, ok := json_get_int(uobj, "input_tokens"); ok {
							usage.input = it
							usage.present = true
						}
						if ot, ok := json_get_int(uobj, "output_tokens"); ok {
							usage.output = ot
							usage.present = true
						}
						if cr, ok := json_get_int(uobj, "cache_read_input_tokens"); ok {
							usage.cache_read = cr
						}
					}
				}
			case "content_block_start":
				idx, _ := json_get_int(obj, "index")
				if cb, has_cb := json_get_object(obj, "content_block"); has_cb {
					cbt, _ := json_get_string(cb, "type")
					if cbt == "tool_use" {
						cid, _ := json_get_string(cb, "id")
						name, _ := json_get_string(cb, "name")
						cid_copy := strings.clone(cid)
						tool_id_by_idx[idx] = cid_copy
						on_delta(user_data, Delta_Tool_Use_Start{call_id = cid_copy, name = name})
					} else if cbt == "text" {
						if txt, ok := json_get_string(cb, "text"); ok && len(txt) > 0 {
							on_delta(user_data, Delta_Text{text = txt})
						}
					}
				}
			case "content_block_delta":
				idx, _ := json_get_int(obj, "index")
				if delta, has_d := json_get_object(obj, "delta"); has_d {
					dt, _ := json_get_string(delta, "type")
					switch dt {
					case "text_delta":
						if txt, ok := json_get_string(delta, "text"); ok && len(txt) > 0 {
							on_delta(user_data, Delta_Text{text = txt})
						}
					case "input_json_delta":
						if pj, ok := json_get_string(delta, "partial_json"); ok && len(pj) > 0 {
							if cid, found := tool_id_by_idx[idx]; found {
								on_delta(user_data, Delta_Tool_Use_Input{call_id = cid, input_chunk = pj})
							}
						}
					case "thinking_delta":
						if th, ok := json_get_string(delta, "thinking"); ok && len(th) > 0 {
							on_delta(user_data, Delta_Thinking{text = th})
						}
					}
				}
			case "message_delta":
				if delta, has_d := json_get_object(obj, "delta"); has_d {
					if sr, ok := json_get_string(delta, "stop_reason"); ok && len(sr) > 0 {
						stop_reason^ = strings.clone(sr)
					}
				}
				if uobj, has_u := json_get_object(obj, "usage"); has_u {
					if ot, ok := json_get_int(uobj, "output_tokens"); ok {
						usage.output = ot
						usage.present = true
					}
					if it, ok := json_get_int(uobj, "input_tokens"); ok {
						usage.input = it
						usage.present = true
					}
				}
			case "message_stop":
				done_seen^ = true
			}
		}
	}

	consume_sse_lines :: proc(
		raw_buf: ^[dynamic]byte,
		provider: Provider_Kind,
		cur_event: ^string,
		data_lines: ^[dynamic]string,
		stop_reason: ^string,
		usage: ^Usage,
		tool_id_by_idx: ^map[int]string,
		stream_err: ^string,
		done_seen: ^bool,
		user_data: rawptr,
		on_delta: Delta_Callback,
	) {
		for {
			s := string(raw_buf[:])
			nl := strings.index_byte(s, '\n')
			if nl < 0 {
				break
			}
			line := s[:nl]
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			// Copy line before mutating raw_buf
			line_copy := strings.clone(line, context.temp_allocator)
			remove_range(raw_buf, 0, nl + 1)

			if len(line_copy) == 0 {
				// End of SSE frame
				if len(data_lines^) > 0 {
					joined := strings.join(data_lines[:], "\n", context.temp_allocator)
					process_sse_frame(provider, cur_event^, joined, stop_reason, usage, tool_id_by_idx, stream_err, done_seen, user_data, on_delta)
					clear(data_lines)
				}
				cur_event^ = ""
				if len(stream_err^) > 0 || done_seen^ {
					return
				}
			} else if strings.has_prefix(line_copy, "event:") {
				cur_event^ = strings.clone(strings.trim_space(line_copy[6:]))
			} else if strings.has_prefix(line_copy, "data:") {
				val := line_copy[5:]
				if len(val) > 0 && val[0] == ' ' {
					val = val[1:]
				}
				append(data_lines, strings.clone(val))
			}
			// Comments (:...) and other fields are ignored
		}
	}

	last_data := time.now()
	idle_limit := time.Duration(cfg.idle_timeout_s) * time.Second
	chunk: [8192]byte

	for {
		if g_interrupted {
			kill_and_reap(pid)
			return Stream_Outcome{status = .Cancelled}
		}

		pfd := posix.pollfd{fd = out_fd, events = {.IN}}
		rc := posix.poll(&pfd, 1, 100)
		if g_interrupted {
			kill_and_reap(pid)
			return Stream_Outcome{status = .Cancelled}
		}
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			kill_and_reap(pid)
			return Stream_Outcome{status = .Error, error_msg = "poll failed on provider stream"}
		}
		if rc == 0 {
			if time.since(last_data) >= idle_limit {
				kill_and_reap(pid)
				return Stream_Outcome{
					status    = .Idle_Timeout,
					error_msg = fmt.aprintf("no data from %s for %ds", provider_name(provider), cfg.idle_timeout_s),
				}
			}
			continue
		}

		n := posix.read(out_fd, &chunk[0], len(chunk))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break // EOF
		}

		last_data = time.now()
		append(&raw_buf, ..chunk[:n])

		if in_headers {
			for in_headers {
				hend, bstart, found := find_header_end(raw_buf[:])
				if !found {
					break
				}
				st := parse_http_status(string(raw_buf[:hend]))
				remove_range(&raw_buf, 0, bstart)
				http_status = st
				if st >= 100 && st < 200 {
					continue
				}
				in_headers = false
			}
		}

		if !in_headers {
			if http_status < 200 || http_status >= 300 {
				append(&err_body, ..raw_buf[:])
				clear(&raw_buf)
			} else {
				consume_sse_lines(&raw_buf, provider, &cur_event, &data_lines, &stop_reason, &usage, &tool_id_by_idx, &stream_err, &done_seen, user_data, on_delta)
				if len(stream_err) > 0 {
					kill_and_reap(pid)
					return Stream_Outcome{status = .Error, error_msg = stream_err}
				}
				if done_seen {
					break
				}
			}
		}
	}

	// Flush any trailing buffered SSE data on EOF
	if !in_headers && http_status >= 200 && http_status < 300 && !done_seen {
		if len(raw_buf) > 0 {
			append(&raw_buf, '\n')
			consume_sse_lines(&raw_buf, provider, &cur_event, &data_lines, &stop_reason, &usage, &tool_id_by_idx, &stream_err, &done_seen, user_data, on_delta)
		}
		if len(data_lines) > 0 {
			joined := strings.join(data_lines[:], "\n", context.temp_allocator)
			process_sse_frame(provider, cur_event, joined, &stop_reason, &usage, &tool_id_by_idx, &stream_err, &done_seen, user_data, on_delta)
		}
		if len(stream_err) > 0 {
			kill_and_reap(pid)
			return Stream_Outcome{status = .Error, error_msg = stream_err}
		}
	}

	raw_err := read_all_fd(err_fd, context.temp_allocator)
	exit_code := reap_child(pid)

	if g_interrupted {
		return Stream_Outcome{status = .Cancelled}
	}

	if !in_headers && (http_status < 200 || http_status >= 300) {
		return Stream_Outcome{
			status    = .Error,
			error_msg = extract_http_error(http_status, string(err_body[:])),
		}
	}

	if in_headers || (exit_code != 0 && !done_seen) {
		msg := strings.trim_space(raw_err)
		if len(msg) == 0 {
			msg = fmt.aprintf("transport error (curl exit %d)", exit_code)
		} else {
			msg = strings.clone(msg)
		}
		return Stream_Outcome{status = .Error, error_msg = msg}
	}

	stop := Delta_Stop{reason = stop_reason, usage = usage}
	on_delta(user_data, stop)
	return Stream_Outcome{status = .OK, stop = stop}
}
