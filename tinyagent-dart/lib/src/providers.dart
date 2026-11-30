import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'core.dart';

const anthropicVersion = '2023-06-01';

/// Provider stream deltas, straight from the spec's `Delta` sum type plus the
/// two bookkeeping variants (usage, error) the loop needs.
sealed class Delta {
  const Delta();
}

final class TextDelta extends Delta {
  const TextDelta(this.text);
  final String text;
}

final class ToolUseStart extends Delta {
  const ToolUseStart(this.callId, this.name);
  final String callId;
  final String name;
}

final class ToolUseDelta extends Delta {
  const ToolUseDelta(this.callId, this.chunk);
  final String callId;
  final String chunk;
}

final class ThinkingDelta extends Delta {
  const ThinkingDelta(this.text);
  final String text;
}

final class UsageDelta extends Delta {
  const UsageDelta(this.usage);
  final Usage usage;
}

final class ErrorDelta extends Delta {
  const ErrorDelta(this.message);
  final String message;
}

final class Stop extends Delta {
  const Stop(this.reason);
  final String reason;
}

final class ConfigError implements Exception {
  const ConfigError(this.message);
  final String message;
  @override
  String toString() => message;
}

final class MissingKeyError implements Exception {
  const MissingKeyError(this.variable);
  final String variable;
  @override
  String toString() => '$variable is not set';
}

final class ProviderHttpError implements Exception {
  const ProviderHttpError(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => 'http $status: $message';
}

/// Cancellation shared by a turn, its tools and its delegates. SIGINT flips it.
class CancelToken {
  bool _cancelled = false;
  final Set<void Function()> _callbacks = <void Function()>{};

  bool get cancelled => _cancelled;

  /// Runs [callback] on cancel (at once if already cancelled). The returned
  /// function unregisters it, so finished work is never "cancelled" later.
  void Function() onCancel(void Function() callback) {
    if (_cancelled) {
      callback();
      return () {};
    }
    _callbacks.add(callback);
    return () => _callbacks.remove(callback);
  }

  void cancel() {
    if (_cancelled) {
      return;
    }
    _cancelled = true;
    final callbacks = _callbacks.toList();
    _callbacks.clear();
    for (final callback in callbacks) {
      callback();
    }
  }
}

/// Provider-neutral request: `messages` and `tools` are Anthropic-shaped, as
/// stored in the JSONL log. Each provider converts to its own wire format.
class ProviderRequest {
  const ProviderRequest({
    required this.model,
    required this.systemPrompt,
    required this.messages,
    required this.tools,
    this.maxTokens = 32000,
  });

  final String model;
  final String systemPrompt;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> tools;
  final int maxTokens;
}

enum ProviderKind {
  openai,
  anthropic;

  static ProviderKind? tryParse(String value) => switch (value.trim().toLowerCase()) {
        'openai' => ProviderKind.openai,
        'anthropic' => ProviderKind.anthropic,
        _ => null,
      };
}

String _stripSlash(String url) => url.endsWith('/') ? url.substring(0, url.length - 1) : url;

String _envOr(Map<String, String> env, String name, String fallback) {
  final value = env[name] ?? '';
  return value.isEmpty ? fallback : value;
}

/// One value per wire format. Everything provider-specific lives behind this.
sealed class Provider {
  const Provider(this.env);

  factory Provider.of(ProviderKind kind, Map<String, String> env) => switch (kind) {
        ProviderKind.openai => OpenAIProvider(env),
        ProviderKind.anthropic => AnthropicProvider(env),
      };

  final Map<String, String> env;

  String get keyVar;

  /// `openai` / `anthropic`, as in `error: no data from <provider> for <n>s`.
  String get name;
  Uri get endpoint;
  void setHeaders(HttpHeaders headers, String key);
  Map<String, dynamic> body(ProviderRequest request, {required bool stream});
  _SseDecoder decoder();

  String apiKey() {
    final key = env[keyVar] ?? '';
    if (key.isEmpty) {
      throw MissingKeyError(keyVar);
    }
    return key;
  }

  /// Connect timeout for both wire formats (SPECIFICATION.md → Timeouts).
  static const connectTimeout = Duration(seconds: 30);

  /// Stream idle timeout: 120 s with no bytes, `TINYAGENT_IDLE_TIMEOUT`
  /// (seconds) overrides.
  Duration get idleTimeout {
    final seconds = int.tryParse((env['TINYAGENT_IDLE_TIMEOUT'] ?? '').trim());
    return Duration(seconds: seconds != null && seconds > 0 ? seconds : 120);
  }

  HttpClient _client() => HttpClient()..connectionTimeout = connectTimeout;

  Future<HttpClientResponse> _post(
    HttpClient client,
    String key,
    Map<String, dynamic> payload, {
    bool sse = false,
  }) async {
    final request = await client.postUrl(endpoint);
    setHeaders(request.headers, key);
    if (sse) {
      request.headers.set('accept', 'text/event-stream');
    }
    request.headers.contentType = ContentType.json;
    // A known Content-Length instead of dart:io's default chunked body: a
    // server that reads only Content-Length bytes leaves a chunked body
    // unread, and closing a socket with unread input sends RST, which makes
    // the kernel drop response bytes not yet read: the stream's tail
    // (finish_reason, usage, [DONE]) vanishes under load.
    final bytes = utf8.encode(jsonEncode(payload));
    request.contentLength = bytes.length;
    request.add(bytes);
    return request.close();
  }

  /// One non-streaming request; returns the raw response JSON.
  Future<Map<String, dynamic>> callOnce(ProviderRequest request) async {
    final key = apiKey();
    final client = _client();
    try {
      final response = await _post(client, key, body(request, stream: false));
      final raw = await utf8.decoder.bind(response).join();
      if (response.statusCode != 200) {
        throw ProviderHttpError(response.statusCode, errorMessage(raw));
      }
      return asMap(jsonDecode(raw));
    } finally {
      client.close(force: true);
    }
  }

  /// Streams deltas. The key is read eagerly so a missing key throws
  /// [MissingKeyError] here rather than surfacing as a stream error.
  Stream<Delta> stream(ProviderRequest request, CancelToken token) =>
      _stream(apiKey(), request, token);

  Stream<Delta> _stream(String key, ProviderRequest request, CancelToken token) async* {
    final client = _client();
    final unregister = token.onCancel(() => client.close(force: true));
    final idle = idleTimeout;
    try {
      // No bytes for [idle] — waiting for the headers or mid-stream — aborts.
      final response = await _post(client, key, body(request, stream: true), sse: true).timeout(idle);
      if (response.statusCode != 200) {
        final raw = await utf8.decoder.bind(response).join();
        // The provider's `error.message` only (SPECIFICATION.md → Transcript format).
        yield ErrorDelta(switch (errorMessage(raw)) {
          '' => 'http ${response.statusCode}',
          final message => message,
        });
        yield const Stop('error');
        return;
      }
      final decode = decoder();
      final frame = StringBuffer();
      // Without onTimeout, a gap of [idle] surfaces as a TimeoutException.
      final bytes = response.timeout(idle);
      await for (final rawLine
          in bytes.transform(utf8.decoder).transform(const LineSplitter())) {
        if (token.cancelled) {
          yield const Stop('cancelled');
          return;
        }
        final line = rawLine.endsWith('\r') ? rawLine.substring(0, rawLine.length - 1) : rawLine;
        if (line.startsWith('data:')) {
          final payload = line.substring(5);
          frame.write(payload.startsWith(' ') ? payload.substring(1) : payload);
          continue;
        }
        if (line.isNotEmpty || frame.isEmpty) {
          continue;
        }
        final data = frame.toString();
        frame.clear();
        for (final delta in decode.frame(data)) {
          yield delta;
          if (delta is Stop) {
            return;
          }
        }
      }
      if (frame.isNotEmpty) {
        for (final delta in decode.frame(frame.toString())) {
          yield delta;
          if (delta is Stop) {
            return;
          }
        }
      }
      yield* Stream.fromIterable(decode.end());
    } on TimeoutException {
      if (token.cancelled) {
        yield const Stop('cancelled');
        return;
      }
      client.close(force: true);
      yield ErrorDelta('no data from $name for ${idle.inSeconds}s');
      yield const Stop('error');
    } catch (error) {
      if (token.cancelled) {
        yield const Stop('cancelled');
        return;
      }
      yield ErrorDelta(error.toString());
      yield const Stop('error');
    } finally {
      unregister();
      client.close(force: true);
    }
  }
}

/// Pulls `error.message` out of an error body, falling back to the raw text.
String errorMessage(String raw) {
  try {
    final message = stringValue(asMap(asMap(jsonDecode(raw))['error'])['message']);
    if (message.isNotEmpty) {
      return message;
    }
  } catch (_) {}
  return raw.trim();
}

sealed class _SseDecoder {
  Iterable<Delta> frame(String data);
  Iterable<Delta> end();
}

// ---------------------------------------------------------------- openai ---

final class OpenAIProvider extends Provider {
  const OpenAIProvider(super.env);

  @override
  String get keyVar => 'OPENAI_API_KEY';

  @override
  String get name => 'openai';

  String get baseUrl => _stripSlash(_envOr(env, 'OPENAI_BASE_URL', 'https://api.openai.com/v1'));

  @override
  Uri get endpoint => Uri.parse('$baseUrl/chat/completions');

  /// Unset → "none"; set to "" → omit the field.
  String? get reasoningEffort =>
      env.containsKey('OPENAI_REASONING_EFFORT') ? env['OPENAI_REASONING_EFFORT'] : 'none';

  @override
  void setHeaders(HttpHeaders headers, String key) =>
      headers.set('authorization', 'Bearer $key');

  @override
  Map<String, dynamic> body(ProviderRequest request, {required bool stream}) {
    final effort = reasoningEffort;
    return {
      'model': request.model,
      if (stream) 'stream': true,
      if (stream) 'stream_options': {'include_usage': true},
      'max_completion_tokens': request.maxTokens,
      if (effort != null && effort.isNotEmpty) 'reasoning_effort': effort,
      'messages': toOpenAIMessages(request.systemPrompt, request.messages),
      if (request.tools.isNotEmpty) 'tools': toOpenAITools(request.tools),
    };
  }

  @override
  _SseDecoder decoder() => _OpenAIDecoder();
}

String mapFinishReason(String finish) => switch (finish) {
      'stop' => 'end_turn',
      'tool_calls' => 'tool_use',
      'length' => 'max_tokens',
      _ => 'end_turn',
    };

Usage openAIUsage(Map<String, dynamic> usage) => Usage(
      inTokens: intValue(usage['prompt_tokens']),
      outTokens: intValue(usage['completion_tokens']),
      cacheRead: intValue(asMap(usage['prompt_tokens_details'])['cached_tokens']),
    );

final class _OpenAIDecoder extends _SseDecoder {
  final Map<int, String> _callIds = <int, String>{};
  String _stop = 'end_turn';

  @override
  Iterable<Delta> frame(String data) sync* {
    if (data == '[DONE]') {
      yield Stop(_stop);
      return;
    }
    final Map<String, dynamic> json;
    try {
      json = asMap(jsonDecode(data));
    } catch (_) {
      return;
    }
    final error = asMap(json['error']);
    if (error.isNotEmpty) {
      yield ErrorDelta(stringValue(error['message'], jsonEncode(error)));
      yield const Stop('error');
      return;
    }
    final usage = asMap(json['usage']);
    if (usage.isNotEmpty) {
      yield UsageDelta(openAIUsage(usage));
    }
    final choices = asList(json['choices']);
    if (choices.isEmpty) {
      return;
    }
    final choice = asMap(choices.first);
    final delta = asMap(choice['delta']);
    final content = stringValue(delta['content']);
    if (content.isNotEmpty) {
      yield TextDelta(content);
    }
    for (final raw in asList(delta['tool_calls'])) {
      final call = asMap(raw);
      final index = intValue(call['index']);
      final function = asMap(call['function']);
      var callId = _callIds[index];
      if (callId == null) {
        final id = stringValue(call['id']);
        callId = id.isEmpty ? newCallId() : id;
        _callIds[index] = callId;
        yield ToolUseStart(callId, stringValue(function['name']));
      }
      final args = stringValue(function['arguments']);
      if (args.isNotEmpty) {
        yield ToolUseDelta(callId, args);
      }
    }
    final finish = stringValue(choice['finish_reason']);
    if (finish.isNotEmpty) {
      // Usage arrives in a later chunk; stop only at [DONE].
      _stop = mapFinishReason(finish);
    }
  }

  @override
  Iterable<Delta> end() => [Stop(_stop)];
}

List<Map<String, dynamic>> toOpenAITools(List<Map<String, dynamic>> tools) => [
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

/// Anthropic-shaped log messages → Chat Completions messages. Tool results
/// become one `tool` message each, ahead of any user text in the same turn.
List<Map<String, dynamic>> toOpenAIMessages(
  String systemPrompt,
  List<Map<String, dynamic>> messages,
) {
  final out = <Map<String, dynamic>>[
    if (systemPrompt.isNotEmpty) {'role': 'system', 'content': systemPrompt},
  ];
  for (final message in messages) {
    final text = <String>[];
    final toolCalls = <Map<String, dynamic>>[];
    final toolResults = <Map<String, dynamic>>[];
    for (final block in asList(message['content']).map(ContentBlock.fromJson)) {
      switch (block) {
        case TextBlock(:final value):
          if (value.isNotEmpty) text.add(value);
        case ToolUseBlock(:final callId, :final name, :final input):
          toolCalls.add({
            'id': callId,
            'type': 'function',
            'function': {'name': name, 'arguments': jsonEncode(input)},
          });
        case ToolResultBlock(:final callId, :final content, :final isError):
          toolResults.add({
            'role': 'tool',
            'tool_call_id': callId,
            'content': isError ? 'Error: $content' : content,
          });
        case ThinkingBlock():
          break;
      }
    }
    switch (stringValue(message['role'])) {
      case 'user':
        out.addAll(toolResults);
        if (text.isNotEmpty) {
          out.add({'role': 'user', 'content': text.join('\n')});
        }
      case 'assistant':
        out.add({
          'role': 'assistant',
          'content': text.isEmpty ? null : text.join('\n'),
          if (toolCalls.isNotEmpty) 'tool_calls': toolCalls,
        });
    }
  }
  return out;
}

// ------------------------------------------------------------- anthropic ---

final class AnthropicProvider extends Provider {
  const AnthropicProvider(super.env);

  @override
  String get keyVar => 'ANTHROPIC_API_KEY';

  @override
  String get name => 'anthropic';

  String get baseUrl => _stripSlash(_envOr(env, 'ANTHROPIC_BASE_URL', 'https://api.anthropic.com'));

  @override
  Uri get endpoint => Uri.parse('$baseUrl/v1/messages');

  @override
  void setHeaders(HttpHeaders headers, String key) {
    headers.set('x-api-key', key);
    headers.set('anthropic-version', anthropicVersion);
  }

  @override
  Map<String, dynamic> body(ProviderRequest request, {required bool stream}) => {
        'model': request.model,
        'max_tokens': request.maxTokens,
        if (request.systemPrompt.isNotEmpty) 'system': request.systemPrompt,
        'messages': request.messages,
        if (request.tools.isNotEmpty) 'tools': request.tools,
        if (stream) 'stream': true,
      };

  @override
  _SseDecoder decoder() => _AnthropicDecoder();
}

Usage anthropicUsage(Map<String, dynamic> usage) => Usage(
      inTokens: intValue(usage['input_tokens']),
      outTokens: intValue(usage['output_tokens']),
      cacheRead: intValue(usage['cache_read_input_tokens']),
    );

final class _AnthropicDecoder extends _SseDecoder {
  final Map<int, String> _toolBlocks = <int, String>{};
  String _stop = 'end_turn';

  @override
  Iterable<Delta> frame(String data) sync* {
    final Map<String, dynamic> json;
    try {
      json = asMap(jsonDecode(data));
    } catch (_) {
      return;
    }
    switch (stringValue(json['type'])) {
      case 'message_start':
        yield UsageDelta(anthropicUsage(asMap(asMap(json['message'])['usage'])));
      case 'content_block_start':
        final block = asMap(json['content_block']);
        if (stringValue(block['type']) == 'tool_use') {
          final callId = stringValue(block['id']);
          _toolBlocks[intValue(json['index'])] = callId;
          yield ToolUseStart(callId, stringValue(block['name']));
        }
      case 'content_block_delta':
        final delta = asMap(json['delta']);
        switch (stringValue(delta['type'])) {
          case 'text_delta':
            yield TextDelta(stringValue(delta['text']));
          case 'input_json_delta':
            final callId = _toolBlocks[intValue(json['index'])];
            if (callId != null) {
              yield ToolUseDelta(callId, stringValue(delta['partial_json']));
            }
          case 'thinking_delta':
            yield ThinkingDelta(stringValue(delta['thinking']));
        }
      case 'message_delta':
        final reason = stringValue(asMap(json['delta'])['stop_reason']);
        if (reason.isNotEmpty) {
          _stop = reason;
        }
        final usage = asMap(json['usage']);
        if (usage.isNotEmpty) {
          yield UsageDelta(anthropicUsage(usage));
        }
      case 'message_stop':
        yield Stop(_stop);
      case 'error':
        yield ErrorDelta(stringValue(asMap(json['error'])['message'], data));
        yield const Stop('error');
    }
  }

  @override
  Iterable<Delta> end() => [Stop(_stop)];
}
