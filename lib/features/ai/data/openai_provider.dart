import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../domain/ai_models.dart';
import '../domain/ai_log.dart';
import '../domain/ai_provider.dart';
import 'ai_diagnostics.dart';
import 'ai_log_store.dart';
import 'sse.dart';

/// OpenAI-compatible chat completions with SSE streaming and native tools.
///
/// Supports custom base URLs (including proxies and local servers), custom
/// model names and configurable timeouts.
class OpenAICompatibleProvider implements AIProvider {
  OpenAICompatibleProvider(this._dio, {AILogStore? logs})
    : _logs = logs ?? AILogStore.silent();

  final Dio _dio;
  final AILogStore _logs;

  @override
  Stream<AIStreamEvent> streamChat({
    required AIConfig config,
    required List<AIMessage> messages,
    required List<ToolDefinition> tools,
    String? sessionId,
  }) {
    final controller = StreamController<AIStreamEvent>();
    final cancelToken = CancelToken();
    controller.onCancel = () {
      if (!cancelToken.isCancelled) cancelToken.cancel('cancelled');
    };

    Future<void>(() async {
      final watch = Stopwatch()..start();
      final endpoint = config.chatEndpoint();
      final providerLabel = config.provider.label;
      try {
        final effort = config.normalizedReasoningEffort;
        final maxTokens = effort != null && effort != 'none' && config.maxTokens < 8192
            ? 8192
            : config.maxTokens;
        final body = <String, Object?>{
          'model': config.model,
          'messages': _wireMessages(messages),
          'stream': true,
          'temperature': config.temperature,
          'max_tokens': maxTokens,
          'reasoning_effort': ?effort,
        };
        if (tools.isNotEmpty) {
          body['tools'] = [
            for (final tool in tools)
              {
                'type': 'function',
                'function': {
                  'name': tool.name,
                  'description': tool.description,
                  'parameters': tool.parameters,
                },
              },
          ];
          body['tool_choice'] = 'auto';
        }

        final response = await _dio.post<ResponseBody>(
          endpoint,
          data: body,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.stream,
            headers: _headers(config, stream: true, sessionId: sessionId),
            receiveTimeout: Duration(seconds: config.timeoutSeconds),
            sendTimeout: const Duration(seconds: 30),
            validateStatus: (status) => status != null && status < 500,
          ),
        );

        _logs.info(
          'پاسخ سرویس‌دهنده (${response.statusCode})',
          area: AILogArea.network,
          provider: providerLabel,
          model: config.model,
          statusCode: response.statusCode,
          durationMs: watch.elapsedMilliseconds,
          detail: 'endpoint: $endpoint\nstream: true',
        );

        if (response.statusCode != 200) {
          final detail = await _readErrorBody(response.data);
          _logs.error(
            'سرویس‌دهنده درخواست را نپذیرفت (${response.statusCode})',
            area: AILogArea.network,
            provider: providerLabel,
            model: config.model,
            statusCode: response.statusCode,
            durationMs: watch.elapsedMilliseconds,
            detail: 'endpoint: $endpoint\n$detail',
          );
          controller.add(
            AIStreamError(
              persianAIError(detail, statusCode: response.statusCode),
            ),
          );
          await controller.close();
          return;
        }

        final accumulator = OpenAIToolCallAccumulator();
        final thinkSplitter = _ThinkTagSplitter(
          onAnswer: (text) => controller.add(AIStreamText(text)),
          onThinking: (text) => controller.add(AIStreamThinking(text)),
        );
        String? finishReason;
        int? inputTokens;
        int? outputTokens;
        var sawError = false;

        await for (final event in SseReader.dataEvents(response.data!)) {
          if (event == '[DONE]') break;
          final decoded = _decode(event);
          if (decoded == null) continue;
          final error = decoded['error'];
          if (error is Map) {
            sawError = true;
            final message = _errorMessage(error);
            _logs.error(
              'خطای سرویس‌دهنده در جریان پاسخ',
              area: AILogArea.network,
              provider: providerLabel,
              model: config.model,
              statusCode: response.statusCode,
              durationMs: watch.elapsedMilliseconds,
              detail: 'endpoint: $endpoint\nmessage: $message',
            );
            controller.add(AIStreamError(message));
            break;
          }
          final usage = decoded['usage'];
          if (usage is Map) {
            final prompt = usage['prompt_tokens'];
            final completion = usage['completion_tokens'];
            if (prompt is num) inputTokens = prompt.toInt();
            if (completion is num) outputTokens = completion.toInt();
          }
          final choices = decoded['choices'];
          if (choices is! List || choices.isEmpty) continue;
          final choice = choices.first;
          if (choice is! Map) continue;
          final delta = choice['delta'];
          if (delta is Map) {
            for (final key in const [
              'reasoning_content',
              'reasoning',
              'thinking',
            ]) {
              final thought = delta[key];
              if (thought is String && thought.isNotEmpty) {
                controller.add(AIStreamThinking(thought));
              }
            }
            final content = delta['content'];
            if (content is String && content.isNotEmpty) {
              thinkSplitter.add(content);
            }
            final toolCalls = delta['tool_calls'];
            if (toolCalls is List) accumulator.add(toolCalls);
          }
          final reason = choice['finish_reason'];
          if (reason is String) finishReason = reason;
        }

        if (!sawError) {
          thinkSplitter.flush();
          final calls = accumulator.build();
          if (calls.isNotEmpty) controller.add(AIStreamToolCalls(calls));
          controller.add(
            AIStreamDone(
              finishReason: finishReason,
              inputTokens: inputTokens,
              outputTokens: outputTokens,
            ),
          );
          _logs.info(
            'جریان پاسخ کامل شد',
            area: AILogArea.network,
            provider: providerLabel,
            model: config.model,
            statusCode: response.statusCode,
            durationMs: watch.elapsedMilliseconds,
            detail:
                'endpoint: $endpoint\nfinishReason: ${finishReason ?? '-'}\n'
                'toolCalls: ${calls.length}',
          );
        }
      } on DioException catch (error) {
        if (CancelToken.isCancel(error)) {
          _logs.info(
            'درخواست دستیار لغو شد',
            area: AILogArea.network,
            provider: providerLabel,
            model: config.model,
            durationMs: watch.elapsedMilliseconds,
            detail: 'endpoint: $endpoint',
          );
          return;
        }
        final status = error.response?.statusCode;
        _logs.error(
          'خطای شبکه: ${dioErrorTypeLabel(error.type)}',
          area: AILogArea.network,
          provider: providerLabel,
          model: config.model,
          statusCode: status,
          durationMs: watch.elapsedMilliseconds,
          detail: describeDioException(error),
        );
        controller.add(
          AIStreamError(persianAIError(error, statusCode: status)),
        );
      } on Object catch (error) {
        _logs.error(
          'خطا در پردازش پاسخ سرویس‌دهنده',
          area: AILogArea.network,
          provider: providerLabel,
          model: config.model,
          durationMs: watch.elapsedMilliseconds,
          detail: 'endpoint: $endpoint\n${error.toString()}',
        );
        controller.add(AIStreamError(persianAIError(error)));
      } finally {
        if (!controller.isClosed) await controller.close();
      }
    });

    return controller.stream;
  }

  /// Headers shared by the streaming and connection-test requests.
  Map<String, String> _headers(
    AIConfig config, {
    required bool stream,
    String? sessionId,
  }) {
    final headers = <String, String>{
      'Authorization': 'Bearer ${config.apiKey}',
      'Content-Type': 'application/json',
      if (stream) 'Accept': 'text/event-stream',
    };
    if (config.provider.isOpenCode) {
      // OpenCode routes/caches by conversation when this header is stable.
      final raw = sessionId?.trim();
      final id = raw == null || raw.isEmpty ? 'daram' : raw;
      headers['x-opencode-session'] = id.startsWith('ses_') ? id : 'ses_$id';
    }
    return headers;
  }

  @override
  Future<AIConnectionResult> testConnection(AIConfig config) async {
    final watch = Stopwatch()..start();
    final endpoint = config.chatEndpoint();
    try {
      final response = await _dio.post<dynamic>(
        endpoint,
        data: {
          'model': config.model,
          'messages': [
            {'role': 'user', 'content': 'سلام'},
          ],
          'max_tokens': 5,
        },
        options: Options(
          headers: _headers(config, stream: false),
          receiveTimeout: Duration(seconds: config.timeoutSeconds),
          sendTimeout: const Duration(seconds: 30),
          validateStatus: (status) => status != null,
        ),
      );
      if (response.statusCode == 200) {
        _logs.info(
          'تست اتصال موفق بود',
          area: AILogArea.network,
          provider: config.provider.label,
          model: config.model,
          statusCode: response.statusCode,
          durationMs: watch.elapsedMilliseconds,
          detail: 'endpoint: $endpoint',
        );
        return const AIConnectionResult.success(
          'اتصال برقرار است و مدل پاسخ داد.',
        );
      }
      final message = persianAIError(
        response.data ?? 'error',
        statusCode: response.statusCode,
      );
      _logs.warning(
        'تست اتصال ناموفق بود (${response.statusCode})',
        area: AILogArea.network,
        provider: config.provider.label,
        model: config.model,
        statusCode: response.statusCode,
        durationMs: watch.elapsedMilliseconds,
        detail: 'endpoint: $endpoint\n$message',
      );
      return AIConnectionResult.failure(message);
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      _logs.error(
        'تست اتصال ناموفق بود: ${dioErrorTypeLabel(error.type)}',
        area: AILogArea.network,
        provider: config.provider.label,
        model: config.model,
        statusCode: status,
        durationMs: watch.elapsedMilliseconds,
        detail: describeDioException(error),
      );
      return AIConnectionResult.failure(
        persianAIError(error, statusCode: status),
      );
    }
  }

  List<Map<String, Object?>> _wireMessages(List<AIMessage> messages) {
    return [
      for (final message in messages)
        {
          'role': switch (message.role) {
            AIRole.system => 'system',
            AIRole.user => 'user',
            AIRole.assistant => 'assistant',
            AIRole.tool => 'tool',
          },
          'content': message.content,
          if (message.role == AIRole.assistant && message.toolCalls.isNotEmpty)
            'tool_calls': [
              for (final call in message.toolCalls)
                {
                  'id': call.id,
                  'type': 'function',
                  'function': {
                    'name': call.name,
                    'arguments': call.rawArguments.isEmpty
                        ? jsonEncode(call.arguments)
                        : call.rawArguments,
                  },
                },
            ],
          if (message.role == AIRole.tool) 'tool_call_id': message.toolCallId,
          if (message.role == AIRole.tool && message.name != null)
            'name': message.name,
        },
    ];
  }

  Future<String> _readErrorBody(ResponseBody? body) async {
    if (body == null) return 'unknown';
    try {
      final bytes = await body.stream.fold<List<int>>(
        <int>[],
        (previous, chunk) => previous..addAll(chunk),
      );
      final text = utf8.decode(bytes, allowMalformed: true);
      final decoded = _decode(text);
      if (decoded != null) {
        final error = decoded['error'];
        if (error is Map) return _errorMessage(error);
        if (error is String) return error;
      }
      return text.length > 300 ? text.substring(0, 300) : text;
    } on Object {
      return 'unknown';
    }
  }

  Map<String, Object?>? _decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry('$key', value));
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  String _errorMessage(Map error) {
    final message = error['message'];
    return message is String ? message : 'خطای نامشخص سرویس‌دهنده';
  }
}

/// Splits inline `<think>...</think>` blocks inside streamed `content` chunks
/// into [onThinking] and [onAnswer] callbacks, handling tags split across chunks.
class _ThinkTagSplitter {
  _ThinkTagSplitter({required this.onAnswer, required this.onThinking});

  final void Function(String text) onAnswer;
  final void Function(String text) onThinking;

  static const _openTag = '<think>';
  static const _closeTag = '</think>';

  bool _inThink = false;
  String _pending = '';

  void add(String chunk) {
    _pending += chunk;
    while (_pending.isNotEmpty) {
      final tag = _inThink ? _closeTag : _openTag;
      final index = _pending.indexOf(tag);
      if (index != -1) {
        final before = _pending.substring(0, index);
        if (before.isNotEmpty) {
          (_inThink ? onThinking : onAnswer)(before);
        }
        _pending = _pending.substring(index + tag.length);
        _inThink = !_inThink;
        continue;
      }
      final keep = _trailingPartialTagLength(_pending, tag);
      if (keep > 0) {
        final safe = _pending.substring(0, _pending.length - keep);
        if (safe.isNotEmpty) {
          (_inThink ? onThinking : onAnswer)(safe);
        }
        _pending = _pending.substring(_pending.length - keep);
      } else {
        (_inThink ? onThinking : onAnswer)(_pending);
        _pending = '';
      }
      break;
    }
  }

  void flush() {
    if (_pending.isEmpty) return;
    (_inThink ? onThinking : onAnswer)(_pending);
    _pending = '';
  }

  int _trailingPartialTagLength(String text, String tag) {
    final max = tag.length - 1;
    final limit = text.length < max ? text.length : max;
    for (var len = limit; len > 0; len--) {
      if (text.endsWith(tag.substring(0, len))) return len;
    }
    return 0;
  }
}
