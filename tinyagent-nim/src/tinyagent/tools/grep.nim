## `grep(pattern, path?, glob?, case_insensitive?)` — prefers `rg`, falls
## back to `grep -R` when ripgrep is missing.
import std/[json, osproc, os, strutils]
import ../core
import ./registry

const schema = """
{
  "type": "object",
  "properties": {
    "pattern":          {"type": "string"},
    "path":             {"type": "string"},
    "glob":             {"type": "string"},
    "case_insensitive": {"type": "boolean"}
  },
  "required": ["pattern"]
}
"""

proc hasRg(): bool =
  findExe("rg").len > 0

proc grepTool*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(schema))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  let pattern = input{"pattern"}.getStr
  let path    = input{"path"}.getStr(".")
  let glob    = input{"glob"}.getStr("")
  let ci      = input{"case_insensitive"}.getBool(false)
  var cmd: string
  if hasRg():
    cmd = "rg --no-heading --line-number --color=never"
    if ci: cmd &= " -i"
    if glob.len > 0: cmd &= " --glob " & quoteShell(glob)
    cmd &= " " & quoteShell(pattern) & " " & quoteShell(path)
  else:
    cmd = "grep -R -n"
    if ci: cmd &= " -i"
    cmd &= " " & quoteShell(pattern) & " " & quoteShell(path)
  let (output, exit) = execCmdEx(cmd)
  let (body, trunc, orig) = truncateOutput(output)
  # rg exit=1 means "no matches found"; not an error.
  let isErr = exit != 0 and exit != 1 and output.len == 0
  var matches = 0
  for line in output.splitLines:
    if line.len > 0: inc matches
  ToolResult(
    content: body,
    isError: isErr,
    summary: (if matches == 0: "no matches" else: $matches & " matches"),
    truncated: trunc,
    originalBytes: orig
  )

proc spec*(): ToolSpec =
  ToolSpec(
    name: "grep",
    description: "Search files with ripgrep (or grep -R fallback). Respects .gitignore.",
    inputSchema: parseJson(schema)
  )
