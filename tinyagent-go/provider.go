package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"time"
)

type DeltaKind int

const (
	DeltaText DeltaKind = iota
	DeltaToolUseStart
	DeltaToolUseDelta
	DeltaThinking
	DeltaStop
)

type Delta struct {
	Kind       DeltaKind
	Text       string
	CallID     string
	ToolName   string
	InputChunk string
	StopReason string
	Usage      *Usage
}

func newHTTPClient() *http.Client {
	return &http.Client{
		Transport: &http.Transport{
			DialContext: (&net.Dialer{
				Timeout:   30 * time.Second,
				KeepAlive: 30 * time.Second,
			}).DialContext,
			TLSHandshakeTimeout: 30 * time.Second,
		},
	}
}

type idleTimeoutReader struct {
	rc       io.ReadCloser
	timeout  time.Duration
	timer    *time.Timer
	timedOut atomic.Bool
	cancel   context.CancelFunc
}

func newIdleTimeoutReader(rc io.ReadCloser, timeout time.Duration, cancel context.CancelFunc) *idleTimeoutReader {
	r := &idleTimeoutReader{
		rc:      rc,
		timeout: timeout,
		cancel:  cancel,
	}
	r.timer = time.AfterFunc(timeout, func() {
		r.timedOut.Store(true)
		cancel()
		_ = rc.Close()
	})
	return r
}

func (r *idleTimeoutReader) Read(p []byte) (int, error) {
	n, err := r.rc.Read(p)
	if n > 0 {
		r.timer.Reset(r.timeout)
	}
	return n, err
}

func (r *idleTimeoutReader) Close() error {
	r.timer.Stop()
	return r.rc.Close()
}

func StreamProvider(
	ctx context.Context,
	cfg *Config,
	ep AgentEndpoint,
	systemPrompt string,
	items []ReqItem,
	tools []Tool,
	onDelta func(Delta),
) error {
	switch ep.Provider {
	case ProviderOpenAI:
		return streamOpenAI(ctx, cfg, ep.Model, systemPrompt, items, tools, onDelta)
	case ProviderAnthropic:
		return streamAnthropic(ctx, cfg, ep.Model, systemPrompt, items, tools, onDelta)
	default:
		return fmt.Errorf("unknown provider: %s", ep.Provider)
	}
}

func DebugPrompt(ctx context.Context, cfg *Config, ep AgentEndpoint, systemPrompt, userText string, tools []Tool) ([]byte, error) {
	items := []ReqItem{{
		Kind:    "user",
		Content: []ContentBlock{{Type: "text", Text: userText}},
	}}
	switch ep.Provider {
	case ProviderOpenAI:
		return debugOpenAI(ctx, cfg, ep.Model, systemPrompt, items, tools)
	case ProviderAnthropic:
		return debugAnthropic(ctx, cfg, ep.Model, systemPrompt, items, tools)
	default:
		return nil, fmt.Errorf("unknown provider: %s", ep.Provider)
	}
}

// ── OpenAI Chat Completions ──────────────────────────────────────────────────

func buildOpenAIPayload(cfg *Config, model, systemPrompt string, items []ReqItem, tools []Tool, stream bool, maxTokens int) map[string]any {
	msgs := make([]map[string]any, 0, len(items)+1)
	msgs = append(msgs, map[string]any{
		"role":    "system",
		"content": systemPrompt,
	})
	for _, it := range items {
		switch it.Kind {
		case "user":
			var sb strings.Builder
			for _, b := range it.Content {
				if b.Type == "text" {
					sb.WriteString(b.Text)
				}
			}
			msgs = append(msgs, map[string]any{
				"role":    "user",
				"content": sb.String(),
			})
		case "assistant":
			var sb strings.Builder
			var tcs []map[string]any
			for _, b := range it.Content {
				switch b.Type {
				case "text":
					sb.WriteString(b.Text)
				case "tool_use":
					argStr := string(b.Input)
					if argStr == "" {
						argStr = "{}"
					}
					tcs = append(tcs, map[string]any{
						"id":   b.ID,
						"type": "function",
						"function": map[string]any{
							"name":      b.Name,
							"arguments": argStr,
						},
					})
				}
			}
			m := map[string]any{"role": "assistant"}
			if sb.Len() > 0 {
				m["content"] = sb.String()
			} else {
				m["content"] = nil
			}
			if len(tcs) > 0 {
				m["tool_calls"] = tcs
			}
			msgs = append(msgs, m)
		case "tool_result":
			content := it.ToolText
			if it.IsError {
				content = "Error: " + content
			}
			msgs = append(msgs, map[string]any{
				"role":         "tool",
				"tool_call_id": it.CallID,
				"content":      content,
			})
		}
	}

	payload := map[string]any{
		"model":                 model,
		"stream":                stream,
		"max_completion_tokens": maxTokens,
		"messages":              msgs,
	}
	if stream {
		payload["stream_options"] = map[string]any{"include_usage": true}
	}
	if cfg.ReasoningEffort != nil {
		payload["reasoning_effort"] = *cfg.ReasoningEffort
	}
	if len(tools) > 0 {
		oaiTools := make([]map[string]any, 0, len(tools))
		for _, t := range tools {
			oaiTools = append(oaiTools, map[string]any{
				"type": "function",
				"function": map[string]any{
					"name":        t.Name,
					"description": t.Description,
					"parameters":  t.InputSchema,
				},
			})
		}
		payload["tools"] = oaiTools
	}
	return payload
}

func extractAPIError(status int, body []byte) error {
	var parsed struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal(body, &parsed) == nil && parsed.Error.Message != "" {
		return errors.New(parsed.Error.Message)
	}
	s := strings.TrimSpace(string(body))
	if len(s) > 300 {
		s = s[:300]
	}
	if s == "" {
		return fmt.Errorf("HTTP %d", status)
	}
	return fmt.Errorf("HTTP %d: %s", status, s)
}

func debugOpenAI(ctx context.Context, cfg *Config, model, systemPrompt string, items []ReqItem, tools []Tool) ([]byte, error) {
	payload := buildOpenAIPayload(cfg, model, systemPrompt, items, tools, false, 1024)
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	url := cfg.OpenAIBaseURL + "/chat/completions"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(bodyBytes))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+cfg.OpenAIKey)
	req.Header.Set("Content-Type", "application/json")

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return data, extractAPIError(resp.StatusCode, data)
	}
	return data, nil
}

func streamOpenAI(ctx context.Context, cfg *Config, model, systemPrompt string, items []ReqItem, tools []Tool, onDelta func(Delta)) error {
	reqCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	payload := buildOpenAIPayload(cfg, model, systemPrompt, items, tools, true, 32000)
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	url := cfg.OpenAIBaseURL + "/chat/completions"
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, url, bytes.NewReader(bodyBytes))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+cfg.OpenAIKey)
	req.Header.Set("Content-Type", "application/json")

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return err
	}

	// Ensure context cancellation immediately unblocks body reads
	stopClose := context.AfterFunc(ctx, func() {
		_ = resp.Body.Close()
	})
	defer stopClose()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		defer resp.Body.Close()
		data, _ := io.ReadAll(resp.Body)
		return extractAPIError(resp.StatusCode, data)
	}

	idleDur := time.Duration(cfg.IdleTimeoutSec) * time.Second
	itr := newIdleTimeoutReader(resp.Body, idleDur, cancel)
	defer itr.Close()

	sc := bufio.NewScanner(itr)
	sc.Buffer(make([]byte, 64*1024), 4*1024*1024)

	type oaiChunk struct {
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
		Choices []struct {
			FinishReason *string `json:"finish_reason"`
			Delta        struct {
				Content   *string `json:"content"`
				ToolCalls []struct {
					Index    int    `json:"index"`
					ID       string `json:"id"`
					Function struct {
						Name      string `json:"name"`
						Arguments string `json:"arguments"`
					} `json:"function"`
				} `json:"tool_calls"`
			} `json:"delta"`
		} `json:"choices"`
		Usage *struct {
			PromptTokens        int `json:"prompt_tokens"`
			CompletionTokens    int `json:"completion_tokens"`
			PromptTokensDetails *struct {
				CachedTokens int `json:"cached_tokens"`
			} `json:"prompt_tokens_details"`
		} `json:"usage"`
	}

	toolCallIDs := make(map[int]string)
	stopReason := "end_turn"
	var usage *Usage
	doneEmitted := false

	for sc.Scan() {
		line := strings.TrimRight(sc.Text(), "\r")
		if line == "" || strings.HasPrefix(line, ":") {
			continue
		}
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if data == "[DONE]" {
			onDelta(Delta{Kind: DeltaStop, StopReason: stopReason, Usage: usage})
			doneEmitted = true
			break
		}
		var ch oaiChunk
		if err := json.Unmarshal([]byte(data), &ch); err != nil {
			continue
		}
		if ch.Error != nil && ch.Error.Message != "" {
			return errors.New(ch.Error.Message)
		}
		if ch.Usage != nil {
			u := &Usage{
				In:  ch.Usage.PromptTokens,
				Out: ch.Usage.CompletionTokens,
			}
			if ch.Usage.PromptTokensDetails != nil {
				u.CacheRead = ch.Usage.PromptTokensDetails.CachedTokens
			}
			usage = u
		}
		if len(ch.Choices) > 0 {
			c0 := ch.Choices[0]
			if c0.Delta.Content != nil && *c0.Delta.Content != "" {
				onDelta(Delta{Kind: DeltaText, Text: *c0.Delta.Content})
			}
			for _, tc := range c0.Delta.ToolCalls {
				if tc.ID != "" {
					toolCallIDs[tc.Index] = tc.ID
					onDelta(Delta{Kind: DeltaToolUseStart, CallID: tc.ID, ToolName: tc.Function.Name})
				} else if _, ok := toolCallIDs[tc.Index]; !ok && tc.Function.Name != "" {
					id := fmt.Sprintf("call_%d", tc.Index)
					toolCallIDs[tc.Index] = id
					onDelta(Delta{Kind: DeltaToolUseStart, CallID: id, ToolName: tc.Function.Name})
				}
				if tc.Function.Arguments != "" {
					onDelta(Delta{Kind: DeltaToolUseDelta, CallID: toolCallIDs[tc.Index], InputChunk: tc.Function.Arguments})
				}
			}
			if c0.FinishReason != nil && *c0.FinishReason != "" {
				switch *c0.FinishReason {
				case "stop":
					stopReason = "end_turn"
				case "tool_calls":
					stopReason = "tool_use"
				case "length":
					stopReason = "max_tokens"
				default:
					stopReason = "end_turn"
				}
			}
		}
	}

	if itr.timedOut.Load() {
		return fmt.Errorf("no data from openai for %ds", cfg.IdleTimeoutSec)
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err := sc.Err(); err != nil {
		return err
	}
	if !doneEmitted {
		onDelta(Delta{Kind: DeltaStop, StopReason: stopReason, Usage: usage})
	}
	return nil
}

// ── Anthropic Messages ───────────────────────────────────────────────────────

func buildAnthropicPayload(model, systemPrompt string, items []ReqItem, tools []Tool, stream bool, maxTokens int) map[string]any {
	type antMsg struct {
		Role       string
		ToolBlocks []map[string]any
		Other      []map[string]any
	}
	var merged []antMsg

	push := func(role string, isToolResult bool, blocks ...map[string]any) {
		if len(blocks) == 0 {
			return
		}
		if len(merged) == 0 || merged[len(merged)-1].Role != role {
			merged = append(merged, antMsg{Role: role})
		}
		last := &merged[len(merged)-1]
		if isToolResult {
			last.ToolBlocks = append(last.ToolBlocks, blocks...)
		} else {
			last.Other = append(last.Other, blocks...)
		}
	}

	for _, it := range items {
		switch it.Kind {
		case "user":
			var bs []map[string]any
			for _, b := range it.Content {
				if b.Type == "text" {
					bs = append(bs, map[string]any{"type": "text", "text": b.Text})
				}
			}
			push("user", false, bs...)
		case "assistant":
			var bs []map[string]any
			for _, b := range it.Content {
				switch b.Type {
				case "text":
					if b.Text != "" {
						bs = append(bs, map[string]any{"type": "text", "text": b.Text})
					}
				case "tool_use":
					var inp any = map[string]any{}
					if len(b.Input) > 0 {
						var parsed any
						if json.Unmarshal(b.Input, &parsed) == nil && parsed != nil {
							inp = parsed
						}
					}
					bs = append(bs, map[string]any{
						"type":  "tool_use",
						"id":    b.ID,
						"name":  b.Name,
						"input": inp,
					})
				}
			}
			push("assistant", false, bs...)
		case "tool_result":
			push("user", true, map[string]any{
				"type":        "tool_result",
				"tool_use_id": it.CallID,
				"content":     it.ToolText,
				"is_error":    it.IsError,
			})
		}
	}

	outMsgs := make([]map[string]any, 0, len(merged))
	for _, m := range merged {
		// Tool results always go before any text in a user message
		content := make([]map[string]any, 0, len(m.ToolBlocks)+len(m.Other))
		content = append(content, m.ToolBlocks...)
		content = append(content, m.Other...)
		outMsgs = append(outMsgs, map[string]any{
			"role":    m.Role,
			"content": content,
		})
	}

	payload := map[string]any{
		"model":      model,
		"max_tokens": maxTokens,
		"system":     systemPrompt,
		"messages":   outMsgs,
		"stream":     stream,
	}
	if len(tools) > 0 {
		antTools := make([]map[string]any, 0, len(tools))
		for _, t := range tools {
			antTools = append(antTools, map[string]any{
				"name":         t.Name,
				"description":  t.Description,
				"input_schema": t.InputSchema,
			})
		}
		payload["tools"] = antTools
	}
	return payload
}

func debugAnthropic(ctx context.Context, cfg *Config, model, systemPrompt string, items []ReqItem, tools []Tool) ([]byte, error) {
	payload := buildAnthropicPayload(model, systemPrompt, items, tools, false, 1024)
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	url := cfg.AnthropicURL + "/v1/messages"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(bodyBytes))
	if err != nil {
		return nil, err
	}
	req.Header.Set("x-api-key", cfg.AnthropicKey)
	req.Header.Set("anthropic-version", "2023-06-01")
	req.Header.Set("Content-Type", "application/json")

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return data, extractAPIError(resp.StatusCode, data)
	}
	return data, nil
}

func streamAnthropic(ctx context.Context, cfg *Config, model, systemPrompt string, items []ReqItem, tools []Tool, onDelta func(Delta)) error {
	reqCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	payload := buildAnthropicPayload(model, systemPrompt, items, tools, true, 32000)
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	url := cfg.AnthropicURL + "/v1/messages"
	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, url, bytes.NewReader(bodyBytes))
	if err != nil {
		return err
	}
	req.Header.Set("x-api-key", cfg.AnthropicKey)
	req.Header.Set("anthropic-version", "2023-06-01")
	req.Header.Set("Content-Type", "application/json")

	resp, err := newHTTPClient().Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return err
	}

	stopClose := context.AfterFunc(ctx, func() {
		_ = resp.Body.Close()
	})
	defer stopClose()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		defer resp.Body.Close()
		data, _ := io.ReadAll(resp.Body)
		return extractAPIError(resp.StatusCode, data)
	}

	idleDur := time.Duration(cfg.IdleTimeoutSec) * time.Second
	itr := newIdleTimeoutReader(resp.Body, idleDur, cancel)
	defer itr.Close()

	sc := bufio.NewScanner(itr)
	sc.Buffer(make([]byte, 64*1024), 4*1024*1024)

	eventType := ""
	blockCallIDs := make(map[int]string)
	stopReason := "end_turn"
	usage := &Usage{}
	hasUsage := false
	doneEmitted := false

	for sc.Scan() {
		line := strings.TrimRight(sc.Text(), "\r")
		if line == "" || strings.HasPrefix(line, ":") {
			continue
		}
		if strings.HasPrefix(line, "event:") {
			eventType = strings.TrimSpace(strings.TrimPrefix(line, "event:"))
			continue
		}
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))

		switch eventType {
		case "message_start":
			var ev struct {
				Message struct {
					Usage struct {
						InputTokens          int `json:"input_tokens"`
						CacheReadInputTokens int `json:"cache_read_input_tokens"`
					} `json:"usage"`
				} `json:"message"`
			}
			if json.Unmarshal([]byte(data), &ev) == nil {
				usage.In = ev.Message.Usage.InputTokens
				usage.CacheRead = ev.Message.Usage.CacheReadInputTokens
				hasUsage = true
			}
		case "content_block_start":
			var ev struct {
				Index        int `json:"index"`
				ContentBlock struct {
					Type string `json:"type"`
					Text string `json:"text"`
					ID   string `json:"id"`
					Name string `json:"name"`
				} `json:"content_block"`
			}
			if json.Unmarshal([]byte(data), &ev) == nil {
				switch ev.ContentBlock.Type {
				case "text":
					if ev.ContentBlock.Text != "" {
						onDelta(Delta{Kind: DeltaText, Text: ev.ContentBlock.Text})
					}
				case "tool_use":
					blockCallIDs[ev.Index] = ev.ContentBlock.ID
					onDelta(Delta{Kind: DeltaToolUseStart, CallID: ev.ContentBlock.ID, ToolName: ev.ContentBlock.Name})
				}
			}
		case "content_block_delta":
			var ev struct {
				Index int `json:"index"`
				Delta struct {
					Type        string `json:"type"`
					Text        string `json:"text"`
					PartialJSON string `json:"partial_json"`
					Thinking    string `json:"thinking"`
				} `json:"delta"`
			}
			if json.Unmarshal([]byte(data), &ev) == nil {
				switch ev.Delta.Type {
				case "text_delta":
					if ev.Delta.Text != "" {
						onDelta(Delta{Kind: DeltaText, Text: ev.Delta.Text})
					}
				case "input_json_delta":
					if ev.Delta.PartialJSON != "" {
						onDelta(Delta{Kind: DeltaToolUseDelta, CallID: blockCallIDs[ev.Index], InputChunk: ev.Delta.PartialJSON})
					}
				case "thinking_delta":
					if ev.Delta.Thinking != "" {
						onDelta(Delta{Kind: DeltaThinking, Text: ev.Delta.Thinking})
					}
				}
			}
		case "message_delta":
			var ev struct {
				Delta struct {
					StopReason string `json:"stop_reason"`
				} `json:"delta"`
				Usage *struct {
					OutputTokens int `json:"output_tokens"`
				} `json:"usage"`
			}
			if json.Unmarshal([]byte(data), &ev) == nil {
				if ev.Delta.StopReason != "" {
					stopReason = ev.Delta.StopReason
				}
				if ev.Usage != nil {
					usage.Out = ev.Usage.OutputTokens
					hasUsage = true
				}
			}
		case "message_stop":
			var u *Usage
			if hasUsage {
				u = usage
			}
			onDelta(Delta{Kind: DeltaStop, StopReason: stopReason, Usage: u})
			doneEmitted = true
		case "error":
			var ev struct {
				Error struct {
					Message string `json:"message"`
				} `json:"error"`
			}
			if json.Unmarshal([]byte(data), &ev) == nil && ev.Error.Message != "" {
				return errors.New(ev.Error.Message)
			}
			return fmt.Errorf("anthropic stream error: %s", data)
		}
		if doneEmitted {
			break
		}
	}

	if itr.timedOut.Load() {
		return fmt.Errorf("no data from anthropic for %ds", cfg.IdleTimeoutSec)
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err := sc.Err(); err != nil {
		return err
	}
	if !doneEmitted {
		var u *Usage
		if hasUsage {
			u = usage
		}
		onDelta(Delta{Kind: DeltaStop, StopReason: stopReason, Usage: u})
	}
	return nil
}
