import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tinyagent_dart/src/agents.dart';
import 'package:tinyagent_dart/src/core.dart';
import 'package:tinyagent_dart/src/loop.dart';
import 'package:tinyagent_dart/src/providers.dart';
import 'package:tinyagent_dart/src/session.dart';
import 'package:tinyagent_dart/src/term.dart';
import 'package:tinyagent_dart/src/tools.dart';

const usageText = '''
tinyagent — minimal AI coding agent (Dart)

  tinyagent-dart                         Start a new coder session in \$PWD.
  tinyagent-dart --agent <kind>          Start in a specific agent (coder|planner|explorer).
  tinyagent-dart --resume <id|last>      Resume a prior session (last = most recent).
  tinyagent-dart --prompt "…"            Headless single turn; prints `session: <path>` to stderr.
  tinyagent-dart --resume last --prompt "…"   Append one headless turn to a session.
  tinyagent-dart --debug-prompt "…"      Non-streaming one-shot; dumps raw JSON to stderr.
  tinyagent-dart -h | --help             Show this help.
''';

/// Parsed command line. A usage error carries its message.
sealed class Cli {
  const Cli();

  static Cli parse(List<String> args) {
    String? debugPrompt, prompt, agent, resume;
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      final eq = arg.indexOf('=');
      final flag = arg.startsWith('--') && eq > 0 ? arg.substring(0, eq) : arg;
      String? value() {
        if (flag != arg) return arg.substring(eq + 1);
        return ++i < args.length ? args[i] : null;
      }

      switch (flag) {
        case '-h' || '--help':
          return const Help();
        case '--debug-prompt':
          debugPrompt = value();
          if (debugPrompt == null) return const UsageError('--debug-prompt needs a value');
        case '--prompt':
          prompt = value();
          if (prompt == null) return const UsageError('--prompt needs a value');
        case '--agent' || '-a':
          agent = value();
          if (agent == null) return const UsageError('--agent needs a value');
        case '--resume':
          resume = value();
          if (resume == null) return const UsageError('--resume needs a value');
        default:
          return UsageError(arg.startsWith('-') ? 'unknown flag: $arg' : 'unexpected argument: $arg');
      }
    }
    if (debugPrompt != null) return DebugPrompt(debugPrompt);
    AgentKind? kind;
    if (agent != null) {
      try {
        kind = parseAgentKind(agent);
      } on ArgumentError {
        return UsageError('unknown agent: $agent (expected coder|planner|explorer)');
      }
    }
    return Run(agent: kind, resume: resume, prompt: prompt);
  }
}

final class Help extends Cli {
  const Help();
}

final class UsageError extends Cli {
  const UsageError(this.message);
  final String message;
}

final class DebugPrompt extends Cli {
  const DebugPrompt(this.text);
  final String text;
}

final class Run extends Cli {
  const Run({this.agent, this.resume, this.prompt});
  final AgentKind? agent;
  final String? resume;
  final String? prompt;
}

/// One non-streaming request to the coder's provider/model, with tools.
/// 0 ok, 1 transport/HTTP error, 2 missing key. Writes no session file.
Future<int> debugPrompt(ToolRegistry registry, String prompt) async {
  final spec = agentSpec(AgentKind.coder);
  final cwd = Directory.current.path;
  final request = ProviderRequest(
    model: spec.model,
    systemPrompt: renderSystemPrompt(registry, spec, cwd, gitBranchOf(cwd), 'none'),
    messages: [
      {
        'role': 'user',
        'content': [TextBlock(prompt).toJson()],
      },
    ],
    tools: registry.toolsJson(spec.toolNames),
    maxTokens: 1024,
  );
  try {
    stderr.writeln(jsonEncode(await spec.provider.callOnce(request)));
    return 0;
  } on MissingKeyError catch (error) {
    stderr.writeln('error: $error');
    return 2;
  } on Exception catch (error) {
    stderr.writeln('error: $error');
    return 1;
  }
}

/// Headless `--prompt`: one user turn. 0 on end_turn, 1 on any other ending.
/// The key check has already passed, so nothing here exits 2.
Future<int> runPrompt(ToolRegistry registry, SessionLog session, AgentKind agent, String prompt) async {
  stderr.writeln('session: ${session.path}');
  session.appendMessage('user', agent, [TextBlock(prompt)]);
  final result = await runTurn(registry, session, agent, emit: stdout.write, cancelToken: CancelToken());
  await stdout.flush();
  return result.stopReason == 'end_turn' ? 0 : 1;
}

void printResumed(List<Map<String, dynamic>> entries) {
  stdout.writeln(dim('[resumed session — ${entries.length} entries]'));
  for (final entry in entries) {
    switch (stringValue(entry['type'])) {
      case 'message':
        final text = [
          for (final block in asList(entry['content']).map(asMap))
            if (block['type'] == 'text') stringValue(block['text']),
        ].join(' ').trim();
        if (text.isEmpty) break;
        final prefix = entry['role'] == 'user' ? bold('> ') : cyan('[${stringValue(entry['agent'])}] ');
        stdout.writeln('$prefix$text');
      case 'tool_use':
        stdout.writeln(dim('  ∘ ${stringValue(entry['name'])}(…)'));
    }
  }
}

/// The plain line REPL: status line, `> ` prompt, a blocking line read, then
/// the streamed turn. SIGINT is only watched while a turn is in flight (it
/// cancels the turn); at the idle prompt the default disposition applies and
/// SIGINT exits. The read is `readLineSync` on purpose: dart:io's async stdin
/// never reports EOF on a FIFO on macOS, and nothing else runs while idle.
Future<int> runInteractive(ToolRegistry registry, SessionLog session, AgentKind startAgent, bool resumed) async {
  if (resumed) printResumed(loadEntries(session.path));
  var agent = startAgent;
  var keysChecked = false;
  while (true) {
    final spec = agentSpec(agent);
    stdout.writeln(statusLine(session.pwd, agentName(agent), spec.model, session.contextUsed, contextWindow));
    stdout.write(bold('> '));
    await stdout.flush();
    final line = stdin.readLineSync(encoding: utf8);
    if (line == null) {
      stdout.writeln();
      return 0;
    }
    final input = line.trim();
    if (input.isEmpty) continue;
    if (input == '/exit') return 0;
    if (input.startsWith('/agent')) {
      final name = input.substring('/agent'.length).trim();
      try {
        agent = parseAgentKind(name);
        stdout.writeln(dim('[switched to ${agentName(agent)}]'));
      } on ArgumentError {
        stdout.writeln(red('unknown agent: $name'));
      }
      continue;
    }
    if (!keysChecked) {
      try {
        checkKeys();
        keysChecked = true;
      } on MissingKeyError catch (error) {
        stderr.writeln('error: $error');
        return 2;
      }
    }
    session.appendMessage('user', agent, [TextBlock(input)]);
    final token = CancelToken();
    final sigint = ProcessSignal.sigint.watch().listen((_) {
      stdout.write('\n');
      token.cancel();
    });
    try {
      await runTurn(registry, session, agent, emit: stdout.write, cancelToken: token);
    } catch (error) {
      stdout.writeln(red('[error] $error'));
    } finally {
      await sigint.cancel();
    }
  }
}

Future<int> run(List<String> args) async {
  final Run options;
  switch (Cli.parse(args)) {
    case Help():
      stdout.write(usageText);
      return 0;
    case UsageError(:final message):
      stderr.writeln('error: $message\n\n$usageText');
      return 2;
    case DebugPrompt(:final text):
      return switch (_validate()) { 0 => await debugPrompt(makeRegistry(), text), final code => code };
    case final Run parsed:
      options = parsed;
  }
  if (_validate() case final code when code != 0) return code;
  final registry = makeRegistry();

  final SessionLog session;
  if (options.resume case final resume?) {
    final id = resume == 'last' ? lastSessionId() : resume;
    final found = id.isEmpty ? null : SessionLog.resume(id);
    if (found == null) {
      stderr.writeln('error: no session to resume${id.isEmpty ? '' : ': $id'}');
      return 2;
    }
    session = found;
    if (Directory(session.pwd).existsSync()) Directory.current = session.pwd;
  } else {
    final agent = options.agent ?? AgentKind.coder;
    session = SessionLog.create(Directory.current.path, agent, agentSpec(agent).model);
  }
  final agent = options.agent ?? session.lastAgent;

  if (options.prompt case final prompt?) {
    // Key check before the session file exists or gets another line.
    try {
      checkKeys();
    } on MissingKeyError catch (error) {
      stderr.writeln('error: $error');
      return 2;
    }
    return runPrompt(registry, session, agent, prompt);
  }
  return runInteractive(registry, session, agent, options.resume != null);
}

/// Unknown provider values are startup errors (exit 2).
int _validate() {
  try {
    validateAgentConfig();
    return 0;
  } on ConfigError catch (error) {
    stderr.writeln('error: $error');
    return 2;
  }
}

Future<void> main(List<String> args) async {
  final code = await run(args);
  await stdout.flush();
  exit(code);
}
