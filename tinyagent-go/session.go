package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

type Usage struct {
	In        int `json:"in"`
	Out       int `json:"out"`
	CacheRead int `json:"cache_read"`
}

type ContentBlock struct {
	Type     string          `json:"type"`
	Text     string          `json:"text,omitempty"`
	Thinking string          `json:"thinking,omitempty"`
	ID       string          `json:"id,omitempty"`
	Name     string          `json:"name,omitempty"`
	Input    json.RawMessage `json:"input,omitempty"`
}

type Entry struct {
	Type          string          `json:"type"`
	ID            string          `json:"id"`
	TS            string          `json:"ts"`
	Cwd           string          `json:"cwd,omitempty"`
	GitBranch     *string         `json:"git_branch,omitempty"`
	Agent         string          `json:"agent,omitempty"`
	Model         string          `json:"model,omitempty"`
	Role          string          `json:"role,omitempty"`
	Content       []ContentBlock  `json:"content,omitempty"`
	Usage         *Usage          `json:"usage,omitempty"`
	StopReason    string          `json:"stop_reason,omitempty"`
	CallID        string          `json:"call_id,omitempty"`
	Name          string          `json:"name,omitempty"`
	Input         json.RawMessage `json:"input,omitempty"`
	IsError       *bool           `json:"is_error,omitempty"`
	ToolContent   *string         `json:"-"` // handled via custom marshal/unmarshal since "content" is array on message and string on tool_result
	Truncated     *bool           `json:"truncated,omitempty"`
	OriginalBytes *int            `json:"original_bytes,omitempty"`
	From          string          `json:"from,omitempty"`
	To            string          `json:"to,omitempty"`
	ParentCallID  string          `json:"parent_call_id,omitempty"`
	Brief         string          `json:"brief,omitempty"`
	Summary       string          `json:"summary,omitempty"`

	// Raw JSON line cached for token counting and expand_index
	RawLine string `json:"-"`
}

// MarshalJSON handles the polymorphic "content" field and explicit null git_branch on session_start.
func (e Entry) MarshalJSON() ([]byte, error) {
	switch e.Type {
	case "session_start":
		return json.Marshal(struct {
			Type      string  `json:"type"`
			ID        string  `json:"id"`
			TS        string  `json:"ts"`
			Cwd       string  `json:"cwd"`
			GitBranch *string `json:"git_branch"`
			Agent     string  `json:"agent"`
			Model     string  `json:"model"`
		}{
			Type:      e.Type,
			ID:        e.ID,
			TS:        e.TS,
			Cwd:       e.Cwd,
			GitBranch: e.GitBranch,
			Agent:     e.Agent,
			Model:     e.Model,
		})
	case "message":
		return json.Marshal(struct {
			Type       string         `json:"type"`
			ID         string         `json:"id"`
			TS         string         `json:"ts"`
			Role       string         `json:"role"`
			Agent      string         `json:"agent"`
			Content    []ContentBlock `json:"content"`
			Usage      *Usage         `json:"usage,omitempty"`
			StopReason string         `json:"stop_reason,omitempty"`
		}{
			Type:       e.Type,
			ID:         e.ID,
			TS:         e.TS,
			Role:       e.Role,
			Agent:      e.Agent,
			Content:    e.Content,
			Usage:      e.Usage,
			StopReason: e.StopReason,
		})
	case "tool_use":
		inp := e.Input
		if len(inp) == 0 {
			inp = json.RawMessage("{}")
		}
		return json.Marshal(struct {
			Type   string          `json:"type"`
			ID     string          `json:"id"`
			TS     string          `json:"ts"`
			Agent  string          `json:"agent"`
			CallID string          `json:"call_id"`
			Name   string          `json:"name"`
			Input  json.RawMessage `json:"input"`
		}{
			Type:   e.Type,
			ID:     e.ID,
			TS:     e.TS,
			Agent:  e.Agent,
			CallID: e.CallID,
			Name:   e.Name,
			Input:  inp,
		})
	case "tool_result":
		isErr := false
		if e.IsError != nil {
			isErr = *e.IsError
		}
		trunc := false
		if e.Truncated != nil {
			trunc = *e.Truncated
		}
		orig := 0
		if e.OriginalBytes != nil {
			orig = *e.OriginalBytes
		}
		tc := ""
		if e.ToolContent != nil {
			tc = *e.ToolContent
		}
		return json.Marshal(struct {
			Type          string `json:"type"`
			ID            string `json:"id"`
			TS            string `json:"ts"`
			Agent         string `json:"agent"`
			CallID        string `json:"call_id"`
			IsError       bool   `json:"is_error"`
			Content       string `json:"content"`
			Truncated     bool   `json:"truncated"`
			OriginalBytes int    `json:"original_bytes"`
		}{
			Type:          e.Type,
			ID:            e.ID,
			TS:            e.TS,
			Agent:         e.Agent,
			CallID:        e.CallID,
			IsError:       isErr,
			Content:       tc,
			Truncated:     trunc,
			OriginalBytes: orig,
		})
	case "delegate_start":
		return json.Marshal(struct {
			Type         string `json:"type"`
			ID           string `json:"id"`
			TS           string `json:"ts"`
			From         string `json:"from"`
			To           string `json:"to"`
			ParentCallID string `json:"parent_call_id"`
			Brief        string `json:"brief"`
		}{
			Type:         e.Type,
			ID:           e.ID,
			TS:           e.TS,
			From:         e.From,
			To:           e.To,
			ParentCallID: e.ParentCallID,
			Brief:        e.Brief,
		})
	case "delegate_end":
		return json.Marshal(struct {
			Type         string `json:"type"`
			ID           string `json:"id"`
			TS           string `json:"ts"`
			From         string `json:"from"`
			To           string `json:"to"`
			ParentCallID string `json:"parent_call_id"`
			Summary      string `json:"summary"`
		}{
			Type:         e.Type,
			ID:           e.ID,
			TS:           e.TS,
			From:         e.From,
			To:           e.To,
			ParentCallID: e.ParentCallID,
			Summary:      e.Summary,
		})
	default:
		type alias Entry
		return json.Marshal(alias(e))
	}
}

func UnmarshalEntry(line string) (Entry, error) {
	var raw struct {
		Type          string          `json:"type"`
		ID            string          `json:"id"`
		TS            string          `json:"ts"`
		Cwd           string          `json:"cwd"`
		GitBranch     *string         `json:"git_branch"`
		Agent         string          `json:"agent"`
		Model         string          `json:"model"`
		Role          string          `json:"role"`
		Content       json.RawMessage `json:"content"`
		Usage         *Usage          `json:"usage"`
		StopReason    string          `json:"stop_reason"`
		CallID        string          `json:"call_id"`
		Name          string          `json:"name"`
		Input         json.RawMessage `json:"input"`
		IsError       *bool           `json:"is_error"`
		Truncated     *bool           `json:"truncated"`
		OriginalBytes *int            `json:"original_bytes"`
		From          string          `json:"from"`
		To            string          `json:"to"`
		ParentCallID  string          `json:"parent_call_id"`
		Brief         string          `json:"brief"`
		Summary       string          `json:"summary"`
	}
	if err := json.Unmarshal([]byte(line), &raw); err != nil {
		return Entry{}, err
	}
	e := Entry{
		Type:          raw.Type,
		ID:            raw.ID,
		TS:            raw.TS,
		Cwd:           raw.Cwd,
		GitBranch:     raw.GitBranch,
		Agent:         raw.Agent,
		Model:         raw.Model,
		Role:          raw.Role,
		Usage:         raw.Usage,
		StopReason:    raw.StopReason,
		CallID:        raw.CallID,
		Name:          raw.Name,
		Input:         raw.Input,
		IsError:       raw.IsError,
		Truncated:     raw.Truncated,
		OriginalBytes: raw.OriginalBytes,
		From:          raw.From,
		To:            raw.To,
		ParentCallID:  raw.ParentCallID,
		Brief:         raw.Brief,
		Summary:       raw.Summary,
		RawLine:       line,
	}
	if len(raw.Content) > 0 {
		if raw.Type == "tool_result" {
			var s string
			if err := json.Unmarshal(raw.Content, &s); err == nil {
				e.ToolContent = &s
			}
		} else {
			var blocks []ContentBlock
			if err := json.Unmarshal(raw.Content, &blocks); err == nil {
				e.Content = blocks
			} else {
				var s string
				if err := json.Unmarshal(raw.Content, &s); err == nil {
					e.Content = []ContentBlock{{Type: "text", Text: s}}
				}
			}
		}
	}
	return e, nil
}

type Session struct {
	ID        string
	Path      string
	Cwd       string
	GitBranch *string
	Agent     AgentKind
	Model     string
	Entries   []Entry
	persisted bool
}

func NewSession(cwd string, gitBranch *string, agent AgentKind, model string) *Session {
	id := NewULID()
	path := filepath.Join(SessionsDir(), id+".jsonl")
	start := Entry{
		Type:      "session_start",
		ID:        NewULID(),
		TS:        NowTS(),
		Cwd:       cwd,
		GitBranch: gitBranch,
		Agent:     string(agent),
		Model:     model,
	}
	if b, err := json.Marshal(start); err == nil {
		start.RawLine = string(b)
	}
	return &Session{
		ID:        id,
		Path:      path,
		Cwd:       cwd,
		GitBranch: gitBranch,
		Agent:     agent,
		Model:     model,
		Entries:   []Entry{start},
		persisted: false,
	}
}

func LoadSession(resumeArg string) (*Session, error) {
	dir := SessionsDir()
	var path string
	if resumeArg == "last" {
		matches, err := filepath.Glob(filepath.Join(dir, "*.jsonl"))
		if err != nil || len(matches) == 0 {
			return nil, fmt.Errorf("no sessions found to resume")
		}
		sort.Slice(matches, func(i, j int) bool {
			fi, _ := os.Stat(matches[i])
			fj, _ := os.Stat(matches[j])
			if fi == nil || fj == nil {
				return matches[i] < matches[j]
			}
			return fi.ModTime().Before(fj.ModTime())
		})
		path = matches[len(matches)-1]
	} else {
		candidate := filepath.Join(dir, strings.TrimSuffix(resumeArg, ".jsonl")+".jsonl")
		if _, err := os.Stat(candidate); err == nil {
			path = candidate
		} else {
			matches, _ := filepath.Glob(filepath.Join(dir, resumeArg+"*.jsonl"))
			if len(matches) == 1 {
				path = matches[0]
			} else if len(matches) > 1 {
				return nil, fmt.Errorf("ambiguous session id %q (%d matches)", resumeArg, len(matches))
			} else {
				return nil, fmt.Errorf("session not found: %s", resumeArg)
			}
		}
	}

	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	var entries []Entry
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 16*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		e, err := UnmarshalEntry(line)
		if err != nil {
			continue
		}
		entries = append(entries, e)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if len(entries) == 0 || entries[0].Type != "session_start" {
		return nil, fmt.Errorf("invalid session file (missing session_start): %s", path)
	}

	id := strings.TrimSuffix(filepath.Base(path), ".jsonl")
	start := entries[0]
	agent := AgentKind(start.Agent)
	if !ValidAgent(string(agent)) {
		agent = AgentCoder
	}
	return &Session{
		ID:        id,
		Path:      path,
		Cwd:       start.Cwd,
		GitBranch: start.GitBranch,
		Agent:     agent,
		Model:     start.Model,
		Entries:   entries,
		persisted: true,
	}, nil
}

func (s *Session) ensureDirs() error {
	if err := os.MkdirAll(TinyagentDir(), 0o700); err != nil {
		return err
	}
	if err := os.MkdirAll(SessionsDir(), 0o700); err != nil {
		return err
	}
	return nil
}

func (s *Session) writeLine(line string) error {
	if err := s.ensureDirs(); err != nil {
		return err
	}
	f, err := os.OpenFile(s.Path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.WriteString(line + "\n")
	return err
}

func (s *Session) Append(e Entry) error {
	if e.ID == "" {
		e.ID = NewULID()
	}
	if e.TS == "" {
		e.TS = NowTS()
	}
	b, err := json.Marshal(e)
	if err != nil {
		return err
	}
	e.RawLine = string(b)

	if !s.persisted {
		startLine := s.Entries[0].RawLine
		if startLine == "" {
			sb, _ := json.Marshal(s.Entries[0])
			startLine = string(sb)
			s.Entries[0].RawLine = startLine
		}
		if err := s.writeLine(startLine); err != nil {
			return err
		}
		s.persisted = true
	}
	if err := s.writeLine(e.RawLine); err != nil {
		return err
	}
	s.Entries = append(s.Entries, e)
	return nil
}

func (s *Session) LastUsedTokens(agent AgentKind) int {
	for i := len(s.Entries) - 1; i >= 0; i-- {
		e := s.Entries[i]
		if e.Type == "message" && e.Role == "assistant" && e.Agent == string(agent) && e.Usage != nil {
			return e.Usage.In + e.Usage.Out
		}
	}
	return 0
}

// ReqItem represents a normalized conversation item ready for provider encoding.
type ReqItem struct {
	LogIndex int
	Kind     string // "user", "assistant", "tool_result"
	Content  []ContentBlock
	CallID   string
	ToolText string
	IsError  bool
	Tokens   int
}

func estimateTokens(raw string) int {
	n := len(raw)
	return (n + 3) / 4
}

// BuildRequestItems filters, budgets (safe buffer), and repairs entries for the active agent.
func (s *Session) BuildRequestItems(agent AgentKind, contextWindow int, safeBufferRatio float64) ([]ReqItem, string) {
	// Collect agent-owned entries, dropping anything between delegate_start and delegate_end where from == agent.
	var own []ReqItem
	delegateDepth := 0
	for i, e := range s.Entries {
		if e.Type == "delegate_start" && e.From == string(agent) {
			delegateDepth++
			continue
		}
		if e.Type == "delegate_end" && e.From == string(agent) {
			if delegateDepth > 0 {
				delegateDepth--
			}
			continue
		}
		if delegateDepth > 0 {
			continue
		}
		if e.Agent != string(agent) {
			continue
		}
		if e.Type == "message" && (e.Role == "user" || e.Role == "assistant") {
			own = append(own, ReqItem{
				LogIndex: i,
				Kind:     e.Role,
				Content:  e.Content,
				Tokens:   estimateTokens(e.RawLine),
			})
		} else if e.Type == "tool_result" {
			tc := ""
			if e.ToolContent != nil {
				tc = *e.ToolContent
			}
			isErr := false
			if e.IsError != nil {
				isErr = *e.IsError
			}
			own = append(own, ReqItem{
				LogIndex: i,
				Kind:     "tool_result",
				CallID:   e.CallID,
				ToolText: tc,
				IsError:  isErr,
				Tokens:   estimateTokens(e.RawLine),
			})
		}
	}

	budget := int(float64(contextWindow) * safeBufferRatio)
	if budget < 1 {
		budget = 1
	}

	// Find index of newest user turn so it is always kept.
	lastUserIdx := -1
	for i := len(own) - 1; i >= 0; i-- {
		if own[i].Kind == "user" {
			lastUserIdx = i
			break
		}
	}

	// Walk newest-first until budget is exceeded; stop at first entry that doesn't fit.
	startIdx := len(own)
	used := 0
	for i := len(own) - 1; i >= 0; i-- {
		t := own[i].Tokens
		if used+t > budget {
			if lastUserIdx >= 0 && i >= lastUserIdx {
				// Must keep newest user turn (and anything after it in the current turn)
				used += t
				startIdx = i
				continue
			}
			break
		}
		used += t
		startIdx = i
	}
	if startIdx > len(own) {
		startIdx = len(own)
	}
	droppedCount := startIdx
	kept := own[startIdx:]

	// Step 0: Start at a user turn.
	for len(kept) > 0 && kept[0].Kind != "user" {
		kept = kept[1:]
		droppedCount++
	}

	// Repair steps 2, 3, 4:
	// Walk kept items, deduplicating call_ids, removing orphaned tool_results,
	// and inserting synthetic tool_results for unanswered tool_uses.
	var repaired []ReqItem
	seenCallIDs := make(map[string]bool)
	seenResultIDs := make(map[string]bool)

	// Index available tool_results after each assistant message.
	for i := 0; i < len(kept); i++ {
		it := kept[i]
		switch it.Kind {
		case "user":
			repaired = append(repaired, it)
		case "assistant":
			// Deduplicate tool_use call_ids within assistant blocks
			var blocks []ContentBlock
			var callOrder []string
			for _, b := range it.Content {
				if b.Type == "tool_use" {
					if seenCallIDs[b.ID] {
						continue
					}
					seenCallIDs[b.ID] = true
					callOrder = append(callOrder, b.ID)
				}
				blocks = append(blocks, b)
			}
			if len(blocks) == 0 {
				continue
			}
			it.Content = blocks
			repaired = append(repaired, it)

			if len(callOrder) > 0 {
				// Gather immediately following tool_results
				found := make(map[string]ReqItem)
				j := i + 1
				for j < len(kept) && kept[j].Kind == "tool_result" {
					tr := kept[j]
					if !seenResultIDs[tr.CallID] {
						seenResultIDs[tr.CallID] = true
						found[tr.CallID] = tr
					}
					j++
				}
				i = j - 1
				for _, cid := range callOrder {
					if tr, ok := found[cid]; ok {
						repaired = append(repaired, tr)
					} else {
						repaired = append(repaired, ReqItem{
							LogIndex: it.LogIndex,
							Kind:     "tool_result",
							CallID:   cid,
							ToolText: "[tool call interrupted: no result recorded]",
							IsError:  true,
						})
					}
				}
			}
		case "tool_result":
			// Orphaned tool_result (not immediately after an assistant message with matching tool_use) -> drop
			continue
		}
	}

	// Build history manifest
	lastLogIdx := len(s.Entries) - 1
	if lastLogIdx < 0 {
		lastLogIdx = 0
	}
	var manifest string
	if droppedCount == 0 || len(repaired) == 0 {
		manifest = fmt.Sprintf("History: entries 0..%d are all in context.", lastLogIdx)
	} else {
		k := repaired[0].LogIndex - 1
		if k < 0 {
			k = 0
		}
		manifest = fmt.Sprintf("History: entries 0..%d are not in context; call read_history to fetch them. Entries %d..%d follow.", k, k+1, lastLogIdx)
	}

	return repaired, manifest
}

// RenderHistory implements the read_history tool logic.
func (s *Session) RenderHistory(offset, limit int, types []string, role, query string, expandIndex *int) (string, int, error) {
	if expandIndex != nil {
		idx := *expandIndex
		if idx < 0 || idx >= len(s.Entries) {
			return "", 0, fmt.Errorf("index %d out of range (0..%d)", idx, len(s.Entries)-1)
		}
		raw := s.Entries[idx].RawLine
		if raw == "" {
			b, _ := json.Marshal(s.Entries[idx])
			raw = string(b)
		}
		return raw, 1, nil
	}

	if offset < 0 {
		offset = 0
	}
	if limit <= 0 {
		limit = 20
	}

	typeSet := make(map[string]bool, len(types))
	for _, t := range types {
		typeSet[t] = true
	}

	// Map call_id -> tool name for tool_result <who>
	callNames := make(map[string]string)
	for _, e := range s.Entries {
		if e.Type == "tool_use" && e.CallID != "" && e.Name != "" {
			callNames[e.CallID] = e.Name
		}
	}

	qLower := strings.ToLower(query)
	var lines []string
	for i := offset; i < len(s.Entries) && len(lines) < limit; i++ {
		e := s.Entries[i]
		if len(typeSet) > 0 && !typeSet[e.Type] {
			continue
		}
		if role != "" && e.Role != role {
			continue
		}
		rendered := formatHistoryLine(i, e, callNames)
		if qLower != "" && !strings.Contains(strings.ToLower(rendered), qLower) {
			continue
		}
		lines = append(lines, rendered)
	}
	if len(lines) == 0 {
		return "(no matching entries)", 0, nil
	}
	return strings.Join(lines, "\n"), len(lines), nil
}

func formatHistoryLine(idx int, e Entry, callNames map[string]string) string {
	var who, preview string
	switch e.Type {
	case "session_start":
		who = "-"
		branch := "no git branch"
		if e.GitBranch != nil && *e.GitBranch != "" {
			branch = *e.GitBranch
		}
		preview = fmt.Sprintf("cwd=%s branch=%s agent=%s model=%s", e.Cwd, branch, e.Agent, e.Model)
	case "message":
		who = e.Agent + "/" + e.Role
		var parts []string
		for _, b := range e.Content {
			switch b.Type {
			case "text":
				if b.Text != "" {
					parts = append(parts, b.Text)
				}
			case "tool_use":
				parts = append(parts, fmt.Sprintf("[tool_use:%s]", b.Name))
			}
		}
		preview = strings.Join(parts, " ")
	case "tool_use":
		who = e.Agent + "/" + e.Name
		preview = string(e.Input)
	case "tool_result":
		name := callNames[e.CallID]
		if name == "" {
			name = e.CallID
		}
		who = e.Agent + "/" + name
		if e.ToolContent != nil {
			preview = *e.ToolContent
		}
	case "delegate_start":
		who = e.From + "→" + e.To
		preview = e.Brief
	case "delegate_end":
		who = e.From + "→" + e.To
		preview = e.Summary
	default:
		who = "-"
		preview = e.RawLine
	}
	preview = strings.ReplaceAll(preview, "\r", " ")
	preview = strings.ReplaceAll(preview, "\n", " ")
	preview = truncateRunes(preview, 200)
	return fmt.Sprintf("[%d] %s %s %s: %s", idx, e.TS, e.Type, who, preview)
}

func truncateRunes(s string, max int) string {
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	if max <= 1 {
		return string(r[:max])
	}
	return string(r[:max-1]) + "…"
}
