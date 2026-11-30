## App orchestration — ties together tools, providers, session log, REPL.
##
## Responsibilities:
##   - Build the tool registry up front, wire session + history contexts.
##   - Rebuild a well-formed request from the JSONL for one agent.
##   - `runTurn`: stream a provider response, execute tool calls inline,
##     append entries to the log, loop until the model stops asking for tools.
##   - `debugPrompt` (`--debug-prompt`), `runPrompt` (`--prompt`) and
##     `runInteractive` (the plain line-based REPL).

import std/[json, strutils, options, tables, sets, os, sequtils, unicode]

import ./core
import ./term
import ./lineedit
import std/posix
import ./session/log
import ./providers
import ./tools/registry
import ./tools/read as rdmod
import ./tools/write as wrmod
import ./tools/bash as bashmod
import ./tools/grep as grepmod
import ./tools/task as taskmod
import ./tools/read_history as hist
import ./tools/delegate as delmod
import ./agents/spec as agents

const
  safeBufferRatio = 0.30
  maxOutputTokens = 32_000
  debugOutputTokens = 1_024
  maxRoundTrips = 50

proc contextWindow*(): int =
  ## `TINYAGENT_CONTEXT_WINDOW` (tokens), default 1M; empty counts as unset.
  result = 1_000_000
  try: result = parseInt(getEnv("TINYAGENT_CONTEXT_WINDOW").strip)
  except ValueError: discard

proc makeRegistry*(): ToolRegistry =
  result = newRegistry()
  result.register(rdmod.spec(),        rdmod.readTool)
  result.register(wrmod.spec(),        wrmod.writeTool)
  result.register(bashmod.spec(),      bashmod.bashTool)
  result.register(grepmod.spec(),      grepmod.grepTool)
  result.register(taskmod.specCreate(),    taskmod.taskCreate)
  result.register(taskmod.specUpdate(),    taskmod.taskUpdate)
  result.register(taskmod.specList(),      taskmod.taskList)
  result.register(taskmod.specGetActive(), taskmod.taskGetActive)
  result.register(hist.spec(),         hist.readHistoryTool)
  result.register(delmod.spec(),       delmod.delegateTool)

proc ensureKeys*() =
  ## Every provider some agent resolves to must have its key — checked before
  ## the first request and before anything is written. Raises MissingKeyError.
  for kind in AgentKind:
    discard apiKey(agentSpec(kind).provider)

# ---------------------------------------------------------------------------
# Session log -> provider-neutral messages + safe buffer + repair.

proc blocksOf(m: JsonNode, kind: string): seq[JsonNode] =
  for b in m{"content"}:
    if b{"type"}.getStr == kind: result.add b

proc repair(msgs: seq[JsonNode]): JsonNode =
  ## The spec's rebuild rules 2–5, applied to the request only:
  ## every tool_use gets a result (synthetic if none was recorded), results
  ## without a tool_use are dropped, duplicate call ids keep the first, and
  ## consecutive same-role messages merge with tool results before any text.
  var results = initTable[string, JsonNode]()
  for m in msgs:
    for b in m.blocksOf("tool_result"):
      let id = b{"tool_use_id"}.getStr
      if id notin results: results[id] = b
  var seen = initHashSet[string]()
  var ordered: seq[JsonNode] = @[]
  for m in msgs:
    var content = newJArray()
    var answers = newJArray()
    for b in m{"content"}:
      case b{"type"}.getStr
      of "tool_result": discard   # re-attached after its tool_use below
      of "tool_use":
        let id = b{"id"}.getStr
        if seen.containsOrIncl(id): continue
        content.add b
        answers.add results.getOrDefault(id, %*{
          "type": "tool_result", "tool_use_id": id, "is_error": true,
          "content": "[tool call interrupted: no result recorded]"})
      else: content.add b
    if content.len > 0:
      ordered.add %*{"role": m{"role"}.getStr, "content": content}
    if answers.len > 0:
      ordered.add %*{"role": "user", "content": answers}
  result = newJArray()
  for m in ordered:
    if result.len > 0 and result[^1]{"role"}.getStr == m{"role"}.getStr:
      for b in m{"content"}: result[^1]["content"].add b
    else:
      result.add m

proc agentEntries(entries: seq[JsonNode], forAgent: AgentKind): seq[int] =
  ## Indices of the `message` / `tool_result` entries that belong in
  ## `forAgent`'s request. Standalone `tool_use` entries duplicate the
  ## assistant's blocks and are skipped.
  let agentStr = $forAgent
  var callers: seq[string] = @[]   # `from` of each open delegate span
  for i, e in entries:
    case e{"type"}.getStr
    of "delegate_start":
      callers.add e{"from"}.getStr
      continue
    of "delegate_end":
      if callers.len > 0: discard callers.pop
      continue
    of "message", "tool_result": discard
    else: continue
    # Rule 1: inside a delegation this agent made, everything is the callee's.
    if agentStr in callers: continue
    if e.hasKey("agent") and e["agent"].getStr != agentStr: continue
    result.add i

proc isUserMessage(e: JsonNode): bool =
  e{"type"}.getStr == "message" and e{"role"}.getStr == "user"

proc entryTokens(e: JsonNode): int =
  ## ceil(utf8_bytes(entry JSON line) / 4); Nim strings are UTF-8 bytes and
  ## `$` reproduces the line as it was written.
  (len($e) + 3) div 4

proc buildMessages(entries: seq[JsonNode], forAgent: AgentKind):
    tuple[messages: JsonNode, cutoff: int] =
  ## The repaired safe-buffer messages for `forAgent` plus the index of the
  ## first entry still in the buffer (older ones go in the manifest).
  let mine = agentEntries(entries, forAgent)
  # Newest first while the running total fits; stop at the first misfit.
  let budget = int(safeBufferRatio * contextWindow().float)
  var used = 0
  var first = mine.len
  while first > 0:
    let t = entryTokens(entries[mine[first - 1]])
    if used + t > budget: break
    used += t
    dec first
  # Rule 0: start at a user turn. If none fits, the newest user message
  # alone still goes (an empty request is a 400).
  while first < mine.len and not isUserMessage(entries[mine[first]]): inc first
  if first == mine.len:
    for k in countdown(mine.len - 1, 0):
      if isUserMessage(entries[mine[k]]):
        first = k
        break
  var msgs: seq[JsonNode] = @[]
  var pending = newJArray()   # consecutive tool results -> one user message
  for k in first ..< mine.len:
    let e = entries[mine[k]]
    if e{"type"}.getStr == "tool_result":
      pending.add %*{
        "type": "tool_result",
        "tool_use_id": e{"call_id"}.getStr,
        "content":     e{"content"}.getStr,
        "is_error":    e{"is_error"}.getBool(false)
      }
    else:
      if pending.len > 0:
        msgs.add %*{"role": "user", "content": pending}
        pending = newJArray()
      msgs.add %*{"role": e{"role"}.getStr, "content": e{"content"}}
  if pending.len > 0: msgs.add %*{"role": "user", "content": pending}
  result.messages = repair(msgs)
  result.cutoff = if first < mine.len: mine[first] else: entries.len

# ---------------------------------------------------------------------------
# System prompt rendering (tool docs + pwd + tasks + manifest).

proc renderToolsMd(reg: ToolRegistry, names: seq[string]): string =
  for n in names:
    if reg.entries.hasKey(n):
      let s = reg.entries[n].spec
      result &= "- " & s.name & " — " & s.description & "\n"

proc renderSystem*(reg: ToolRegistry, spec: AgentSpec, pwd, gitBranch: string,
                   manifest: string): string =
  let toolsMd = renderToolsMd(reg, spec.toolNames)
  result = agents.renderPrompt(spec.promptTemplate, pwd, gitBranch,
                               spec.model, taskmod.renderActive(), toolsMd)
  if manifest.len > 0: result &= "\n" & manifest

# ---------------------------------------------------------------------------
# Stream driver — consumes Deltas from the worker thread.

type
  Emit = proc(s: string)

  StreamOutcome = object
    blocks: seq[ContentBlock]
    stopReason: string
    usage: Usage
    error: string        ## the provider's message when stopReason == "error"

  TurnResult* = object
    text*: string
    stopReason*: string  ## end_turn | tool_use | max_tokens | error | cancelled | loop_cap
    error*: string       ## message for "error" / "loop_cap", not yet printed when nested

proc runStreamLoop(ch: ptr Channel[Delta], jobCancel: ptr bool, agent: AgentKind,
                   emit: Emit): StreamOutcome =
  var acc: seq[ContentBlock] = @[]
  var toolNames = initTable[string, string]()
  var toolInputs = initTable[string, string]()
  var toolOrder: seq[string] = @[]
  var currentText = ""
  var inBlock = false      # `[<agent>] ` printed for the current text block
  var atLineStart = true   # of what this stream printed
  proc put(s: string) =
    if s.len > 0:
      emit(s)
      atLineStart = s[^1] == '\n'
  result.stopReason = "end_turn"
  while true:
    if gCancel:
      # The worker polls this flag every 50 ms, even mid-read.
      jobCancel[] = true
      result.stopReason = "cancelled"
      break
    let (has, d) = ch[].tryRecv()
    if not has:
      os.sleep(5)
      continue
    case d.kind
    of dkText:
      currentText.add d.text
      if inBlock: put(d.text)
      else:
        # The prefix opens the block on its own line; leading blank lines
        # are not printed (they stay in the log).
        let shown = d.text.strip(trailing = false)
        if shown.len > 0:
          if not atLineStart: put("\n")
          put(agentTag($agent) & " " & shown)
          inBlock = true
    of dkToolUseStart:
      if currentText.len > 0:
        acc.add textBlock(currentText)
        currentText = ""
      inBlock = false
      toolNames[d.callId] = d.toolName
      toolInputs[d.callId] = ""
      toolOrder.add d.callId
    of dkToolUseDelta:
      if toolInputs.hasKey(d.tdCallId):
        toolInputs[d.tdCallId].add d.chunk
    of dkThinking: discard
    of dkUsage:
      result.usage.inTok     = max(result.usage.inTok, d.usage.inTok)
      result.usage.outTok    = max(result.usage.outTok, d.usage.outTok)
      result.usage.cacheRead = max(result.usage.cacheRead, d.usage.cacheRead)
    of dkError:
      # Printed by the caller: once, and in the delegate line when nested.
      if result.error.len == 0: result.error = d.message
    of dkStop:
      result.stopReason = d.reason
      break
  if not atLineStart: put("\n")
  if currentText.len > 0: acc.add textBlock(currentText)
  for cid in toolOrder:
    var input = newJObject()
    let buf = toolInputs[cid]
    if buf.len > 0:
      try: input = parseJson(buf) except CatchableError: discard
    acc.add toolUseBlock(cid, toolNames[cid], input)
  result.blocks = acc

proc streamOnce(req: ProviderRequest, agent: AgentKind, emit: Emit): StreamOutcome =
  ## One provider round-trip on a worker thread. The channel and the cancel
  ## flag live in shared memory; the thread handle stays in this frame.
  let ch = createShared(Channel[Delta])
  ch[].open()
  let jobCancel = createShared(bool)
  var thr: Thread[StreamJob]
  createThread(thr, providers.runStream,
               StreamJob(req: req, ch: ch, cancelFlag: jobCancel))
  result = runStreamLoop(ch, jobCancel, agent, emit)
  joinThread(thr)
  ch[].close()
  deallocShared(ch)
  deallocShared(jobCancel)

# ---------------------------------------------------------------------------
# `--debug-prompt`: one non-streaming request to the coder's provider/model.

proc debugPrompt*(reg: ToolRegistry, prompt: string): int =
  ## Prints the raw response JSON to stderr. Returns the exit code:
  ## 0 ok, 1 transport/HTTP error, 2 missing key. Writes no session file.
  let spec = agentSpec(akCoder)
  let pwd = getCurrentDir()
  try:
    let req = newRequest(spec.provider, spec.model,
                         renderSystem(reg, spec, pwd, gitBranchOf(pwd), ""),
                         %*[{"role": "user",
                             "content": [{"type": "text", "text": prompt}]}],
                         toolsJson(reg, spec.toolNames), debugOutputTokens)
    let (code, body) = providers.callOnce(req)
    stderr.writeLine body
    if code != 200:
      stderr.writeLine $spec.provider & " http " & $code & ": " & errorMessage(body)
      return 1
    0
  except MissingKeyError as e:
    stderr.writeLine "error: " & e.msg
    2
  except CatchableError as e:
    stderr.writeLine "error: " & e.msg
    1

# ---------------------------------------------------------------------------
# Transcript lines (SPECIFICATION.md → Transcript format).

proc writeOut(s: string) =
  stdout.write(s)
  stdout.flushFile

proc argSummary(name: string, input: JsonNode): string =
  let s = case name
    of "bash": input{"command"}.getStr
    of "read", "write": input{"path"}.getStr
    of "grep":
      let path = input{"path"}.getStr
      input{"pattern"}.getStr & (if path.len > 0: " in " & path else: "")
    of "read_history":
      if input{"expand_index"} != nil and input{"expand_index"}.kind == JInt:
        "expand " & $input{"expand_index"}.getInt
      else: $input{"offset"}.getInt(0) & "+" & $input{"limit"}.getInt(20)
    of "task_create": input{"title"}.getStr
    of "task_update":
      let st = input{"status"}.getStr
      input{"id"}.getStr & " " & (if st.len > 0: st else: "text")
    of "task_list", "task_get_active": ""
    else: $input
  clip(s, 80)

proc resultSummary(res: ToolResult): string =
  if res.summary.len > 0: res.summary
  elif res.isError:
    let lines = res.content.strip.splitLines
    "error: " & clip(if lines.len > 0: lines[0] else: "", 80)
  else: "ok"

proc toolCallLine(name: string, input: JsonNode): string =
  "  " & yellow("⊙ " & name & "(" & argSummary(name, input) & ")")

proc toolResultLine(summary: string, isError: bool): string =
  let s = "→ " & summary
  "    " & (if isError and summary.startsWith("error:"): red(s) else: gray(s))

proc delegateStartLine(agent, brief: string): string =
  let b = brief.replace('\n', ' ')
  "  " & magenta("∘ delegate(" & agent & ", \"" & b.runeSubStr(0, min(60, b.runeLen)) & "\")")

proc delegateEndLine(outcome: string): string =
  ## `<n> chars`, `cancelled` or `error: <message>`.
  "  " & magenta("∘ delegate → " & outcome)

proc chars(s: string): string = $s.runeLen & " chars"

# ---------------------------------------------------------------------------
# Core agent loop: runs one agent until it stops asking for tools.
#
# Pre: the user's message (or the delegate brief) is already in the log.

var
  currentCallId = ""   ## tool call being dispatched; read by delegate wiring
  subAgentAbort = ""   ## "error" / "cancelled": a sub-agent ended the caller's turn

const cancelledResult = ToolResult(content: "[cancelled by user]", isError: true,
                                   summary: "cancelled")

proc runTool(reg: ToolRegistry, tu: ContentBlock, emit: Emit): ToolResult =
  ## Prints the call line, runs the tool, prints the result line.
  if tu.toolName == "delegate":
    emit(delegateStartLine(tu.input{"agent"}.getStr, tu.input{"brief"}.getStr) & "\n")
  else:
    emit(toolCallLine(tu.toolName, tu.input) & "\n")
  currentCallId = tu.callId
  result = reg.dispatch(tu.toolName, tu.input)
  if gCancel: result = cancelledResult
  if tu.toolName == "delegate" and result.summary.len > 0:
    # The sub-agent ran: `∘ delegate → <n> chars | cancelled | error: …`.
    emit(delegateEndLine(result.summary) & "\n")
  else:
    # Ordinary tools, and a refused delegate (no sub-agent ran).
    emit(toolResultLine(resultSummary(result), result.isError) & "\n")

proc runTurn*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
              emit: Emit, nested = false): TurnResult =
  ## Loops until the model stops asking for tools, a cancel, an error or the
  ## 50-round-trip cap ("loop_cap"). A delegated sub-agent gets its own 50.
  ## A `nested` (delegated) turn leaves its error to the delegate end line.
  let spec = agentSpec(agent)
  var trips = 0
  while true:
    if trips == maxRoundTrips:
      result.error = "stopped after " & $maxRoundTrips & " model round-trips"
      if not nested: emit(red("error: " & result.error) & "\n")
      result.stopReason = "loop_cap"
      break
    inc trips
    let entries = loadEntries(sess.path)
    let (messages, cutoff) = buildMessages(entries, agent)
    let req = newRequest(spec.provider, spec.model,
                         renderSystem(reg, spec, sess.pwd, sess.gitBranch,
                                      hist.buildManifest(entries, cutoff)),
                         messages, toolsJson(reg, spec.toolNames),
                         maxOutputTokens)
    let outcome = streamOnce(req, agent, emit)
    result.stopReason = outcome.stopReason
    if outcome.stopReason == "error":
      # A provider error never writes an assistant message.
      result.error = outcome.error
      if not nested: emit(red("error: " & outcome.error) & "\n")
      break
    let cancelled = outcome.stopReason == "cancelled"
    var blocks = outcome.blocks
    if cancelled:
      # Keep what was said, without usage; a half-streamed tool call never ran.
      blocks = blocks.filterIt(it.kind == bkText and it.text.len > 0)
    if blocks.len > 0:
      sess.appendMessage("assistant", agent, blocks,
                         (if cancelled: none(Usage) else: some(outcome.usage)),
                         outcome.stopReason)
    result.text = ""
    for b in blocks:
      if b.kind == bkText: result.text.add b.text
    if cancelled: break
    # Tools run whenever the turn has them, whatever the stop_reason says;
    # each tool_use entry is followed by its tool_result.
    let toolUses = blocks.filterIt(it.kind == bkToolUse)
    if toolUses.len == 0: break
    for tu in toolUses:
      sess.appendToolUse(tu.callId, tu.toolName, tu.input, agent)
      let res = if gCancel: cancelledResult else: runTool(reg, tu, emit)
      sess.appendToolResult(tu.callId, res, agent)
      if subAgentAbort.len > 0: break
    if gCancel:
      result.stopReason = "cancelled"
      break
    if subAgentAbort == "error":
      # Already printed in the delegate line; the turn ends here.
      result.stopReason = "error"
      result.error = ""
      break

proc wireDelegate(reg: ToolRegistry, sess: SessionLog, emit: Emit,
                  current: ptr AgentKind) =
  ## The delegate tool runs the sub-agent in-process on the same session.
  ## Its request is the brief plus its own earlier entries (agent-tagged).
  delmod.setDelegateFn(proc(target: AgentKind, brief: string): ToolResult =
    let caller = current[]
    if target == caller:
      return ToolResult(isError: true, content: "cannot delegate to " & $target &
                        ": an agent cannot delegate to itself")
    let parentCall = currentCallId
    sess.appendDelegateStart(caller, target, parentCall, brief)
    sess.appendMessage("user", target, @[textBlock(brief)])
    current[] = target
    let r = runTurn(reg, sess, target, emit, nested = true)
    current[] = caller
    # `summary` set = the sub-agent ran (the transcript's delegate-end line).
    result = case r.stopReason
      of "end_turn": ToolResult(content: r.text, summary: chars(r.text))
      of "error":
        subAgentAbort = "error"
        ToolResult(content: "[delegate failed: " & r.error & "]",
                   isError: true, summary: "error: " & r.error)
      of "cancelled":
        subAgentAbort = "cancelled"
        cancelledResult
      of "loop_cap": ToolResult(content: r.error, isError: true,
                                summary: "error: " & r.error)
      else:
        let text = r.text & "\n[" & $target & " stopped: " & r.stopReason & "]"
        ToolResult(content: text, summary: chars(text))
    sess.appendDelegateEnd(caller, target, parentCall, result.content))

# ---------------------------------------------------------------------------
# Headless `--prompt`: one user turn, no terminal mode changes.

proc runPrompt*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
                prompt: string): int =
  ## Returns the exit code: 0 end_turn, 1 anything else. The caller has
  ## already checked keys (exit 2) before anything was written.
  stderr.writeLine "session: " & sess.path
  var current = agent
  wireDelegate(reg, sess, writeOut, addr current)
  sess.appendMessage("user", agent, @[textBlock(prompt)])
  gBusy = true
  subAgentAbort = ""
  let r = runTurn(reg, sess, agent, writeOut)
  if r.stopReason == "cancelled": writeOut(yellow("[cancelled]") & "\n")
  sess.close()
  if r.stopReason == "end_turn": 0 else: 1

# ---------------------------------------------------------------------------
# Interactive session: a plain line-based REPL.

proc fmtTokens*(n: int): string =
  ## `999`, `1k`, `1.2k`, `12.3k`, `1M`, `1.5M`: one decimal, half up,
  ## a trailing `.0` dropped.
  proc oneDecimal(n, unit: int, suffix: string): string =
    let tenths = (n * 10 + unit div 2) div unit
    result = $(tenths div 10)
    if tenths mod 10 != 0: result &= "." & $(tenths mod 10)
    result &= suffix
  if n < 1_000: $n
  elif n < 1_000_000: oneDecimal(n, 1_000, "k")
  else: oneDecimal(n, 1_000_000, "M")

proc usedTokens(entries: seq[JsonNode], agent: AgentKind): int =
  ## in+out of the agent's most recent assistant message that has usage.
  for i in countdown(entries.len - 1, 0):
    let e = entries[i]
    if e{"type"}.getStr == "message" and e{"role"}.getStr == "assistant" and
       e{"agent"}.getStr == $agent and e{"usage"} != nil:
      return e["usage"]{"in"}.getInt + e["usage"]{"out"}.getInt

proc statusLine(sess: SessionLog, agent: AgentKind): string =
  let used = usedTokens(loadEntries(sess.path), agent)
  let parts = [homeShorten(sess.pwd), $agent, agentSpec(agent).model,
               fmtTokens(used) & "/" & fmtTokens(contextWindow())]
  gray(parts.join(" · "))

proc printResumed(entries: seq[JsonNode]) =
  ## Replays a resumed session into the scrollback, in transcript format.
  for e in entries:
    case e{"type"}.getStr
    of "message":
      var txt = ""
      for b in e{"content"}:
        if b{"type"}.getStr == "text": txt.add b{"text"}.getStr
      if txt.strip.len > 0:
        let prefix = if e{"role"}.getStr == "user": bold("> ")
                     else: agentTag(e{"agent"}.getStr) & " "
        writeOut(prefix & txt.strip & "\n")
    of "tool_use":
      if e{"name"}.getStr != "delegate":
        writeOut(toolCallLine(e{"name"}.getStr, e{"input"}) & "\n")
    of "delegate_start":
      writeOut(delegateStartLine(e{"to"}.getStr, e{"brief"}.getStr) & "\n")
    of "delegate_end":
      writeOut(delegateEndLine(chars(e{"summary"}.getStr)) & "\n")
    else: discard

const helpText = "/help\n/exit\n/quit\n"

proc runInteractive*(reg: ToolRegistry, sess: SessionLog,
                     agent: AgentKind, resumed: bool) =
  ## One agent for the whole session; others are reached via `delegate`.
  ## With a TTY on both ends the line editor reads the prompt; otherwise a
  ## plain line read (pipes, the smoke test).
  var current = agent
  wireDelegate(reg, sess, writeOut, addr current)
  writeOut(statusLine(sess, agent) & "\n")   # always the first line
  if resumed: printResumed(loadEntries(sess.path))
  let editor =
    if isatty(STDIN_FILENO) == 1 and isatty(STDOUT_FILENO) == 1:
      newEditor(proc(): string = statusLine(sess, agent))
    else: nil
  ttyEditor = editor != nil
  proc finish(code: int) =
    sess.close()
    restoreTerminal()
    quit(code)
  while true:
    var input: string
    if editor != nil:
      let r = editor.readLine()
      case r.kind
      of rkEof: finish(0)
      of rkLine: input = r.line
    else:
      writeOut(bold("> "))
      if not stdin.readLine(input):
        writeOut("\n")
        finish(0)
      input = input.strip
    if input.len == 0: continue
    if input.startsWith("/"):
      case input
      of "/exit", "/quit": finish(0)
      of "/help": writeOut(helpText)
      else: writeOut("unknown command: " & input & "  (try /help)\n")
      continue
    try: ensureKeys()
    except MissingKeyError as e:
      # Nothing has been written yet: the session file is lazy.
      stderr.writeLine "error: " & e.msg
      finish(2)
    sess.appendMessage("user", agent, @[textBlock(input)])
    gCancel = false
    subAgentAbort = ""
    gBusy = true
    let r = runTurn(reg, sess, agent, writeOut)
    gBusy = false
    gCancel = false
    if r.stopReason == "cancelled": writeOut(yellow("[cancelled]") & "\n")
    writeOut(statusLine(sess, agent) & "\n")
