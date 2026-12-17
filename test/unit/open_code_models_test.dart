import 'package:daram/features/ai/data/open_code_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses names, ids, context and tool support from the catalog', () {
    final models = OpenCodeModels.parseModels({
      'object': 'list',
      'data': [
        {
          'id': 'kimi-k3',
          'name': 'Kimi K3',
          'limit': {'context': 262144},
          'capabilities': {
            'tools': {'supported': true},
          },
        },
        {
          'id': 'glm-5.3',
          'name': 'GLM 5.3',
          'capabilities': {
            'tools': {'supported': false},
          },
        },
        {'id': 'kimi-k3', 'name': 'Duplicate'},
        {'name': 'No id'},
        'not-a-model',
      ],
    });

    expect(models, hasLength(2));
    expect(models.first.id, 'glm-5.3');
    expect(models.first.supportsTools, isFalse);
    expect(models.first.contextWindow, isNull);
    expect(models.last.id, 'kimi-k3');
    expect(models.last.name, 'Kimi K3');
    expect(models.last.supportsTools, isTrue);
    expect(models.last.contextWindow, 262144);
  });

  test('an invalid payload yields an empty catalog', () {
    expect(OpenCodeModels.parseModels(null), isEmpty);
    expect(OpenCodeModels.parseModels({'data': 'nope'}), isEmpty);
  });

  test('parses reasoning efforts, compatibility field, and token costs', () {
    final models = OpenCodeModels.parseModels({
      'data': [
        {
          'id': 'deepseek-v4.1-flash',
          'name': 'DeepSeek V4.1 Flash',
          'type': 'chat',
          'capabilities': {
            'tools': {'supported': true},
            'reasoning': {
              'supported': true,
              'toggle': true,
              'effort': ['low', 'high', 'max'],
              'default': {'type': 'effort', 'value': 'high'},
            },
          },
          'cost': {
            'text': {
              'input': {
                'price': 0.15,
                'cache': {'read': 0.003},
              },
              'output': {'price': 0.6},
            },
          },
          'api': {
            'chat-completions': {
              'compatibility': {'reasoning_field': 'reasoning_content'},
            },
          },
        },
        {
          'id': 'big-pickle',
          'name': 'Big Pickle',
          'type': 'chat',
          'cost': {
            'text': {
              'input': {'price': 0},
              'output': {'price': 0},
            },
          },
        },
        {
          'id': 'text-embedding-3-small',
          'name': 'Embedding',
          'type': 'embedding',
        },
      ],
    });

    expect(models, hasLength(2));
    final pickle = models.first;
    expect(pickle.id, 'big-pickle');
    expect(pickle.isFree, isTrue);
    expect(pickle.formatCostFa(), 'رایگان');

    final deepseek = models.last;
    expect(deepseek.supportsReasoning, isTrue);
    expect(deepseek.supportsReasoningToggle, isTrue);
    expect(deepseek.reasoningEfforts, ['low', 'high', 'max']);
    expect(deepseek.defaultReasoningEffort, 'high');
    expect(deepseek.reasoningField, 'reasoning_content');
    expect(deepseek.inputCostPerMillion, 0.15);
    expect(deepseek.outputCostPerMillion, 0.6);
    expect(deepseek.cacheReadCostPerMillion, 0.003);
    expect(deepseek.isFree, isFalse);
    expect(deepseek.formatCostFa(compact: true), r'$0.15 / $0.6 (1M)');
  });
}
