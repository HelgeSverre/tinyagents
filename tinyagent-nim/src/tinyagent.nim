## tinyagent entrypoint.

import std/[os, strutils]
import tinyagent/[core, app]
import tinyagent/session/log
import tinyagent/tools/task as taskmod
import tinyagent/tools/read_history as hist

proc usage() =
  echo """
tinyagent — minimal AI coding agent (Nim)

  tinyagent                      Start a new coder session in $PWD.
  tinyagent --agent <kind>       Start in a specific agent (coder|planner|explorer).
  tinyagent --resume <id|last>   Resume a prior session (last = most recent).
  tinyagent --debug-prompt "…"   Non-streaming one-shot; dumps raw JSON to stderr.
  tinyagent -h | --help          Show this help.
"""

proc main() =
  var
    debugPromptArg = ""
    batchPromptArg = ""
    agentArg       = "coder"
    resumeArg      = ""
    wantHelp       = false
  # Hand-roll arg parsing: accept both `--flag value` and `--flag=value`.
  # Any trailing positional arg is treated as the batch prompt.
  let args = commandLineParams()
  var i = 0
  var positional: seq[string] = @[]
  while i < args.len:
    let a = args[i]
    proc nextVal(): string =
      if i + 1 < args.len:
        result = args[i+1]; inc i
      else:
        result = ""
    if a == "--debug-prompt": debugPromptArg = nextVal()
    elif a.startsWith("--debug-prompt="): debugPromptArg = a[("--debug-prompt=").len .. ^1]
    elif a == "--batch": batchPromptArg = nextVal()
    elif a.startsWith("--batch="): batchPromptArg = a[("--batch=").len .. ^1]
    elif a == "--agent" or a == "-a": agentArg = nextVal()
    elif a.startsWith("--agent="): agentArg = a[("--agent=").len .. ^1]
    elif a == "--resume": resumeArg = nextVal()
    elif a.startsWith("--resume="): resumeArg = a[("--resume=").len .. ^1]
    elif a == "--help" or a == "-h": wantHelp = true
    elif not a.startsWith("-"): positional.add a
    inc i
  if batchPromptArg.len == 0 and positional.len > 0:
    batchPromptArg = positional.join(" ")
  if wantHelp:
    usage(); quit(0)
  if debugPromptArg.len > 0:
    app.debugPrompt(debugPromptArg); quit(0)
  let reg = makeRegistry()
  var agent = akCoder
  try: agent = parseAgentKind(agentArg)
  except ValueError:
    stderr.writeLine "unknown agent: " & agentArg
    quit(2)
  var sessId = ""
  var resumed = false
  if resumeArg.len > 0:
    if resumeArg == "last":
      sessId = lastSessionId()
      if sessId.len == 0:
        stderr.writeLine "no prior sessions to resume"
        quit(2)
    else:
      sessId = resumeArg
    resumed = true
  else:
    sessId = newUlid()
  let sess = openSession(sessId, getCurrentDir())
  # Wire global task + history contexts.
  taskmod.setTaskCtx(taskmod.TaskCtx(
    tasksDir: sess.tasksDir, sessionId: sess.id))
  hist.setHistCtx(hist.HistCtx(sessionPath: sess.path))
  if not resumed:
    sess.appendSessionStart(agent, "")  # model recorded per turn
  if batchPromptArg.len > 0:
    runBatch(reg, sess, agent, batchPromptArg)
    quit(0)
  runInteractive(reg, sess, agent, resumed)

when isMainModule:
  main()
