import 'dart:convert';
import 'dart:io';
import 'dart:math';

const maxToolBytes = 100000;
const maxToolLines = 2000;
const safeBufferRatio = 0.30;

/// `TINYAGENT_CONTEXT_WINDOW` (tokens), default 1M. Sizes the safe buffer and
/// the status line's budget.
final int contextWindow = () {
  final parsed = int.tryParse(Platform.environment['TINYAGENT_CONTEXT_WINDOW'] ?? '');
  return parsed == null || parsed <= 0 ? 1000000 : parsed;
}();

final _random = Random.secure();
final _prettyJson = const JsonEncoder.withIndent('  ');
const _crockford = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

String prettyJson(Object? value) => _prettyJson.convert(value);

enum AgentKind { explorer, planner, coder }

String agentName(AgentKind kind) => switch (kind) {
      AgentKind.explorer => 'explorer',
      AgentKind.planner => 'planner',
      AgentKind.coder => 'coder',
    };

AgentKind parseAgentKind(String value) {
  switch (value.toLowerCase()) {
    case 'explorer':
      return AgentKind.explorer;
    case 'planner':
      return AgentKind.planner;
    case 'coder':
      return AgentKind.coder;
    default:
      throw ArgumentError('unknown agent: $value');
  }
}

/// Content blocks, tagged by `type` in the JSONL log (Anthropic shape).
sealed class ContentBlock {
  const ContentBlock();

  Map<String, dynamic> toJson() => switch (this) {
        TextBlock(:final value) => {'type': 'text', 'text': value},
        ToolUseBlock(:final callId, :final name, :final input) => {
            'type': 'tool_use',
            'id': callId,
            'name': name,
            'input': input,
          },
        ToolResultBlock(:final callId, :final content, :final isError) => {
            'type': 'tool_result',
            'tool_use_id': callId,
            'content': content,
            'is_error': isError,
          },
        ThinkingBlock(:final value) => {'type': 'thinking', 'thinking': value},
      };

  static ContentBlock fromJson(Object? raw) {
    final map = asMap(raw);
    return switch (stringValue(map['type'])) {
      'text' => TextBlock(stringValue(map['text'])),
      'tool_use' => ToolUseBlock(
          stringValue(map['id']),
          stringValue(map['name']),
          asMap(map['input']),
        ),
      'tool_result' => ToolResultBlock(
          stringValue(map['tool_use_id']),
          map['content'] is String ? map['content'] as String : jsonEncode(map['content']),
          isError: boolValue(map['is_error']),
        ),
      'thinking' => ThinkingBlock(stringValue(map['thinking'])),
      _ => TextBlock(jsonEncode(map)),
    };
  }
}

final class TextBlock extends ContentBlock {
  const TextBlock(this.value);
  final String value;
}

final class ToolUseBlock extends ContentBlock {
  const ToolUseBlock(this.callId, this.name, this.input);
  final String callId;
  final String name;
  final Map<String, dynamic> input;
}

final class ToolResultBlock extends ContentBlock {
  const ToolResultBlock(this.callId, this.content, {this.isError = false});
  final String callId;
  final String content;
  final bool isError;
}

final class ThinkingBlock extends ContentBlock {
  const ThinkingBlock(this.value);
  final String value;
}

class ToolResult {
  const ToolResult({
    required this.content,
    this.isError = false,
    this.truncated = false,
    this.originalBytes = 0,
  });

  /// What a cancelled tool call records (SPECIFICATION.md → Data model).
  static const cancelled = ToolResult(content: cancelledContent, isError: true);
  static const cancelledContent = '[cancelled by user]';

  final String content;
  final bool isError;
  final bool truncated;
  final int originalBytes;
}

class Usage {
  int inTokens;
  int outTokens;
  int cacheRead;

  Usage({
    this.inTokens = 0,
    this.outTokens = 0,
    this.cacheRead = 0,
  });

  Map<String, dynamic> toJson() => {
        'in': inTokens,
        'out': outTokens,
        'cache_read': cacheRead,
      };

  void add(Usage other) {
    inTokens += other.inTokens;
    outTokens += other.outTokens;
    cacheRead += other.cacheRead;
  }
}

class TruncatedOutput {
  const TruncatedOutput(this.body, this.truncated, this.originalBytes);

  final String body;
  final bool truncated;
  final int originalBytes;
}

Map<String, dynamic> asMap(Object? value) {
  if (value is Map<String, dynamic>) {
    return value;
  }
  if (value is Map) {
    return value.map(
      (key, dynamic v) => MapEntry(key.toString(), v),
    );
  }
  return <String, dynamic>{};
}

List<dynamic> asList(Object? value) {
  if (value is List<dynamic>) {
    return value;
  }
  if (value is List) {
    return List<dynamic>.from(value);
  }
  return const <dynamic>[];
}

String stringValue(Object? value, [String fallback = '']) {
  if (value is String) {
    return value;
  }
  if (value == null) {
    return fallback;
  }
  return value.toString();
}

int intValue(Object? value, [int fallback = 0]) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.toInt();
  }
  if (value is String) {
    return int.tryParse(value) ?? fallback;
  }
  return fallback;
}

bool boolValue(Object? value, [bool fallback = false]) {
  if (value is bool) {
    return value;
  }
  if (value is String) {
    return value.toLowerCase() == 'true';
  }
  return fallback;
}

/// RFC 3339 UTC with milliseconds: `2026-11-30T09:04:24.123Z`.
String nowIso() {
  final t = DateTime.now().toUtc();
  String pad(int value, [int width = 2]) => value.toString().padLeft(width, '0');
  return '${pad(t.year, 4)}-${pad(t.month)}-${pad(t.day)}T'
      '${pad(t.hour)}:${pad(t.minute)}:${pad(t.second)}.${pad(t.millisecond, 3)}Z';
}

String newUlid() {
  var timestamp = DateTime.now().millisecondsSinceEpoch;
  final ts = List<String>.filled(10, '0');
  for (var i = 9; i >= 0; i--) {
    ts[i] = _crockford[timestamp & 0x1f];
    timestamp = timestamp >> 5;
  }
  final rand = List<String>.generate(16, (_) => _crockford[_random.nextInt(32)]);
  return [...ts, ...rand].join();
}

String newCallId() => 'toolu_${newUlid()}';

/// Random (v4) UUID, for `tasks-<uuid>.json`.
String newUuid() {
  final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-'
      '${hex.substring(16, 20)}-${hex.substring(20)}';
}

TruncatedOutput truncateOutput(String value) {
  final originalBytes = utf8.encode(value).length;
  final lineCount = '\n'.allMatches(value).length;
  if (originalBytes <= maxToolBytes && lineCount <= maxToolLines) {
    return TruncatedOutput(value, false, originalBytes);
  }
  final buffer = StringBuffer();
  var bytes = 0;
  var lines = 0;
  for (final unit in value.runes) {
    final chunk = String.fromCharCode(unit);
    final chunkBytes = utf8.encode(chunk).length;
    if (bytes + chunkBytes > maxToolBytes) {
      break;
    }
    if (chunk == '\n') {
      lines += 1;
      if (lines > maxToolLines) {
        break;
      }
    }
    buffer.write(chunk);
    bytes += chunkBytes;
  }
  buffer.write('\n\n[... truncated; original_bytes=$originalBytes ...]');
  return TruncatedOutput(buffer.toString(), true, originalBytes);
}

String homeShorten(String path) {
  final home = Platform.environment['HOME'] ?? '';
  if (home.isNotEmpty && (path == home || path.startsWith('$home/'))) {
    return '~${path.substring(home.length)}';
  }
  return path;
}

bool looksBinary(List<int> bytes) {
  final take = bytes.length < 8192 ? bytes.length : 8192;
  for (var i = 0; i < take; i++) {
    if (bytes[i] == 0) {
      return true;
    }
  }
  return false;
}
