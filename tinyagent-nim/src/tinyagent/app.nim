## App orchestration — ties together tools, providers, session log, REPL.
##
## Responsibilities:
##   - Build the tool registry up front, wire session + history contexts.
##   - Rebuild a well-formed request from the JSONL for one agent.
##   - `runTurn`: stream a provider response, execute tool calls inline,
##     append entries to the log, loop until the model stops asking for tools.
##   - `debugPrompt` (`--debug-prompt`), `runPrompt` (`--prompt`) and
##     `runInteractive` (the plain line-based REPL).

import std/[json, strutils, options, tables, sets, os, strformat, sequtils]

import ./core
import ./term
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

proc isTurnStart(m: JsonNode): bool =
  ## A user message with real text — a safe first message for either wire
  ## format (never an orphaned tool_result).
  if m{"role"}.getStr != "user": return false
  for b in m{"content"}:
    if b{"type"}.getStr == "tool_result": return false
  true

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

proc buildMessages(entries: seq[JsonNode], forAgent: AgentKind):
    tuple[messages: JsonNode, cutoff: int] =
  ## Returns the repaired safe-buffer messages for `forAgent` plus the index
  ## of the first entry still in the buffer (older ones go in the manifest).
  var msgs: seq[JsonNode] = @[]
  var firstEntry: seq[int] = @[]
  var pending = newJArray()
  var pendingFrom = 0
  proc flush() =
    if pending.len > 0:
      msgs.add %*{"role": "user", "content": pending}
      firstEntry.add pendingFrom
      pending = newJArray()
  let agentStr = $forAgent
  var callers: seq[string] = @[]   # `from` of each open delegate span
  for i, e in entries:
    case e{"type"}.getStr
    of "delegate_start": callers.add e{"from"}.getStr; continue
    of "delegate_end":
      if callers.len > 0: discard callers.pop
      continue
    else: discard
    # Rule 1: inside a delegation this agent made, everything is the callee's.
    if agentStr in callers: continue
    if e.hasKey("agent") and e["agent"].getStr != agentStr: continue
    case e{"type"}.getStr
    of "message":
      flush()
      msgs.add %*{"role": e{"role"}.getStr, "content": e{"content"}}
      firstEntry.add i
    of "tool_result":
      if pending.len == 0: pendingFrom = i
      pending.add %*{
        "type": "tool_result",
        "tool_use_id": e{"call_id"}.getStr,
        "content":     e{"content"}.getStr,
        "is_error":    e{"is_error"}.getBool(false)
      }
    else: discard   # standalone tool_use entries duplicate the assistant's blocks
  flush()
  # Budget in characters (~4 per token), newest first; keep at least 2.
  let budget = int(safeBufferRatio * contextWindow().float * 4.0)
  var size = 0
  var start = msgs.len
  for i in countdown(msgs.len - 1, 0):
    let n = ($msgs[i]).len
    if size + n > budget and i < msgs.len - 2: break
    size += n
    start = i
  while start < msgs.len and not isTurnStart(msgs[start]): inc start
  if start >= msgs.len: start = 0
  result.messages = repair(msgs[start .. ^1])
  result.cutoff = if msgs.len == 0: 0 else: firstEntry[start]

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

  TurnResult* = object
    text*: string
    stopReason*: string

proc runStreamLoop(ch: ptr Channel[Delta], jobCancel: ptr bool, agent: AgentKind,
                   emit: Emit): StreamOutcome =
  var acc: seq[ContentBlock] = @[]
  var toolNames = initTable[string, string]()
  var toolInputs = initTable[string, string]()
  var toolOrder: seq[string] = @[]
  var currentText = ""
  var started = false
  result.stopReason = "end_turn"
  while true:
    if gCancel:
      # The worker polls this flag every 50 ms, even mid-read.
      jobCancel[] = true
      result.stopReason = "canceled"
      break
    let (has, d) = ch[].tryRecv()
    if not has:
      os.sleep(5)
      continue
    case d.kind
    of dkText:
      if not started:
        emit(cyan("[" & $agent & "] "))
        started = true
      currentText.add d.text
      emit(d.text)
    of dkToolUseStart:
      if currentText.len > 0:
        acc.add textBlock(currentText)
        currentText = ""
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
      emit("\n" & red("[provider error] " & d.message) & "\n")
    of dkStop:
      result.stopReason = d.reason
      break
  if started: emit("\n")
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
# Core agent loop: runs one full turn starting from current JSONL state.
#
# Pre: the user's message has already been appended to the session log.

var currentCallId = ""   ## tool call being dispatched; read by delegate wiring
var lastUsage* = 0       ## in+out of the newest response, for the status line

proc argPreview(input: JsonNode): string =
  for k in ["command", "path", "pattern", "agent"]:
    if input{k} != nil and input{k}.kind == JString:
      result = input{k}.getStr
      break
  if result.len == 0: result = $input
  result = result.replace("\n", " ")
  if result.len > 80: result = result[0 ..< 80] & "…"

proc summaryOf(res: ToolResult): string =
  let lines = res.content.strip.splitLines
  let tag = if res.isError: red("error") else: green("ok")
  tag & dim(" · " & $lines.len & " lines")

proc runTurn*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
              emit: Emit): TurnResult =
  ## Loops until the model stops asking for tools, a cancel, an error or the
  ## 50-round-trip cap ("loop_cap").
  let spec = agentSpec(agent)
  var trips = 0
  while true:
    if trips == maxRoundTrips:
      emit(red("[stopped: " & $maxRoundTrips & " round-trips this turn]") & "\n")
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
      break   # a provider error never writes an assistant message
    var blocks = outcome.blocks
    if outcome.stopReason == "canceled":
      # Keep what was said; a half-streamed tool call never ran.
      blocks = blocks.filterIt(it.kind == bkText)
    if blocks.len > 0:
      sess.appendMessage("assistant", agent, blocks,
                         some(outcome.usage), outcome.stopReason)
    lastUsage = outcome.usage.inTok + outcome.usage.outTok
    result.text = ""
    for b in blocks:
      if b.kind == bkText: result.text.add b.text
    if outcome.stopReason == "canceled":
      emit(dim("[canceled]") & "\n")
      break
    # Tools run whenever the turn has them, whatever the stop_reason says.
    let toolUses = blocks.filterIt(it.kind == bkToolUse)
    if toolUses.len == 0: break
    for tu in toolUses:
      sess.appendToolUse(tu.callId, tu.toolName, tu.input, agent)
      if gCancel:
        sess.appendToolResult(tu.callId,
          ToolResult(content: "[canceled by user before running]", isError: true), agent)
        continue
      let mark = if tu.toolName == "delegate": "∘" else: "⊙"
      emit("  " & mark & " " & yellow(tu.toolName) & dim("(" & argPreview(tu.input) & ")") & "\n")
      currentCallId = tu.callId
      let res = reg.dispatch(tu.toolName, tu.input)
      sess.appendToolResult(tu.callId, res, agent)
      emit("  → " & summaryOf(res) & "\n")
    if gCancel:
      emit(dim("[canceled]") & "\n")
      result.stopReason = "canceled"
      break

proc wireDelegate(reg: ToolRegistry, sess: SessionLog, emit: Emit,
                  current: ptr AgentKind) =
  ## The delegate tool runs the sub-agent in-process on the same session.
  delmod.setDelegateFn(proc(target: AgentKind, brief: string): string =
    let parentCall = currentCallId
    let caller = current[]
    sess.appendDelegateStart(caller, target, parentCall, brief)
    sess.appendMessage("user", target, @[textBlock(brief)])
    current[] = target
    let r = runTurn(reg, sess, target, emit)
    current[] = caller
    sess.appendDelegateEnd(caller, target, parentCall, r.text)
    case r.stopReason
    of "error": "[delegate failed: provider error]"
    of "canceled": "[delegate canceled by user]" & (if r.text.len > 0: "\n" & r.text else: "")
    else: r.text)

proc writeOut(s: string) =
  stdout.write(s)
  stdout.flushFile

proc echoTool(s: string) = writeOut(dim(s))

# ---------------------------------------------------------------------------
# Headless `--prompt`: one user turn, no terminal mode changes.

proc runPrompt*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
                prompt: string): int =
  ## Returns the exit code: 0 end_turn, 1 anything else. The caller has
  ## already checked keys (exit 2) before creating the session file.
  stderr.writeLine "session: " & sess.path
  var current = agent
  wireDelegate(reg, sess, writeOut, addr current)
  gToolEcho = echoTool
  sess.appendMessage("user", agent, @[textBlock(prompt)])
  gBusy = true
  let r = runTurn(reg, sess, agent, writeOut)
  sess.close()
  if r.stopReason == "end_turn": 0 else: 1

# ---------------------------------------------------------------------------
# Interactive session: a plain line-based REPL.

proc fmtTokens(n: int): string =
  if n >= 1_000_000:
    let m = n.float / 1e6
    if m == m.int.float: $m.int & "M" else: &"{m:.1f}M"
  elif n >= 1_000: &"{n.float / 1e3:.1f}k"
  else: $n

proc statusLine(sess: SessionLog, agent: AgentKind): string =
  let parts = [homeShorten(sess.pwd), $agent, agentSpec(agent).model,
               fmtTokens(lastUsage) & "/" & fmtTokens(contextWindow())]
  dim(parts.join(" · "))

proc printResumed(entries: seq[JsonNode]) =
  writeOut(dim("[resumed session — " & $entries.len & " entries]") & "\n")
  for e in entries:
    case e{"type"}.getStr
    of "message":
      var txt = ""
      for b in e{"content"}:
        if b{"type"}.getStr == "text": txt.add b{"text"}.getStr & " "
      if txt.strip.len > 0:
        let prefix = if e{"role"}.getStr == "user": bold("> ")
                     else: cyan("[" & e{"agent"}.getStr & "] ")
        writeOut(prefix & txt.strip & "\n")
      let u = e{"usage"}
      if u != nil: lastUsage = u{"in"}.getInt + u{"out"}.getInt
    of "tool_use":
      writeOut(dim("  ⊙ " & e{"name"}.getStr & "(" & argPreview(e{"input"}) & ")") & "\n")
    else: discard

proc runInteractive*(reg: ToolRegistry, sess: SessionLog,
                     startAgent: AgentKind, resumed: bool) =
  var agent = startAgent
  wireDelegate(reg, sess, writeOut, addr agent)
  gToolEcho = echoTool
  if resumed: printResumed(loadEntries(sess.path))
  var line = ""
  while true:
    writeOut(statusLine(sess, agent) & "\n" & bold("> "))
    if not stdin.readLine(line):
      writeOut("\n")
      break
    let input = line.strip
    if input.len == 0: continue
    if input == "/exit": break
    if input.startsWith("/agent"):
      let name = input["/agent".len .. ^1].strip
      try:
        agent = parseAgentKind(name)
        writeOut(dim("[switched to " & $agent & "]") & "\n")
      except ValueError:
        writeOut(red("unknown agent: " & name) & "\n")
      continue
    try: ensureKeys()
    except MissingKeyError as e:
      writeOut(red("error: " & e.msg) & "\n")
      continue
    sess.appendMessage("user", agent, @[textBlock(input)])
    gCancel = false
    gBusy = true
    discard runTurn(reg, sess, agent, writeOut)
    gBusy = false
    gCancel = false
  sess.close()
