package tinyagent

import "core:fmt"
import "core:strings"

PROMPT_EXPLORER :: #load("../prompts/explorer.md", string)
PROMPT_PLANNER  :: #load("../prompts/planner.md", string)
PROMPT_CODER    :: #load("../prompts/coder.md", string)

raw_prompt_for :: proc(agent: Agent_Kind) -> string {
	switch agent {
	case .Explorer: return PROMPT_EXPLORER
	case .Planner:  return PROMPT_PLANNER
	case .Coder:    return PROMPT_CODER
	}
	return PROMPT_CODER
}

render_system_prompt :: proc(
	agent: Agent_Kind,
	model: string,
	cwd: string,
	git_branch: string,
	has_git_branch: bool,
	task_md: string,
	history_manifest: string,
	allocator := context.allocator,
) -> string {
	tmpl := raw_prompt_for(agent)
	tools_md := format_tools_markdown(agent, context.temp_allocator)
	branch_str := has_git_branch && len(git_branch) > 0 ? git_branch : "no git branch"
	date_str := today_iso(context.temp_allocator)
	task_str := len(task_md) > 0 ? task_md : "none"

	s := tmpl
	s, _ = strings.replace_all(s, "{{pwd}}", cwd, context.temp_allocator)
	s, _ = strings.replace_all(s, "{{git_branch}}", branch_str, context.temp_allocator)
	s, _ = strings.replace_all(s, "{{date}}", date_str, context.temp_allocator)
	s, _ = strings.replace_all(s, "{{model}}", model, context.temp_allocator)
	s, _ = strings.replace_all(s, "{{tools}}", tools_md, context.temp_allocator)
	s, _ = strings.replace_all(s, "{{task}}", task_str, context.temp_allocator)
	s, _ = strings.replace_all(s, "{{observations}}", "", context.temp_allocator)

	if len(history_manifest) > 0 {
		return fmt.aprintf("%s\n\n%s", s, history_manifest, allocator = allocator)
	}
	return strings.clone(s, allocator)
}
