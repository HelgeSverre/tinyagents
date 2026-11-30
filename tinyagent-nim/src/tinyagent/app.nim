## App orchestration — ties together tools, providers, session log, TUI.
##
## Responsibilities:
##   - Build the tool registry up front, wire session + history contexts.
##   - Provide `runTurn` that streams a provider response, executes
##     tool calls inline, appends entries to the JSONL log, and loops
##     until the provider says `end_turn`.
##   - Provide `debugPrompt` for `--debug-prompt` (non-streaming one shot).
##   - Provide `runPrompt` (headless `--prompt`) and `runInteractive`.

import std/[json, strutils, options, tables, terminal, os]

import ./core
import ./tui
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

proc contextWindow*(): int =
  ## `TINYAGENT_CONTEXT_WINDOW` (tokens), default 1M.
  result = 1_000_000
  try: result = parseInt(getEnv("TINYAGENT_CONTEXT_WINDOW", "1000000").strip)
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
  ## Fail fast at the first request: every provider some agent resolves to
  ## must have its key. Raises MissingKeyError naming the variable.
  for kind in AgentKind:
    discard apiKey(agentSpec(kind).provider)

# ---------------------------------------------------------------------------
# Session log -> provider-neutral messages + safe buffer.
#
# The JSONL is the source of truth; we rebuild Anthropic-shaped messages for
# one agent and let the wire module convert them. Entries from other agents
# (delegation) are skipped — the caller only sees delegate tool_use/result.

proc isTurnStart(m: JsonNode): bool =
  ## A user message with real text — a safe first message for either wire
  ## format (never an orphaned tool_result).
  if m{"role"}.getStr != "user": return false
  for b in m{"content"}:
    if b{"type"}.getStr == "tool_result": return false
  true

proc buildMessages(entries: seq[JsonNode], forAgent: AgentKind):
    tuple[messages: JsonNode, cutoff: int] =
  ## Returns the safe-buffer messages for `forAgent` plus the index of the
  ## first entry still in the buffer (everything before goes in the manifest).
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
  for i, e in entries:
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
    else: discard   # tool_use entries duplicate the assistant's inline blocks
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
  result.messages = newJArray()
  for i in start ..< msgs.len: result.messages.add msgs[i]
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
  StreamOutcome = object
    blocks: seq[ContentBlock]
    stopReason: string
    usage: Usage

  TurnResult* = object
    text*: string
    stopReason*: string

proc runStreamLoop(ch: ptr Channel[Delta], cancel: ptr bool,
                   emit: proc(s: string), pollStdin: bool): StreamOutcome =
  var acc: seq[ContentBlock] = @[]
  var toolNames = initTable[string, string]()
  var toolInputs = initTable[string, string]()
  var toolOrder: seq[string] = @[]
  var currentText = ""
  var reason = "end_turn"
  var usage = Usage()
  while true:
    if pollStdin:
      let b = tui.tryReadByte()
      if b.isSome and b.get.ord == 27:
        cancel[] = true
    let (has, d) = ch[].tryRecv()
    if not has:
      os.sleep(5)
      continue
    case d.kind
    of dkText:
      currentText.add d.text
      emit(d.text)
    of dkToolUseStart:
      if currentText.len > 0:
        acc.add textBlock(currentText)
        currentText = ""
      toolNames[d.callId] = d.toolName
      toolInputs[d.callId] = ""
      toolOrder.add d.callId
      emit("\n" & dim("◦ ") & yellow(d.toolName) & dim("(…)\n"))
    of dkToolUseDelta:
      if toolInputs.hasKey(d.tdCallId):
        toolInputs[d.tdCallId].add d.chunk
    of dkThinking: discard
    of dkUsage:
      usage.inTok     = max(usage.inTok, d.usage.inTok)
      usage.outTok    = max(usage.outTok, d.usage.outTok)
      usage.cacheRead = max(usage.cacheRead, d.usage.cacheRead)
    of dkError:
      emit("\n" & red("[provider error] " & d.message) & "\n")
    of dkStop:
      reason = d.reason
      break
  if currentText.len > 0: acc.add textBlock(currentText)
  for cid in toolOrder:
    var input = newJObject()
    let buf = toolInputs[cid]
    if buf.len > 0:
      try: input = parseJson(buf) except CatchableError: discard
    acc.add toolUseBlock(cid, toolNames[cid], input)
  StreamOutcome(blocks: acc, stopReason: reason, usage: usage)

# ---------------------------------------------------------------------------
# `--debug-prompt`: one non-streaming request to the coder's provider/model.

proc debugPrompt*(reg: ToolRegistry, prompt: string): int =
  ## Prints the raw response JSON to stderr. Returns the exit code:
  ## 0 ok, 1 transport/HTTP error, 2 missing key.
  let spec = agentSpec(akCoder)
  let pwd = getCurrentDir()
  try:
    let req = newRequest(spec.provider, spec.model,
                         renderSystem(reg, spec, pwd, gitBranchOf(pwd), ""),
                         %*[{"role": "user",
                             "content": [{"type": "text", "text": prompt}]}],
                         toolsJson(reg, spec.toolNames), 4096)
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

proc runTurn*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
              footer: ptr Footer, emit: proc(s: string),
              cancelPtr: ptr bool): TurnResult =
  ## Loops until the model stops asking for tools. Raises MissingKeyError
  ## before any request if a resolved provider has no key.
  ensureKeys()
  let spec = agentSpec(agent)
  var loopCount = 0
  while true:
    inc loopCount
    if loopCount > 24:
      emit("\n" & red("[safety] max tool loops reached") & "\n")
      result.stopReason = "max_loops"
      break
    let entries = loadEntries(sess.path)
    let (messages, cutoff) = buildMessages(entries, agent)
    let req = newRequest(spec.provider, spec.model,
                         renderSystem(reg, spec, sess.pwd, sess.gitBranch,
                                      hist.buildManifest(entries, cutoff)),
                         messages, toolsJson(reg, spec.toolNames),
                         maxOutputTokens)
    # Channel must live in shared memory so the worker thread can use it.
    let ch = cast[ptr Channel[Delta]](allocShared0(sizeof(Channel[Delta])))
    ch[].open(maxItems = 256)
    footer[].activity = "streaming… (" & $agent & ")"
    footer[].model = spec.model
    footer[].agent = $agent
    if footer[].rows > 0: tui.renderFooter(footer[])
    let polling = footer[].rows > 0
    if polling: tui.setRawPolling()
    # The thread handle lives in this frame, where it is joined.
    var thr: Thread[StreamJob]
    createThread(thr, providers.runStream,
                 StreamJob(req: req, ch: ch, cancelFlag: cancelPtr))
    let outcome = runStreamLoop(ch, cancelPtr, emit, pollStdin = polling)
    joinThread(thr)
    if polling: tui.setRawMode()
    ch[].close()
    deallocShared(ch)
    result.stopReason = outcome.stopReason
    if outcome.stopReason == "error" and outcome.blocks.len == 0:
      break   # nothing to log; an empty assistant message would poison replay
    var toolUses: seq[ContentBlock] = @[]
    for b in outcome.blocks:
      if b.kind == bkToolUse: toolUses.add b
    sess.appendMessage("assistant", agent, outcome.blocks,
                       some(outcome.usage), outcome.stopReason)
    footer[].ctxUsed = outcome.usage.inTok + outcome.usage.outTok
    footer[].ctxBudget = contextWindow()
    if footer[].rows > 0: tui.renderFooter(footer[])
    result.text = ""
    for b in outcome.blocks:
      if b.kind == bkText: result.text.add b.text
    if cancelPtr[]:
      emit("\n" & dim("[canceled]") & "\n")
      cancelPtr[] = false
      result.stopReason = "canceled"
      break
    if toolUses.len == 0 or outcome.stopReason in ["canceled", "error"]:
      break
    for tu in toolUses:
      emit("\n" & cyan("• running ") & yellow(tu.toolName) & "\n")
      sess.appendToolUse(tu.callId, tu.toolName, tu.input, agent)
      footer[].activity = "tool: " & tu.toolName
      if footer[].rows > 0: tui.renderFooter(footer[])
      currentCallId = tu.callId
      let res = reg.dispatch(tu.toolName, tu.input)
      sess.appendToolResult(tu.callId, res, agent)
      let lines = res.content.splitLines
      let show = if lines.len > 0: lines[0] else: ""
      let tag = if res.isError: red("ERR") else: green("OK ")
      emit("  " & tag & " " & dim("(" & $lines.len & " lines) ") & show & "\n")
  footer[].activity = "idle"
  if footer[].rows > 0: tui.renderFooter(footer[])
  sess.writeMeta()

proc wireDelegate(reg: ToolRegistry, sess: SessionLog, footer: ptr Footer,
                  emit: proc(s: string), cancel: ptr bool,
                  current: ptr AgentKind) =
  ## The delegate tool runs the sub-agent in-process on the same session.
  delmod.setDelegateFn(proc(target: AgentKind, brief: string): string =
    let parentCall = currentCallId
    let prev = current[]
    sess.appendDelegateStart(prev, target, brief, parentCall)
    sess.appendMessage("user", target, @[textBlock(brief)])
    current[] = target
    let r = runTurn(reg, sess, target, footer, emit, cancel)
    current[] = prev
    sess.appendDelegateEnd(parentCall, r.text)
    if r.stopReason == "error": "[delegate failed: provider error]" else: r.text)

# ---------------------------------------------------------------------------
# Headless `--prompt`: one user turn, no terminal mode changes.

proc runPrompt*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
                prompt: string): int =
  ## Returns the exit code: 0 end_turn, 1 provider/transport error, 2 missing key.
  stderr.writeLine "session: " & sess.path
  # rows=0 is the headless sentinel; runTurn skips all footer renders.
  var footer = Footer(rows: 0, cols: 80, cwd: sess.pwd, agent: $agent,
                      model: agentSpec(agent).model, activity: "idle",
                      ctxBudget: contextWindow())
  var cancel = false
  var current = agent
  proc emit(s: string) =
    stdout.write(s)
    stdout.flushFile
  wireDelegate(reg, sess, addr footer, emit, addr cancel, addr current)
  sess.appendMessage("user", agent, @[textBlock(prompt)])
  try:
    let r = runTurn(reg, sess, agent, addr footer, emit, addr cancel)
    stdout.write("\n")
    result = if r.stopReason == "end_turn": 0 else: 1
  except MissingKeyError as e:
    stderr.writeLine "error: " & e.msg
    result = 2
  finally:
    sess.close()

# ---------------------------------------------------------------------------
# Interactive session.

proc printResumed(entries: seq[JsonNode], emit: proc(s: string)) =
  emit(dim("[resumed session — " & $entries.len & " entries]") & "\n")
  for e in entries:
    case e{"type"}.getStr
    of "message":
      let role = e{"role"}.getStr
      var txt = ""
      for b in e{"content"}:
        if b{"type"}.getStr == "text": txt.add b{"text"}.getStr & " "
      if txt.strip.len > 0:
        let prefix = if role == "user": bold("> ") else: cyan("[" & e{"agent"}.getStr & "] ")
        emit(prefix & txt.strip & "\n")
    of "tool_use":
      emit(dim("  ◦ " & e{"name"}.getStr & "(…)") & "\n")
    else: discard

proc runInteractive*(reg: ToolRegistry, sess: SessionLog,
                     startAgent: AgentKind, resumed: bool) =
  let rows = terminalHeight()
  let cols = terminalWidth()
  var footer = Footer(
    buffer: "", rows: rows, cols: cols,
    cwd: sess.pwd, agent: $startAgent,
    model: agentSpec(startAgent).model,
    activity: "idle",
    ctxBudget: contextWindow())
  tui.setRawMode()
  var cancel = false
  var currentAgent = startAgent

  proc emit(s: string) =
    tui.writeInlineNoNewline(footer, s)
    tui.renderFooter(footer)

  wireDelegate(reg, sess, addr footer, emit, addr cancel, addr currentAgent)

  try:
    tui.setup(rows)
    tui.renderFooter(footer)
    emit(dim("tinyagent · agent=" & $startAgent & " · ctrl-D to exit") & "\n")
    if resumed:
      printResumed(loadEntries(sess.path), emit)
    while true:
      let ev = tui.readEvent()
      case ev.kind
      of ekExit: break
      of ekEsc:
        cancel = true
      of ekEnter:
        let buf = footer.buffer
        footer.buffer = ""
        tui.renderFooter(footer)
        if buf.strip.len == 0: continue
        # Slash commands (minimal).
        if buf.startsWith("/agent "):
          let name = buf[("/agent ").len .. ^1].strip
          try:
            currentAgent = parseAgentKind(name)
            footer.agent = $currentAgent
            footer.model = agentSpec(currentAgent).model
            emit(dim("[switched to " & $currentAgent & "]") & "\n")
          except ValueError:
            emit(red("unknown agent: " & name) & "\n")
          continue
        if buf == "/exit":
          break
        emit(bold("> ") & buf & "\n")
        sess.appendMessage("user", currentAgent, @[textBlock(buf)])
        cancel = false
        try:
          discard runTurn(reg, sess, currentAgent, addr footer, emit, addr cancel)
        except MissingKeyError as e:
          emit(red("error: " & e.msg) & "\n")
      of ekChar:
        footer.buffer.add ev.ch
      of ekBackspace:
        if footer.buffer.len > 0:
          footer.buffer.setLen(footer.buffer.len - 1)
      else: discard
      tui.renderFooter(footer)
  finally:
    tui.restoreMode()
    tui.teardown(rows)
    sess.close()
    echo "bye."
