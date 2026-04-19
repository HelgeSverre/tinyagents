import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'core.dart';

const anthropicUrl = 'https://api.anthropic.com/v1/messages';
const anthropicVersion = '2023-06-01';
const groqUrl = 'https://api.groq.com/openai/v1/chat/completions';

enum DeltaKind {
  text,
  toolUseStart,
  toolUseDelta,
  thinking,
  stop,
  usage,
  error,
}

class Delta {
  const Delta._({
    required this.kind,
    this.text = '',
    this.callId = '',
    this.toolName = '',
    this.chunk = '',
    this.thinking = '',
    this.reason = '',
    this.usage,
    this.message = '',
  });

  final DeltaKind kind;
  final String text;
  final String callId;
  final String toolName;
  final String chunk;
  final String thinking;
  final String reason;
  final Usage? usage;
  final String message;

  factory Delta.text(String text) => Delta._(kind: DeltaKind.text, text: text);
  factory Delta.toolUseStart(String callId, String toolName) =>
      Delta._(kind: DeltaKind.toolUseStart, callId: callId, toolName: toolName);
  factory Delta.toolUseDelta(String callId, String chunk) =>
      Delta._(kind: DeltaKind.toolUseDelta, callId: callId, chunk: chunk);
  factory Delta.thinking(String value) =>
      Delta._(kind: DeltaKind.thinking, thinking: value);
  factory Delta.stop(String reason) =>
      Delta._(kind: DeltaKind.stop, reason: reason);
  factory Delta.usage(Usage usage) => Delta._(kind: DeltaKind.usage, usage: usage);
  factory Delta.error(String message) =>
      Delta._(kind: DeltaKind.error, message: message);
}

class NonStreamResult {
  NonStreamResult({
    required this.blocks,
    required this.usage,
    required this.stopReason,
    required this.raw,
  });

  final List<ContentBlock> blocks;
  final Usage usage;
  final String stopReason;
  final Map<String, dynamic> raw;
}

class CancelToken {
  bool _cancelled = false;
  final List<void Function()> _callbacks = <void Function()>[];

  bool get cancelled => _cancelled;

  void onCancel(void Function() callback) {
    if (_cancelled) {
      callback();
      return;
    }
    _callbacks.add(callback);
  }

  void cancel() {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    for (final callback in _callbacks) {
      callback();
    }
    _callbacks.clear();
  }
}

class AnthropicRequest {
  const AnthropicRequest({
    required this.model,
    required this.systemPrompt,
    required this.messages,
    required this.tools,
    required this.maxTokens,
  });

  final String model;
  final String systemPrompt;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> tools;
  final int maxTokens;
}

class GroqRequest {
  const GroqRequest({
    required this.model,
    required this.systemPrompt,
    required this.messages,
    required this.tools,
    required this.maxTokens,
  });

  final String model;
  final String systemPrompt;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> tools;
  final int maxTokens;
}

String _anthropicApiKey() {
  final key = Platform.environment['ANTHROPIC_API_KEY'] ?? '';
  if (key.isEmpty) {
    throw const HttpException('ANTHROPIC_API_KEY not set');
  }
  return key;
}

String _groqApiKey() {
  final key = Platform.environment['GROQ_API_KEY'] ?? '';
  if (key.isEmpty) {
    throw const HttpException('GROQ_API_KEY not set');
  }
  return key;
}

Map<String, dynamic> _buildAnthropicBody(AnthropicRequest request, {required bool stream}) {
  final body = <String, dynamic>{
    'model': request.model,
    'max_tokens': request.maxTokens <= 0 ? 4096 : request.maxTokens,
    'messages': request.messages,
  };
  if (request.systemPrompt.isNotEmpty) {
    body['system'] = request.systemPrompt;
  }
  if (request.tools.isNotEmpty) {
    body['tools'] = request.tools;
  }
  if (stream) {
    body['stream'] = true;
  }
  return body;
}

Future<NonStreamResult> callAnthropicOnce(AnthropicRequest request) async {
  final client = HttpClient();
  try {
    final httpRequest = await client.postUrl(Uri.parse(anthropicUrl));
    httpRequest.headers.set('x-api-key', _anthropicApiKey());
    httpRequest.headers.set('anthropic-version', anthropicVersion);
    httpRequest.headers.contentType = ContentType.json;
    httpRequest.add(utf8.encode(jsonEncode(_buildAnthropicBody(request, stream: false))));
    final response = await httpRequest.close();
    final rawBody = await utf8.decoder.bind(response).join();
    if (response.statusCode != 200) {
      throw HttpException('anthropic http ${response.statusCode}: $rawBody');
    }
    final raw = asMap(jsonDecode(rawBody));
    final blocks = <ContentBlock>[
      for (final block in asList(raw['content'])) ContentBlock.fromJson(block),
    ];
    final usageMap = asMap(raw['usage']);
    return NonStreamResult(
      blocks: blocks,
      usage: Usage(
        inTokens: intValue(usageMap['input_tokens']),
        outTokens: intValue(usageMap['output_tokens']),
        cacheRead: intValue(usageMap['cache_read_input_tokens']),
      ),
      stopReason: stringValue(raw['stop_reason']),
      raw: raw,
    );
  } finally {
    client.close(force: true);
  }
}

class _AnthropicBlockAcc {
  _AnthropicBlockAcc({
    this.kind = 'other',
    this.toolName = '',
    this.toolCallId = '',
    String? inputBuf,
  }) : inputBuf = inputBuf ?? '';

  String kind;
  String toolName;
  String toolCallId;
  String inputBuf;
}

List<Delta> _handleAnthropicSseData(
  String data,
  Map<int, _AnthropicBlockAcc> blocks,
) {
  if (data.isEmpty) {
    return const <Delta>[];
  }
  Map<String, dynamic> json;
  try {
    json = asMap(jsonDecode(data));
  } catch (_) {
    return const <Delta>[];
  }
  final type = stringValue(json['type']);
  switch (type) {
    case 'content_block_start':
      final index = intValue(json['index']);
      final contentBlock = asMap(json['content_block']);
      final blockType = stringValue(contentBlock['type']);
      if (blockType == 'tool_use') {
        final acc = _AnthropicBlockAcc(
          kind: 'tool_use',
          toolName: stringValue(contentBlock['name']),
          toolCallId: stringValue(contentBlock['id']),
        );
        blocks[index] = acc;
        return [Delta.toolUseStart(acc.toolCallId, acc.toolName)];
      }
      blocks[index] = _AnthropicBlockAcc(kind: blockType);
      return const <Delta>[];
    case 'content_block_delta':
      final index = intValue(json['index']);
      final delta = asMap(json['delta']);
      final deltaType = stringValue(delta['type']);
      if (deltaType == 'text_delta') {
        return [Delta.text(stringValue(delta['text']))];
      }
      if (deltaType == 'input_json_delta') {
        final chunk = stringValue(delta['partial_json']);
        final acc = blocks[index];
        if (acc != null) {
          acc.inputBuf += chunk;
          return [Delta.toolUseDelta(acc.toolCallId, chunk)];
        }
      }
      if (deltaType == 'thinking_delta') {
        return [Delta.thinking(stringValue(delta['thinking']))];
      }
      return const <Delta>[];
    case 'message_start':
      final message = asMap(json['message']);
      final usageMap = asMap(message['usage']);
      return [
        Delta.usage(
          Usage(
            inTokens: intValue(usageMap['input_tokens']),
            outTokens: intValue(usageMap['output_tokens']),
            cacheRead: intValue(usageMap['cache_read_input_tokens']),
          ),
        ),
      ];
    case 'message_delta':
      final deltas = <Delta>[];
      final delta = asMap(json['delta']);
      final stopReason = stringValue(delta['stop_reason']);
      if (stopReason.isNotEmpty) {
        deltas.add(Delta.stop(stopReason));
      }
      final usageMap = asMap(json['usage']);
      if (usageMap.isNotEmpty) {
        deltas.add(
          Delta.usage(
            Usage(
              inTokens: intValue(usageMap['input_tokens']),
              outTokens: intValue(usageMap['output_tokens']),
              cacheRead: intValue(usageMap['cache_read_input_tokens']),
            ),
          ),
        );
      }
      return deltas;
    case 'error':
      return [Delta.error(jsonEncode(json))];
    default:
      return const <Delta>[];
  }
}

Stream<Delta> streamAnthropic(AnthropicRequest request, CancelToken token) async* {
  final client = HttpClient();
  token.onCancel(() => client.close(force: true));
  try {
    final httpRequest = await client.postUrl(Uri.parse(anthropicUrl));
    httpRequest.headers.set('x-api-key', _anthropicApiKey());
    httpRequest.headers.set('anthropic-version', anthropicVersion);
    httpRequest.headers.set('accept', 'text/event-stream');
    httpRequest.headers.contentType = ContentType.json;
    httpRequest.add(utf8.encode(jsonEncode(_buildAnthropicBody(request, stream: true))));
    final response = await httpRequest.close();
    if (response.statusCode != 200) {
      final rawBody = await utf8.decoder.bind(response).join();
      yield Delta.error('http ${response.statusCode} $rawBody');
      yield Delta.stop('error');
      return;
    }
    final blocks = <int, _AnthropicBlockAcc>{};
    var dataBuf = StringBuffer();
    await for (final rawLine in response.transform(utf8.decoder).transform(const LineSplitter())) {
      if (token.cancelled) {
        yield Delta.stop('canceled');
        return;
      }
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;
      if (line.isEmpty) {
        final payload = dataBuf.toString();
        dataBuf = StringBuffer();
        for (final delta in _handleAnthropicSseData(payload, blocks)) {
          yield delta;
          if (delta.kind == DeltaKind.stop) {
            return;
          }
        }
        continue;
      }
      if (line.startsWith('data:')) {
        var payload = line.substring(5);
        if (payload.startsWith(' ')) {
          payload = payload.substring(1);
        }
        dataBuf.write(payload);
      }
    }
    if (!token.cancelled && dataBuf.isNotEmpty) {
      for (final delta in _handleAnthropicSseData(dataBuf.toString(), blocks)) {
        yield delta;
        if (delta.kind == DeltaKind.stop) {
          return;
        }
      }
    }
    yield Delta.stop('end_turn');
  } catch (error) {
    if (token.cancelled) {
      yield Delta.stop('canceled');
      return;
    }
    yield Delta.error(error.toString());
    yield Delta.stop('error');
  } finally {
    client.close(force: true);
  }
}

List<Map<String, dynamic>> anthropicToolsToOpenAI(List<Map<String, dynamic>> tools) {
  return [
    for (final tool in tools)
      {
        'type': 'function',
        'function': {
          'name': stringValue(tool['name']),
          'description': stringValue(tool['description']),
          'parameters': asMap(tool['input_schema']),
        },
      },
  ];
}

List<Map<String, dynamic>> anthropicMessagesToOpenAI(
  String systemPrompt,
  List<Map<String, dynamic>> messages,
) {
  final out = <Map<String, dynamic>>[];
  if (systemPrompt.isNotEmpty) {
    out.add({'role': 'system', 'content': systemPrompt});
  }
  for (final message in messages) {
    final role = stringValue(message['role']);
    final content = asList(message['content']);
    final textParts = <String>[];
    final toolCalls = <Map<String, dynamic>>[];
    final toolResults = <Map<String, dynamic>>[];
    for (final blockRaw in content) {
      final block = asMap(blockRaw);
      switch (stringValue(block['type'])) {
        case 'text':
          textParts.add(stringValue(block['text']));
        case 'tool_use':
          toolCalls.add({
            'id': stringValue(block['id']),
            'type': 'function',
            'function': {
              'name': stringValue(block['name']),
              'arguments': jsonEncode(asMap(block['input'])),
            },
          });
        case 'tool_result':
          toolResults.add({
            'role': 'tool',
            'tool_call_id': stringValue(block['tool_use_id']),
            'content': block['content'] is String
                ? block['content']
                : jsonEncode(block['content']),
          });
        default:
          break;
      }
    }
    if (role == 'user') {
      out.addAll(toolResults);
      if (textParts.isNotEmpty) {
        out.add({'role': 'user', 'content': textParts.join('\n')});
      }
      continue;
    }
    if (role == 'assistant') {
      final assistant = <String, dynamic>{
        'role': 'assistant',
        'content': textParts.isEmpty ? null : textParts.join('\n'),
      };
      if (toolCalls.isNotEmpty) {
        assistant['tool_calls'] = toolCalls;
      }
      out.add(assistant);
    }
  }
  return out;
}

Map<String, dynamic> _buildGroqBody(GroqRequest request, {required bool stream}) {
  final body = <String, dynamic>{
    'model': request.model,
    'messages': anthropicMessagesToOpenAI(request.systemPrompt, request.messages),
    'max_tokens': request.maxTokens <= 0 ? 4096 : request.maxTokens,
  };
  if (request.tools.isNotEmpty) {
    body['tools'] = anthropicToolsToOpenAI(request.tools);
  }
  if (stream) {
    body['stream'] = true;
  }
  return body;
}

Future<NonStreamResult> callGroqOnce(GroqRequest request) async {
  final client = HttpClient();
  try {
    final httpRequest = await client.postUrl(Uri.parse(groqUrl));
    httpRequest.headers.set('authorization', 'Bearer ${_groqApiKey()}');
    httpRequest.headers.contentType = ContentType.json;
    httpRequest.add(utf8.encode(jsonEncode(_buildGroqBody(request, stream: false))));
    final response = await httpRequest.close();
    final rawBody = await utf8.decoder.bind(response).join();
    if (response.statusCode != 200) {
      throw HttpException('groq http ${response.statusCode}: $rawBody');
    }
    final raw = asMap(jsonDecode(rawBody));
    final choices = asList(raw['choices']);
    final usageMap = asMap(raw['usage']);
    final blocks = <ContentBlock>[];
    var stopReason = 'end_turn';
    if (choices.isNotEmpty) {
      final choice = asMap(choices.first);
      final message = asMap(choice['message']);
      final finish = stringValue(choice['finish_reason']);
      stopReason = switch (finish) {
        'stop' => 'end_turn',
        'tool_calls' => 'tool_use',
        'length' => 'max_tokens',
        _ => finish.isEmpty ? 'end_turn' : finish,
      };
      final content = stringValue(message['content']);
      if (content.isNotEmpty) {
        blocks.add(ContentBlock.text(content));
      }
      for (final callRaw in asList(message['tool_calls'])) {
        final call = asMap(callRaw);
        final function = asMap(call['function']);
        final argsRaw = stringValue(function['arguments']);
        Map<String, dynamic> args = <String, dynamic>{};
        if (argsRaw.isNotEmpty) {
          try {
            args = asMap(jsonDecode(argsRaw));
          } catch (_) {
            args = <String, dynamic>{};
          }
        }
        blocks.add(
          ContentBlock.toolUse(
            stringValue(call['id']),
            stringValue(function['name']),
            args,
          ),
        );
      }
    }
    return NonStreamResult(
      blocks: blocks,
      usage: Usage(
        inTokens: intValue(usageMap['prompt_tokens']),
        outTokens: intValue(usageMap['completion_tokens']),
      ),
      stopReason: stopReason,
      raw: raw,
    );
  } finally {
    client.close(force: true);
  }
}

class _GroqToolAcc {
  _GroqToolAcc({
    this.callId = '',
    this.name = '',
    String? args,
  }) : args = args ?? '';

  String callId;
  String name;
  String args;
}

List<Delta> _handleGroqSseData(String data, List<_GroqToolAcc> tools) {
  if (data == '[DONE]' || data.isEmpty) {
    return const <Delta>[];
  }
  Map<String, dynamic> json;
  try {
    json = asMap(jsonDecode(data));
  } catch (_) {
    return const <Delta>[];
  }
  final deltas = <Delta>[];
  final choices = asList(json['choices']);
  if (choices.isEmpty) {
    return deltas;
  }
  final choice = asMap(choices.first);
  final delta = asMap(choice['delta']);
  final content = stringValue(delta['content']);
  if (content.isNotEmpty) {
    deltas.add(Delta.text(content));
  }
  for (final callRaw in asList(delta['tool_calls'])) {
    final call = asMap(callRaw);
    final index = intValue(call['index']);
    while (tools.length <= index) {
      tools.add(_GroqToolAcc());
    }
    final acc = tools[index];
    final id = stringValue(call['id']);
    final function = asMap(call['function']);
    final name = stringValue(function['name']);
    if (id.isNotEmpty) {
      acc.callId = id;
    }
    if (name.isNotEmpty) {
      acc.name = name;
    }
    if (acc.callId.isEmpty) {
      acc.callId = newCallId();
    }
    if (acc.name.isNotEmpty && (id.isNotEmpty || name.isNotEmpty)) {
      deltas.add(Delta.toolUseStart(acc.callId, acc.name));
    }
    final argsChunk = stringValue(function['arguments']);
    if (argsChunk.isNotEmpty) {
      acc.args += argsChunk;
      deltas.add(Delta.toolUseDelta(acc.callId, argsChunk));
    }
  }
  final finishReason = stringValue(choice['finish_reason']);
  if (finishReason.isNotEmpty) {
    deltas.add(
      Delta.stop(
        switch (finishReason) {
          'stop' => 'end_turn',
          'tool_calls' => 'tool_use',
          'length' => 'max_tokens',
          _ => finishReason,
        },
      ),
    );
  }
  final usageMap = asMap(asMap(json['x_groq'])['usage']);
  if (usageMap.isNotEmpty) {
    deltas.add(
      Delta.usage(
        Usage(
          inTokens: intValue(usageMap['prompt_tokens']),
          outTokens: intValue(usageMap['completion_tokens']),
        ),
      ),
    );
  }
  return deltas;
}

Stream<Delta> streamGroq(GroqRequest request, CancelToken token) async* {
  final client = HttpClient();
  token.onCancel(() => client.close(force: true));
  try {
    final httpRequest = await client.postUrl(Uri.parse(groqUrl));
    httpRequest.headers.set('authorization', 'Bearer ${_groqApiKey()}');
    httpRequest.headers.set('accept', 'text/event-stream');
    httpRequest.headers.contentType = ContentType.json;
    httpRequest.add(utf8.encode(jsonEncode(_buildGroqBody(request, stream: true))));
    final response = await httpRequest.close();
    if (response.statusCode != 200) {
      final rawBody = await utf8.decoder.bind(response).join();
      yield Delta.error('http ${response.statusCode} $rawBody');
      yield Delta.stop('error');
      return;
    }
    final tools = <_GroqToolAcc>[];
    var dataBuf = StringBuffer();
    await for (final rawLine in response.transform(utf8.decoder).transform(const LineSplitter())) {
      if (token.cancelled) {
        yield Delta.stop('canceled');
        return;
      }
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;
      if (line.isEmpty) {
        final payload = dataBuf.toString();
        dataBuf = StringBuffer();
        for (final delta in _handleGroqSseData(payload, tools)) {
          yield delta;
          if (delta.kind == DeltaKind.stop) {
            return;
          }
        }
        continue;
      }
      if (line.startsWith('data:')) {
        var payload = line.substring(5);
        if (payload.startsWith(' ')) {
          payload = payload.substring(1);
        }
        dataBuf.write(payload);
      }
    }
    if (!token.cancelled && dataBuf.isNotEmpty) {
      for (final delta in _handleGroqSseData(dataBuf.toString(), tools)) {
        yield delta;
        if (delta.kind == DeltaKind.stop) {
          return;
        }
      }
    }
    yield Delta.stop('end_turn');
  } catch (error) {
    if (token.cancelled) {
      yield Delta.stop('canceled');
      return;
    }
    yield Delta.error(error.toString());
    yield Delta.stop('error');
  } finally {
    client.close(force: true);
  }
}
