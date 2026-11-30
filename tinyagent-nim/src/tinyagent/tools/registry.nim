## Tool registry — the single source of truth for JSON Schema + dispatch.
##
## Each tool module declares a `spec()` proc (name + description + schema)
## and a `run(input)` proc. This module wires them by name.

import std/[json, tables]
import ../core

type
  ToolSpec* = object
    name*: string
    description*: string
    inputSchema*: JsonNode

  ToolRunner* = proc(input: JsonNode): ToolResult {.closure.}

  ToolEntry* = object
    spec*:   ToolSpec
    runner*: ToolRunner

  ToolRegistry* = ref object
    entries*: Table[string, ToolEntry]

proc newRegistry*(): ToolRegistry =
  ToolRegistry(entries: initTable[string, ToolEntry]())

proc register*(reg: ToolRegistry, spec: ToolSpec, runner: ToolRunner) =
  reg.entries[spec.name] = ToolEntry(spec: spec, runner: runner)

proc has*(reg: ToolRegistry, name: string): bool = reg.entries.hasKey(name)

proc dispatch*(reg: ToolRegistry, name: string, input: JsonNode): ToolResult =
  if not reg.entries.hasKey(name):
    return ToolResult(content: "unknown tool: " & name, isError: true)
  let entry = reg.entries[name]
  try:
    return entry.runner(input)
  except CatchableError as e:
    return ToolResult(content: "tool error: " & e.msg, isError: true)

proc toolsJson*(reg: ToolRegistry, names: seq[string]): JsonNode =
  ## Emit the Anthropic `tools` array shape (OpenAI shape is derived in providers/openai.nim).
  result = newJArray()
  for n in names:
    if not reg.entries.hasKey(n): continue
    let s = reg.entries[n].spec
    result.add %*{
      "name":        s.name,
      "description": s.description,
      "input_schema": s.inputSchema
    }

# ---------------------------------------------------------------------------
# Minimal JSON-Schema validation: required + type + simple string/int check.
# Returns empty string on success, else an error message.

proc validateSchema*(input: JsonNode, schema: JsonNode): string =
  if schema == nil or schema.kind != JObject: return ""
  if schema.hasKey("required"):
    for r in schema["required"]:
      let key = r.getStr
      if not input.hasKey(key) or input[key].kind == JNull:
        return "missing required field: " & key
  if schema.hasKey("properties"):
    let props = schema["properties"]
    for key, sub in props.pairs:
      if input.hasKey(key):
        let want = sub{"type"}.getStr
        let have = input[key].kind
        let ok = case want
                 of "string":  have == JString
                 of "integer": have == JInt
                 of "number":  have in {JInt, JFloat}
                 of "boolean": have == JBool
                 of "array":   have == JArray
                 of "object":  have == JObject
                 else: true
        if not ok:
          return "field " & key & " expected " & want & " got " & $have
  return ""
