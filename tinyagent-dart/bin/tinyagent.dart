import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:tinyagent_dart/src/agents.dart';
import 'package:tinyagent_dart/src/core.dart';
import 'package:tinyagent_dart/src/loop.dart';
import 'package:tinyagent_dart/src/providers.dart';
import 'package:tinyagent_dart/src/session.dart';
import 'package:tinyagent_dart/src/term.dart';
import 'package:tinyagent_dart/src/tools.dart';
import 'package:tinyagent_dart/src/transcript.dart';

const usageText = '''
tinyagent — minimal AI coding agent (Dart)

  tinyagent-dart                         Start a new coder session in \$PWD.
  tinyagent-dart --agent <kind>          Start in a specific agent (coder|planner|explorer).
  tinyagent-dart --resume <id|last>      Resume a session with its own agent (last = most recent).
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

/// Headless `--prompt`: one user turn. 0 on end_turn, 1 on any other ending
/// (SIGINT included: it cancels the turn and kills the tool's group).
/// The key check has already passed, so nothing here exits 2.
Future<int> runPrompt(ToolRegistry registry, SessionLog session, String prompt) async {
  stderr.writeln('session: ${session.path}');
  session.appendMessage('user', session.agent, [TextBlock(prompt)]);
  final token = CancelToken();
  final sigint = ProcessSignal.sigint.watch().listen((_) => token.cancel());
  try {
    final result = await runTurn(registry, session, session.agent, emit: stdout.write, cancelToken: token);
    return result.stopReason == 'end_turn' ? 0 : 1;
  } finally {
    await sigint.cancel();
    await stdout.flush();
  }
}

/// Replays a resumed session's log in the live transcript format.
void printResumed(List<Map<String, dynamic>> entries) {
  final toolNames = <String, String>{};
  for (final entry in entries) {
    switch (entry) {
      case {'type': 'message', 'role': final role, 'content': final List<dynamic> content}:
        final text = [
          for (final block in content.map(asMap))
            if (block['type'] == 'text') stringValue(block['text']),
        ].join(' ').trim();
        if (text.isEmpty) break;
        final prefix = role == 'user' ? bold('> ') : cyan('[${stringValue(entry['agent'])}] ');
        stdout.writeln('$prefix$text');
      case {'type': 'tool_use', 'name': final String name} when name != 'delegate':
        toolNames[stringValue(entry['call_id'])] = name;
        stdout.writeln(toolCallLine(name, asMap(entry['input'])));
      case {'type': 'tool_result', 'call_id': final String callId}:
        if (toolNames[callId] case final name?) {
          final result = ToolResult(content: stringValue(entry['content']), isError: boolValue(entry['is_error']));
          stdout.writeln(toolResultLine(name, result));
        }
      case {'type': 'delegate_start', 'to': final to, 'brief': final brief}:
        stdout.writeln(toolCallLine('delegate', {'agent': to, 'brief': brief}));
      case {'type': 'delegate_end', 'summary': final String summary}:
        stdout.writeln('  ${dim('∘')} delegate → ${summary.length} chars');
    }
  }
}

const helpText = '''
/help   list these commands
/exit   exit (same as Ctrl-D)
/quit   exit (same as Ctrl-D)''';

/// Blocking line reads on a helper isolate. The read is `readLineSync` on
/// purpose (dart:io's async stdin never reports EOF on a FIFO on macOS); it
/// runs off the main isolate so the main one stays free to handle SIGINT at
/// the idle prompt. One line is read per request, so nothing is read ahead.
final class LineReader {
  LineReader._(this._requests, this._replies);

  final SendPort _requests;
  final StreamIterator<Object?> _replies;

  static Future<LineReader> start() async {
    final port = ReceivePort();
    await Isolate.spawn(_serve, port.sendPort);
    final replies = StreamIterator<Object?>(port);
    await replies.moveNext();
    return LineReader._(replies.current! as SendPort, replies);
  }

  static void _serve(SendPort replies) {
    final requests = ReceivePort();
    replies.send(requests.sendPort);
    requests.listen((_) => replies.send(stdin.readLineSync(encoding: utf8)));
  }

  /// The next line, or null at EOF.
  Future<String?> readLine() async {
    _requests.send(null);
    await _replies.moveNext();
    return _replies.current as String?;
  }
}

/// The plain line REPL: status line, `> ` prompt, a blocking line read, then
/// the streamed turn. SIGINT cancels the turn in flight, and at the idle
/// prompt exits 0 like Ctrl-D.
Future<int> runInteractive(ToolRegistry registry, SessionLog session, bool resumed) async {
  final agent = session.agent;
  final spec = agentSpec(agent);
  String status() => statusLine(session.pwd, agentName(agent), spec.model, session.contextUsed, contextWindow);
  stdout.writeln(status());
  if (resumed) printResumed(loadEntries(session.path));
  final reader = await LineReader.start();

  CancelToken? inFlight;
  final sigint = ProcessSignal.sigint.watch().listen((_) async {
    if (inFlight case final token?) {
      token.cancel();
    } else {
      stdout.writeln();
      await stdout.flush();
      exit(0);
    }
  });
  var keysChecked = false;
  var printStatus = false;
  try {
    while (true) {
      if (printStatus) stdout.writeln(status());
      printStatus = true;
      stdout.write(bold('> '));
      await stdout.flush();
      final line = await reader.readLine();
      if (line == null) {
        stdout.writeln();
        return 0;
      }
      final input = line.trim();
      if (input.isEmpty) {
        printStatus = false;
        continue;
      }
      if (input.startsWith('/')) {
        switch (input) {
          case '/exit' || '/quit':
            return 0;
          case '/help':
            stdout.writeln(helpText);
          default:
            stdout.writeln('unknown command: $input  (try /help)');
        }
        printStatus = false;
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
      final token = inFlight = CancelToken();
      try {
        await runTurn(registry, session, agent, emit: stdout.write, cancelToken: token);
      } on Exception catch (error) {
        stdout.writeln(red('error: $error'));
      } finally {
        inFlight = null;
      }
    }
  } finally {
    await sigint.cancel();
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
    // One agent per session: --agent may only repeat the session's own.
    if (options.agent case final agent? when agent != session.agent) {
      stderr.writeln('error: session ${session.id} runs ${agentName(session.agent)}; '
          '--agent ${agentName(agent)} cannot switch it');
      return 2;
    }
    if (session.missingCwd case final missing?) {
      stderr.writeln('warning: session directory $missing no longer exists; staying in ${session.pwd}');
    }
    Directory.current = session.pwd;
  } else {
    final agent = options.agent ?? AgentKind.coder;
    session = SessionLog.create(Directory.current.path, agent, agentSpec(agent).model);
  }

  if (options.prompt case final prompt?) {
    // Key check before the session file exists or gets another line.
    try {
      checkKeys();
    } on MissingKeyError catch (error) {
      stderr.writeln('error: $error');
      return 2;
    }
    return runPrompt(registry, session, prompt);
  }
  return runInteractive(registry, session, options.resume != null);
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
