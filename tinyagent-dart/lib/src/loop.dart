import 'dart:convert';

import 'agents.dart';
import 'core.dart';
import 'providers.dart';
import 'session.dart';
import 'term.dart';
import 'tools.dart';

/// Model round-trips allowed per user turn before stopping with `loop_cap`.
const loopCap = 50;

typedef _Msg = ({int index, String role, List<Map<String, dynamic>> content});

/// The request messages for [forAgent], rebuilt from the log and repaired
/// (spec rules 1–5), plus the log index where the safe buffer starts
/// (0 when nothing was dropped).
({List<Map<String, dynamic>> messages, int dropped}) buildMessages(
  List<Map<String, dynamic>> entries,
  AgentKind forAgent,
) {
  final agent = agentName(forAgent);
  final spans = <String>[];
  final results = <String, Map<String, dynamic>>{};
  final included = <(int, Map<String, dynamic>)>[];
  for (final (index, entry) in entries.indexed) {
    final type = stringValue(entry['type']);
    switch (type) {
      case 'delegate_start':
        spans.add(stringValue(entry['to']));
        continue;
      case 'delegate_end':
        if (spans.isNotEmpty) spans.removeLast();
        continue;
    }
    // Rule 1: inside a delegate span only the delegate's own entries count.
    if (spans.isNotEmpty && spans.last != agent) continue;
    final tag = stringValue(entry['agent']);
    if (tag.isNotEmpty && tag != agent) continue;
    switch (type) {
      case 'message':
        included.add((index, entry));
      case 'tool_result':
        // Rule 4: duplicate call ids keep the first.
        results.putIfAbsent(stringValue(entry['call_id']), () => entry);
    }
  }

  final seen = <String>{};
  final messages = <_Msg>[];
  void push(int index, String role, List<Map<String, dynamic>> content) {
    // Rule 5: merge consecutive same-role messages (results stay first).
    if (messages.isNotEmpty && messages.last.role == role) {
      messages.last.content.addAll(content);
    } else {
      messages.add((index: index, role: role, content: content));
    }
  }

  for (final (index, entry) in included) {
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
    push(index, role, blocks);
    if (calls.isEmpty) continue;
    // Rules 2 + 3: every call gets exactly its result, synthetic if missing;
    // results whose call isn't in the request never get here.
    push(index, 'user', [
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

  // A tool call and its results move in and out of the buffer together.
  final units = <List<_Msg>>[];
  for (var i = 0; i < messages.length; i++) {
    final hasCalls = messages[i].role == 'assistant' &&
        messages[i].content.any((block) => block['type'] == 'tool_use');
    if (hasCalls && i + 1 < messages.length) {
      units.add([messages[i], messages[++i]]);
    } else {
      units.add([messages[i]]);
    }
  }
  final budget = (safeBufferRatio * contextWindow * 4).toInt();
  var size = 0;
  var start = units.length;
  while (start > 0) {
    final chunk = jsonEncode([for (final m in units[start - 1]) m.content]).length;
    if (size + chunk > budget && start < units.length) break;
    size += chunk;
    start -= 1;
  }
  // Both providers want the conversation to open with a user message.
  while (start < units.length - 1 && units[start].first.role != 'user') {
    start += 1;
  }
  final kept = [for (final unit in units.skip(start)) ...unit];
  return (
    messages: [
      for (final m in kept) {'role': m.role, 'content': m.content},
    ],
    dropped: start == 0 || kept.isEmpty ? 0 : kept.first.index,
  );
}

String historyManifest(int dropped) => dropped == 0
    ? ''
    : '# History manifest\n'
        'Entries [0..${dropped - 1}] of the session log are outside the safe buffer.\n'
        'Call `read_history` with {offset, limit, types?, role?, query?} or {expand_index} to fetch them.\n';

String renderToolsMarkdown(ToolRegistry registry, List<String> names) => [
      for (final name in names)
        if (registry.entries[name] case final entry?) '- ${entry.spec.name} — ${entry.spec.description}',
    ].join('\n');

String renderSystemPrompt(ToolRegistry registry, AgentSpec spec, String pwd, String gitBranch, String tasks) =>
    renderPrompt(spec.promptTemplate, pwd, gitBranch, spec.model, tasks,
        renderToolsMarkdown(registry, spec.toolNames));

ProviderRequest buildRequest(ToolRegistry registry, AgentSpec spec, SessionLog session) {
  final rebuilt = buildMessages(loadEntries(session.path), spec.kind);
  final prompt = renderSystemPrompt(
      registry, spec, session.pwd, session.gitBranch, renderActiveTasks(session.tasksDir));
  final manifest = historyManifest(rebuilt.dropped);
  return ProviderRequest(
    model: spec.model,
    systemPrompt: manifest.isEmpty ? prompt : '$prompt\n\n$manifest',
    messages: rebuilt.messages,
    tools: registry.toolsJson(spec.toolNames),
  );
}

typedef StreamOutcome = ({List<ContentBlock> blocks, String stopReason, Usage usage});

Future<StreamOutcome> runStreamLoop(Stream<Delta> stream, AgentKind agent, void Function(String) emit) async {
  final blocks = <ContentBlock>[];
  final toolNames = <String, String>{};
  final toolInputs = <String, StringBuffer>{};
  final toolIndices = <String, int>{};
  final text = StringBuffer();
  final usage = Usage();
  var stopReason = 'end_turn';
  int max(int a, int b) => a > b ? a : b;
  void flushText() {
    if (text.isNotEmpty) {
      blocks.add(TextBlock(text.toString()));
      text.clear();
      emit('\n');
    }
  }

  await for (final delta in stream) {
    switch (delta) {
      case TextDelta(text: final chunk):
        if (text.isEmpty) emit(cyan('[${agentName(agent)}] '));
        text.write(chunk);
        emit(chunk);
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
        emit('\n${red('[provider error] $message')}\n');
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
      } catch (_) {}
    }
    blocks[index] = ToolUseBlock(callId, toolNames[callId] ?? '', input);
  }
  return (blocks: blocks, stopReason: stopReason, usage: usage);
}

String extractText(List<ContentBlock> blocks) => [
      for (final block in blocks)
        if (block case TextBlock(:final value)) value,
    ].join();

String _preview(ToolUseBlock call) {
  final input = call.input;
  final arg = switch (call.name) {
    'bash' => stringValue(input['command']),
    'read' || 'write' => stringValue(input['path']),
    'grep' => stringValue(input['pattern']),
    'delegate' => '${stringValue(input['agent'])}, "${stringValue(input['brief'])}"',
    _ => input.isEmpty ? '' : jsonEncode(input),
  };
  final line = arg.replaceAll('\n', ' ');
  return line.length > 80 ? '${line.substring(0, 80)}…' : line;
}

/// How a turn ended: the agent's final text plus the last stop reason
/// (`end_turn`, `error`, `canceled`, `max_tokens`, `loop_cap`, ...).
typedef TurnResult = ({String text, String stopReason});

/// One user turn for [agent]: stream, run every tool call, loop until the
/// model stops calling tools, the token is cancelled, or [loopCap] is hit.
Future<TurnResult> runTurn(
  ToolRegistry registry,
  SessionLog session,
  AgentKind agent, {
  required void Function(String text) emit,
  required CancelToken cancelToken,
  int depth = 0,
}) async {
  final spec = agentSpec(agent);
  var finalText = '';
  for (var round = 1;; round++) {
    if (round > loopCap) {
      emit('${red('[loop cap] $loopCap model round-trips in one turn')}\n');
      return (text: finalText, stopReason: 'loop_cap');
    }
    final outcome = await runStreamLoop(
      spec.provider.stream(buildRequest(registry, spec, session), cancelToken),
      agent,
      emit,
    );
    if (cancelToken.cancelled || outcome.stopReason == 'canceled') {
      emit('${dim('[canceled]')}\n');
      return (text: finalText, stopReason: 'canceled');
    }
    if (outcome.stopReason == 'error' || outcome.blocks.isEmpty) {
      // Never log an empty assistant message: it poisons every later request.
      return (text: finalText, stopReason: outcome.stopReason == 'error' ? 'error' : outcome.stopReason);
    }
    session.appendMessage('assistant', agent, outcome.blocks,
        usage: outcome.usage, stopReason: outcome.stopReason, topLevel: depth == 0);
    finalText = extractText(outcome.blocks);
    final calls = outcome.blocks.whereType<ToolUseBlock>().toList();
    // Tools run whenever the turn has calls, whatever the stop_reason says.
    if (calls.isEmpty) {
      return (text: finalText, stopReason: outcome.stopReason);
    }
    for (final call in calls) {
      session.appendToolUse(agent, call);
      if (cancelToken.cancelled) {
        session.appendToolResult(agent, call.callId,
            const ToolResult(content: '[tool call canceled]', isError: true));
        continue;
      }
      emit('  ${dim('∘')} ${yellow(call.name)}${dim('(${_preview(call)})')}\n');
      final result = await registry.dispatch(
        call.name,
        call.input,
        ToolExecutionContext(
          sessionPath: session.path,
          tasksDir: session.tasksDir,
          sessionId: session.id,
          currentAgent: agent,
          depth: depth,
          emit: call.name == 'bash' ? (chunk) => emit(dim(chunk)) : emit,
          cancelToken: cancelToken,
          runDelegate: (target, brief) async {
            session.appendDelegateStart(agent, target, call.callId, brief);
            session.appendMessage('user', target, [TextBlock(brief)], topLevel: false);
            final sub = await runTurn(registry, session, target,
                emit: emit, cancelToken: cancelToken, depth: depth + 1);
            final summary = switch (sub) {
              (text: final text, stopReason: 'end_turn') => text,
              (text: final text, :final stopReason) =>
                '[${agentName(target)} stopped: $stopReason]${text.isEmpty ? '' : '\n$text'}',
            };
            session.appendDelegateEnd(agent, target, call.callId, summary);
            return summary;
          },
        ),
      );
      session.appendToolResult(agent, call.callId, result);
      final lines = const LineSplitter().convert(result.content);
      final last = lines.isEmpty ? '' : lines.last;
      final shown = last.length > 100 ? '${last.substring(0, 100)}…' : last;
      emit('  ${result.isError ? red('✗') : green('⊙')} ${dim('${lines.length} lines · $shown')}\n');
    }
    if (cancelToken.cancelled) {
      emit('${dim('[canceled]')}\n');
      return (text: finalText, stopReason: 'canceled');
    }
  }
}
