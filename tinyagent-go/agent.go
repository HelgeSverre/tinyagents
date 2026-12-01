package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

const maxAgentRounds = 50

// errAlreadyPrinted marks a provider error already rendered on a delegate line.
type errAlreadyPrinted struct {
	err error
}

func (e errAlreadyPrinted) Error() string { return e.err.Error() }

func RunUserTurn(
	ctx context.Context,
	cfg *Config,
	sess *Session,
	reg map[string]Tool,
	rend *Renderer,
	agent AgentKind,
	userText string,
) (string, error) {
	err := sess.Append(Entry{
		Type:    "message",
		Role:    "user",
		Agent:   string(agent),
		Content: []ContentBlock{{Type: "text", Text: userText}},
	})
	if err != nil {
		return "", err
	}

	stopReason, _, err := runAgentLoop(ctx, cfg, sess, reg, rend, agent)
	if stopReason == "cancelled" {
		rend.PrintCancelled()
		return "cancelled", nil
	}
	if stopReason == "loop_cap" {
		rend.PrintError("stopped after 50 model round-trips")
		return "loop_cap", nil
	}
	if err != nil {
		var ap errAlreadyPrinted
		if !errors.As(err, &ap) {
			rend.PrintError(err.Error())
		}
		return "error", err
	}
	return stopReason, nil
}

func runAgentLoop(
	ctx context.Context,
	cfg *Config,
	sess *Session,
	reg map[string]Tool,
	rend *Renderer,
	agent AgentKind,
) (string, string, error) {
	ep := cfg.Agents[agent]
	tools := ToolsForAgent(agent, reg)

	for round := 0; round < maxAgentRounds; round++ {
		if ctx.Err() != nil {
			return "cancelled", "", nil
		}

		items, manifest := sess.BuildRequestItems(agent, cfg.ContextWindow, cfg.SafeBufferRatio)
		tl, _, _ := LoadActiveTaskList(sess.ID)
		taskMD := RenderTaskListMarkdown(tl)
		sysPrompt := RenderPrompt(agent, ep.Model, sess.Cwd, sess.GitBranch, tools, taskMD, manifest)

		var textBuf strings.Builder
		type pendingCall struct {
			ID   string
			Name string
			Args strings.Builder
		}
		var calls []*pendingCall
		callMap := make(map[string]*pendingCall)

		printedPrefix := false
		endsWithNL := false
		stopReason := "end_turn"
		var usage *Usage

		streamErr := StreamProvider(ctx, cfg, ep, sysPrompt, items, tools, func(d Delta) {
			switch d.Kind {
			case DeltaText:
				if d.Text == "" {
					return
				}
				if !printedPrefix {
					fmt.Fprint(rend.Out, rend.AgentPrefix(agent))
					printedPrefix = true
				}
				fmt.Fprint(rend.Out, d.Text)
				textBuf.WriteString(d.Text)
				endsWithNL = strings.HasSuffix(d.Text, "\n")
			case DeltaToolUseStart:
				pc := &pendingCall{ID: d.CallID, Name: d.ToolName}
				calls = append(calls, pc)
				callMap[d.CallID] = pc
			case DeltaToolUseDelta:
				if pc, ok := callMap[d.CallID]; ok {
					pc.Args.WriteString(d.InputChunk)
				}
			case DeltaStop:
				if d.StopReason != "" {
					stopReason = d.StopReason
				}
				usage = d.Usage
			}
		})

		if printedPrefix && !endsWithNL {
			fmt.Fprintln(rend.Out)
		}

		if streamErr != nil {
			if errors.Is(streamErr, context.Canceled) || ctx.Err() != nil {
				if textBuf.Len() > 0 {
					_ = sess.Append(Entry{
						Type:       "message",
						Role:       "assistant",
						Agent:      string(agent),
						Content:    []ContentBlock{{Type: "text", Text: textBuf.String()}},
						StopReason: "cancelled",
					})
				}
				return "cancelled", textBuf.String(), nil
			}
			// Provider error: never write an assistant message
			return "error", "", streamErr
		}

		// Build assistant content blocks
		var blocks []ContentBlock
		if textBuf.Len() > 0 {
			blocks = append(blocks, ContentBlock{Type: "text", Text: textBuf.String()})
		}
		parsedArgs := make([]json.RawMessage, len(calls))
		for i, pc := range calls {
			rawStr := strings.TrimSpace(pc.Args.String())
			if rawStr == "" || !json.Valid([]byte(rawStr)) {
				rawStr = "{}"
			}
			raw := json.RawMessage(rawStr)
			parsedArgs[i] = raw
			blocks = append(blocks, ContentBlock{
				Type:  "tool_use",
				ID:    pc.ID,
				Name:  pc.Name,
				Input: raw,
			})
		}

		if len(blocks) > 0 {
			if err := sess.Append(Entry{
				Type:       "message",
				Role:       "assistant",
				Agent:      string(agent),
				Content:    blocks,
				Usage:      usage,
				StopReason: stopReason,
			}); err != nil {
				return "error", "", err
			}
		}

		if len(calls) == 0 {
			return stopReason, textBuf.String(), nil
		}

		// Execute all tool calls sequentially
		for i, pc := range calls {
			if ctx.Err() != nil {
				return "cancelled", "", nil
			}
			rawInput := parsedArgs[i]

			if err := sess.Append(Entry{
				Type:   "tool_use",
				Agent:  string(agent),
				CallID: pc.ID,
				Name:   pc.Name,
				Input:  rawInput,
			}); err != nil {
				return "error", "", err
			}

			var res ToolResult
			var delegateCancelled bool
			var delegateFatal error

			if pc.Name == "delegate" {
				res, delegateCancelled, delegateFatal = runDelegateCall(ctx, cfg, sess, reg, rend, agent, pc.ID, rawInput)
			} else {
				rend.PrintToolCall(pc.Name, rawInput)
				if tool, ok := reg[pc.Name]; ok && tool.Run != nil {
					res = tool.Run(ctx, rawInput)
				} else {
					res = errResult("unknown tool: " + pc.Name)
				}
				rend.PrintToolResult(pc.Name, res)
			}

			isErr := res.IsError
			trunc := res.Truncated
			orig := res.OriginalBytes
			content := res.Content
			if err := sess.Append(Entry{
				Type:          "tool_result",
				Agent:         string(agent),
				CallID:        pc.ID,
				IsError:       &isErr,
				ToolContent:   &content,
				Truncated:     &trunc,
				OriginalBytes: &orig,
			}); err != nil {
				return "error", "", err
			}

			if delegateCancelled || res.Cancelled || ctx.Err() != nil {
				return "cancelled", "", nil
			}
			if delegateFatal != nil {
				return "error", "", errAlreadyPrinted{err: delegateFatal}
			}
		}
	}

	return "loop_cap", "", nil
}

func runDelegateCall(
	ctx context.Context,
	cfg *Config,
	sess *Session,
	reg map[string]Tool,
	rend *Renderer,
	caller AgentKind,
	callID string,
	rawInput json.RawMessage,
) (ToolResult, bool, error) {
	var args struct {
		Agent string `json:"agent"`
		Brief string `json:"brief"`
	}
	if err := json.Unmarshal(rawInput, &args); err != nil {
		res := errResult("invalid delegate input: " + err.Error())
		rend.PrintDelegateStart(args.Agent, args.Brief)
		rend.PrintToolResult("delegate", res)
		return res, false, nil
	}

	rend.PrintDelegateStart(args.Agent, args.Brief)

	if args.Agent == string(caller) {
		res := errResult(fmt.Sprintf("cannot delegate to self (%s)", caller))
		rend.PrintToolResult("delegate", res)
		return res, false, nil
	}
	target := AgentKind(args.Agent)
	if target != AgentExplorer && target != AgentPlanner {
		res := errResult(fmt.Sprintf("unknown delegate agent: %s", args.Agent))
		rend.PrintToolResult("delegate", res)
		return res, false, nil
	}

	// Log delegate_start and sub-agent's user message
	if err := sess.Append(Entry{
		Type:         "delegate_start",
		From:         string(caller),
		To:           string(target),
		ParentCallID: callID,
		Brief:        args.Brief,
	}); err != nil {
		return errResult(err.Error()), false, err
	}
	if err := sess.Append(Entry{
		Type:    "message",
		Role:    "user",
		Agent:   string(target),
		Content: []ContentBlock{{Type: "text", Text: args.Brief}},
	}); err != nil {
		return errResult(err.Error()), false, err
	}

	subStop, subText, subErr := runAgentLoop(ctx, cfg, sess, reg, rend, target)
	if subStop == "cancelled" || ctx.Err() != nil {
		rend.PrintDelegateCancelled()
		return ToolResult{
			Content:       "[cancelled by user]",
			IsError:       true,
			Cancelled:     true,
			OriginalBytes: len("[cancelled by user]"),
		}, true, nil
	}
	if subErr != nil {
		rend.PrintDelegateError(subErr.Error())
		return errResult(subErr.Error()), false, subErr
	}
	if subStop == "loop_cap" {
		msg := "sub-agent stopped after 50 model round-trips"
		rend.PrintDelegateError(msg)
		return errResult(msg), false, nil
	}

	if err := sess.Append(Entry{
		Type:         "delegate_end",
		From:         string(caller),
		To:           string(target),
		ParentCallID: callID,
		Summary:      subText,
	}); err != nil {
		return errResult(err.Error()), false, err
	}

	rend.PrintDelegateEnd(len([]rune(subText)))
	return ToolResult{
		Content:       subText,
		IsError:       false,
		OriginalBytes: len(subText),
	}, false, nil
}
