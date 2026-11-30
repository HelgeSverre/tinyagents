## `delegate(agent, brief)` — hands off to a sub-agent synchronously.
##
## The actual sub-agent loop lives in app.nim; the tool runner here is just
## a closure bound by the top-level wiring, which also knows the calling
## agent (and so rejects self-delegation). This module owns the schema.
import std/[json]
import ../core
import ./registry

type
  DelegateFn* = proc(agent: AgentKind, brief: string): ToolResult {.closure.}

var gDelegate*: DelegateFn

proc setDelegateFn*(fn: DelegateFn) = gDelegate = fn

const schemaJson = """
{
  "type":"object",
  "properties":{
    "agent":{"type":"string","enum":["explorer","planner"]},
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
  if agentStr notin ["explorer", "planner"]:
    return ToolResult(content: "unknown agent: " & agentStr &
                      " (delegate to explorer or planner)", isError: true)
  gDelegate(parseAgentKind(agentStr), input{"brief"}.getStr)

proc spec*(): ToolSpec =
  ToolSpec(
    name: "delegate",
    description: "Run a sub-agent (explorer|planner) with a brief; returns its final text.",
    inputSchema: parseJson(schemaJson)
  )
