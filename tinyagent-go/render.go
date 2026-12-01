package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
)

type Renderer struct {
	Out   io.Writer
	Color bool
}

func NewRenderer(out io.Writer, isTTY bool) *Renderer {
	color := isTTY && os.Getenv("NO_COLOR") == ""
	return &Renderer{Out: out, Color: color}
}

func (r *Renderer) sgr(code, text string) string {
	if !r.Color {
		return text
	}
	return "\x1b[" + code + "m" + text + "\x1b[0m"
}

func FormatTokens(n int) string {
	if n < 0 {
		n = 0
	}
	if n < 1000 {
		return fmt.Sprintf("%d", n)
	}
	if n < 1000000 {
		tenths := (n + 50) / 100
		if tenths < 10000 {
			whole := tenths / 10
			frac := tenths % 10
			if frac == 0 {
				return fmt.Sprintf("%dk", whole)
			}
			return fmt.Sprintf("%d.%dk", whole, frac)
		}
	}
	tenths := (n + 50000) / 100000
	whole := tenths / 10
	frac := tenths % 10
	if frac == 0 {
		return fmt.Sprintf("%dM", whole)
	}
	return fmt.Sprintf("%d.%dM", whole, frac)
}

func FormatCwd(cwd string) string {
	home := HomeDir()
	if home != "" {
		if cwd == home {
			return "~"
		}
		if strings.HasPrefix(cwd, home+"/") {
			return "~" + cwd[len(home):]
		}
	}
	return cwd
}

func (r *Renderer) StatusLine(cwd string, agent AgentKind, model string, used, budget int) string {
	line := fmt.Sprintf("%s · %s · %s · %s/%s",
		FormatCwd(cwd), string(agent), model, FormatTokens(used), FormatTokens(budget))
	return r.sgr("90", line)
}

func (r *Renderer) PrintStatus(cwd string, agent AgentKind, model string, used, budget int) {
	fmt.Fprintln(r.Out, r.StatusLine(cwd, agent, model, used, budget))
}

func (r *Renderer) PromptStr() string {
	return r.sgr("1", "> ")
}

func (r *Renderer) AgentPrefix(agent AgentKind) string {
	code := "1;36"
	switch agent {
	case AgentPlanner:
		code = "1;33"
	case AgentExplorer:
		code = "1;35"
	}
	return r.sgr(code, "["+string(agent)+"]") + " "
}

func (r *Renderer) PrintToolCall(name string, input json.RawMessage) {
	summary := FormatToolArgSummary(name, input)
	body := fmt.Sprintf("⊙ %s(%s)", name, summary)
	fmt.Fprintf(r.Out, "  %s\n", r.sgr("33", body))
}

func (r *Renderer) PrintToolResult(name string, res ToolResult) {
	summary, isErrStyle := FormatToolResultSummary(name, res)
	body := "→ " + summary
	code := "90"
	if isErrStyle {
		code = "31"
	}
	fmt.Fprintf(r.Out, "    %s\n", r.sgr(code, body))
}

func (r *Renderer) PrintDelegateStart(target, brief string) {
	b := strings.ReplaceAll(brief, "\r", " ")
	b = strings.ReplaceAll(b, "\n", " ")
	b = truncateRunes(b, 60)
	body := fmt.Sprintf("∘ delegate(%s, %q)", target, b)
	fmt.Fprintf(r.Out, "  %s\n", r.sgr("35", body))
}

func (r *Renderer) PrintDelegateEnd(chars int) {
	body := fmt.Sprintf("∘ delegate → %d chars", chars)
	fmt.Fprintf(r.Out, "  %s\n", r.sgr("35", body))
}

func (r *Renderer) PrintDelegateError(msg string) {
	body := fmt.Sprintf("∘ delegate → error: %s", firstLine(msg, 200))
	fmt.Fprintf(r.Out, "  %s\n", r.sgr("35", body))
}

func (r *Renderer) PrintDelegateCancelled() {
	fmt.Fprintf(r.Out, "  %s\n", r.sgr("35", "∘ delegate → cancelled"))
}

func (r *Renderer) PrintError(msg string) {
	fmt.Fprintln(r.Out, r.sgr("31", "error: "+msg))
}

func (r *Renderer) PrintCancelled() {
	fmt.Fprintln(r.Out, r.sgr("33", "[cancelled]"))
}

func FormatToolArgSummary(name string, raw json.RawMessage) string {
	var m map[string]any
	_ = json.Unmarshal(raw, &m)
	getStr := func(k string) string {
		if v, ok := m[k].(string); ok {
			return v
		}
		return ""
	}
	var s string
	switch name {
	case "bash":
		s = getStr("command")
	case "read", "write":
		s = getStr("path")
	case "grep":
		s = getStr("pattern")
		if p := getStr("path"); p != "" {
			s += " in " + p
		}
	case "read_history":
		if v, ok := m["expand_index"]; ok && v != nil {
			if f, ok := v.(float64); ok {
				s = fmt.Sprintf("expand %d", int(f))
			}
		}
		if s == "" {
			off := 0
			lim := 20
			if f, ok := m["offset"].(float64); ok {
				off = int(f)
			}
			if f, ok := m["limit"].(float64); ok && int(f) > 0 {
				lim = int(f)
			}
			s = fmt.Sprintf("%d+%d", off, lim)
		}
	case "task_create":
		s = getStr("title")
	case "task_update":
		id := getStr("id")
		st := getStr("status")
		if st == "" {
			st = "text"
		}
		s = strings.TrimSpace(id + " " + st)
	case "task_list", "task_get_active":
		s = ""
	default:
		s = string(raw)
	}
	s = strings.ReplaceAll(s, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	return truncateRunes(s, 80)
}

func CountLines(s string) int {
	if s == "" {
		return 0
	}
	n := strings.Count(s, "\n")
	if !strings.HasSuffix(s, "\n") {
		n++
	}
	return n
}

func firstLine(s string, max int) string {
	if idx := strings.IndexAny(s, "\r\n"); idx >= 0 {
		s = s[:idx]
	}
	return truncateRunes(s, max)
}

func FormatToolResultSummary(name string, res ToolResult) (string, bool) {
	if res.Cancelled {
		return "cancelled", false
	}
	if name == "bash" {
		if res.TimedOut {
			return fmt.Sprintf("killed after %ds timeout", res.TimeoutSec), false
		}
		if res.HasExitCode {
			return fmt.Sprintf("exit=%d · %d lines", res.ExitCode, res.LineCount), false
		}
		if res.IsError {
			return "error: " + firstLine(res.Content, 80), true
		}
		return fmt.Sprintf("exit=0 · %d lines", res.LineCount), false
	}
	if res.IsError {
		return "error: " + firstLine(res.Content, 80), true
	}
	switch name {
	case "read":
		return fmt.Sprintf("%d lines", CountLines(res.Content)), false
	case "write":
		return fmt.Sprintf("%d bytes", res.BytesWritten), false
	case "grep":
		if res.MatchCount == 0 {
			return "no matches", false
		}
		return fmt.Sprintf("%d matches", res.MatchCount), false
	case "read_history":
		return fmt.Sprintf("%d entries", res.EntryCount), false
	case "task_create", "task_update", "task_list", "task_get_active":
		return "ok", false
	default:
		return "ok", false
	}
}

// ReplaySession prints earlier turns of a resumed session in the transcript format.
func (r *Renderer) ReplaySession(s *Session) {
	callNames := make(map[string]string)
	for _, e := range s.Entries {
		switch e.Type {
		case "message":
			if e.Role == "user" {
				// Only show top-level session agent user turns (sub-agent briefs are shown via delegate_start)
				if e.Agent == string(s.Agent) {
					var parts []string
					for _, b := range e.Content {
						if b.Type == "text" {
							parts = append(parts, b.Text)
						}
					}
					fmt.Fprintf(r.Out, "%s%s\n", r.PromptStr(), strings.Join(parts, ""))
				}
			} else if e.Role == "assistant" {
				var textParts []string
				for _, b := range e.Content {
					if b.Type == "text" && b.Text != "" {
						textParts = append(textParts, b.Text)
					}
				}
				if len(textParts) > 0 {
					text := strings.Join(textParts, "")
					fmt.Fprintf(r.Out, "%s%s", r.AgentPrefix(AgentKind(e.Agent)), text)
					if !strings.HasSuffix(text, "\n") {
						fmt.Fprintln(r.Out)
					}
				}
			}
		case "tool_use":
			callNames[e.CallID] = e.Name
			if e.Name != "delegate" {
				r.PrintToolCall(e.Name, e.Input)
			}
		case "tool_result":
			name := callNames[e.CallID]
			if name == "delegate" {
				continue
			}
			tc := ""
			if e.ToolContent != nil {
				tc = *e.ToolContent
			}
			isErr := e.IsError != nil && *e.IsError
			res := reconstructToolResult(name, tc, isErr)
			r.PrintToolResult(name, res)
		case "delegate_start":
			r.PrintDelegateStart(e.To, e.Brief)
		case "delegate_end":
			r.PrintDelegateEnd(len([]rune(e.Summary)))
		}
	}
}

func reconstructToolResult(name, content string, isErr bool) ToolResult {
	res := ToolResult{Content: content, IsError: isErr}
	if content == "[cancelled by user]" && isErr {
		res.Cancelled = true
		return res
	}
	switch name {
	case "write":
		var m struct {
			BytesWritten int `json:"bytes_written"`
		}
		if json.Unmarshal([]byte(content), &m) == nil {
			res.BytesWritten = m.BytesWritten
		}
	case "grep":
		if content != "" && content != "no matches" {
			res.MatchCount = CountLines(content)
		}
	case "read_history":
		if content != "" && content != "(no matching entries)" {
			res.EntryCount = CountLines(content)
		}
	case "bash":
		if idx := strings.LastIndex(content, "exit="); idx >= 0 {
			var code int
			if _, err := fmt.Sscanf(content[idx:], "exit=%d", &code); err == nil {
				res.HasExitCode = true
				res.ExitCode = code
				body := strings.TrimSuffix(content[:idx], "\n")
				res.LineCount = CountLines(body)
			}
		}
	}
	return res
}
