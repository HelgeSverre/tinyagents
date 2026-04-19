import 'dart:convert';
import 'dart:io';
import 'dart:math';

const maxToolBytes = 100000;
const maxToolLines = 2000;
const defaultContextWindow = 200000;
const safeBufferRatio = 0.30;

final _random = Random();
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

enum BlockKind { text, toolUse, toolResult, thinking }

class ContentBlock {
  const ContentBlock._({
    required this.kind,
    this.text = '',
    this.callId = '',
    this.toolName = '',
    this.input = const <String, dynamic>{},
    this.isError = false,
    this.content = '',
    this.thought = '',
  });

  final BlockKind kind;
  final String text;
  final String callId;
  final String toolName;
  final Map<String, dynamic> input;
  final bool isError;
  final String content;
  final String thought;

  factory ContentBlock.text(String text) =>
      ContentBlock._(kind: BlockKind.text, text: text);

  factory ContentBlock.toolUse(
    String callId,
    String toolName,
    Map<String, dynamic> input,
  ) =>
      ContentBlock._(
        kind: BlockKind.toolUse,
        callId: callId,
        toolName: toolName,
        input: input,
      );

  factory ContentBlock.toolResult(
    String callId,
    String content, {
    bool isError = false,
  }) =>
      ContentBlock._(
        kind: BlockKind.toolResult,
        callId: callId,
        content: content,
        isError: isError,
      );

  factory ContentBlock.thinking(String thought) =>
      ContentBlock._(kind: BlockKind.thinking, thought: thought);

  Map<String, dynamic> toJson() => switch (kind) {
        BlockKind.text => {
            'type': 'text',
            'text': text,
          },
        BlockKind.toolUse => {
            'type': 'tool_use',
            'id': callId,
            'name': toolName,
            'input': input,
          },
        BlockKind.toolResult => {
            'type': 'tool_result',
            'tool_use_id': callId,
            'content': content,
            'is_error': isError,
          },
        BlockKind.thinking => {
            'type': 'thinking',
            'thinking': thought,
          },
      };

  static ContentBlock fromJson(Object? raw) {
    final map = asMap(raw);
    switch (stringValue(map['type'])) {
      case 'text':
        return ContentBlock.text(stringValue(map['text']));
      case 'tool_use':
        return ContentBlock.toolUse(
          stringValue(map['id']),
          stringValue(map['name']),
          asMap(map['input']),
        );
      case 'tool_result':
        return ContentBlock.toolResult(
          stringValue(map['tool_use_id']),
          map['content'] is String
              ? map['content'] as String
              : jsonEncode(map['content']),
          isError: boolValue(map['is_error']),
        );
      case 'thinking':
        return ContentBlock.thinking(stringValue(map['thinking']));
      default:
        return ContentBlock.text(jsonEncode(map));
    }
  }
}

class ToolResult {
  const ToolResult({
    required this.content,
    this.isError = false,
    this.truncated = false,
    this.originalBytes = 0,
  });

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

String nowIso() => DateTime.now().toUtc().toIso8601String();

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
  if (home.isNotEmpty && path.startsWith(home)) {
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
