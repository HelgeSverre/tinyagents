import 'dart:convert';

import 'agents.dart';
import 'core.dart';
import 'providers.dart';
import 'session.dart';
import 'term.dart';
import 'tools.dart';
import 'transcript.dart';

/// Model round-trips allowed per agent loop (a delegate gets its own 50).
const loopCap = 50;

typedef _Msg = ({String role, List<Map<String, dynamic>> content});
typedef _Indexed = (int, Map<String, dynamic>);

/// Safe-buffer cost of one log entry: `ceil(utf8_bytes(JSON line) / 4)`.
int entryTokens(Map<String, dynamic> entry) => (utf8.encode(jsonEncode(entry)).length + 3) ~/ 4;

/// The request messages for [forAgent], rebuilt from the log and repaired
/// (spec rules 0–5), plus the log index where the safe buffer starts
/// (0 when nothing was dropped).
({List<Map<String, dynamic>> messages, int dropped}) buildMessages(
  List<Map<String, dynamic>> entries,
  AgentKind forAgent, {
  int? budgetTokens,
}) {
  final agent = agentName(forAgent);

  // The agent's own entries. Rule 1: inside a delegate span only the
  // delegate's entries count, whatever their tag says.
  final spans = <String>[];
  final scoped = <_Indexed>[];
  for (final (index, entry) in entries.indexed) {
    switch (stringValue(entry['type'])) {
      case 'delegate_start':
        spans.add(stringValue(entry['to']));
      case 'delegate_end':
        if (spans.isNotEmpty) spans.removeLast();
      case 'message' || 'tool_use' || 'tool_result':
        if (spans.isNotEmpty && spans.last != agent) continue;
        final tag = stringValue(entry['agent']);
        if (tag.isEmpty || tag == agent) scoped.add((index, entry));
    }
  }

  // Safe buffer: newest first while the total fits; stop at the first entry
  // that doesn't (the newest one is always kept). Only entries that go into
  // this agent's request count: standalone tool_use entries are never sent.
  final budget = budgetTokens ?? (safeBufferRatio * contextWindow).floor();
  var used = 0;
  var start = scoped.length;
  while (start > 0) {
    final entry = scoped[start - 1].$2;
    final cost = entry['type'] == 'tool_use' ? 0 : entryTokens(entry);
    if (used + cost > budget && start < scoped.length) break;
    used += cost;
    start -= 1;
  }
  // Rule 0: open at a user turn. When the buffer holds none, fall back to the
  // latest user message (kept even over budget: an empty request is a 400).
  bool isUser(_Indexed item) => item.$2['type'] == 'message' && item.$2['role'] == 'user';
  final firstUser = scoped.indexWhere(isUser, start);
  start = firstUser >= 0 ? firstUser : scoped.lastIndexWhere(isUser).clamp(0, scoped.length);
  final kept = scoped.sublist(start);

  // Rule 4: duplicate call ids keep the first result.
  final results = <String, Map<String, dynamic>>{};
  for (final (_, entry) in kept) {
    if (entry['type'] == 'tool_result') results.putIfAbsent(stringValue(entry['call_id']), () => entry);
  }

  final seen = <String>{};
  final messages = <_Msg>[];
  void push(String role, List<Map<String, dynamic>> content) {
    // Rule 5: merge consecutive same-role messages (results stay first).
    if (messages.isNotEmpty && messages.last.role == role) {
      messages.last.content.addAll(content);
    } else {
      messages.add((role: role, content: content));
    }
  }

  // Standalone tool_use entries are skipped: calls come from the assistant
  // message's content, so they are never sent twice.
  for (final (_, entry) in kept.where((item) => item.$2['type'] == 'message')) {
    final role = stringValue(entry['role']);
    final blocks = <Map<String, dynamic>>[];
    final calls = <String>[];
    for (final block in asList(entry['content']).map(asMap)) {
      switch (stringValue(block['type'])) {
        case 'text' when stringValue(block['text']).isEmpty:
        case 'thinking' || 'tool_result':
          break;
        case 'tool_use':
          final id = stringValue(block['id']);
          if (role == 'assistant' && seen.add(id)) {
            calls.add(id);
            blocks.add(block);
          }
        default:
          blocks.add(block);
      }
    }
    if (blocks.isEmpty) continue;
    push(role, blocks);
    if (calls.isEmpty) continue;
    // Rules 2 + 3: every call gets exactly its result, synthetic if missing;
    // results whose call isn't in the request never get here.
    push('user', [
      for (final id in calls)
        switch (results[id]) {
          final result? => ToolResultBlock(
              id,
              stringValue(result['content']),
              isError: boolValue(result['is_error']),
            ).toJson(),
          null => ToolResultBlock(id, '[tool call interrupted: no result recorded]', isError: true)
              .toJson(),
        },
    ]);
  }

  return (
    messages: [
      for (final m in messages) {'role': m.role, 'content': m.content},
    ],
    dropped: start == 0 || kept.isEmpty ? 0 : kept.first.$1,
  );
}

/// The one-line manifest. [last] is the log's last entry index, [dropped]
/// the index where the safe buffer starts (0 when nothing was dropped).
String historyManifest(int dropped, int last) => dropped == 0
    ? 'History: entries 0..$last are all in context.'
    : 'History: entries 0..${dropped - 1} are not in context; call read_history to fetch them. '
        'Entries $dropped..$last follow.';

String renderToolsMarkdown(ToolRegistry registry, List<String> names) => [
      for (final name in names)
        if (registry.entries[name] case final entry?) '- ${entry.spec.name} — ${entry.spec.description}',
    ].join('\n');

String renderSystemPrompt(ToolRegistry registry, AgentSpec spec, String pwd, String? gitBranch, String tasks) =>
    renderPrompt(spec.promptTemplate, pwd, gitBranch, spec.model, tasks,
        renderToolsMarkdown(registry, spec.toolNames));

ProviderRequest buildRequest(ToolRegistry registry, AgentSpec spec, SessionLog session) {
  final entries = loadEntries(session.path);
  final rebuilt = buildMessages(entries, spec.kind);
  final prompt = renderSystemPrompt(
      registry, spec, session.pwd, session.gitBranch, renderActiveTasks(session.tasksDir));
  final manifest = historyManifest(rebuilt.dropped, entries.length - 1);
  return ProviderRequest(
    model: spec.model,
    systemPrompt: '$prompt\n\n$manifest',
    messages: rebuilt.messages,
    tools: registry.toolsJson(spec.toolNames),
  );
}

typedef StreamOutcome = ({List<ContentBlock> blocks, String stopReason, Usage usage, String? error});

/// Drains one provider stream: text is printed as it arrives behind the
/// agent's prefix, tool calls are collected. A provider error is printed
/// only by the session agent ([printErrors]); a sub-agent's error is shown
/// once, in its `∘ delegate → error:` line.
Future<StreamOutcome> runStreamLoop(Stream<Delta> stream, AgentKind agent, {required bool printErrors}) async {
  final blocks = <ContentBlock>[];
  final toolNames = <String, String>{};
  final toolInputs = <String, StringBuffer>{};
  final toolIndices = <String, int>{};
  final text = StringBuffer();
  final usage = Usage();
  var stopReason = 'end_turn';
  String? error;
  int max(int a, int b) => a > b ? a : b;
  void flushText() {
    if (text.isNotEmpty) {
      blocks.add(TextBlock(text.toString()));
      text.clear();
      console.freshLine();
    }
  }

  await for (final delta in stream) {
    switch (delta) {
      case TextDelta(text: final chunk):
        if (chunk.isEmpty) break;
        if (text.isEmpty) {
          console.freshLine();
          console.write(agentPrefix(agentName(agent)));
        }
        text.write(chunk);
        console.write(chunk);
      case ToolUseStart(:final callId, :final name):
        flushText();
        toolNames[callId] = name;
        toolInputs[callId] = StringBuffer();
        toolIndices[callId] = blocks.length;
        blocks.add(ToolUseBlock(callId, name, const <String, dynamic>{}));
      case ToolUseDelta(:final callId, :final chunk):
        toolInputs.putIfAbsent(callId, StringBuffer.new).write(chunk);
      case ThinkingDelta():
        break;
      case UsageDelta(usage: final u):
        usage
          ..inTokens = max(u.inTokens, usage.inTokens)
          ..outTokens = max(u.outTokens, usage.outTokens)
          ..cacheRead = max(u.cacheRead, usage.cacheRead);
      case ErrorDelta(:final message):
        flushText();
        error = message.trim();
        if (printErrors) console.line(Style.error('error: $error'));
      case Stop(:final reason):
        stopReason = reason;
    }
    if (delta is Stop) break;
  }
  flushText();
  for (final MapEntry(key: callId, value: index) in toolIndices.entries) {
    var input = <String, dynamic>{};
    final raw = toolInputs[callId]?.toString() ?? '';
    if (raw.isNotEmpty) {
      try {
        input = asMap(jsonDecode(raw));
      } on FormatException {
        // Leave the input empty; the tool reports its missing fields.
      }
    }
    blocks[index] = ToolUseBlock(callId, toolNames[callId] ?? '', input);
  }
  return (blocks: blocks, stopReason: stopReason, usage: usage, error: error);
}

String extractText(List<ContentBlock> blocks) => [
      for (final block in blocks)
        if (block case TextBlock(:final value)) value,
    ].join();

/// How a turn ended: the agent's final text plus the last stop reason
/// (`end_turn`, `error`, `cancelled`, `max_tokens`, `loop_cap`, ...) and, for
/// `error` / `loop_cap`, the message printed after `error: `.
typedef TurnResult = ({String text, String stopReason, String? error});

/// One agent loop for [agent]: stream, run every tool call, loop until the
/// model stops calling tools, the token is cancelled, or [loopCap] is hit.
/// [depth] is 0 for the session agent and grows with each `delegate`.
/// Output goes to [console]; the turn ends at column 0.
Future<TurnResult> runTurn(
  ToolRegistry registry,
  SessionLog session,
  AgentKind agent, {
  required CancelToken cancelToken,
  int depth = 0,
}) async {
  final spec = agentSpec(agent);
  final topLevel = depth == 0;
  TurnResult cancelled(String text) {
    if (topLevel) console.line(Style.cancelled('[cancelled]'));
    return (text: text, stopReason: 'cancelled', error: null);
  }

  var finalText = '';
  for (var round = 1;; round++) {
    if (round > loopCap) {
      const message = 'stopped after $loopCap model round-trips';
      if (topLevel) console.line(Style.error('error: $message'));
      return (text: finalText, stopReason: 'loop_cap', error: message);
    }
    final outcome = await runStreamLoop(
      spec.provider.stream(buildRequest(registry, spec, session), cancelToken),
      agent,
      printErrors: topLevel,
    );
    if (cancelToken.cancelled || outcome.stopReason == 'cancelled') {
      // Keep partial text (no usage); half-streamed tool calls are dropped.
      final partial = [
        for (final block in outcome.blocks)
          if (block case TextBlock(:final value) when value.isNotEmpty) block,
      ];
      if (partial.isNotEmpty) {
        session.appendMessage('assistant', agent, partial, stopReason: 'cancelled');
      }
      return cancelled(extractText(partial));
    }
    if (outcome.stopReason == 'error' || outcome.blocks.isEmpty) {
      // Never log an empty assistant message: it poisons every later request.
      return (text: finalText, stopReason: outcome.stopReason, error: outcome.error);
    }
    session.appendMessage('assistant', agent, outcome.blocks,
        usage: outcome.usage, stopReason: outcome.stopReason);
    finalText = extractText(outcome.blocks);
    final calls = outcome.blocks.whereType<ToolUseBlock>().toList();
    // Tools run whenever the turn has calls, whatever the stop_reason says.
    if (calls.isEmpty) {
      return (text: finalText, stopReason: outcome.stopReason, error: null);
    }
    // Sequential, in model order; entries interleave tool_use, tool_result.
    for (final call in calls) {
      session.appendToolUse(agent, call);
      if (cancelToken.cancelled) {
        session.appendToolResult(agent, call.callId, ToolResult.cancelled);
        continue;
      }
      console.line(toolCallLine(call.name, call.input));
      TurnResult? sub;
      var result = await registry.dispatch(
        call.name,
        call.input,
        ToolExecutionContext(
          sessionPath: session.path,
          tasksDir: session.tasksDir,
          sessionId: session.id,
          currentAgent: agent,
          depth: depth,
          cancelToken: cancelToken,
          runDelegate: (target, brief) async {
            // The sub-agent's request: the brief plus its own earlier entries.
            session.appendDelegateStart(agent, target, call.callId, brief);
            session.appendMessage('user', target, [TextBlock(brief)]);
            final ended = sub = await runTurn(registry, session, target, cancelToken: cancelToken, depth: depth + 1);
            final summary = switch (ended) {
              (text: final text, stopReason: 'end_turn', error: _) => text,
              (text: final text, :final stopReason, error: _) =>
                '[${agentName(target)} stopped: $stopReason]${text.isEmpty ? '' : '\n$text'}',
            };
            session.appendDelegateEnd(agent, target, call.callId, summary);
            return ToolResult(content: summary, isError: ended.error != null);
          },
        ),
      );
      if (cancelToken.cancelled) result = ToolResult.cancelled;
      session.appendToolResult(agent, call.callId, result);
      console.line(switch (sub) {
        _ when cancelToken.cancelled && sub != null => delegateLine('delegate → cancelled'),
        (stopReason: 'cancelled', text: _, error: _) => delegateLine('delegate → cancelled'),
        (stopReason: _, text: _, :final error?) => delegateLine('delegate → error: $error'),
        (stopReason: _, text: _, error: null) => delegateLine('delegate → ${result.content.runes.length} chars'),
        null => toolResultLine(call.name, result),
      });
      // A sub-agent's provider error ends this turn too; it was printed
      // once, in the delegate line above.
      if (sub case (stopReason: 'error', text: _, :final error)) {
        return (text: finalText, stopReason: 'error', error: error);
      }
    }
    if (cancelToken.cancelled) return cancelled(finalText);
  }
}
