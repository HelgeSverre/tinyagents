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
  tinyagent-dart --batch "…"        Headless single-turn run.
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
        messages.add({
          'role': stringValue(entry['role']),
          'content': asList(entry['content']).map(asMap).toList(),
        });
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
  final budget = (safeBufferRatio * defaultContextWindow * 4).toInt();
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

AnthropicRequest buildAnthropicRequest(
  ToolRegistry registry,
  AgentSpec spec,
  SessionLog session,
  List<Map<String, dynamic>> entries,
  String manifest,
) {
  return AnthropicRequest(
    model: spec.model,
    systemPrompt: renderSystem(registry, spec, session, manifest),
    messages: buildMessages(entries, spec.kind),
    tools: registry.toolsJson(spec.toolNames),
    maxTokens: 4096,
  );
}

GroqRequest buildGroqRequest(
  ToolRegistry registry,
  AgentSpec spec,
  SessionLog session,
  List<Map<String, dynamic>> entries,
  String manifest,
) {
  return GroqRequest(
    model: spec.model,
    systemPrompt: renderSystem(registry, spec, session, manifest),
    messages: buildMessages(entries, spec.kind),
    tools: registry.toolsJson(spec.toolNames),
    maxTokens: 4096,
  );
}

Future<void> debugPrompt(String prompt) async {
  final request = AnthropicRequest(
    model: defaultCoderModel,
    systemPrompt: '',
    messages: [
      {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': prompt}
        ],
      }
    ],
    tools: const <Map<String, dynamic>>[],
    maxTokens: 1024,
  );
  final response = await callAnthropicOnce(request);
  stderr.write('${jsonEncode(response.raw)}\n');
  stderr.flush();
  for (final block in response.blocks) {
    if (block.kind == BlockKind.text) {
      stdout.writeln(block.text);
    }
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
  await for (final delta in stream) {
    switch (delta.kind) {
      case DeltaKind.text:
        currentText.write(delta.text);
        emit(delta.text);
      case DeltaKind.toolUseStart:
        if (currentText.isNotEmpty) {
          blocks.add(ContentBlock.text(currentText.toString()));
          currentText.clear();
        }
        toolNames[delta.callId] = delta.toolName;
        toolInputs[delta.callId] = StringBuffer();
        toolIndices[delta.callId] = blocks.length;
        blocks.add(ContentBlock.toolUse(delta.callId, delta.toolName, const <String, dynamic>{}));
        emit('\n${dim('◦ ')}${yellow(delta.toolName)}${dim('(…)\n')}');
      case DeltaKind.toolUseDelta:
        toolInputs.putIfAbsent(delta.callId, StringBuffer.new).write(delta.chunk);
      case DeltaKind.thinking:
        break;
      case DeltaKind.usage:
        usage.inTokens = usage.usageMax(delta.usage?.inTokens ?? 0, usage.inTokens);
        usage.outTokens = usage.usageMax(delta.usage?.outTokens ?? 0, usage.outTokens);
        usage.cacheRead = usage.usageMax(delta.usage?.cacheRead ?? 0, usage.cacheRead);
      case DeltaKind.error:
        emit('\n${red('[provider error] ${delta.message}')}\n');
      case DeltaKind.stop:
        stopReason = delta.reason;
        break;
    }
    if (delta.kind == DeltaKind.stop) {
      break;
    }
  }
  if (currentText.isNotEmpty) {
    blocks.add(ContentBlock.text(currentText.toString()));
  }
  for (final entry in toolIndices.entries) {
    final callId = entry.key;
    Map<String, dynamic> input = <String, dynamic>{};
    final raw = toolInputs[callId]?.toString() ?? '';
    if (raw.isNotEmpty) {
      try {
        input = asMap(jsonDecode(raw));
      } catch (_) {
        input = <String, dynamic>{};
      }
    }
    blocks[entry.value] = ContentBlock.toolUse(callId, toolNames[callId] ?? '', input);
  }
  return StreamOutcome(blocks: blocks, stopReason: stopReason, usage: usage);
}

extension on Usage {
  int usageMax(int left, int right) => left > right ? left : right;
}

String extractText(List<ContentBlock> blocks) {
  final buffer = StringBuffer();
  for (final block in blocks) {
    if (block.kind == BlockKind.text) {
      buffer.write(block.text);
    }
  }
  return buffer.toString();
}

Future<String> runTurn(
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
  var loopCount = 0;
  while (true) {
    loopCount += 1;
    if (loopCount > 24) {
      emit('\n${red('[safety] max tool loops reached')}\n');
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
    final stream = switch (spec.provider) {
      ProviderKind.anthropic => streamAnthropic(
          buildAnthropicRequest(registry, spec, session, entries, manifest),
          cancelToken,
        ),
      ProviderKind.groq => streamGroq(
          buildGroqRequest(registry, spec, session, entries, manifest),
          cancelToken,
        ),
    };
    final outcome = await runStreamLoop(stream, emit);
    if (cancelToken.cancelled || outcome.stopReason == 'canceled') {
      emit('\n${dim('[canceled]')}\n');
      break;
    }
    session.appendMessage(
      'assistant',
      agent,
      outcome.blocks,
      usage: outcome.usage,
      stopReason: outcome.stopReason,
    );
    if (footer != null) {
      footer.ctxUsed = session.tokens.inTokens + session.tokens.outTokens;
      footer.ctxBudget = defaultContextWindow;
      renderFooter?.call();
    }
    finalText = extractText(outcome.blocks);
    final toolUses = [
      for (final block in outcome.blocks)
        if (block.kind == BlockKind.toolUse) block,
    ];
    if (toolUses.isEmpty &&
        const <String>{
          'end_turn',
          'stop',
          'max_tokens',
          'stop_sequence',
          'canceled',
          'error',
        }.contains(outcome.stopReason)) {
      break;
    }
    for (final toolUse in toolUses) {
      emit('\n${cyan('• running ')}${yellow(toolUse.toolName)}\n');
      session.appendToolUse(toolUse.callId, toolUse.toolName, toolUse.input, agent);
      if (footer != null) {
        footer.activity = 'tool: ${toolUse.toolName}';
        renderFooter?.call();
      }
      final result = await registry.dispatch(
        toolUse.toolName,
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
            session.appendMessage('user', target, [ContentBlock.text(brief)]);
            final summary = await runTurn(
              registry,
              session,
              target,
              emit: emit,
              cancelToken: cancelToken,
              footer: footer,
              renderFooter: renderFooter,
              depth: depth + 1,
            );
            session.appendDelegateEnd('', summary);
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
  return finalText;
}

Future<void> runBatch(
  ToolRegistry registry,
  SessionLog session,
  AgentKind agent,
  String prompt,
) async {
  final cancelToken = CancelToken();
  session.appendMessage('user', agent, [ContentBlock.text(prompt)]);
  await runTurn(
    registry,
    session,
    agent,
    emit: (text) {
      stdout.write(text);
      stdout.flush();
    },
    cancelToken: cancelToken,
  );
  stdout.write('\n');
  session.close();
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
    ctxBudget: defaultContextWindow,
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
    session.appendMessage('user', currentAgent, [ContentBlock.text(prompt)]);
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
  var batchPromptArg = '';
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
    } else if (arg == '--batch') {
      batchPromptArg = nextValue();
    } else if (arg.startsWith('--batch=')) {
      batchPromptArg = arg.substring('--batch='.length);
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
  if (batchPromptArg.isEmpty && positional.isNotEmpty) {
    batchPromptArg = positional.join(' ');
  }
  if (wantHelp) {
    usage();
    return;
  }
  if (debugPromptArg.isNotEmpty) {
    await debugPrompt(debugPromptArg);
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
  final registry = makeRegistry();
  if (batchPromptArg.isNotEmpty) {
    await runBatch(registry, session, agent, batchPromptArg);
    return;
  }
  await runInteractive(registry, session, agent, resumed);
}
