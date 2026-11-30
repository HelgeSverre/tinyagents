import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tinyagent_dart/src/agents.dart';
import 'package:tinyagent_dart/src/core.dart';
import 'package:tinyagent_dart/src/providers.dart';
import 'package:tinyagent_dart/src/session.dart';
import 'package:tinyagent_dart/src/tools.dart';
import 'package:tinyagent_dart/src/tui.dart';

void usage() {
  stdout.write('''
tinyagent — minimal AI coding agent (Dart)

  tinyagent-dart                    Start a new coder session in \$PWD.
  tinyagent-dart --agent <kind>     Start in a specific agent (coder|planner|explorer).
  tinyagent-dart --resume <id|last> Resume a prior session (last = most recent).
  tinyagent-dart --debug-prompt "…" Non-streaming one-shot; dumps raw JSON to stderr.
  tinyagent-dart --prompt "…"       Headless single turn; prints `session: <path>` to stderr.
  tinyagent-dart -h | --help        Show this help.
''');
}

class StreamOutcome {
  StreamOutcome({
    required this.blocks,
    required this.stopReason,
    required this.usage,
  });

  final List<ContentBlock> blocks;
  final String stopReason;
  final Usage usage;
}

List<Map<String, dynamic>> buildMessages(
  List<Map<String, dynamic>> entries,
  AgentKind forAgent,
) {
  final messages = <Map<String, dynamic>>[];
  final pendingToolResults = <Map<String, dynamic>>[];
  final agent = agentName(forAgent);
  for (final entry in entries) {
    if (entry.containsKey('agent') && stringValue(entry['agent']) != agent) {
      continue;
    }
    final type = stringValue(entry['type']);
    switch (type) {
      case 'message':
        if (pendingToolResults.isNotEmpty) {
          messages.add({
            'role': 'user',
            'content': List<Map<String, dynamic>>.from(pendingToolResults),
          });
          pendingToolResults.clear();
        }
        final content = asList(entry['content']).map(asMap).toList();
        if (content.isNotEmpty) {
          messages.add({'role': stringValue(entry['role']), 'content': content});
        }
      case 'tool_use':
        break;
      case 'tool_result':
        pendingToolResults.add({
          'type': 'tool_result',
          'tool_use_id': stringValue(entry['call_id']),
          'content': stringValue(entry['content']),
          'is_error': boolValue(entry['is_error']),
        });
      default:
        break;
    }
  }
  if (pendingToolResults.isNotEmpty) {
    messages.add({
      'role': 'user',
      'content': List<Map<String, dynamic>>.from(pendingToolResults),
    });
  }
  final units = <List<Map<String, dynamic>>>[];
  for (var index = 0; index < messages.length; index++) {
    final current = messages[index];
    if (_messageHasToolUse(current) &&
        index + 1 < messages.length &&
        _messageIsPureToolResults(messages[index + 1])) {
      units.add([current, messages[index + 1]]);
      index += 1;
      continue;
    }
    units.add([current]);
  }
  final budget = (safeBufferRatio * contextWindow * 4).toInt();
  var size = 0;
  var start = units.length;
  for (var index = units.length - 1; index >= 0; index--) {
    final chunk = jsonEncode(units[index]).length;
    if (size + chunk > budget && index < units.length - 2) {
      break;
    }
    size += chunk;
    start = index;
  }
  return [
    for (final unit in units.sublist(start)) ...unit,
  ];
}

bool _messageHasToolUse(Map<String, dynamic> message) {
  for (final blockRaw in asList(message['content'])) {
    if (stringValue(asMap(blockRaw)['type']) == 'tool_use') {
      return true;
    }
  }
  return false;
}

bool _messageIsPureToolResults(Map<String, dynamic> message) {
  final content = asList(message['content']);
  if (content.isEmpty) {
    return false;
  }
  for (final blockRaw in content) {
    if (stringValue(asMap(blockRaw)['type']) != 'tool_result') {
      return false;
    }
  }
  return true;
}

String renderToolsMarkdown(ToolRegistry registry, List<String> names) {
  final buffer = StringBuffer();
  for (final name in names) {
    final entry = registry.entries[name];
    if (entry == null) {
      continue;
    }
    buffer.writeln('- ${entry.spec.name} — ${entry.spec.description}');
  }
  return buffer.toString();
}

String renderSystem(
  ToolRegistry registry,
  AgentSpec spec,
  SessionLog session,
  String manifest,
) {
  final prompt = renderPrompt(
    spec.promptTemplate,
    session.pwd,
    session.gitBranch,
    spec.model,
    renderActiveTasks(session.tasksDir),
    renderToolsMarkdown(registry, spec.toolNames),
  );
  return manifest.isEmpty ? prompt : '$prompt\n$manifest';
}

ProviderRequest buildRequest(
  ToolRegistry registry,
  AgentSpec spec,
  SessionLog session,
  List<Map<String, dynamic>> entries,
  String manifest,
) =>
    ProviderRequest(
      model: spec.model,
      systemPrompt: renderSystem(registry, spec, session, manifest),
      messages: buildMessages(entries, spec.kind),
      tools: registry.toolsJson(spec.toolNames),
    );

/// One non-streaming request to the coder's provider/model, with tools.
/// Returns the process exit code: 0 ok, 1 transport/HTTP error, 2 missing key.
Future<int> debugPrompt(ToolRegistry registry, String prompt) async {
  final spec = agentSpec(AgentKind.coder);
  final cwd = Directory.current.path;
  final request = ProviderRequest(
    model: spec.model,
    systemPrompt: renderPrompt(
      spec.promptTemplate,
      cwd,
      gitBranchOf(cwd),
      spec.model,
      '',
      renderToolsMarkdown(registry, spec.toolNames),
    ),
    messages: [
      {
        'role': 'user',
        'content': [TextBlock(prompt).toJson()],
      },
    ],
    tools: registry.toolsJson(spec.toolNames),
    maxTokens: 4096,
  );
  try {
    final raw = await spec.provider.callOnce(request);
    stderr.writeln(jsonEncode(raw));
    return 0;
  } on MissingKeyError catch (error) {
    stderr.writeln('error: $error');
    return 2;
  } on Exception catch (error) {
    stderr.writeln('error: $error');
    return 1;
  }
}

Future<StreamOutcome> runStreamLoop(
  Stream<Delta> stream,
  void Function(String text) emit,
) async {
  final blocks = <ContentBlock>[];
  final toolNames = <String, String>{};
  final toolInputs = <String, StringBuffer>{};
  final toolIndices = <String, int>{};
  final currentText = StringBuffer();
  final usage = Usage();
  var stopReason = 'end_turn';
  int max(int a, int b) => a > b ? a : b;
  await for (final delta in stream) {
    switch (delta) {
      case TextDelta(:final text):
        currentText.write(text);
        emit(text);
      case ToolUseStart(:final callId, :final name):
        if (currentText.isNotEmpty) {
          blocks.add(TextBlock(currentText.toString()));
          currentText.clear();
        }
        toolNames[callId] = name;
        toolInputs[callId] = StringBuffer();
        toolIndices[callId] = blocks.length;
        blocks.add(ToolUseBlock(callId, name, const <String, dynamic>{}));
        emit('\n${dim('◦ ')}${yellow(name)}${dim('(…)\n')}');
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
    if (delta is Stop) {
      break;
    }
  }
  if (currentText.isNotEmpty) {
    blocks.add(TextBlock(currentText.toString()));
  }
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
  return StreamOutcome(blocks: blocks, stopReason: stopReason, usage: usage);
}

String extractText(List<ContentBlock> blocks) => [
      for (final block in blocks)
        if (block case TextBlock(:final value)) value,
    ].join();

/// How a turn ended: the agent's final text plus the last stop reason
/// (`end_turn`, `error`, `canceled`, `max_tokens`, `loop_limit`, ...).
typedef TurnResult = ({String text, String stopReason});

Future<TurnResult> runTurn(
  ToolRegistry registry,
  SessionLog session,
  AgentKind agent, {
  required void Function(String text) emit,
  required CancelToken cancelToken,
  FooterState? footer,
  void Function()? renderFooter,
  int depth = 0,
}) async {
  final spec = agentSpec(agent);
  var finalText = '';
  var stopReason = 'end_turn';
  var loopCount = 0;
  while (true) {
    loopCount += 1;
    if (loopCount > 24) {
      emit('\n${red('[safety] max tool loops reached')}\n');
      stopReason = 'loop_limit';
      break;
    }
    final entries = loadEntries(session.path);
    final manifest = buildManifest(session.path, 30);
    if (footer != null) {
      footer.activity = 'streaming… (${agentName(agent)})';
      footer.model = spec.model;
      footer.agent = agentName(agent);
      renderFooter?.call();
    }
    final outcome = await runStreamLoop(
      spec.provider.stream(buildRequest(registry, spec, session, entries, manifest), cancelToken),
      emit,
    );
    stopReason = outcome.stopReason;
    if (cancelToken.cancelled || stopReason == 'canceled') {
      emit('\n${dim('[canceled]')}\n');
      stopReason = 'canceled';
      break;
    }
    if (stopReason == 'error') {
      // Nothing usable came back; don't log an empty assistant message.
      break;
    }
    session.appendMessage(
      'assistant',
      agent,
      outcome.blocks,
      usage: outcome.usage,
      stopReason: stopReason,
    );
    if (footer != null) {
      footer.ctxUsed = session.tokens.inTokens + session.tokens.outTokens;
      footer.ctxBudget = contextWindow;
      renderFooter?.call();
    }
    finalText = extractText(outcome.blocks);
    final toolUses = outcome.blocks.whereType<ToolUseBlock>().toList();
    if (toolUses.isEmpty) {
      break;
    }
    for (final toolUse in toolUses) {
      emit('\n${cyan('• running ')}${yellow(toolUse.name)}\n');
      session.appendToolUse(toolUse.callId, toolUse.name, toolUse.input, agent);
      if (footer != null) {
        footer.activity = 'tool: ${toolUse.name}';
        renderFooter?.call();
      }
      final result = await registry.dispatch(
        toolUse.name,
        toolUse.input,
        ToolExecutionContext(
          sessionPath: session.path,
          tasksDir: session.tasksDir,
          sessionId: session.id,
          currentAgent: agent,
          depth: depth,
          emit: emit,
          cancelToken: cancelToken,
          runDelegate: (target, brief) async {
            session.appendDelegateStart(agent, target, brief);
            session.appendMessage('user', target, [TextBlock(brief)]);
            final sub = await runTurn(
              registry,
              session,
              target,
              emit: emit,
              cancelToken: cancelToken,
              footer: footer,
              renderFooter: renderFooter,
              depth: depth + 1,
            );
            final summary = sub.stopReason == 'error' && sub.text.isEmpty
                ? '[${agentName(target)} failed: provider error]'
                : sub.text;
            session.appendDelegateEnd(toolUse.callId, summary);
            return summary;
          },
        ),
      );
      session.appendToolResult(toolUse.callId, result, agent);
      final lines = const LineSplitter().convert(result.content);
      final first = lines.isEmpty ? '' : lines.first;
      final tag = result.isError ? red('ERR') : green('OK ');
      emit('  $tag ${dim('(${lines.length} lines) ')}$first\n');
    }
  }
  if (footer != null) {
    footer.activity = 'idle';
    renderFooter?.call();
  }
  session.writeMeta();
  return (text: finalText, stopReason: stopReason);
}

/// Headless `--prompt`: one user turn, then exit.
/// Returns 0 on end_turn, 1 on provider/transport error (or any other stop),
/// 2 on a missing API key.
Future<int> runPrompt(
  ToolRegistry registry,
  SessionLog session,
  AgentKind agent,
  String prompt,
) async {
  stderr.writeln('session: ${session.path}');
  session.appendMessage('user', agent, [TextBlock(prompt)]);
  try {
    final result = await runTurn(
      registry,
      session,
      agent,
      emit: stdout.write,
      cancelToken: CancelToken(),
    );
    stdout.write('\n');
    return result.stopReason == 'end_turn' ? 0 : 1;
  } on MissingKeyError catch (error) {
    stderr.writeln('error: $error');
    return 2;
  } finally {
    session.close();
  }
}

void printResumed(
  List<Map<String, dynamic>> entries,
  void Function(String text) emit,
) {
  emit('${dim('[resumed session — ${entries.length} entries]')}\n');
  for (final entry in entries) {
    switch (stringValue(entry['type'])) {
      case 'message':
        final role = stringValue(entry['role']);
        final text = <String>[
          for (final blockRaw in asList(entry['content']))
            if (stringValue(asMap(blockRaw)['type']) == 'text')
              stringValue(asMap(blockRaw)['text']),
        ].join(' ').trim();
        if (text.isEmpty) {
          break;
        }
        final prefix =
            role == 'user' ? bold('> ') : cyan('[${stringValue(entry['agent'])}] ');
        emit('$prefix$text\n');
      case 'tool_use':
        emit('${dim('  ◦ ${stringValue(entry['name'])}(…)')}\n');
      default:
        break;
    }
  }
}

Future<void> runInteractive(
  ToolRegistry registry,
  SessionLog session,
  AgentKind startAgent,
  bool resumed,
) async {
  final footer = FooterState(
    cwd: session.pwd,
    agent: agentName(startAgent),
    model: agentSpec(startAgent).model,
    ctxUsed: session.tokens.inTokens + session.tokens.outTokens,
    ctxBudget: contextWindow,
  );
  final terminal = TinyTerminal(footer);
  terminal.enterRawMode();
  terminal.setup();
  terminal.renderFooter();
  terminal.writeInline('${dim('tinyagent-dart · agent=${agentName(startAgent)} · ctrl-D to exit')}\n');
  if (resumed) {
    printResumed(loadEntries(session.path), terminal.writeInlineNoNewline);
  }
  var currentAgent = startAgent;
  CancelToken? activeCancel;
  Future<void>? activeRun;
  var exiting = false;
  final done = Completer<void>();

  Future<void> startTurn(String prompt) async {
    terminal.writeInlineNoNewline('${bold('> ')}$prompt\n');
    session.appendMessage('user', currentAgent, [TextBlock(prompt)]);
    final token = CancelToken();
    activeCancel = token;
    activeRun = (() async {
      try {
        await runTurn(
          registry,
          session,
          currentAgent,
          emit: (text) {
            terminal.writeInlineNoNewline(text);
            terminal.renderFooter();
          },
          cancelToken: token,
          footer: footer,
          renderFooter: terminal.renderFooter,
        );
      } catch (error) {
        terminal.writeInlineNoNewline('\n${red('[error] $error')}\n');
      }
    })().whenComplete(() {
      activeRun = null;
      activeCancel = null;
      footer.activity = 'idle';
      terminal.renderFooter();
      if (exiting && !done.isCompleted) {
        done.complete();
      }
    });
  }

  final subscription = terminal.events.listen((event) {
    if (event.kind == TerminalEventKind.resize) {
      terminal.setup();
      terminal.renderFooter();
      return;
    }
    if (event.kind == TerminalEventKind.exit) {
      exiting = true;
      activeCancel?.cancel();
      if (activeRun == null && !done.isCompleted) {
        done.complete();
      }
      return;
    }
    if (activeRun != null) {
      if (event.kind == TerminalEventKind.esc) {
        activeCancel?.cancel();
      }
      return;
    }
    switch (event.kind) {
      case TerminalEventKind.char:
        footer.buffer += event.char;
        terminal.renderFooter();
      case TerminalEventKind.backspace:
        if (footer.buffer.isNotEmpty) {
          footer.buffer = footer.buffer.substring(0, footer.buffer.length - 1);
          terminal.renderFooter();
        }
      case TerminalEventKind.enter:
        final buffer = footer.buffer;
        footer.buffer = '';
        terminal.renderFooter();
        if (buffer.trim().isEmpty) {
          return;
        }
        if (buffer.startsWith('/agent ')) {
          final name = buffer.substring('/agent '.length).trim();
          try {
            currentAgent = parseAgentKind(name);
            footer.agent = agentName(currentAgent);
            footer.model = agentSpec(currentAgent).model;
            terminal.writeInlineNoNewline('${dim('[switched to ${agentName(currentAgent)}]')}\n');
          } catch (_) {
            terminal.writeInlineNoNewline('${red('unknown agent: $name')}\n');
          }
          terminal.renderFooter();
          return;
        }
        if (buffer == '/exit') {
          exiting = true;
          if (!done.isCompleted) {
            done.complete();
          }
          return;
        }
        unawaited(startTurn(buffer));
      case TerminalEventKind.esc:
      case TerminalEventKind.exit:
      case TerminalEventKind.resize:
        break;
    }
  });

  await done.future;
  await subscription.cancel();
  if (activeRun != null) {
    await activeRun;
  }
  terminal.restoreMode();
  terminal.teardown();
  await terminal.close();
  session.close();
  stdout.writeln('bye.');
}

Future<void> main(List<String> args) async {
  var debugPromptArg = '';
  var promptArg = '';
  var agentArg = 'coder';
  var resumeArg = '';
  var wantHelp = false;
  var agentExplicit = false;
  final positional = <String>[];
  for (var i = 0; i < args.length; i++) {
    String nextValue() {
      if (i + 1 < args.length) {
        i += 1;
        return args[i];
      }
      return '';
    }

    final arg = args[i];
    if (arg == '--debug-prompt') {
      debugPromptArg = nextValue();
    } else if (arg.startsWith('--debug-prompt=')) {
      debugPromptArg = arg.substring('--debug-prompt='.length);
    } else if (arg == '--prompt' || arg == '--batch') {
      promptArg = nextValue();
    } else if (arg.startsWith('--prompt=')) {
      promptArg = arg.substring('--prompt='.length);
    } else if (arg == '--agent' || arg == '-a') {
      agentArg = nextValue();
      agentExplicit = true;
    } else if (arg.startsWith('--agent=')) {
      agentArg = arg.substring('--agent='.length);
      agentExplicit = true;
    } else if (arg == '--resume') {
      resumeArg = nextValue();
    } else if (arg.startsWith('--resume=')) {
      resumeArg = arg.substring('--resume='.length);
    } else if (arg == '--help' || arg == '-h') {
      wantHelp = true;
    } else if (!arg.startsWith('-')) {
      positional.add(arg);
    }
  }
  if (promptArg.isEmpty && positional.isNotEmpty) {
    promptArg = positional.join(' ');
  }
  if (wantHelp) {
    usage();
    return;
  }
  try {
    validateAgentConfig();
  } on ConfigError catch (error) {
    stderr.writeln('error: $error');
    exitCode = 2;
    return;
  }
  final registry = makeRegistry();
  if (debugPromptArg.isNotEmpty) {
    exitCode = await debugPrompt(registry, debugPromptArg);
    return;
  }
  late AgentKind agent;
  try {
    agent = parseAgentKind(agentArg);
  } catch (_) {
    stderr.writeln('unknown agent: $agentArg');
    exitCode = 2;
    return;
  }
  var sessionId = '';
  var resumed = false;
  if (resumeArg.isNotEmpty) {
    sessionId = resumeArg == 'last' ? lastSessionId() : resumeArg;
    if (sessionId.isEmpty) {
      stderr.writeln('no prior sessions to resume');
      exitCode = 2;
      return;
    }
    resumed = true;
  } else {
    sessionId = newUlid();
  }
  final session = SessionLog.openSession(sessionId, Directory.current.path);
  if (resumed && !agentExplicit) {
    agent = session.lastAgent;
  }
  if (!resumed) {
    session.appendSessionStart(agent, agentSpec(agent).model);
  }
  if (promptArg.isNotEmpty) {
    exitCode = await runPrompt(registry, session, agent, promptArg);
    return;
  }
  await runInteractive(registry, session, agent, resumed);
}
