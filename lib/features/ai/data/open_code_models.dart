import 'package:dio/dio.dart';
import 'package:meta/meta.dart';

import '../../../core/errors/app_exception.dart';
import '../domain/ai_models.dart';
import '../domain/ai_provider.dart';

/// One entry from the live OpenCode model catalogs.
@immutable
final class AIModelOption {
  const AIModelOption({
    required this.id,
    required this.name,
    this.supportsTools,
    this.contextWindow,
    this.supportsReasoning,
    this.reasoningEfforts = const <String>[],
    this.defaultReasoningEffort,
    this.supportsReasoningToggle,
    this.reasoningField,
    this.inputCostPerMillion,
    this.outputCostPerMillion,
    this.cacheReadCostPerMillion,
  });

  final String id;
  final String name;
  final bool? supportsTools;
  final int? contextWindow;
  final bool? supportsReasoning;
  final List<String> reasoningEfforts;
  final String? defaultReasoningEffort;
  final bool? supportsReasoningToggle;
  final String? reasoningField;

  /// Cost in USD per 1M tokens.
  final double? inputCostPerMillion;
  final double? outputCostPerMillion;
  final double? cacheReadCostPerMillion;

  bool get hasPricing =>
      inputCostPerMillion != null || outputCostPerMillion != null;

  bool get isFree =>
      hasPricing &&
      (inputCostPerMillion ?? 0) == 0 &&
      (outputCostPerMillion ?? 0) == 0;

  String? formatCostFa({bool compact = false}) {
    if (!hasPricing) return null;
    if (isFree) return 'رایگان';
    final input = _usd(inputCostPerMillion);
    final output = _usd(outputCostPerMillion);
    if (compact) {
      if (input != null && output != null) return '$input / $output (1M)';
      if (input != null) return 'ورودی $input (1M)';
      return 'خروجی $output (1M)';
    }
    final parts = <String>[
      if (input != null) 'ورودی $input',
      if (output != null) 'خروجی $output',
    ];
    return '${parts.join(' · ')} به ازای ۱M توکن';
  }

  static String? _usd(double? price) {
    if (price == null) return null;
    if (price == 0) return r'$0';
    var formatted = price.toStringAsFixed(price < 0.1 ? 3 : 2);
    if (formatted.contains('.')) {
      formatted = formatted
          .replaceFirst(RegExp(r'0+$'), '')
          .replaceFirst(RegExp(r'\.$'), '');
    }
    return '\$$formatted';
  }
}

/// Reads `https://opencode.ai/inference/v1/models` (OpenCode) or the Go
/// catalog. The public list works without a key; with a key it is filtered to
/// the models that workspace can actually call.
class OpenCodeModels {
  OpenCodeModels(this._dio);

  final Dio _dio;
  final Map<String, List<AIModelOption>> _cache = {};

  void clearCache() => _cache.clear();

  Future<List<AIModelOption>> list(AIConfig config) async {
    final endpoint = config.modelsEndpoint();
    final key = config.apiKey.trim();
    final cacheKey = '$endpoint|$key';
    if (_cache.containsKey(cacheKey)) {
      return _cache[cacheKey]!;
    }
    try {
      final response = await _dio.get<dynamic>(
        endpoint,
        options: Options(
          headers: {
            'Accept': 'application/json',
            if (key.isNotEmpty) 'Authorization': 'Bearer $key',
          },
          receiveTimeout: const Duration(seconds: 30),
          sendTimeout: const Duration(seconds: 15),
          validateStatus: (status) => status != null,
        ),
      );
      if (response.statusCode != 200) {
        throw ValidationException(
          persianAIError(
            response.data ?? 'error',
            statusCode: response.statusCode,
          ),
        );
      }
      final parsed = parseModels(response.data);
      _cache[cacheKey] = parsed;
      return parsed;
    } on DioException catch (error) {
      throw ValidationException(
        persianAIError(error, statusCode: error.response?.statusCode),
      );
    } on AppException {
      rethrow;
    } on Object {
      throw const ValidationException(
        'دریافت فهرست مدل‌های OpenCode ممکن نشد.',
      );
    }
  }

  /// Parses the OpenAI-shaped `{data: [...]}` response.
  static List<AIModelOption> parseModels(Object? payload) {
    final map = payload is Map ? payload : null;
    final data = map?['data'];
    if (data is! List) return const [];

    final seen = <String>{};
    final models = <AIModelOption>[];
    for (final raw in data) {
      if (raw is! Map) continue;
      final modelType = raw['type'];
      if (modelType is String && modelType.isNotEmpty && modelType != 'chat') {
        continue;
      }
      final id = raw['id'];
      if (id is! String || id.trim().isEmpty || !seen.add(id.trim())) {
        continue;
      }
      final name = raw['name'];
      final capabilities = raw['capabilities'];
      final tools = capabilities is Map ? capabilities['tools'] : null;
      final reasoning = capabilities is Map ? capabilities['reasoning'] : null;
      final limit = raw['limit'];
      final context = limit is Map ? limit['context'] : null;

      bool? supportsReasoning;
      bool? supportsReasoningToggle;
      String? defaultEffort;
      final efforts = <String>[];
      if (reasoning is Map) {
        if (reasoning.containsKey('supported')) {
          supportsReasoning = reasoning['supported'] == true;
        }
        if (reasoning.containsKey('toggle')) {
          supportsReasoningToggle = reasoning['toggle'] == true;
        }
        final rawEfforts = reasoning['effort'];
        if (rawEfforts is List) {
          for (final item in rawEfforts) {
            if (item is String &&
                item.trim().isNotEmpty &&
                !efforts.contains(item.trim())) {
              efforts.add(item.trim());
            }
          }
        }
        final rawDefault = reasoning['default'];
        if (rawDefault is Map &&
            rawDefault['type'] == 'effort' &&
            rawDefault['value'] is String) {
          defaultEffort = (rawDefault['value'] as String).trim();
        }
      }

      String? reasoningField;
      final api = raw['api'];
      if (api is Map) {
        final chat = api['chat-completions'];
        if (chat is Map) {
          final compat = chat['compatibility'];
          if (compat is Map && compat['reasoning_field'] is String) {
            reasoningField = (compat['reasoning_field'] as String).trim();
          }
        }
      }

      double? inputCost;
      double? outputCost;
      double? cacheReadCost;
      final cost = raw['cost'];
      if (cost is Map) {
        final textCost = cost['text'];
        if (textCost is Map) {
          final input = textCost['input'];
          if (input is Map) {
            inputCost = (input['price'] as num?)?.toDouble();
            final cache = input['cache'];
            if (cache is Map) {
              cacheReadCost = (cache['read'] as num?)?.toDouble();
            }
          }
          final output = textCost['output'];
          if (output is Map) {
            outputCost = (output['price'] as num?)?.toDouble();
          }
        }
      }

      models.add(
        AIModelOption(
          id: id.trim(),
          name: name is String && name.trim().isNotEmpty
              ? name.trim()
              : id.trim(),
          supportsTools: tools is Map && tools.containsKey('supported')
              ? tools['supported'] == true
              : null,
          contextWindow: context is int ? context : null,
          supportsReasoning: supportsReasoning,
          reasoningEfforts: List<String>.unmodifiable(efforts),
          defaultReasoningEffort: defaultEffort,
          supportsReasoningToggle: supportsReasoningToggle,
          reasoningField: reasoningField,
          inputCostPerMillion: inputCost,
          outputCostPerMillion: outputCost,
          cacheReadCostPerMillion: cacheReadCost,
        ),
      );
    }
    models.sort(
      (first, second) =>
          first.name.toLowerCase().compareTo(second.name.toLowerCase()),
    );
    return models;
  }
}
