## Agent specs: provider + model resolution, embedded prompt, toolset.
##
## `staticRead` embeds the markdown prompts at build time so the released
## binary has zero runtime file dependencies.

import std/[os, strutils, times]
import ../core
import ../providers/wire

const
  promptExplorer* = staticRead("../../../prompts/explorer.md")
  promptPlanner*  = staticRead("../../../prompts/planner.md")
  promptCoder*    = staticRead("../../../prompts/coder.md")

type
  AgentSpec* = object
    kind*: AgentKind
    provider*: ProviderKind
    model*: string
    toolNames*: seq[string]
    promptTemplate*: string

proc defaultModel*(p: ProviderKind, kind: AgentKind): string =
  case p
  of pkOpenai: "gpt-6-luna"
  of pkAnthropic:
    if kind == akExplorer: "claude-haiku-5-5" else: "claude-opus-5-5"

proc firstEnv(names: varargs[string]): string =
  for n in names:
    let v = getEnv(n)
    if v.len > 0: return v

proc envPrefix(kind: AgentKind): string = "TINYAGENT_" & toUpperAscii($kind)

proc resolveProvider*(kind: AgentKind): ProviderKind =
  ## `TINYAGENT_<AGENT>_PROVIDER` -> `TINYAGENT_PROVIDER` -> openai.
  ## Raises ValueError on an unknown value (a startup error).
  for name in [envPrefix(kind) & "_PROVIDER", "TINYAGENT_PROVIDER"]:
    let v = getEnv(name)
    if v.len == 0: continue
    try: return parseProvider(v)
    except ValueError: raise newException(ValueError, name & "=" & v & " is not a known provider")
  pkOpenai

proc resolveModel*(kind: AgentKind, p: ProviderKind): string =
  result = firstEnv(envPrefix(kind) & "_MODEL", "TINYAGENT_MODEL")
  if result.len == 0: result = defaultModel(p, kind)

proc agentSpec*(kind: AgentKind): AgentSpec =
  let p = resolveProvider(kind)
  result = AgentSpec(kind: kind, provider: p, model: resolveModel(kind, p))
  case kind
  of akExplorer:
    result.toolNames = @["bash", "grep", "read", "read_history"]
    result.promptTemplate = promptExplorer
  of akPlanner:
    result.toolNames = @["grep", "read", "read_history",
                         "task_create", "task_update", "task_list",
                         "task_get_active", "delegate"]
    result.promptTemplate = promptPlanner
  of akCoder:
    result.toolNames = @["bash", "grep", "read", "write", "read_history",
                         "task_create", "task_update", "task_list",
                         "task_get_active", "delegate"]
    result.promptTemplate = promptCoder

proc renderPrompt*(tmpl, pwd, gitBranch, model, tasksMd, toolsMd: string): string =
  result = tmpl
  result = result.replace("{{pwd}}", pwd)
  result = result.replace("{{git_branch}}", (if gitBranch.len == 0: "no git branch" else: gitBranch))
  result = result.replace("{{date}}", now().utc.format("yyyy-MM-dd"))
  result = result.replace("{{model}}", model)
  result = result.replace("{{tools}}", toolsMd)
  result = result.replace("{{task}}", (if tasksMd.len == 0: "none" else: tasksMd))
  result = result.replace("{{observations}}", "")
