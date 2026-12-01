local util = require("util")
local json = require("json")
local prompts = require("prompts")
local term = require("term")
local tools = require("tools")
local provider = require("provider")

local M = {}

local MAX_ROUNDS = 50
local VALID_DELEGATE_TARGETS = { explorer = true, planner = true }

local function build_system_prompt(agent_kind, model, session, manifest)
  local base = prompts.render(agent_kind, {
    pwd = ta.getcwd(),
    git_branch = session.git_branch or "no git branch",
    date = ta.today_iso(),
    model = model,
    tools = tools.tools_markdown(agent_kind),
    task = tools.task_markdown_for_prompt(session),
    observations = "",
  })
  return base .. "\n\n" .. manifest
end

function M.run_loop(agent_kind, session, cfg, is_subagent)
  local ag_cfg = cfg.agents[agent_kind]
  local agent_tools = tools.tools_for(agent_kind)
  local last_text = ""

  for _ = 1, MAX_ROUNDS do
    if ta.sigint_flag() then
      return { status = "cancelled", text = last_text }
    end

    local hist = session:build_history(agent_kind, cfg.context_window)
    local sys_prompt = build_system_prompt(agent_kind, ag_cfg.model, session, hist.manifest)

    local prefix_printed = false
    local ended_with_nl = true

    local res = provider.stream({
      provider = ag_cfg.provider,
      model = ag_cfg.model,
      cfg = cfg,
      system_prompt = sys_prompt,
      history_items = hist.items,
      tools = agent_tools,
      on_text = function(chunk)
        if not prefix_printed then
          term.write(term.agent_prefix(agent_kind) .. " ")
          prefix_printed = true
        end
        term.write(chunk)
        ended_with_nl = (chunk:sub(-1) == "\n")
      end,
    })

    if prefix_printed and not ended_with_nl then
      term.write("\n")
    end

    if not res.ok then
      -- Provider error: never log an assistant message
      return { status = "error", error = res.error, text = last_text }
    end

    if res.cancelled then
      if #res.text > 0 then
        session:append({
          type = "message",
          role = "assistant",
          agent = agent_kind,
          content = json.array({ { type = "text", text = res.text } }),
          stop_reason = "cancelled",
        })
      end
      return { status = "cancelled", text = res.text }
    end

    -- Build assistant content blocks
    local content_blocks = json.array({})
    if #res.text > 0 then
      content_blocks[#content_blocks + 1] = { type = "text", text = res.text }
      last_text = res.text
    end
    for _, tc in ipairs(res.tool_calls) do
      content_blocks[#content_blocks + 1] = {
        type = "tool_use",
        id = tc.id,
        name = tc.name,
        input = tc.input,
      }
    end

    if #content_blocks > 0 then
      local msg_entry = {
        type = "message",
        role = "assistant",
        agent = agent_kind,
        content = content_blocks,
        stop_reason = res.stop_reason,
      }
      if res.usage then
        msg_entry.usage = res.usage
      end
      session:append(msg_entry)
    end

    -- Execute tool calls if any (regardless of stop_reason)
    if #res.tool_calls == 0 then
      if res.stop_reason == "end_turn" then
        return { status = "end_turn", text = last_text }
      else
        return { status = res.stop_reason or "end_turn", text = last_text }
      end
    end

    for _, tc in ipairs(res.tool_calls) do
      if ta.sigint_flag() then
        -- Log cancelled tool_result for remaining calls? Stop turn cleanly.
        return { status = "cancelled", text = last_text }
      end

      -- Append standalone tool_use entry
      session:append({
        type = "tool_use",
        agent = agent_kind,
        call_id = tc.id,
        name = tc.name,
        input = tc.input,
      })

      if tc.name == "delegate" then
        local target = type(tc.input.agent) == "string" and tc.input.agent or ""
        local brief = type(tc.input.brief) == "string" and tc.input.brief or ""
        term.print_delegate_start(target, brief)

        if target == agent_kind or not VALID_DELEGATE_TARGETS[target] then
          local msg
          if target == agent_kind then
            msg = string.format("agent %s cannot delegate to itself", agent_kind)
          else
            msg = string.format("unknown delegate target: %s", target)
          end
          term.print_tool_result("error: " .. msg, true)
          session:append({
            type = "tool_result",
            agent = agent_kind,
            call_id = tc.id,
            is_error = true,
            content = msg,
            truncated = false,
            original_bytes = #msg,
          })
        else
          session:append({
            type = "delegate_start",
            from = agent_kind,
            to = target,
            parent_call_id = tc.id,
            brief = brief,
          })
          session:append({
            type = "message",
            role = "user",
            agent = target,
            content = json.array({ { type = "text", text = brief } }),
          })

          local sub = M.run_loop(target, session, cfg, true)
          if sub.status == "cancelled" then
            term.print_delegate_cancelled()
            session:append({
              type = "delegate_end",
              from = agent_kind,
              to = target,
              parent_call_id = tc.id,
              summary = "[cancelled]",
            })
            session:append({
              type = "tool_result",
              agent = agent_kind,
              call_id = tc.id,
              is_error = true,
              content = "[cancelled by user]",
              truncated = false,
              original_bytes = 19,
            })
            return { status = "cancelled", text = last_text, already_printed = true }
          elseif sub.status == "error" then
            term.print_delegate_error(sub.error or "provider error")
            session:append({
              type = "delegate_end",
              from = agent_kind,
              to = target,
              parent_call_id = tc.id,
              summary = "error: " .. (sub.error or "provider error"),
            })
            local emsg = "delegate error: " .. (sub.error or "provider error")
            session:append({
              type = "tool_result",
              agent = agent_kind,
              call_id = tc.id,
              is_error = true,
              content = emsg,
              truncated = false,
              original_bytes = #emsg,
            })
            return { status = "error", error = sub.error, text = last_text, already_printed = true }
          elseif sub.status == "loop_cap" then
            local emsg = "stopped after 50 model round-trips"
            term.print_delegate_error(emsg)
            session:append({
              type = "delegate_end",
              from = agent_kind,
              to = target,
              parent_call_id = tc.id,
              summary = emsg,
            })
            session:append({
              type = "tool_result",
              agent = agent_kind,
              call_id = tc.id,
              is_error = true,
              content = emsg,
              truncated = false,
              original_bytes = #emsg,
            })
          else
            local summary = sub.text or ""
            local n_chars = #util.utf8_codepoints(summary)
            term.print_delegate_end(n_chars)
            session:append({
              type = "delegate_end",
              from = agent_kind,
              to = target,
              parent_call_id = tc.id,
              summary = summary,
            })
            session:append({
              type = "tool_result",
              agent = agent_kind,
              call_id = tc.id,
              is_error = false,
              content = summary,
              truncated = false,
              original_bytes = #summary,
            })
          end
        end
      else
        term.print_tool_call(tc.name, tools.arg_summary(tc.name, tc.input))
        local tdef = tools.catalog[tc.name]
        local tres
        if not tdef or not tools.agent_has_tool(agent_kind, tc.name) then
          local msg = "unknown tool: " .. tostring(tc.name)
          tres = { content = msg, is_error = true, truncated = false, original_bytes = #msg }
        else
          tres = tdef.run(tc.input or {}, session)
        end

        local sum, is_err_style = tools.result_summary(tc.name, tres)
        term.print_tool_result(sum, is_err_style)

        session:append({
          type = "tool_result",
          agent = agent_kind,
          call_id = tc.id,
          is_error = tres.is_error == true,
          content = tres.content or "",
          truncated = tres.truncated == true,
          original_bytes = tres.original_bytes or #(tres.content or ""),
        })

        if tres.cancelled then
          return { status = "cancelled", text = last_text }
        end
      end
    end
  end

  if not is_subagent then
    term.print_error("stopped after 50 model round-trips")
  end
  return { status = "loop_cap", text = last_text, already_printed = not is_subagent }
end

return M
