## App orchestration — ties together tools, providers, session log, TUI.
##
## Responsibilities:
##   - Build the tool registry up front, wire session + history contexts.
##   - Provide `runAgentTurn` that streams a provider response, executes
##     tool calls inline, appends entries to the JSONL log, and loops
##     until the provider says `end_turn`.
##   - Provide `debugPrompt` for `--debug-prompt` (non-streaming one shot).
##   - Provide `runInteractive` for the TUI session loop.

import std/[json, strutils, options, tables, terminal, os]

import ./core
import ./tui
import ./session/log
import ./providers/anthropic as ant
import ./providers/groq
import ./tools/registry
import ./tools/read as rdmod
import ./tools/write as wrmod
import ./tools/bash as bashmod
import ./tools/grep as grepmod
import ./tools/task as taskmod
import ./tools/read_history as hist
import ./tools/delegate as delmod
import ./agents/spec as agents

# Rough safe-buffer budget in tokens (approx 4 chars per token).
const safeBufferRatio = 0.30
const defaultCtxWindow = 200_000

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

# ---------------------------------------------------------------------------
# Message history -> provider request builder.
#
# Our JSONL is the source of truth; we reconstruct the provider-facing
# message array by scanning the entries list. Tool uses and tool results are
# grouped back into their surrounding assistant/user messages.

proc buildMessages(entries: seq[JsonNode], keepRecent: int,
                   forAgent: AgentKind): JsonNode =
  ## Return an Anthropic-shaped messages array (user/assistant, content blocks)
  ## for the given agent only. Entries produced by other agents (via
  ## delegation) are skipped — they become opaque to the caller, which sees
  ## just the delegate tool_use + its tool_result.
  result = newJArray()
  var msgs: seq[JsonNode] = @[]
  var pendingToolResults: seq[JsonNode] = @[]
  let agentStr = $forAgent
  for e in entries:
    let t = e{"type"}.getStr
    # Cross-agent filtering: only keep entries tagged with our agent.
    if e.hasKey("agent") and e["agent"].getStr != agentStr:
      continue
    case t
    of "message":
      # Flush pending tool results as a user message before the next assistant turn.
      if pendingToolResults.len > 0:
        var blocks = newJArray()
        for tr in pendingToolResults: blocks.add tr
        msgs.add %*{"role":"user", "content": blocks}
        pendingToolResults.setLen(0)
      let role = e{"role"}.getStr
      let content = e{"content"}
      msgs.add %*{"role": role, "content": content}
    of "tool_use":
      # Assistant messages already carry their tool_use blocks inline in
      # `content`; the standalone JSONL entry is a denormalized index for
      # querying only. Skip it here to avoid duplicate ids on the wire.
      discard
    of "tool_result":
      pendingToolResults.add %*{
        "type":"tool_result",
        "tool_use_id": e{"call_id"}.getStr,
        "content":     e{"content"}.getStr,
        "is_error":    e{"is_error"}.getBool(false)
      }
    else: discard
  # Trailing tool results (unlikely in steady state).
  if pendingToolResults.len > 0:
    var blocks = newJArray()
    for tr in pendingToolResults: blocks.add tr
    msgs.add %*{"role":"user", "content": blocks}
  # Apply keepRecent budget. We measure budget in characters as a cheap
  # stand-in for tokens; 4 chars ~= 1 token.
  var size = 0
  var start = msgs.len
  let budget = int(safeBufferRatio * defaultCtxWindow.float * 4.0)
  for i in countdown(msgs.len - 1, 0):
    let s = ($msgs[i]).len
    if size + s > budget and i < msgs.len - 2:
      break
    size += s
    start = i
  for i in start ..< msgs.len: result.add msgs[i]

# ---------------------------------------------------------------------------
# System prompt rendering (tool docs + pwd + tasks + manifest).

proc renderToolsMd(reg: ToolRegistry, names: seq[string]): string =
  var b = ""
  for n in names:
    if reg.entries.hasKey(n):
      let s = reg.entries[n].spec
      b &= "- " & s.name & " — " & s.description & "\n"
  b

proc renderSystem*(reg: ToolRegistry, spec: AgentSpec, sess: SessionLog,
                   manifest: string): string =
  let toolsMd = renderToolsMd(reg, spec.toolNames)
  let tasksMd = taskmod.renderActive()
  var p = agents.renderPrompt(spec.promptTemplate, sess.pwd, sess.gitBranch,
                              spec.model, tasksMd, toolsMd)
  if manifest.len > 0: p &= "\n" & manifest
  p

# ---------------------------------------------------------------------------
# Streaming agent turn.
#
# We spawn a worker thread for the provider stream; the main loop polls the
# channel, renders text tokens to the TUI, and watches for Esc.

type
  StreamOutcome = object
    blocks: seq[ContentBlock]
    stopReason: string
    usage: Usage

proc toolsArrayFor(reg: ToolRegistry, spec: AgentSpec): JsonNode =
  toolsJson(reg, spec.toolNames)

proc buildAnthropicReq(reg: ToolRegistry, spec: AgentSpec, sess: SessionLog,
                       entries: seq[JsonNode], manifest: string): ant.AnthropicRequest =
  ant.AnthropicRequest(
    model: spec.model,
    systemPrompt: renderSystem(reg, spec, sess, manifest),
    messages: buildMessages(entries, 200, spec.kind),
    tools: toolsArrayFor(reg, spec),
    maxTokens: 4096
  )

proc buildGroqReq(reg: ToolRegistry, spec: AgentSpec, sess: SessionLog,
                  entries: seq[JsonNode], manifest: string): groq.GroqRequest =
  groq.GroqRequest(
    model: spec.model,
    systemPrompt: renderSystem(reg, spec, sess, manifest),
    messages: buildMessages(entries, 200, spec.kind),
    tools: toolsArrayFor(reg, spec),
    maxTokens: 4096
  )

# ---------------------------------------------------------------------------
# Stream driver — consumes Deltas and produces a StreamOutcome.
#
# Two provider threads share the same Delta channel + shape.

proc runStreamLoop(chPtr: ptr Channel[ant.Delta],
                   cancel: ptr bool,
                   footer: ptr Footer,
                   onToken: proc(s: string),
                   agent: AgentKind,
                   pollStdin: bool): StreamOutcome =
  var acc: seq[ContentBlock] = @[]
  # Track tool_use accumulators keyed by call_id.
  var toolNames = initTable[string, string]()
  var toolInputs = initTable[string, string]()
  var toolOrder: seq[string] = @[]
  var currentText = ""
  var reason = "end_turn"
  var usage = Usage()
  while true:
    # When we're running inside the TUI, poll stdin for Esc non-blocking.
    if pollStdin:
      let b = tui.tryReadByte()
      if b.isSome and b.get.ord == 27:
        cancel[] = true
    let (has, d) = chPtr[].tryRecv()
    if not has:
      if cancel[]:
        # Let the worker thread notice the cancel flag and send a Stop.
        discard
      os.sleep(10)
      continue
    case d.kind
    of ant.dkText:
      currentText.add d.text
      onToken(d.text)
    of ant.dkToolUseStart:
      if currentText.len > 0:
        acc.add textBlock(currentText)
        currentText = ""
      toolNames[d.callId] = d.toolName
      toolInputs[d.callId] = ""
      toolOrder.add d.callId
      onToken("\n" & dim("◦ ") & yellow(d.toolName) & dim("(…)\n"))
    of ant.dkToolUseDelta:
      if toolInputs.hasKey(d.tdCallId):
        toolInputs[d.tdCallId].add d.chunk
    of ant.dkThinking: discard
    of ant.dkUsage:
      usage.inTok     = max(usage.inTok, d.usage.inTok)
      usage.outTok    = max(usage.outTok, d.usage.outTok)
      usage.cacheRead = max(usage.cacheRead, d.usage.cacheRead)
    of ant.dkError:
      onToken("\n" & red("[provider error] " & d.message) & "\n")
    of ant.dkStop:
      reason = d.reason
      break
  if currentText.len > 0: acc.add textBlock(currentText)
  # Finalize tool_use blocks with parsed input JSON.
  for cid in toolOrder:
    let name = toolNames[cid]
    var inputNode: JsonNode = newJObject()
    let buf = toolInputs[cid]
    if buf.len > 0:
      try: inputNode = parseJson(buf) except CatchableError: discard
    acc.add toolUseBlock(cid, name, inputNode)
  return StreamOutcome(blocks: acc, stopReason: reason, usage: usage)

# Thread trampolines (can't take closures / generics).
proc antThreadTramp(job: ant.StreamJob) {.thread, nimcall.} =
  ant.runStream(job)
proc groqThreadTramp(job: groq.GroqStreamJob) {.thread, nimcall.} =
  groq.runStream(job)
# Thread handles must live in the stack frame of the code that joins them —
# Thread[T] is not trivially copyable. `startAnthropic`/`startGroq` therefore
# take a pre-declared `Thread` var by reference.
proc startAnthropic(thr: var Thread[ant.StreamJob],
                    req: ant.AnthropicRequest,
                    ch: ptr Channel[ant.Delta],
                    cancel: ptr bool) =
  createThread(thr, antThreadTramp,
               ant.StreamJob(req: req, ch: ch, cancelFlag: cancel))

proc startGroq(thr: var Thread[groq.GroqStreamJob],
               req: groq.GroqRequest,
               ch: ptr Channel[ant.Delta],
               cancel: ptr bool) =
  createThread(thr, groqThreadTramp,
               groq.GroqStreamJob(req: req, ch: ch, cancelFlag: cancel))

# ---------------------------------------------------------------------------
# Public one-shot: non-streaming debug.
proc debugPrompt*(prompt: string) =
  let req = ant.AnthropicRequest(
    model: defaultCoderModel,
    systemPrompt: "",
    messages: %*[{"role":"user","content":[{"type":"text","text": prompt}]}],
    tools: newJArray(),
    maxTokens: 1024
  )
  let r = ant.callOnce(req)
  stderr.write($r.raw & "\n")
  stderr.flushFile
  # Also print the text to stdout for convenience.
  for b in r.blocks:
    if b.kind == bkText: stdout.write(b.text & "\n")

# ---------------------------------------------------------------------------
# Core agent loop: runs one full turn starting from current JSONL state.
#
# Pre: the user's message has already been appended to the session log.

proc renderManifest(sess: SessionLog): string =
  # Right now we keep everything in-buffer. Manifest tracks entries the
  # buffer-budget has evicted (implemented via message count cap).
  hist.buildManifest(sess.path, 30)

proc runTurn*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
              footer: ptr Footer, emit: proc(s: string),
              cancelPtr: ptr bool, depth: int = 0): string =
  ## Runs until stop_reason = "end_turn". Returns the final assistant text
  ## (for use as a delegate result).
  let spec = agentSpec(agent)
  var finalText = ""
  var loopCount = 0
  while true:
    inc loopCount
    if loopCount > 24:
      emit("\n" & red("[safety] max tool loops reached") & "\n")
      break
    let entries = loadEntries(sess.path)
    let manifest = renderManifest(sess)
    # Channel must live in shared memory so the worker thread can safely
    # read/write it; see Nim docs on channels_builtin.
    let ch = cast[ptr Channel[ant.Delta]](
      allocShared0(sizeof(Channel[ant.Delta])))
    ch[].open(maxItems = 256)
    footer[].activity = "streaming… (" & $agent & ")"
    footer[].model = spec.model
    footer[].agent = $agent
    if footer[].rows > 0: tui.renderFooter(footer[])
    var outcome: StreamOutcome
    var thrA: Thread[ant.StreamJob]
    var thrG: Thread[groq.GroqStreamJob]
    let polling = footer[].rows > 0
    if polling: tui.setRawPolling()
    case spec.provider
    of prAnthropic:
      let req = buildAnthropicReq(reg, spec, sess, entries, manifest)
      startAnthropic(thrA, req, ch, cancelPtr)
      outcome = runStreamLoop(ch, cancelPtr, footer, emit, agent,
                               pollStdin = polling)
      joinThread(thrA)
    of prGroq:
      let req = buildGroqReq(reg, spec, sess, entries, manifest)
      startGroq(thrG, req, ch, cancelPtr)
      outcome = runStreamLoop(ch, cancelPtr, footer, emit, agent,
                               pollStdin = polling)
      joinThread(thrG)
    if polling: tui.setRawMode()
    ch[].close()
    deallocShared(ch)
    # Append the assistant message entry.
    var assistantBlocks: seq[ContentBlock] = @[]
    var toolUses: seq[ContentBlock] = @[]
    for b in outcome.blocks:
      assistantBlocks.add b
      if b.kind == bkToolUse: toolUses.add b
    sess.appendMessage("assistant", agent, assistantBlocks,
                       some(outcome.usage),
                       outcome.stopReason)
    footer[].ctxUsed = sess.tokens.inTok + sess.tokens.outTok
    footer[].ctxBudget = defaultCtxWindow
    if footer[].rows > 0: tui.renderFooter(footer[])
    # Assemble finalText from the text blocks.
    finalText = ""
    for b in assistantBlocks:
      if b.kind == bkText: finalText.add b.text
    # Cancellation or error → stop.
    if cancelPtr[]:
      emit("\n" & dim("[canceled]") & "\n")
      cancelPtr[] = false
      break
    if outcome.stopReason in ["end_turn", "stop", "max_tokens",
                              "stop_sequence", "canceled", "error"] and
       toolUses.len == 0:
      break
    # Execute tool calls and append tool_result entries.
    for tu in toolUses:
      emit("\n" & cyan("• running ") & yellow(tu.toolName) & "\n")
      sess.appendToolUse(tu.callId, tu.toolName, tu.input, agent)
      footer[].activity = "tool: " & tu.toolName
      if footer[].rows > 0: tui.renderFooter(footer[])
      let res = reg.dispatch(tu.toolName, tu.input)
      sess.appendToolResult(tu.callId, res, agent)
      # Render a compact summary inline.
      let first = res.content.splitLines
      let show = if first.len > 0: first[0] else: ""
      let lineCount = first.len
      let tag = if res.isError: red("ERR") else: green("OK ")
      emit("  " & tag & " " & dim("(" & $lineCount & " lines) ") & show & "\n")
    # Loop again to let the model react to tool_results.
  footer[].activity = "idle"
  if footer[].rows > 0: tui.renderFooter(footer[])
  sess.writeMeta()
  finalText

# ---------------------------------------------------------------------------
# Headless / batch mode — useful for automated verification.

proc runBatch*(reg: ToolRegistry, sess: SessionLog, agent: AgentKind,
               prompt: string) =
  ## Run one user turn without the TUI. Streams tokens to stdout;
  ## tool events are also printed. Exits after stop_reason = end_turn.
  # rows=0 is the batch-mode sentinel; runTurn skips all footer renders
  # when rows == 0.
  var footer = Footer(
    buffer: "", rows: 0, cols: 80,
    cwd: sess.pwd, agent: $agent,
    model: agentSpec(agent).model,
    activity: "idle", ctxBudget: defaultCtxWindow)
  var cancel = false
  proc emit(s: string) =
    stdout.write(s)
    stdout.flushFile

  # Wire delegate callback for batch mode too.
  var currentAgent = agent
  delmod.setDelegateFn(proc(a: AgentKind, brief: string): string =
    sess.appendDelegateStart(currentAgent, a, brief)
    sess.appendMessage("user", a, @[textBlock(brief)])
    let prev = currentAgent
    currentAgent = a
    let summary = runTurn(reg, sess, a, addr footer, emit, addr cancel, depth = 1)
    currentAgent = prev
    sess.appendDelegateEnd("", summary)
    summary)

  sess.appendMessage("user", agent, @[textBlock(prompt)])
  discard runTurn(reg, sess, agent, addr footer, emit, addr cancel)
  stdout.write("\n")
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
    ctxUsed: sess.tokens.inTok + sess.tokens.outTok,
    ctxBudget: defaultCtxWindow)
  tui.setRawMode()
  var cancel = false
  var currentAgent = startAgent

  proc emit(s: string) =
    tui.writeInlineNoNewline(footer, s)
    tui.renderFooter(footer)

  # Wire delegate callback (runs a sub-agent inside the same session file).
  delmod.setDelegateFn(proc(agent: AgentKind, brief: string): string =
    sess.appendDelegateStart(currentAgent, agent, brief)
    sess.appendMessage("user", agent,
                       @[textBlock(brief)])
    let prev = currentAgent
    currentAgent = agent
    let summary = runTurn(reg, sess, agent, addr footer, emit, addr cancel, depth = 1)
    currentAgent = prev
    sess.appendDelegateEnd("", summary)
    summary)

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
        discard runTurn(reg, sess, currentAgent, addr footer, emit, addr cancel)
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
