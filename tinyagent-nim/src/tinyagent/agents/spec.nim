## Agent specs: model, prompt template (embedded at compile time), toolset.
##
## `staticRead` embeds the markdown prompts at build time so the released
## binary has zero runtime file dependencies.

import std/[strutils, times]
import ../core

const
  promptExplorer* = staticRead("../../../prompts/explorer.md")
  promptPlanner*  = staticRead("../../../prompts/planner.md")
  promptCoder*    = staticRead("../../../prompts/coder.md")

# Suggested defaults (overridable via env/CLI later).
const
  defaultExplorerModel* = "meta-llama/llama-4-scout-17b-16e-instruct"
  defaultPlannerModel*  = "claude-opus-4-7"
  defaultCoderModel*    = "claude-opus-4-7"

type
  Provider* = enum prAnthropic, prGroq

  AgentSpec* = object
    kind*: AgentKind
    provider*: Provider
    model*: string
    toolNames*: seq[string]
    promptTemplate*: string

proc agentSpec*(kind: AgentKind): AgentSpec =
  case kind
  of akExplorer:
    AgentSpec(kind: kind, provider: prGroq, model: defaultExplorerModel,
              toolNames: @["bash", "grep", "read", "read_history"],
              promptTemplate: promptExplorer)
  of akPlanner:
    AgentSpec(kind: kind, provider: prAnthropic, model: defaultPlannerModel,
              toolNames: @["grep","read","read_history",
                           "task_create","task_update","task_list","task_get_active",
                           "delegate"],
              promptTemplate: promptPlanner)
  of akCoder:
    AgentSpec(kind: kind, provider: prAnthropic, model: defaultCoderModel,
              toolNames: @["bash","grep","read","write","read_history",
                           "task_create","task_update","task_list","task_get_active",
                           "delegate"],
              promptTemplate: promptCoder)

proc renderPrompt*(tmpl, pwd, gitBranch, model, tasksMd, toolsMd: string): string =
  result = tmpl
  result = result.replace("{{pwd}}", pwd)
  result = result.replace("{{git_branch}}", (if gitBranch.len == 0: "-" else: gitBranch))
  result = result.replace("{{date}}", now().utc.format("yyyy-MM-dd"))
  result = result.replace("{{model}}", model)
  result = result.replace("{{tools}}", toolsMd)
  result = result.replace("{{task}}", (if tasksMd.len == 0: "none" else: tasksMd))
  result = result.replace("{{observations}}", "")
