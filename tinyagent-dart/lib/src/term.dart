import 'dart:io';

import 'core.dart';

/// Color only when stdout is a terminal and `NO_COLOR` is unset or empty.
/// `stdioType` is isatty; `stdout.hasTerminal` also wants a window size and
/// says false on a fresh pty.
final bool _color = stdioType(stdout) == StdioType.terminal &&
    stdout.supportsAnsiEscapes &&
    (Platform.environment['NO_COLOR'] ?? '').isEmpty;

String _sgr(String code, String value) => _color ? '\x1b[${code}m$value\x1b[0m' : value;
String dim(String value) => _sgr('2', value);
String bold(String value) => _sgr('1', value);
String cyan(String value) => _sgr('36', value);
String green(String value) => _sgr('32', value);
String yellow(String value) => _sgr('33', value);
String red(String value) => _sgr('31', value);

String _compact(int tokens) => switch (tokens) {
      >= 1000000 => '${_trim(tokens / 1000000)}M',
      >= 1000 => '${_trim(tokens / 1000)}k',
      _ => '$tokens',
    };

String _trim(double value) {
  final fixed = value.toStringAsFixed(1);
  return fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed;
}

/// `~/code/foo · coder · <model> · 12.3k/1M` — a plain printed line.
String statusLine(String cwd, String agent, String model, int used, int budget) =>
    dim('${homeShorten(cwd)} · $agent · $model · ${_compact(used)}/${_compact(budget)}');
