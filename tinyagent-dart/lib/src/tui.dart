import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'core.dart';

const footerHeight = 4;

const _escSave = '\x1b7';
const _escRestore = '\x1b8';
const _escClearLine = '\x1b[2K';
const _escHideCursor = '\x1b[?25l';
const _escShowCursor = '\x1b[?25h';
const _escResetScrollRegion = '\x1b[r';

String escGoto(int row, int col) => '\x1b[${row};${col}H';
String escScrollRegion(int top, int bottom) => '\x1b[${top};${bottom}r';
final bool _color = stdout.hasTerminal && stdout.supportsAnsiEscapes;
String _sgr(String code, String value) => _color ? '\x1b[${code}m$value\x1b[0m' : value;
String dim(String value) => _sgr('2', value);
String bold(String value) => _sgr('1', value);
String cyan(String value) => _sgr('36', value);
String green(String value) => _sgr('32', value);
String yellow(String value) => _sgr('33', value);
String red(String value) => _sgr('31', value);

enum TerminalEventKind { char, backspace, enter, exit, esc, resize }

class TerminalEvent {
  const TerminalEvent._(this.kind, [this.char = '']);

  final TerminalEventKind kind;
  final String char;

  const TerminalEvent.character(String value)
      : this._(TerminalEventKind.char, value);
  const TerminalEvent.backspace() : this._(TerminalEventKind.backspace);
  const TerminalEvent.enter() : this._(TerminalEventKind.enter);
  const TerminalEvent.exit() : this._(TerminalEventKind.exit);
  const TerminalEvent.esc() : this._(TerminalEventKind.esc);
  const TerminalEvent.resize() : this._(TerminalEventKind.resize);
}

class FooterState {
  FooterState({
    required this.cwd,
    required this.agent,
    required this.model,
    this.buffer = '',
    this.rows = 0,
    this.cols = 0,
    this.ctxUsed = 0,
    this.ctxBudget = 0,
    this.activity = 'idle',
  });

  String buffer;
  int rows;
  int cols;
  String cwd;
  String agent;
  String model;
  int ctxUsed;
  int ctxBudget;
  String activity;
}

class TinyTerminal {
  TinyTerminal(this.footer);

  final FooterState footer;
  final StreamController<TerminalEvent> _events =
      StreamController<TerminalEvent>.broadcast(sync: true);
  StreamSubscription<List<int>>? _stdinSub;
  StreamSubscription<ProcessSignal>? _winchSub;
  bool _rawMode = false;

  Stream<TerminalEvent> get events => _events.stream;

  void refreshSize() {
    footer.rows = stdout.hasTerminal ? stdout.terminalLines : 24;
    footer.cols = stdout.hasTerminal ? stdout.terminalColumns : 80;
  }

  void enterRawMode() {
    if (_rawMode) {
      return;
    }
    refreshSize();
    stdin.echoMode = false;
    stdin.lineMode = false;
    _rawMode = true;
    _stdinSub = stdin.listen(_onBytes);
    _winchSub = ProcessSignal.sigwinch.watch().listen((_) {
      refreshSize();
      _events.add(const TerminalEvent.resize());
    });
  }

  void restoreMode() {
    if (!_rawMode) {
      return;
    }
    try {
      stdin.lineMode = true;
      stdin.echoMode = true;
    } catch (_) {
      // Ignore restore errors on shutdown.
    }
    _rawMode = false;
  }

  Future<void> close() async {
    await _stdinSub?.cancel();
    await _winchSub?.cancel();
    await _events.close();
  }

  void _onBytes(List<int> bytes) {
    var index = 0;
    while (index < bytes.length) {
      final byte = bytes[index];
      if (byte == 27) {
        if (index + 1 < bytes.length &&
            (bytes[index + 1] == 91 || bytes[index + 1] == 79)) {
          index += 2;
          while (index < bytes.length && !_isEscapeFinalByte(bytes[index])) {
            index += 1;
          }
          index += 1;
          continue;
        }
        _events.add(const TerminalEvent.esc());
        index += 1;
        continue;
      }
      switch (byte) {
        case 3:
        case 4:
          _events.add(const TerminalEvent.exit());
        case 10:
        case 13:
          _events.add(const TerminalEvent.enter());
        case 8:
        case 127:
          _events.add(const TerminalEvent.backspace());
        default:
          if (byte >= 32 && byte <= 126) {
            _events.add(TerminalEvent.character(String.fromCharCode(byte)));
          }
      }
      index += 1;
    }
  }

  bool _isEscapeFinalByte(int byte) =>
      (byte >= 64 && byte <= 126) || byte == 126;

  void setup() {
    refreshSize();
    stdout.write(escScrollRegion(1, max(1, footer.rows - footerHeight)));
    stdout.write(escGoto(max(1, footer.rows - footerHeight), 1));
  }

  void teardown() {
    stdout.write('$_escResetScrollRegion${escGoto(max(1, footer.rows), 1)}$_escShowCursor\n');
  }

  void renderFooter() {
    if (footer.rows <= 0) {
      refreshSize();
    }
    final top = max(1, footer.rows - footerHeight + 1);
    final ctx = footer.ctxBudget > 0
        ? '${footer.ctxUsed}/${footer.ctxBudget}'
        : '${footer.ctxUsed}';
    final status =
        '${homeShorten(footer.cwd)} · ${bold(footer.agent)} · ${dim(footer.model)} · $ctx · ${footer.activity}';
    final input = '${bold('> ')}${footer.buffer}\x1b[7m \x1b[0m';
    final hints = dim('Enter submit · Esc cancel · Ctrl-D exit · Ctrl-C exit');
    final sep = dim(List<String>.filled(max(1, footer.cols), '-').join());
    final buffer = StringBuffer()
      ..write(_escSave)
      ..write(_escHideCursor)
      ..write(escGoto(top, 1))
      ..write(_escClearLine)
      ..write(status)
      ..write(escGoto(top + 1, 1))
      ..write(_escClearLine)
      ..write(input)
      ..write(escGoto(top + 2, 1))
      ..write(_escClearLine)
      ..write(hints)
      ..write(escGoto(top + 3, 1))
      ..write(_escClearLine)
      ..write(sep)
      ..write(_escShowCursor)
      ..write(_escRestore);
    stdout.write(buffer.toString());
  }

  void writeInline(String text) {
    final row = max(1, footer.rows - footerHeight);
    final suffix = text.endsWith('\n') ? '' : '\n';
    stdout.write('$_escSave${escGoto(row, 1)}$text$suffix$_escRestore');
    renderFooter();
  }

  void writeInlineNoNewline(String text) {
    if (footer.rows <= 0) {
      stdout.write(text);
      return;
    }
    final row = max(1, footer.rows - footerHeight);
    stdout.write('$_escSave${escGoto(row, 1)}$text$_escRestore');
  }
}
