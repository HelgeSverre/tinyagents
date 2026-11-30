import 'dart:io';

import 'core.dart';

/// Color only when stdout is a terminal and `NO_COLOR` is unset or empty.
/// `stdioType` is isatty; `stdout.hasTerminal` also wants a window size and
/// says false on a fresh pty.
final bool _color =
    stdioType(stdout) == StdioType.terminal && (Platform.environment['NO_COLOR'] ?? '').isEmpty;

/// The SGR spans of SPECIFICATION.md → Colors. Each span is closed with
/// `ESC[0m` before the line ends.
enum Style {
  status('90'),
  prompt('1'),
  toolCall('33'),
  toolResult('90'),
  error('31'),
  delegate('35'),
  cancelled('33');

  const Style(this.sgr);
  final String sgr;

  String call(String text) => paint(sgr, text);
}

String paint(String sgr, String text) => _color ? '\x1b[${sgr}m$text\x1b[0m' : text;

/// `[coder] ` / `[planner] ` / `[explorer] `: the bracketed word is colored.
String agentPrefix(String agent) {
  final sgr = switch (agent) {
    'coder' => '1;36',
    'planner' => '1;33',
    'explorer' => '1;35',
    _ => '1',
  };
  return '${paint(sgr, '[$agent]')} ';
}

/// `0`, `999`, `1k`, `1.2k`, `12.3k`, `1M`, `1.5M` — one decimal, half up,
/// trailing `.0` dropped. Integer math, so `1150` is `1.2k`, not `1.1k`.
String compactNumber(int n) {
  String scaled(int unit, String suffix) {
    final tenths = (n * 10 + unit ~/ 2) ~/ unit;
    final whole = tenths ~/ 10, frac = tenths % 10;
    return frac == 0 ? '$whole$suffix' : '$whole.$frac$suffix';
  }

  return switch (n) {
    < 1000 => '$n',
    < 1000000 => scaled(1000, 'k'),
    _ => scaled(1000000, 'M'),
  };
}

/// `~/code/foo · coder · <model> · 12.3k/1M`, all of it SGR 90.
String statusLine(String cwd, String agent, String model, int used, int budget) =>
    Style.status('${homeShorten(cwd)} · $agent · $model · ${compactNumber(used)}/${compactNumber(budget)}');

/// The transcript writer. It remembers whether the cursor sits at column 0,
/// so `[cancelled]`, `error: …` and tool lines can always start on a fresh
/// line without printing blank ones.
final class Console {
  Console(this._sink);

  final IOSink _sink;
  bool _atLineStart = true;

  void write(String text) {
    if (text.isEmpty) return;
    _sink.write(text);
    _atLineStart = text.endsWith('\n');
  }

  void freshLine() {
    if (!_atLineStart) write('\n');
  }

  /// [text] as one whole line.
  void line(String text) {
    freshLine();
    write('$text\n');
  }

  /// The editor moved the cursor itself (prompt line + `\r\n`).
  void markLineStart() => _atLineStart = true;

  Future<void> flush() => _sink.flush();
}

final console = Console(stdout);

/// Terminal width via `TIOCGWINSZ` (dart:io asks the OS on every call); 80
/// when unknown.
int terminalColumns() {
  try {
    final cols = stdout.terminalColumns;
    return cols > 0 ? cols : 80;
  } on StdoutException {
    return 80;
  }
}

/// Raw mode for the prompt line editor, through `stty` on the controlling
/// terminal. dart:io's `stdin.lineMode` / `echoMode` only touch ICANON and
/// ECHO; the editor also needs ISIG off (Ctrl-C as a byte), IXON, ICRNL,
/// IEXTEN and BRKINT off. `stty -g` saves the exact settings and hands them
/// back as one restorable argument.
abstract final class TerminalMode {
  /// The settings captured before the first change, kept for the process
  /// lifetime so every exit path can put them back exactly.
  static String? _saved;
  static bool _changed = false;
  static bool _raw = false;

  static bool get isRaw => _raw;

  static List<String> get _device => [Platform.isMacOS ? '-f' : '-F', '/dev/tty'];

  static ProcessResult _stty(List<String> args) => Process.runSync('stty', [..._device, ...args]);

  static void enterRaw() {
    if (_raw) return;
    if (_saved == null) {
      final saved = _stty(['-g']);
      if (saved.exitCode != 0) return;
      _saved = (saved.stdout as String).trim();
    }
    _stty(['-icanon', '-echo', '-isig', '-iexten', '-ixon', '-icrnl', '-brkint', 'opost', 'min', '1', 'time', '0']);
    _raw = _changed = true;
    stdout.write('\x1b[?2004h');
  }

  /// Before a turn: the saved settings with ECHOCTL cleared (cooked, so
  /// SIGINT cancels, but the kernel does not echo `^C`), bracketed paste off.
  static void cooked() {
    final saved = _saved;
    if (!_raw || saved == null) return;
    _raw = false;
    stdout.write('\x1b[?2004l');
    _stty([saved, '-echoctl']);
  }

  /// Back to the saved settings exactly, bracketed paste off. Safe to call
  /// on any exit path, any number of times.
  static void restore() {
    final saved = _saved;
    if (saved == null || !_changed) return;
    if (_raw) stdout.write('\x1b[?2004l');
    _raw = _changed = false;
    _stty([saved]);
  }
}
