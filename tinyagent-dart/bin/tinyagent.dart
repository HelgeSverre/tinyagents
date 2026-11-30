import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:tinyagent_dart/src/agents.dart';
import 'package:tinyagent_dart/src/line_editor.dart';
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
    final result = await runTurn(registry, session, session.agent, cancelToken: token);
    return result.stopReason == 'end_turn' ? 0 : 1;
  } finally {
    await sigint.cancel();
    await console.flush();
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
        final prefix = role == 'user' ? Style.prompt('> ') : agentPrefix(stringValue(entry['agent']));
        console.line('$prefix$text');
      case {'type': 'tool_use', 'name': final String name} when name != 'delegate':
        toolNames[stringValue(entry['call_id'])] = name;
        console.line(toolCallLine(name, asMap(entry['input'])));
      case {'type': 'tool_result', 'call_id': final String callId}:
        if (toolNames[callId] case final name?) {
          final result = ToolResult(content: stringValue(entry['content']), isError: boolValue(entry['is_error']));
          console.line(toolResultLine(name, result));
        }
      case {'type': 'delegate_start', 'to': final to, 'brief': final brief}:
        console.line(toolCallLine('delegate', {'agent': to, 'brief': brief}));
      case {'type': 'delegate_end', 'summary': final String summary}:
        console.line(delegateLine('delegate → ${summary.runes.length} chars'));
    }
  }
}

/// Where submitted lines come from: the raw-mode line editor when stdin and
/// stdout are both terminals, plain blocking line reads otherwise.
sealed class PromptInput {
  /// The next submitted line, or null to exit 0 (Ctrl-D, EOF).
  Future<String?> readLine();

  /// Cooked mode for a turn: the saved settings with ECHOCTL cleared.
  void beforeTurn();

  /// Hands the terminal back in its saved mode exactly, on every exit path.
  void suspend();

  /// A SIGINT arrived while no turn was running.
  void onIdleInterrupt();
}

/// The prompt line editor (SPECIFICATION.md → Prompt line editor).
final class EditorInput extends PromptInput {
  EditorInput(String Function() status) : this._(KeyReader(), status);
  EditorInput._(this._keys, String Function() status) : _editor = LineEditor(_keys, status: status);

  final KeyReader _keys;
  final LineEditor _editor;

  @override
  Future<String?> readLine() async => switch (await _editor.readLine()) {
        Submitted(:final line) => line,
        EndOfInput() => null,
      };

  @override
  void beforeTurn() => TerminalMode.cooked();

  @override
  void suspend() => TerminalMode.restore();

  /// ISIG is off while editing, so this is a `kill -INT` from outside: it
  /// acts as the Ctrl-C key.
  @override
  void onIdleInterrupt() => _keys.inject(const Interrupt());
}

/// Blocking line reads on a helper isolate. The read is `readLineSync` on
/// purpose (dart:io's async stdin never reports EOF on a FIFO on macOS); it
/// runs off the main isolate so the main one stays free to handle SIGINT at
/// the idle prompt. One line is read per request, so nothing is read ahead.
final class PlainInput extends PromptInput {
  PlainInput._(this._requests, this._replies);

  final SendPort _requests;
  final StreamIterator<Object?> _replies;

  static Future<PlainInput> start() async {
    final port = ReceivePort();
    await Isolate.spawn(_serve, port.sendPort);
    final replies = StreamIterator<Object?>(port);
    await replies.moveNext();
    return PlainInput._(replies.current! as SendPort, replies);
  }

  static void _serve(SendPort replies) {
    final requests = ReceivePort();
    replies.send(requests.sendPort);
    requests.listen((_) => replies.send(stdin.readLineSync(encoding: utf8)));
  }

  @override
  Future<String?> readLine() async {
    console.write(Style.prompt('> '));
    await console.flush();
    _requests.send(null);
    await _replies.moveNext();
    final line = _replies.current as String?;
    if (line == null) {
      console.write('\n');
    } else if (stdioType(stdin) == StdioType.terminal) {
      console.markLineStart(); // the terminal echoed the line and its newline
    }
    return line;
  }

  @override
  void beforeTurn() {}

  @override
  void suspend() {}

  /// Without a TTY, SIGINT at the idle read exits 0.
  @override
  void onIdleInterrupt() {
    console.freshLine();
    console.flush().then((_) => exit(0));
  }
}

bool get _interactiveTerminal =>
    stdioType(stdin) == StdioType.terminal && stdioType(stdout) == StdioType.terminal;

/// The REPL: status line, prompt, then each submitted line is a command or a
/// turn. SIGINT cancels the turn in flight; a status line follows every turn.
Future<int> runInteractive(ToolRegistry registry, SessionLog session, bool resumed) async {
  final agent = session.agent;
  final spec = agentSpec(agent);
  String status() => statusLine(session.pwd, agentName(agent), spec.model, session.contextUsed, contextWindow);
  console.line(status());
  if (resumed) printResumed(loadEntries(session.path));
  final PromptInput input = _interactiveTerminal ? EditorInput(status) : await PlainInput.start();

  CancelToken? inFlight;
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    if (inFlight case final token?) {
      token.cancel();
    } else {
      input.onIdleInterrupt();
    }
  });
  var keysChecked = false;
  try {
    while (true) {
      final line = await input.readLine();
      if (line == null) return 0;
      final text = line.trim();
      if (text.isEmpty) continue;
      if (text.startsWith('/')) {
        switch (text) {
          case '/exit' || '/quit':
            return 0;
          case '/help':
            console.write('/help\n/exit\n/quit\n');
          default:
            console.line('unknown command: $text  (try /help)');
        }
        continue;
      }
      input.beforeTurn();
      if (!keysChecked) {
        try {
          checkKeys();
          keysChecked = true;
        } on MissingKeyError catch (error) {
          stderr.writeln('error: $error');
          return 2;
        }
      }
      session.appendMessage('user', agent, [TextBlock(text)]);
      final token = inFlight = CancelToken();
      try {
        await runTurn(registry, session, agent, cancelToken: token);
      } on Exception catch (error) {
        console.line(Style.error('error: $error'));
      } finally {
        inFlight = null;
      }
      console.line(status());
    }
  } finally {
    input.suspend();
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

/// SIGTERM and SIGHUP end the process with the terminal restored (raw mode
/// and bracketed paste off), exit status 128 + signal number.
void _restoreOnSignals() {
  for (final (signal, code) in [(ProcessSignal.sigterm, 143), (ProcessSignal.sighup, 129)]) {
    signal.watch().listen((_) async {
      TerminalMode.restore();
      await console.flush();
      exit(code);
    });
  }
}

Future<void> main(List<String> args) async {
  _restoreOnSignals();
  final code = await runZonedGuarded(
    () async {
      try {
        return await run(args);
      } finally {
        TerminalMode.restore();
      }
    },
    (error, stack) async {
      // A crash must not leave the terminal raw.
      TerminalMode.restore();
      stderr.writeln('fatal: $error\n$stack');
      await console.flush();
      exit(1);
    },
  );
  await console.flush();
  exit(code ?? 1);
}
