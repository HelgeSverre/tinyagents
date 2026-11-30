import 'dart:convert';

import 'core.dart';
import 'term.dart';

/// The transcript lines of SPECIFICATION.md → Transcript format. Pure
/// functions of a tool call and its result, shared by the live loop and the
/// `--resume` replay.

/// One line, newlines as spaces; longer than [max] → first `max - 1` chars
/// + `…`, so the total is [max].
String clip(String text, int max) {
  final line = text.replaceAll(RegExp(r'\r?\n'), ' ');
  return line.length > max ? '${line.substring(0, max - 1)}…' : line;
}

/// The delegate brief: its first 60 chars (newlines as spaces).
String _brief(String text) {
  final line = text.replaceAll(RegExp(r'\r?\n'), ' ');
  return line.length > 60 ? '${line.substring(0, 60)}…' : line;
}

/// `  ⊙ <tool>(<arg summary>)`, or `  ∘ delegate(<agent>, "<brief>")`.
String toolCallLine(String tool, Map<String, dynamic> input) => tool == 'delegate'
    ? '  ${dim('∘')} delegate(${stringValue(input['agent'])}, "${_brief(stringValue(input['brief']))}")'
    : '  ${dim('⊙')} ${yellow(tool)}${dim('(${argSummary(tool, input)})')}';

String argSummary(String tool, Map<String, dynamic> input) => clip(
      switch (tool) {
        'bash' => stringValue(input['command']),
        'read' || 'write' => stringValue(input['path']),
        'grep' => switch (stringValue(input['path'])) {
            '' => stringValue(input['pattern']),
            final path => '${stringValue(input['pattern'])} in $path',
          },
        'read_history' => input['expand_index'] != null
            ? 'expand ${intValue(input['expand_index'])}'
            : '${intValue(input['offset'])}+${intValue(input['limit'], 20)}',
        'task_create' => stringValue(input['title']),
        'task_update' => '${stringValue(input['id'])} ${input['status'] != null ? stringValue(input['status']) : 'text'}',
        _ => '',
      },
      80,
    );

/// `    → <result summary>`.
String toolResultLine(String tool, ToolResult result) {
  final summary = resultSummary(tool, result);
  return '    ${result.isError ? red('→ $summary') : dim('→ $summary')}';
}

/// Derived from the logged content alone, so `--resume` replays it too.
String resultSummary(String tool, ToolResult result) {
  if (result.content == ToolResult.cancelledContent) return 'cancelled';
  final lines = const LineSplitter().convert(result.content);
  // bash ends its content with `exit=N` or `killed after Ns timeout`
  // (bracketed in logs written before 2026-11-30).
  if (tool == 'bash' && lines.isNotEmpty) {
    if (_bashStatus.firstMatch(lines.last) case final match?) {
      return switch (match[1]!) {
        final killed when killed.startsWith('killed') => killed,
        final exit => '$exit · ${lines.length - 1} lines',
      };
    }
  }
  if (result.isError) {
    final first = lines.firstOrNull ?? '';
    return 'error: ${clip(first, 80)}';
  }
  return switch (tool) {
    'read' => '${lines.length} lines',
    'write' => '${_bytesWritten(result.content)} bytes',
    'grep' => switch (lines.where((line) => line.isNotEmpty).length) {
        0 => 'no matches',
        final n => '$n matches',
      },
    'read_history' => '${lines.where((line) => line.startsWith('[') || line.startsWith('{')).length} entries',
    _ when tool.startsWith('task_') => 'ok',
    _ => '${lines.length} lines',
  };
}

final _bashStatus = RegExp(r'^\[?(exit=-?\d+|killed after \d+s timeout)\]?$');

int _bytesWritten(String content) {
  try {
    return intValue(asMap(jsonDecode(content))['bytes_written']);
  } on FormatException {
    return 0;
  }
}

/// Streams `bash` output with four spaces of indent per line, dimmed on a TTY.
/// [finish] ends a dangling partial line so the result line starts clean.
class IndentedOutput {
  IndentedOutput(this._emit);

  final void Function(String) _emit;
  bool _atLineStart = true;

  void write(String chunk) {
    final out = StringBuffer();
    for (final (i, line) in chunk.split('\n').indexed) {
      if (i > 0) {
        out.write('\n');
        _atLineStart = true;
      }
      if (line.isEmpty) continue;
      if (_atLineStart) out.write('    ');
      out.write(dim(line));
      _atLineStart = false;
    }
    _emit(out.toString());
  }

  void finish() {
    if (!_atLineStart) _emit('\n');
    _atLineStart = true;
  }
}
