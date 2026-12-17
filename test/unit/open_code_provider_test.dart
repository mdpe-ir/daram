import 'dart:typed_data';

import 'package:daram/features/ai/data/openai_provider.dart';
import 'package:daram/features/ai/domain/ai_models.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingAdapter implements HttpClientAdapter {
  RequestOptions? request;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    request = options;
    return ResponseBody.fromString(
      'data: [DONE]\n\n',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test(
    'OpenCode requests carry the API key and stable session header',
    () async {
      final adapter = _RecordingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final provider = OpenAICompatibleProvider(dio);
      const config = AIConfig(
        provider: AIProviderKind.openCodeGo,
        baseUrl: 'https://opencode.ai/inference/go/openai/v1',
        model: 'kimi-k3',
        apiKey: 'oc_sk_test',
      );

      await provider
          .streamChat(
            config: config,
            messages: const [AIMessage.user('سلام')],
            tools: const [],
            sessionId: 'chat-123',
          )
          .toList();

      final headers = {
        for (final entry in adapter.request!.headers.entries)
          entry.key.toLowerCase(): entry.value,
      };
      expect(headers['x-opencode-session'], 'ses_chat-123');
      expect(headers['authorization'], 'Bearer oc_sk_test');
      expect(
        adapter.request!.uri.toString(),
        'https://opencode.ai/inference/go/openai/v1/chat/completions',
      );
    },
  );

  test(
    'other OpenAI-compatible providers do not send the OpenCode header',
    () async {
      final adapter = _RecordingAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final provider = OpenAICompatibleProvider(dio);
      const config = AIConfig(
        provider: AIProviderKind.openAICompatible,
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
        apiKey: 'sk-test',
      );

      await provider
          .streamChat(
            config: config,
            messages: const [AIMessage.user('سلام')],
            tools: const [],
            sessionId: 'chat-123',
          )
          .toList();

      final headers = {
        for (final entry in adapter.request!.headers.entries)
          entry.key.toLowerCase(): entry.value,
      };
      expect(headers.containsKey('x-opencode-session'), isFalse);
    },
  );

  test(
    'OpenCode sends reasoning_effort and streams reasoning_content and think tags',
    () async {
      final sseBody = [
        'data: {"choices":[{"delta":{"reasoning_content":"فکر اول "}}]}',
        'data: {"choices":[{"delta":{"reasoning":"فکر دوم "}}]}',
        'data: {"choices":[{"delta":{"content":"<thi"}}]}',
        'data: {"choices":[{"delta":{"content":"nk>فکر سوم</think>پاسخ "}}]}',
        'data: {"choices":[{"delta":{"content":"نهایی"},"finish_reason":"stop"}]}',
        'data: [DONE]',
        '',
      ].join('\n');
      final adapter = _ScriptedStreamAdapter(sseBody);
      final dio = Dio()..httpClientAdapter = adapter;
      final provider = OpenAICompatibleProvider(dio);
      const config = AIConfig(
        provider: AIProviderKind.openCode,
        baseUrl: 'https://opencode.ai/inference/openai/v1',
        model: 'deepseek-v4.1-flash',
        apiKey: 'oc_sk_test',
        reasoningEffort: 'high',
      );

      final events = await provider
          .streamChat(
            config: config,
            messages: const [AIMessage.user('سلام')],
            tools: const [],
            sessionId: 'chat-1',
          )
          .toList();

      final body = adapter.request!.data as Map<String, Object?>;
      expect(body['reasoning_effort'], 'high');
      expect(body['max_tokens'], greaterThanOrEqualTo(8192));

      final thoughts = events.whereType<AIStreamThinking>().map((e) => e.text).join();
      final text = events.whereType<AIStreamText>().map((e) => e.text).join();
      expect(thoughts, 'فکر اول فکر دوم فکر سوم');
      expect(text, 'پاسخ نهایی');
    },
  );
}

class _ScriptedStreamAdapter implements HttpClientAdapter {
  _ScriptedStreamAdapter(this.sse);

  final String sse;
  RequestOptions? request;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    request = options;
    return ResponseBody.fromString(
      sse,
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
