## tinyagent entrypoint.

import std/[os, strutils, json]
import tinyagent/[core, app, term]
import tinyagent/session/log
import tinyagent/providers/wire
import tinyagent/agents/spec as agents
import tinyagent/tools/task as taskmod
import tinyagent/tools/read_history as hist

proc usage() =
  echo """
tinyagent — minimal AI coding agent (Nim)

  tinyagent                      Start a new coder session in $PWD.
  tinyagent --agent <kind>       Run the session as this agent (coder|planner|explorer).
  tinyagent --resume <id|last>   Resume a prior session with its original agent.
  tinyagent --prompt "…"         Headless: run one turn, print `session: <path>` to stderr.
  tinyagent --debug-prompt "…"   Non-streaming one-shot to the coder; raw JSON to stderr.
  tinyagent -h | --help          Show this help.

Providers: TINYAGENT_[<AGENT>_]PROVIDER (openai|anthropic), TINYAGENT_[<AGENT>_]MODEL,
OPENAI_API_KEY / ANTHROPIC_API_KEY, OPENAI_BASE_URL / ANTHROPIC_BASE_URL.
Commands at the prompt: /help, /exit, /quit.
"""

proc main() =
  var
    debugPromptArg = ""
    promptArg      = ""
    agentArg       = ""      # "" = coder, or the resumed session's agent
    resumeArg      = ""
  # Hand-rolled: accepts both `--flag value` and `--flag=value`.
  let args = commandLineParams()
  var i = 0
  while i < args.len:
    let a = args[i]
    let (flag, inline) =
      if a.startsWith("--") and '=' in a: (a.split('=', 1)[0], a.split('=', 1)[1])
      else: (a, "")
    proc value(): string =
      if flag != a: return inline
      if i + 1 < args.len:
        inc i
        return args[i]
    case flag
    of "--debug-prompt": debugPromptArg = value()
    of "--prompt", "-p": promptArg = value()
    of "--agent", "-a": agentArg = value()
    of "--resume": resumeArg = value()
    of "--help", "-h":
      usage(); quit(0)
    else:
      stderr.writeLine "unknown argument: " & a
      quit(2)
    inc i
  var agent = akCoder
  if agentArg.len > 0:
    try: agent = parseAgentKind(agentArg)
    except ValueError:
      stderr.writeLine "unknown agent: " & agentArg
      quit(2)
  # An unknown provider value is a startup error.
  for kind in AgentKind:
    try: discard resolveProvider(kind)
    except ValueError as e:
      stderr.writeLine "error: " & e.msg & " (expected openai or anthropic)"
      quit(2)
  initTerm()
  let reg = makeRegistry()
  if debugPromptArg.len > 0:
    quit(debugPrompt(reg, debugPromptArg))
  if promptArg.len > 0:
    # Headless: keys are checked before the session file exists.
    try: ensureKeys()
    except MissingKeyError as e:
      stderr.writeLine "error: " & e.msg
      quit(2)
  var sessId = newUlid()
  var cwd = getCurrentDir()
  if resumeArg.len > 0:
    sessId = if resumeArg == "last": lastSessionId() else: resumeArg
    if sessId.len == 0 or not fileExists(sessionPath(sessId)):
      stderr.writeLine "no session to resume: " & resumeArg
      quit(2)
    # One agent per session: resume continues with the original one.
    let start = sessionStart(sessionPath(sessId))
    let original = start{"agent"}.getStr("coder")
    if agentArg.len > 0 and $agent != original:
      stderr.writeLine "--agent " & $agent & " does not match session " & sessId &
                       " (agent " & original & "); one agent per session"
      quit(2)
    try: agent = parseAgentKind(original)
    except ValueError: agent = akCoder
    # The session's cwd comes from its `session_start` line.
    let startCwd = start{"cwd"}.getStr
    if startCwd.len > 0 and dirExists(startCwd):
      cwd = startCwd
      setCurrentDir(cwd)
    else:
      stderr.writeLine "warning: session cwd " & startCwd &
                       " no longer exists; staying in " & cwd
  installSigint()
  let sess = openSession(sessId, cwd)
  taskmod.setTaskCtx(taskmod.TaskCtx(tasksDir: sess.tasksDir, sessionId: sess.id))
  hist.setHistCtx(hist.HistCtx(sessionPath: sess.path))
  if resumeArg.len == 0:
    sess.appendSessionStart(agent, agentSpec(agent).model)
  if promptArg.len > 0:
    quit(runPrompt(reg, sess, agent, promptArg))
  runInteractive(reg, sess, agent, resumeArg.len > 0)

when isMainModule:
  main()
