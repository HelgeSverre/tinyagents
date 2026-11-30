## `delegate(agent, brief)` — hands off to a sub-agent synchronously.
##
## The actual sub-agent loop lives in app.nim; the tool runner here is just
## a closure bound by the top-level wiring. This module defines the schema
## + a shared callback type.
import std/[json]
import ../core
import ./registry

type
  DelegateFn* = proc(agent: AgentKind, brief: string): string {.closure.}

var gDelegate*: DelegateFn

proc setDelegateFn*(fn: DelegateFn) = gDelegate = fn

const schemaJson = """
{
  "type":"object",
  "properties":{
    "agent":{"type":"string","description":"explorer | planner"},
    "brief":{"type":"string"}
  },
  "required":["agent","brief"]
}
"""

proc delegateTool*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(schemaJson))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  if gDelegate == nil:
    return ToolResult(content: "delegate not wired", isError: true)
  let agentStr = input{"agent"}.getStr
  var agent: AgentKind
  try: agent = parseAgentKind(agentStr)
  except ValueError:
    return ToolResult(content: "unknown agent: " & agentStr, isError: true)
  let brief = input{"brief"}.getStr
  let summary = gDelegate(agent, brief)
  ToolResult(content: summary, isError: false)

proc spec*(): ToolSpec =
  ToolSpec(
    name: "delegate",
    description: "Run a sub-agent (explorer|planner) with a brief; returns its summary.",
    inputSchema: parseJson(schemaJson)
  )
