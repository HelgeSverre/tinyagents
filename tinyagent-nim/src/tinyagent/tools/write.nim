## `write(path, content)` — create parent dirs, overwrite freely.
import std/[json, os]
import ../core
import ./registry

const schema = """
{
  "type": "object",
  "properties": {
    "path":    {"type": "string"},
    "content": {"type": "string"}
  },
  "required": ["path", "content"]
}
"""

proc writeTool*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(schema))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  let path = input{"path"}.getStr
  let content = input{"content"}.getStr
  let parent = path.splitFile.dir
  if parent.len > 0 and not dirExists(parent):
    try: createDir(parent)
    except OSError as e:
      return ToolResult(content: "mkdir failed: " & e.msg, isError: true)
  try: writeFile(path, content)
  except IOError as e:
    return ToolResult(content: "write failed: " & e.msg, isError: true)
  ToolResult(content: $(%*{"bytes_written": content.len, "path": path}),
             isError: false, originalBytes: content.len,
             summary: $content.len & " bytes")

proc spec*(): ToolSpec =
  ToolSpec(
    name: "write",
    description: "Write content to a file. Creates parent directories. Overwrites freely.",
    inputSchema: parseJson(schema)
  )
