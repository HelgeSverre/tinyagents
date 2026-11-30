import 'dart:convert';

import 'core.dart';
import 'term.dart';

/// The transcript lines of SPECIFICATION.md → Transcript format. Pure
/// functions of a tool call and its result, shared by the live loop and the
/// `--resume` replay.

/// One line, newlines as spaces; longer than [max] → first `max - 1` chars
/// + `…`, so the total is [max].
String clip(String text, int max) {
  final runes = _oneLine(text).runes;
  return runes.length > max ? '${String.fromCharCodes(runes.take(max - 1))}…' : _oneLine(text);
}

String _oneLine(String text) => text.replaceAll(RegExp(r'\r?\n'), ' ');

/// The delegate brief: its first 60 chars (newlines as spaces).
String _brief(String text) => String.fromCharCodes(_oneLine(text).runes.take(60));

/// `  ⊙ <tool>(<arg summary>)` (yellow from the `⊙`), or the delegate start
/// line `  ∘ delegate(<agent>, "<brief>")` (magenta from the `∘`).
String toolCallLine(String tool, Map<String, dynamic> input) => tool == 'delegate'
    ? delegateLine('delegate(${stringValue(input['agent'])}, "${_brief(stringValue(input['brief']))}")')
    : '  ${Style.toolCall('⊙ $tool(${argSummary(tool, input)})')}';

/// `  ∘ <rest>` in magenta from the `∘`.
String delegateLine(String rest) => '  ${Style.delegate('∘ $rest')}';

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

/// `    → <result summary>`: bright black, red for `→ error: …`.
String toolResultLine(String tool, ToolResult result) {
  final summary = '→ ${resultSummary(tool, result)}';
  return '    ${summary.startsWith('→ error:') ? Style.error(summary) : Style.toolResult(summary)}';
}

/// Derived from the logged content alone, so `--resume` replays it too.
String resultSummary(String tool, ToolResult result) {
  if (result.content == ToolResult.cancelledContent) return 'cancelled';
  final content = result.content;
  final lines = const LineSplitter().convert(content);
  // bash ends its content with `exit=N` or `killed after Ns timeout`
  // (bracketed in logs written before 2026-11-30); the output before it
  // is what gets counted.
  if (tool == 'bash' && lines.isNotEmpty) {
    if (_bashStatus.firstMatch(lines.last) case final match?) {
      return switch (match[1]!) {
        final killed when killed.startsWith('killed') => killed,
        final exit => '$exit · ${countLines(content.substring(0, content.lastIndexOf('\n') + 1))} lines',
      };
    }
  }
  if (result.isError) {
    final first = lines.firstOrNull ?? '';
    return 'error: ${clip(first, 80)}';
  }
  return switch (tool) {
    'read' => '${countLines(content)} lines',
    'write' => '${_bytesWritten(result.content)} bytes',
    'grep' => switch (lines.where((line) => line.isNotEmpty).length) {
        0 => 'no matches',
        final n => '$n matches',
      },
    'read_history' => '${lines.where((line) => line.startsWith('[') || line.startsWith('{')).length} entries',
    _ when tool.startsWith('task_') => 'ok',
    _ => '${countLines(content)} lines',
  };
}

/// `\n` count, plus 1 for a non-empty last line without one:
/// `"alpha\n"` → 1, `""` → 0.
int countLines(String text) => '\n'.allMatches(text).length + (text.isNotEmpty && !text.endsWith('\n') ? 1 : 0);

final _bashStatus = RegExp(r'^\[?(exit=-?\d+|killed after \d+s timeout)\]?$');

int _bytesWritten(String content) {
  try {
    return intValue(asMap(jsonDecode(content))['bytes_written']);
  } on FormatException {
    return 0;
  }
}
