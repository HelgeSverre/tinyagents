## `bash(command, timeout_s?)` — shell exec with streamed merged output.
##
## Important: Nim's `std/osproc` `readLine` is 100x slower than the C stdlib
## and `errorStream` deadlocks under back-pressure (issue #9975). We spawn
## the child with `poStdErrToStdOut`, keep one pipe, and read raw bytes with
## `readBuffer`. Output is merged, truncated per core.truncateOutput.

import std/[json, osproc, os, posix, streams, times]
import ../core
import ./registry

const schema = """
{
  "type": "object",
  "properties": {
    "command":   {"type": "string"},
    "timeout_s": {"type": "integer", "description": "default 120s"}
  },
  "required": ["command"]
}
"""

proc bashTool*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(schema))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  let cmd = input{"command"}.getStr
  let timeout = input{"timeout_s"}.getInt(120)
  var p: Process
  try:
    p = startProcess("/bin/bash", args = ["-c", cmd],
                     options = {poStdErrToStdOut, poUsePath})
  except OSError as e:
    return ToolResult(content: "spawn failed: " & e.msg, isError: true)
  let deadline = epochTime() + timeout.float
  var buf = newString(8192)
  var out2 = newStringOfCap(65536)
  var killed = false
  while true:
    if epochTime() > deadline:
      try: p.terminate() except CatchableError: discard
      # Kill process group as best-effort.
      try: discard kill(p.processID.Pid, SIGKILL) except CatchableError: discard
      killed = true
      break
    let n = p.outputStream.readData(addr buf[0], buf.len)
    if n > 0:
      out2.add buf.substr(0, n - 1)
      if out2.len >= maxToolBytes: break
    elif not p.running:
      break
    else:
      sleep(20)
  var exitCode = -1
  try: exitCode = p.waitForExit() except CatchableError: discard
  try: p.close() except CatchableError: discard
  if killed:
    out2.add "\n[... command killed after " & $timeout & "s timeout ...]"
  let (body, trunc, orig) = truncateOutput(out2)
  let header = "$ " & cmd & "\n[exit=" & $exitCode & "]\n"
  ToolResult(
    content: header & body,
    isError: exitCode != 0 and not killed and exitCode != -1,
    truncated: trunc,
    originalBytes: orig
  )

proc spec*(): ToolSpec =
  ToolSpec(
    name: "bash",
    description: "Run a bash command, capture merged stdout+stderr, return output.",
    inputSchema: parseJson(schema)
  )
