package tinyagent

Agent_Kind :: enum {
	Coder,
	Planner,
	Explorer,
}

Provider_Kind :: enum {
	OpenAI,
	Anthropic,
}

Agent_Config :: struct {
	provider: Provider_Kind,
	model:    string,
}

Config :: struct {
	agents:             [Agent_Kind]Agent_Config,
	openai_api_key:     string,
	anthropic_api_key:  string,
	openai_base_url:    string,
	anthropic_base_url: string,
	reasoning_effort:   string, // empty means omit field
	context_window:     int,
	idle_timeout_s:     int,
}

Usage :: struct {
	input:      int,
	output:     int,
	cache_read: int,
	present:    bool,
}

Content_Text :: struct {
	text: string,
}

Content_Tool_Use :: struct {
	id:         string,
	name:       string,
	input_json: string, // raw JSON object string
}

Content_Tool_Result :: struct {
	tool_use_id: string,
	content:     string,
	is_error:    bool,
}

Content_Thinking :: struct {
	thinking: string,
}

Content_Block :: union {
	Content_Text,
	Content_Tool_Use,
	Content_Tool_Result,
	Content_Thinking,
}

Entry_Kind :: enum {
	Session_Start,
	Message,
	Tool_Use,
	Tool_Result,
	Delegate_Start,
	Delegate_End,
}

Log_Entry :: struct {
	kind:           Entry_Kind,
	id:             string,
	ts:             string,
	raw_line:       string, // exact JSONL line (for byte-size & expand_index)

	// session_start
	cwd:            string,
	git_branch:     string,
	has_git_branch: bool,
	model:          string,

	// message / tool_use / tool_result
	agent:          string,
	role:           string, // "user" | "assistant"
	content:        [dynamic]Content_Block,
	usage:          Usage,
	stop_reason:    string,

	// tool_use / tool_result
	call_id:        string,
	tool_name:      string,
	input_json:     string,
	is_error:       bool,
	result_content: string,
	truncated:      bool,
	original_bytes: int,

	// delegate_start / delegate_end
	from_agent:     string,
	to_agent:       string,
	parent_call_id: string,
	brief:          string,
	summary:        string,
}

Tool_Result :: struct {
	content:        string,
	is_error:       bool,
	truncated:      bool,
	original_bytes: int,
	summary_hint:   string, // optional override (e.g., bash exit/timeout)
	cancelled:      bool,
}

Task_Status :: enum {
	Pending,
	In_Progress,
	Done,
	Skipped,
}

Task_Item :: struct {
	id:     string,
	status: Task_Status,
	text:   string,
}

Task_List :: struct {
	id:         string,
	session_id: string,
	created_at: string,
	updated_at: string,
	title:      string,
	items:      [dynamic]Task_Item,
}

Delta_Text :: struct {
	text: string,
}

Delta_Tool_Use_Start :: struct {
	call_id: string,
	name:    string,
}

Delta_Tool_Use_Input :: struct {
	call_id:     string,
	input_chunk: string,
}

Delta_Thinking :: struct {
	text: string,
}

Delta_Stop :: struct {
	reason: string,
	usage:  Usage,
}

Delta :: union {
	Delta_Text,
	Delta_Tool_Use_Start,
	Delta_Tool_Use_Input,
	Delta_Thinking,
	Delta_Stop,
}

agent_name :: proc(k: Agent_Kind) -> string {
	switch k {
	case .Coder:    return "coder"
	case .Planner:  return "planner"
	case .Explorer: return "explorer"
	}
	return "coder"
}

agent_env_upper :: proc(k: Agent_Kind) -> string {
	switch k {
	case .Coder:    return "CODER"
	case .Planner:  return "PLANNER"
	case .Explorer: return "EXPLORER"
	}
	return "CODER"
}

parse_agent_kind :: proc(s: string) -> (Agent_Kind, bool) {
	switch s {
	case "coder":    return .Coder, true
	case "planner":  return .Planner, true
	case "explorer": return .Explorer, true
	}
	return .Coder, false
}

provider_name :: proc(p: Provider_Kind) -> string {
	switch p {
	case .OpenAI:    return "openai"
	case .Anthropic: return "anthropic"
	}
	return "openai"
}

parse_provider_kind :: proc(s: string) -> (Provider_Kind, bool) {
	switch s {
	case "openai":    return .OpenAI, true
	case "anthropic": return .Anthropic, true
	}
	return .OpenAI, false
}

task_status_name :: proc(s: Task_Status) -> string {
	switch s {
	case .Pending:     return "pending"
	case .In_Progress: return "in_progress"
	case .Done:        return "done"
	case .Skipped:     return "skipped"
	}
	return "pending"
}

parse_task_status :: proc(s: string) -> (Task_Status, bool) {
	switch s {
	case "pending":     return .Pending, true
	case "in_progress": return .In_Progress, true
	case "done":        return .Done, true
	case "skipped":     return .Skipped, true
	}
	return .Pending, false
}

default_model :: proc(p: Provider_Kind, a: Agent_Kind) -> string {
	switch p {
	case .OpenAI:
		return "gpt-6-luna"
	case .Anthropic:
		switch a {
		case .Explorer: return "claude-haiku-5-5"
		case .Planner:  return "claude-opus-5-5"
		case .Coder:    return "claude-opus-5-5"
		}
	}
	return "gpt-6-luna"
}
