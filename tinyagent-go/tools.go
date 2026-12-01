package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type ToolResult struct {
	Content       string
	IsError       bool
	Truncated     bool
	OriginalBytes int

	// Metadata for transcript result summaries
	Cancelled    bool
	TimedOut     bool
	TimeoutSec   int
	HasExitCode  bool
	ExitCode     int
	LineCount    int
	BytesWritten int
	MatchCount   int
	EntryCount   int
}

type Tool struct {
	Name        string
	Description string
	InputSchema map[string]any
	Run         func(ctx context.Context, input json.RawMessage) ToolResult
}

func BuildToolRegistry(sess *Session) map[string]Tool {
	reg := make(map[string]Tool)

	reg["bash"] = Tool{
		Name:        "bash",
		Description: "Run a shell command with bash -c. Returns stdout+stderr and exit status.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"command": map[string]any{
					"type":        "string",
					"description": "Shell command to execute",
				},
				"timeout_s": map[string]any{
					"type":        "integer",
					"description": "Timeout in seconds (default 120)",
				},
			},
			"required": []string{"command"},
		},
		Run: runBashTool,
	}

	reg["grep"] = Tool{
		Name:        "grep",
		Description: "Search files for a regex pattern using rg (or grep -R fallback).",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"pattern": map[string]any{
					"type":        "string",
					"description": "Regex pattern to search for",
				},
				"path": map[string]any{
					"type":        "string",
					"description": "Directory or file to search",
				},
				"glob": map[string]any{
					"type":        "string",
					"description": "Glob pattern to filter files",
				},
				"case_insensitive": map[string]any{
					"type":        "boolean",
					"description": "Case-insensitive search",
				},
			},
			"required": []string{"pattern"},
		},
		Run: runGrepTool,
	}

	reg["read"] = Tool{
		Name:        "read",
		Description: "Read a text file with optional 1-based line offset and line limit (default 2000).",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path": map[string]any{
					"type":        "string",
					"description": "Path to file to read",
				},
				"offset": map[string]any{
					"type":        "integer",
					"description": "Starting line offset (0 or 1-based; default 0)",
				},
				"limit": map[string]any{
					"type":        "integer",
					"description": "Maximum number of lines to read (default 2000)",
				},
			},
			"required": []string{"path"},
		},
		Run: runReadTool,
	}

	reg["write"] = Tool{
		Name:        "write",
		Description: "Write content to a file, creating parent directories and overwriting if it exists.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path": map[string]any{
					"type":        "string",
					"description": "Path to file to write",
				},
				"content": map[string]any{
					"type":        "string",
					"description": "Full content to write",
				},
			},
			"required": []string{"path", "content"},
		},
		Run: runWriteTool,
	}

	reg["read_history"] = Tool{
		Name:        "read_history",
		Description: "Read rendered summaries of earlier session history entries, or expand a single entry by index.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"offset": map[string]any{
					"type":        "integer",
					"description": "0-based entry index to start scanning from (default 0)",
				},
				"limit": map[string]any{
					"type":        "integer",
					"description": "Maximum entries to return (default 20)",
				},
				"types": map[string]any{
					"type":        "array",
					"items":       map[string]any{"type": "string"},
					"description": "Filter by entry type",
				},
				"role": map[string]any{
					"type":        "string",
					"description": "Filter by message role",
				},
				"query": map[string]any{
					"type":        "string",
					"description": "Case-insensitive substring filter",
				},
				"expand_index": map[string]any{
					"type":        "integer",
					"description": "Return full JSON for this single 0-based entry index",
				},
			},
		},
		Run: func(ctx context.Context, input json.RawMessage) ToolResult {
			var args struct {
				Offset      int      `json:"offset"`
				Limit       int      `json:"limit"`
				Types       []string `json:"types"`
				Role        string   `json:"role"`
				Query       string   `json:"query"`
				ExpandIndex *int     `json:"expand_index"`
			}
			if err := json.Unmarshal(input, &args); err != nil {
				return errResult("invalid input: " + err.Error())
			}
			out, count, err := sess.RenderHistory(args.Offset, args.Limit, args.Types, args.Role, args.Query, args.ExpandIndex)
			if err != nil {
				return errResult(err.Error())
			}
			return ToolResult{
				Content:       out,
				OriginalBytes: len(out),
				EntryCount:    count,
			}
		},
	}

	reg["task_create"] = Tool{
		Name:        "task_create",
		Description: "Create a new active task list for this session, archiving any prior list.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"title": map[string]any{
					"type":        "string",
					"description": "Title of the task list",
				},
				"items": map[string]any{
					"type":        "array",
					"items":       map[string]any{"type": "string"},
					"description": "List of task item descriptions",
				},
			},
			"required": []string{"title", "items"},
		},
		Run: func(ctx context.Context, input json.RawMessage) ToolResult {
			var args struct {
				Title string   `json:"title"`
				Items []string `json:"items"`
			}
			if err := json.Unmarshal(input, &args); err != nil {
				return errResult("invalid input: " + err.Error())
			}
			tl, err := CreateTaskList(sess.ID, args.Title, args.Items)
			if err != nil {
				return errResult(err.Error())
			}
			md := RenderTaskListMarkdown(tl)
			return ToolResult{Content: md, OriginalBytes: len(md)}
		},
	}

	reg["task_update"] = Tool{
		Name:        "task_update",
		Description: "Update the status or text of an item in the active task list.",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"id": map[string]any{
					"type":        "string",
					"description": "Task item ID (e.g. t1)",
				},
				"status": map[string]any{
					"type":        "string",
					"enum":        []string{"pending", "in_progress", "done", "skipped"},
					"description": "New status",
				},
				"text": map[string]any{
					"type":        "string",
					"description": "Updated item text",
				},
			},
			"required": []string{"id"},
		},
		Run: func(ctx context.Context, input json.RawMessage) ToolResult {
			var args struct {
				ID     string `json:"id"`
				Status string `json:"status"`
				Text   string `json:"text"`
			}
			if err := json.Unmarshal(input, &args); err != nil {
				return errResult("invalid input: " + err.Error())
			}
			tl, err := UpdateTaskItem(sess.ID, args.ID, args.Status, args.Text)
			if err != nil {
				return errResult(err.Error())
			}
			md := RenderTaskListMarkdown(tl)
			return ToolResult{Content: md, OriginalBytes: len(md)}
		},
	}

	reg["task_list"] = Tool{
		Name:        "task_list",
		Description: "Return the active task list rendered as markdown.",
		InputSchema: map[string]any{
			"type":       "object",
			"properties": map[string]any{},
		},
		Run: func(ctx context.Context, input json.RawMessage) ToolResult {
			tl, _, err := LoadActiveTaskList(sess.ID)
			if err != nil {
				return errResult(err.Error())
			}
			md := RenderTaskListMarkdown(tl)
			return ToolResult{Content: md, OriginalBytes: len(md)}
		},
	}

	reg["task_get_active"] = Tool{
		Name:        "task_get_active",
		Description: "Return the active task file JSON verbatim, or null.",
		InputSchema: map[string]any{
			"type":       "object",
			"properties": map[string]any{},
		},
		Run: func(ctx context.Context, input json.RawMessage) ToolResult {
			p, err := activeTaskFilePath(sess.ID)
			if err != nil {
				return errResult(err.Error())
			}
			if p == "" {
				return ToolResult{Content: "null", OriginalBytes: 4}
			}
			data, err := os.ReadFile(p)
			if err != nil {
				return errResult(err.Error())
			}
			s := strings.TrimSpace(string(data))
			return ToolResult{Content: s, OriginalBytes: len(s)}
		},
	}

	reg["delegate"] = Tool{
		Name:        "delegate",
		Description: "Delegate a focused subtask to a specialist agent (explorer or planner).",
		InputSchema: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"agent": map[string]any{
					"type":        "string",
					"enum":        []string{"explorer", "planner"},
					"description": "Target specialist agent",
				},
				"brief": map[string]any{
					"type":        "string",
					"description": "Clear brief describing what the sub-agent should investigate or plan",
				},
			},
			"required": []string{"agent", "brief"},
		},
		// Handled specially in agent.go
		Run: nil,
	}

	return reg
}

func ToolsForAgent(kind AgentKind, reg map[string]Tool) []Tool {
	var names []string
	switch kind {
	case AgentExplorer:
		names = []string{"bash", "grep", "read", "read_history"}
	case AgentPlanner:
		names = []string{"grep", "read", "read_history", "task_create", "task_update", "task_list", "task_get_active", "delegate"}
	case AgentCoder:
		names = []string{"bash", "grep", "read", "write", "read_history", "task_create", "task_update", "task_list", "task_get_active", "delegate"}
	}
	out := make([]Tool, 0, len(names))
	for _, n := range names {
		if t, ok := reg[n]; ok {
			out = append(out, t)
		}
	}
	return out
}

func errResult(msg string) ToolResult {
	return ToolResult{
		Content:       msg,
		IsError:       true,
		OriginalBytes: len(msg),
	}
}

const (
	maxBashBytes = 100 * 1024
	maxBashLines = 2000
)

func runBashTool(ctx context.Context, input json.RawMessage) ToolResult {
	var args struct {
		Command  string `json:"command"`
		TimeoutS int    `json:"timeout_s"`
	}
	if err := json.Unmarshal(input, &args); err != nil {
		return errResult("invalid input: " + err.Error())
	}
	if args.Command == "" {
		return errResult("missing command")
	}
	timeoutS := args.TimeoutS
	if timeoutS <= 0 {
		timeoutS = 120
	}

	cmd := exec.Command("bash", "-c", args.Command)
	cmd.Stdin = nil // Go uses /dev/null
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	pr, pw, err := os.Pipe()
	if err != nil {
		return errResult("pipe error: " + err.Error())
	}
	cmd.Stdout = pw
	cmd.Stderr = pw

	if err := cmd.Start(); err != nil {
		pr.Close()
		pw.Close()
		return errResult("failed to start bash: " + err.Error())
	}
	pw.Close()

	type readRes struct {
		buf       []byte
		origBytes int
		truncated bool
	}
	readCh := make(chan readRes, 1)
	go func() {
		defer pr.Close()
		var kept bytes.Buffer
		origBytes := 0
		lines := 0
		truncated := false
		tmp := make([]byte, 8192)
		for {
			n, rerr := pr.Read(tmp)
			if n > 0 {
				origBytes += n
				if !truncated {
					chunk := tmp[:n]
					for _, b := range chunk {
						if kept.Len() >= maxBashBytes || lines >= maxBashLines {
							truncated = true
							break
						}
						kept.WriteByte(b)
						if b == '\n' {
							lines++
						}
					}
				}
			}
			if rerr != nil {
				break
			}
		}
		readCh <- readRes{buf: kept.Bytes(), origBytes: origBytes, truncated: truncated}
	}()

	waitCh := make(chan error, 1)
	go func() {
		waitCh <- cmd.Wait()
	}()

	timer := time.NewTimer(time.Duration(timeoutS) * time.Second)
	defer timer.Stop()

	killGroup := func() {
		pgid := cmd.Process.Pid
		_ = syscall.Kill(-pgid, syscall.SIGTERM)
		select {
		case <-waitCh:
			return
		case <-time.After(2 * time.Second):
			_ = syscall.Kill(-pgid, syscall.SIGKILL)
			<-waitCh
		}
	}

	var waitErr error
	timedOut := false
	cancelled := false

	select {
	case waitErr = <-waitCh:
	case <-timer.C:
		timedOut = true
		killGroup()
	case <-ctx.Done():
		cancelled = true
		killGroup()
	}

	// Wait briefly for reader to finish draining after child exit
	var rr readRes
	select {
	case rr = <-readCh:
	case <-time.After(500 * time.Millisecond):
		_ = pr.Close()
		rr = <-readCh
	}

	if cancelled {
		return ToolResult{
			Content:       "[cancelled by user]",
			IsError:       true,
			Cancelled:     true,
			OriginalBytes: len("[cancelled by user]"),
		}
	}

	outStr := string(rr.buf)
	lineCount := CountLines(outStr)
	if rr.truncated {
		outStr += "\n[output truncated]"
	}

	if timedOut {
		msg := fmt.Sprintf("killed after %ds timeout", timeoutS)
		if outStr != "" {
			if !strings.HasSuffix(outStr, "\n") {
				outStr += "\n"
			}
			outStr += msg
		} else {
			outStr = msg
		}
		return ToolResult{
			Content:       outStr,
			IsError:       true,
			Truncated:     rr.truncated,
			OriginalBytes: rr.origBytes,
			TimedOut:      true,
			TimeoutSec:    timeoutS,
			LineCount:     lineCount,
		}
	}

	exitCode := 0
	if waitErr != nil {
		var ee *exec.ExitError
		if errors.As(waitErr, &ee) {
			exitCode = ee.ExitCode()
		} else {
			return errResult(waitErr.Error())
		}
	}

	if outStr != "" && !strings.HasSuffix(outStr, "\n") {
		outStr += "\n"
	}
	outStr += fmt.Sprintf("exit=%d", exitCode)

	return ToolResult{
		Content:       outStr,
		IsError:       false,
		Truncated:     rr.truncated,
		OriginalBytes: rr.origBytes,
		HasExitCode:   true,
		ExitCode:      exitCode,
		LineCount:     lineCount,
	}
}

func runGrepTool(ctx context.Context, input json.RawMessage) ToolResult {
	var args struct {
		Pattern         string `json:"pattern"`
		Path            string `json:"path"`
		Glob            string `json:"glob"`
		CaseInsensitive bool   `json:"case_insensitive"`
	}
	if err := json.Unmarshal(input, &args); err != nil {
		return errResult("invalid input: " + err.Error())
	}
	if args.Pattern == "" {
		return errResult("missing pattern")
	}

	var cmd *exec.Cmd
	if _, err := exec.LookPath("rg"); err == nil {
		rgArgs := []string{"--line-number", "--no-heading", "--color=never"}
		if args.CaseInsensitive {
			rgArgs = append(rgArgs, "-i")
		}
		if args.Glob != "" {
			rgArgs = append(rgArgs, "--glob", args.Glob)
		}
		rgArgs = append(rgArgs, "--", args.Pattern)
		if args.Path != "" {
			rgArgs = append(rgArgs, args.Path)
		}
		cmd = exec.CommandContext(ctx, "rg", rgArgs...)
	} else {
		gArgs := []string{"-R", "-n"}
		if args.CaseInsensitive {
			gArgs = append(gArgs, "-i")
		}
		if args.Glob != "" {
			gArgs = append(gArgs, "--include="+args.Glob)
		}
		gArgs = append(gArgs, "--", args.Pattern)
		if args.Path != "" {
			gArgs = append(gArgs, args.Path)
		} else {
			gArgs = append(gArgs, ".")
		}
		cmd = exec.CommandContext(ctx, "grep", gArgs...)
	}
	cmd.Stdin = nil
	out, err := cmd.CombinedOutput()
	if ctx.Err() != nil {
		return ToolResult{Content: "[cancelled by user]", IsError: true, Cancelled: true, OriginalBytes: len("[cancelled by user]")}
	}
	if err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) && ee.ExitCode() == 1 {
			return ToolResult{Content: "no matches", OriginalBytes: 0, MatchCount: 0}
		}
		return errResult(strings.TrimSpace(string(out)))
	}

	origBytes := len(out)
	truncated := false
	if len(out) > maxBashBytes {
		out = out[:maxBashBytes]
		truncated = true
	}
	s := string(out)
	matches := CountLines(s)
	if truncated {
		s += "\n[output truncated]"
	}
	return ToolResult{
		Content:       s,
		Truncated:     truncated,
		OriginalBytes: origBytes,
		MatchCount:    matches,
	}
}

func runReadTool(ctx context.Context, input json.RawMessage) ToolResult {
	var args struct {
		Path   string `json:"path"`
		Offset int    `json:"offset"`
		Limit  int    `json:"limit"`
	}
	if err := json.Unmarshal(input, &args); err != nil {
		return errResult("invalid input: " + err.Error())
	}
	if args.Path == "" {
		return errResult("missing path")
	}
	f, err := os.Open(args.Path)
	if err != nil {
		return errResult(err.Error())
	}
	defer f.Close()

	data, err := io.ReadAll(f)
	if err != nil {
		return errResult(err.Error())
	}

	// Reject binary files (NUL byte in first 8KB)
	checkLen := len(data)
	if checkLen > 8192 {
		checkLen = 8192
	}
	if bytes.IndexByte(data[:checkLen], 0) >= 0 {
		return errResult("cannot read binary file: " + args.Path)
	}

	limit := args.Limit
	if limit <= 0 {
		limit = 2000
	}
	offset := args.Offset
	if offset < 0 {
		offset = 0
	}

	text := string(data)
	if text == "" {
		return ToolResult{Content: "", OriginalBytes: 0}
	}

	// Split preserving trailing newline semantics
	hasTrailingNL := strings.HasSuffix(text, "\n")
	lines := strings.Split(text, "\n")
	if hasTrailingNL {
		lines = lines[:len(lines)-1]
	}

	if offset >= len(lines) {
		return ToolResult{Content: "", OriginalBytes: len(data)}
	}
	end := offset + limit
	truncated := false
	if end < len(lines) {
		truncated = true
	} else {
		end = len(lines)
	}
	slice := lines[offset:end]
	out := strings.Join(slice, "\n")
	if hasTrailingNL && end == len(lines) {
		out += "\n"
	} else if truncated {
		out += "\n"
	}
	return ToolResult{
		Content:       out,
		Truncated:     truncated,
		OriginalBytes: len(data),
	}
}

func runWriteTool(ctx context.Context, input json.RawMessage) ToolResult {
	var args struct {
		Path    string `json:"path"`
		Content string `json:"content"`
	}
	if err := json.Unmarshal(input, &args); err != nil {
		return errResult("invalid input: " + err.Error())
	}
	if args.Path == "" {
		return errResult("missing path")
	}
	dir := filepath.Dir(args.Path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return errResult(err.Error())
		}
	}
	data := []byte(args.Content)
	if err := os.WriteFile(args.Path, data, 0o644); err != nil {
		return errResult(err.Error())
	}
	resJSON := fmt.Sprintf(`{"bytes_written":%d}`, len(data))
	return ToolResult{
		Content:       resJSON,
		OriginalBytes: len(resJSON),
		BytesWritten:  len(data),
	}
}
