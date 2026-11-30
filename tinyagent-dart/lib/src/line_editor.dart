import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'term.dart';

/// The prompt line editor of SPECIFICATION.md → Prompt line editor: bytes
/// from a raw-mode terminal are decoded into [KeyAction]s, which edit a
/// buffer of codepoints that is redrawn on its one row after every key.

/// What a key (or a bracketed paste) does to the line.
sealed class KeyAction {
  const KeyAction();
}

final class Insert extends KeyAction {
  const Insert(this.text);
  final String text;
}

final class Backspace extends KeyAction {
  const Backspace();
}

final class DeleteForward extends KeyAction {
  const DeleteForward();
}

/// Ctrl-D: exit on an empty line, delete at the cursor otherwise.
final class DeleteOrExit extends KeyAction {
  const DeleteOrExit();
}

final class CursorLeft extends KeyAction {
  const CursorLeft();
}

final class CursorRight extends KeyAction {
  const CursorRight();
}

final class WordLeft extends KeyAction {
  const WordLeft();
}

final class WordRight extends KeyAction {
  const WordRight();
}

final class LineStart extends KeyAction {
  const LineStart();
}

final class LineEnd extends KeyAction {
  const LineEnd();
}

final class KillToStart extends KeyAction {
  const KillToStart();
}

final class KillToEnd extends KeyAction {
  const KillToEnd();
}

final class KillWordBack extends KeyAction {
  const KillWordBack();
}

final class HistoryPrev extends KeyAction {
  const HistoryPrev();
}

final class HistoryNext extends KeyAction {
  const HistoryNext();
}

final class ClearScreen extends KeyAction {
  const ClearScreen();
}

final class Interrupt extends KeyAction {
  const Interrupt();
}

final class Submit extends KeyAction {
  const Submit();
}

/// Bytes → [KeyAction]s. Partial UTF-8 and partial escape sequences wait for
/// more bytes; a lone `ESC` (or an escape that never completes) is dropped
/// after 50 ms. Anything unrecognised is consumed whole and ignored.
final class KeyDecoder {
  KeyDecoder(this._emit);

  final void Function(KeyAction action) _emit;
  final List<int> _pending = [];
  bool _inPaste = false;
  Timer? _escTimer;

  static const _escWait = Duration(milliseconds: 50);
  static const _pasteEnd = [0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]; // ESC[201~

  void feed(List<int> bytes) {
    _escTimer?.cancel();
    _escTimer = null;
    _pending.addAll(bytes);
    _drain();
  }

  void _drain() {
    var i = 0;
    while (i < _pending.length) {
      final used = _inPaste ? _pasteStep(i) : _step(i);
      if (used == 0) break;
      i += used;
    }
    _pending.removeRange(0, i);
    if (!_inPaste && _pending.isNotEmpty && _pending.first == 0x1b) {
      _escTimer = Timer(_escWait, () {
        _escTimer = null;
        _pending.clear();
      });
    }
  }

  /// Bytes consumed at [i], or 0 when the sequence there is incomplete.
  int _step(int i) {
    final b = _pending[i];
    if (b == 0x1b) return _escape(i);
    if (b < 0x20 || b == 0x7f) {
      if (_control(b) case final action?) _emit(action);
      return 1;
    }
    if (b < 0x80) {
      _emit(Insert(String.fromCharCode(b)));
      return 1;
    }
    final (length, codepoint) = _utf8At(i);
    if (length > 0 && codepoint != null) _emit(Insert(String.fromCharCode(codepoint)));
    return length;
  }

  static KeyAction? _control(int b) => switch (b) {
        0x7f || 0x08 => const Backspace(),
        0x04 => const DeleteOrExit(),
        0x02 => const CursorLeft(),
        0x06 => const CursorRight(),
        0x01 => const LineStart(),
        0x05 => const LineEnd(),
        0x15 => const KillToStart(),
        0x0b => const KillToEnd(),
        0x17 => const KillWordBack(),
        0x10 => const HistoryPrev(),
        0x0e => const HistoryNext(),
        0x0c => const ClearScreen(),
        0x03 => const Interrupt(),
        0x0d || 0x0a => const Submit(),
        _ => null, // Tab and every other control byte
      };

  /// One UTF-8 sequence at [i]: (bytes consumed, codepoint or null when
  /// invalid); (0, null) while it is still incomplete.
  (int, int?) _utf8At(int i) {
    final lead = _pending[i];
    final (length, initial) = switch (lead) {
      >= 0xc2 && <= 0xdf => (2, lead & 0x1f),
      >= 0xe0 && <= 0xef => (3, lead & 0x0f),
      >= 0xf0 && <= 0xf4 => (4, lead & 0x07),
      _ => (1, -1),
    };
    if (initial < 0) return (1, null);
    var codepoint = initial;
    for (var k = 1; k < length; k++) {
      if (i + k >= _pending.length) return (0, null);
      final next = _pending[i + k];
      if (next & 0xc0 != 0x80) return (k, null);
      codepoint = (codepoint << 6) | (next & 0x3f);
    }
    return (length, codepoint);
  }

  int _escape(int i) {
    if (i + 1 >= _pending.length) return 0;
    final next = _pending[i + 1];
    switch (next) {
      case 0x5b: // CSI: parameters, intermediates, one final byte
        var j = i + 2;
        while (j < _pending.length && _pending[j] >= 0x30 && _pending[j] <= 0x3f) {
          j++;
        }
        while (j < _pending.length && _pending[j] >= 0x20 && _pending[j] <= 0x2f) {
          j++;
        }
        if (j >= _pending.length) return 0;
        final last = _pending[j];
        if (last < 0x40 || last > 0x7e) return j - i; // malformed: drop what came before
        _csi(String.fromCharCodes(_pending, i + 2, j), String.fromCharCode(last));
        return j - i + 1;
      case 0x4f: // SS3
        if (i + 2 >= _pending.length) return 0;
        if (_cursorKey(String.fromCharCode(_pending[i + 2])) case final action?) _emit(action);
        return 3;
      case 0x1b:
        return 1; // the first of two ESCs is a lone one
      case 0x62:
        _emit(const WordLeft());
        return 2;
      case 0x66:
        _emit(const WordRight());
        return 2;
      case < 0x80:
        return 2;
      default:
        final (length, _) = _utf8At(i + 1);
        return length == 0 ? 0 : 1 + length;
    }
  }

  static KeyAction? _cursorKey(String last) => switch (last) {
        'A' => const HistoryPrev(),
        'B' => const HistoryNext(),
        'C' => const CursorRight(),
        'D' => const CursorLeft(),
        'H' => const LineStart(),
        'F' => const LineEnd(),
        _ => null,
      };

  void _csi(String params, String last) {
    final action = switch ((params, last)) {
      ('', _) => _cursorKey(last),
      ('1;5', 'D') => const WordLeft(),
      ('1;5', 'C') => const WordRight(),
      ('3', '~') => const DeleteForward(),
      ('1' || '7', '~') => const LineStart(),
      ('4' || '8', '~') => const LineEnd(),
      _ => null,
    };
    if (params == '200' && last == '~') _inPaste = true;
    if (action != null) _emit(action);
  }

  /// Inside a bracketed paste: wait for `ESC[201~`, then insert the text
  /// with CR, LF and Tab as one space each and other controls dropped.
  int _pasteStep(int i) {
    for (var k = i; k + _pasteEnd.length <= _pending.length; k++) {
      var match = true;
      for (var m = 0; m < _pasteEnd.length && match; m++) {
        match = _pending[k + m] == _pasteEnd[m];
      }
      if (!match) continue;
      final text = utf8.decode(_pending.sublist(i, k), allowMalformed: true);
      final cleaned = [
        for (final rune in text.runes)
          if (rune == 0x0d || rune == 0x0a || rune == 0x09)
            0x20
          else if (rune >= 0x20 && rune != 0x7f)
            rune,
      ];
      _inPaste = false;
      if (cleaned.isNotEmpty) _emit(Insert(String.fromCharCodes(cleaned)));
      return k - i + _pasteEnd.length;
    }
    return 0;
  }
}

/// Display width of one codepoint (SPECIFICATION.md → Display width).
int codepointWidth(int c) {
  if ((c >= 0x0300 && c <= 0x036f) || (c >= 0x200b && c <= 0x200f) || (c >= 0xfe00 && c <= 0xfe0f)) {
    return 0;
  }
  const wide = [
    (0x1100, 0x115f), (0x2e80, 0x303e), (0x3041, 0x33ff), (0x3400, 0x4dbf), //
    (0x4e00, 0x9fff), (0xa000, 0xa4cf), (0xac00, 0xd7a3), (0xf900, 0xfaff),
    (0xfe30, 0xfe4f), (0xff00, 0xff60), (0xffe0, 0xffe6), (0x1f300, 0x1f64f),
    (0x1f900, 0x1f9ff), (0x20000, 0x3fffd),
  ];
  for (final (lo, hi) in wide) {
    if (c >= lo && c <= hi) return 2;
  }
  return 1;
}

/// How one edit session ended.
sealed class EditOutcome {
  const EditOutcome();
}

final class Submitted extends EditOutcome {
  const Submitted(this.line);
  final String line;
}

/// Ctrl-D on an empty line, or the terminal closed.
final class EndOfInput extends EditOutcome {
  const EndOfInput();
}

/// Keys from stdin, queued. stdin is listened to once for the whole REPL;
/// bytes typed while a turn runs (cooked mode) wait here for the next prompt.
final class KeyReader {
  KeyReader() {
    _decoder = KeyDecoder(_push);
    _subscription = stdin.listen(_decoder.feed, onDone: () {
      _closed = true;
      _wake();
    });
  }

  late final KeyDecoder _decoder;
  late final StreamSubscription<List<int>> _subscription;
  final Queue<KeyAction> _queue = Queue();
  Completer<void>? _waiter;
  bool _closed = false;

  void _push(KeyAction action) {
    _queue.add(action);
    _wake();
  }

  void _wake() {
    final waiter = _waiter;
    _waiter = null;
    waiter?.complete();
  }

  /// A key from elsewhere (SIGINT delivered while editing acts as Ctrl-C).
  void inject(KeyAction action) => _push(action);

  /// The next key, or null once stdin has closed.
  Future<KeyAction?> next() async {
    while (_queue.isEmpty) {
      if (_closed) return null;
      await (_waiter ??= Completer<void>()).future;
    }
    return _queue.removeFirst();
  }

  Future<void> cancel() => _subscription.cancel();
}

/// One prompt row: the `> ` prompt, a horizontally scrolled view of the
/// buffer, and session history.
final class LineEditor {
  LineEditor(this._keys, {required this.status});

  final KeyReader _keys;

  /// The status line, reprinted by Ctrl-L.
  final String Function() status;

  static const _prompt = '> ';
  static const _promptWidth = 2;

  final List<String> _history = [];
  List<int> _buffer = [];
  int _pos = 0;
  int _historyIndex = 0;
  List<int> _draft = [];

  /// Edits one line in raw mode. The terminal stays raw afterwards; the
  /// caller restores it (via [TerminalMode.restore]) before a turn or exit.
  Future<EditOutcome> readLine() async {
    TerminalMode.enterRaw();
    _reset();
    _render();
    while (true) {
      final action = await _keys.next();
      if (action == null) {
        _write('\r\n');
        return const EndOfInput();
      }
      switch (action) {
        case Submit():
          final line = String.fromCharCodes(_buffer);
          _redrawFull('\r\n');
          if (line.trim().isNotEmpty && (_history.isEmpty || _history.last != line)) _history.add(line);
          return Submitted(line);
        case DeleteOrExit() when _buffer.isEmpty:
          _write('\r\n');
          return const EndOfInput();
        case DeleteOrExit() || DeleteForward():
          if (_pos < _buffer.length) _buffer.removeAt(_pos);
        case Interrupt():
          _redrawFull('^C\r\n');
          _reset();
        case ClearScreen():
          _write('\x1b[H\x1b[2J${status()}\r\n');
        case Insert(:final text):
          final runes = text.runes.toList();
          _buffer.insertAll(_pos, runes);
          _pos += runes.length;
        case Backspace():
          if (_pos > 0) _buffer.removeAt(--_pos);
        case CursorLeft():
          if (_pos > 0) _pos--;
        case CursorRight():
          if (_pos < _buffer.length) _pos++;
        case WordLeft():
          _pos = _wordStartBefore(_pos);
        case WordRight():
          while (_pos < _buffer.length && _isSpace(_pos)) {
            _pos++;
          }
          while (_pos < _buffer.length && !_isSpace(_pos)) {
            _pos++;
          }
        case LineStart():
          _pos = 0;
        case LineEnd():
          _pos = _buffer.length;
        case KillToStart():
          _buffer.removeRange(0, _pos);
          _pos = 0;
        case KillToEnd():
          _buffer.removeRange(_pos, _buffer.length);
        case KillWordBack():
          final start = _wordStartBefore(_pos);
          _buffer.removeRange(start, _pos);
          _pos = start;
        case HistoryPrev():
          if (_historyIndex > 0) {
            if (_historyIndex == _history.length) _draft = List.of(_buffer);
            _recall(_historyIndex - 1);
          }
        case HistoryNext():
          if (_historyIndex < _history.length) _recall(_historyIndex + 1);
      }
      _render();
    }
  }

  void _reset() {
    _buffer = [];
    _pos = 0;
    _historyIndex = _history.length;
    _draft = [];
  }

  /// Recalled entries are copies; the history itself never changes.
  void _recall(int index) {
    _historyIndex = index;
    _buffer = index == _history.length ? List.of(_draft) : _history[index].runes.toList();
    _pos = _buffer.length;
  }

  bool _isSpace(int index) => _buffer[index] == 0x20;

  /// Back over spaces, then over non-spaces.
  int _wordStartBefore(int from) {
    var i = from;
    while (i > 0 && _isSpace(i - 1)) {
      i--;
    }
    while (i > 0 && !_isSpace(i - 1)) {
      i--;
    }
    return i;
  }

  int _width(int from, int to) {
    var total = 0;
    for (var i = from; i < to; i++) {
      total += codepointWidth(_buffer[i]);
    }
    return total;
  }

  void _write(String text) {
    stdout.write(text);
    console.markLineStart();
  }

  /// The whole buffer without scrolling (it may wrap), then [tail].
  void _redrawFull(String tail) =>
      _write('\r${Style.prompt(_prompt)}${String.fromCharCodes(_buffer)}\x1b[0K$tail');

  /// SPECIFICATION.md → Horizontal scroll.
  void _render() {
    final cols = terminalColumns();
    var start = 0;
    while (start < _pos && _promptWidth + _width(start, _pos) >= cols) {
      start++;
    }
    var end = _buffer.length;
    while (end > start && _promptWidth + _width(start, end) > cols) {
      end--;
    }
    final column = _promptWidth + _width(start, _pos);
    final slice = String.fromCharCodes(_buffer.sublist(start, end));
    stdout.write('\r${Style.prompt(_prompt)}$slice\x1b[0K\r\x1b[${column}C');
  }
}
