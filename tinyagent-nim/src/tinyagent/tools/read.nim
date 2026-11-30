## `read(path, offset?, limit?)` — slice a text file by line range.
import std/[json, strutils, os]
import ../core
import ./registry

const schema = """
{
  "type": "object",
  "properties": {
    "path":   {"type": "string", "description": "File path to read."},
    "offset": {"type": "integer", "description": "0-based starting line."},
    "limit":  {"type": "integer", "description": "Max lines (default 2000)."}
  },
  "required": ["path"]
}
"""

proc looksBinary(s: string): bool =
  # Heuristic: any NUL byte in first 8 KiB.
  let n = min(s.len, 8192)
  for i in 0 ..< n:
    if s[i] == '\0': return true
  return false

proc readTool*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(schema))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  let path = input{"path"}.getStr
  let offset = input{"offset"}.getInt(0)
  let limit  = (if input.hasKey("limit"): input["limit"].getInt else: 2000)
  if not fileExists(path):
    return ToolResult(content: "no such file: " & path, isError: true)
  var raw: string
  try: raw = readFile(path)
  except IOError as e:
    return ToolResult(content: "read error: " & e.msg, isError: true)
  if looksBinary(raw):
    return ToolResult(content: "binary file rejected: " & path, isError: true)
  var all = raw.split('\n')
  if all.len > 0 and all[^1].len == 0: all.setLen(all.len - 1)  # "a\n" is one line
  let start = max(0, offset)
  let stop  = min(all.len, start + limit)
  var buf = newStringOfCap(min(raw.len, 64 * 1024))
  for i in start ..< stop:
    buf.add all[i]
    # The file's own last line may lack its newline; keep it that way.
    if i < all.len - 1 or raw.endsWith("\n"): buf.add '\n'
  let (body, trunc, orig) = truncateOutput(buf)
  ToolResult(content: body, isError: false, truncated: trunc, originalBytes: orig,
             summary: $lineCount(buf) & " lines")

proc spec*(): ToolSpec =
  ToolSpec(
    name: "read",
    description: "Read a text file, optionally a [offset, offset+limit) line window.",
    inputSchema: parseJson(schema)
  )
