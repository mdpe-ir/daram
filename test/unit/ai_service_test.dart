import 'dart:convert';

import 'sms_search_test.dart' show SearchInbox;

import 'package:daram/core/domain/enums.dart';
import 'package:daram/core/money/currency.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/accounts/data/account_repository.dart';
import 'package:daram/features/ai/data/ai_chat_service.dart';
import 'package:daram/features/ai/data/ai_provider_registry.dart';
import 'package:daram/features/ai/data/tool_executor.dart';
import 'package:daram/features/ai/data/tool_registry.dart';
import 'package:daram/features/ai/domain/ai_models.dart';
import 'package:daram/features/ai/domain/ai_provider.dart';
import 'package:daram/features/categories/data/category_repository.dart';
import 'package:daram/features/chat/data/chat_repository.dart';
import 'package:daram/features/chat/domain/chat_models.dart';
import 'package:daram/features/dashboard/data/analytics_repository.dart';
import 'package:daram/features/loans/data/loan_repository.dart';
import 'package:daram/features/sms/data/sms_review_repository.dart';
import 'package:daram/features/transactions/data/operation_repository.dart';
import 'package:daram/features/transactions/data/transaction_repository.dart';
import 'package:daram/features/assets/data/asset_repository.dart';
import 'package:daram/features/obligations/data/obligation_repository.dart';
import 'package:daram/features/transactions/data/transfer_repository.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _ScriptedProvider implements AIProvider {
  _ScriptedProvider(this.scripts);

  final List<List<AIStreamEvent>> scripts;
  int calls = 0;
  List<AIMessage>? lastMessages;

  @override
  Stream<AIStreamEvent> streamChat({
    required AIConfig config,
    required List<AIMessage> messages,
    required List<ToolDefinition> tools,
    String? sessionId,
  }) async* {
    lastMessages = List<AIMessage>.of(messages);
    final script = scripts[calls.clamp(0, scripts.length - 1)];
    calls++;
    for (final event in script) {
      yield event;
    }
  }

  @override
  Future<AIConnectionResult> testConnection(AIConfig config) async =>
      const AIConnectionResult.success('ok');
}

class _FakeRegistry extends AIProviderRegistry {
  _FakeRegistry(this.provider) : super(Dio());

  final AIProvider provider;

  @override
  AIProvider forKind(AIProviderKind kind) => provider;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late ToolExecutor executor;
  late ToolRegistry tools;
  late SearchInbox inbox;

  setUp(() async {
    db = AppDatabase.memory();
    final operations = OperationRepository(db);
    final categories = CategoryRepository(db);
    await categories.ensureDefaults();
    final accounts = AccountRepository(db, operations);
    await accounts.create(
      bankId: 'mellat',
      bankName: 'بانک ملت',
      accountName: 'حساب ملت',
      accountType: AccountType.bank,
      initialBalance: Rial.fromToman(1000000),
      operationId: 'op-account',
    );
    final transactions = TransactionRepository(db, operations);
    final loans = LoanRepository(db, operations);
    tools = await ToolRegistry.load(rootBundle);
    executor = ToolExecutor(
      registry: tools,
      accounts: accounts,
      categories: categories,
      transactions: transactions,
      loans: loans,
      analytics: AnalyticsRepository(db, accounts, transactions, loans),
      sms: SmsReviewRepository(db, transactions),
      smsInbox: inbox = SearchInbox(),
      chat: ChatRepository(db),
      assets: AssetRepository(db),
      obligations: ObligationRepository(db),
      transfers: TransferRepository(db, operations),
    );
  });

  tearDown(() async => db.close());

  AIConfig config(AIToolMode mode) => AIConfig(
    provider: AIProviderKind.openAICompatible,
    baseUrl: 'https://example.com/v1',
    model: 'test',
    apiKey: 'sk-test',
    toolMode: mode,
  );

  Future<List<ChatRunEvent>> runSearch(
    _ScriptedProvider provider,
    AIToolMode mode,
  ) =>
      AIChatService(
            providers: _FakeRegistry(provider),
            tools: tools,
            executor: executor,
          )
          .run(
            config: config(mode),
            systemPrompt: 'test',
            history: const [],
            userMessage: 'این پنج مورد رو بررسی کن',
            sessionId: 'session-1',
            defaultCurrency: CurrencyUnit.toman,
          )
          .toList();

  for (final mode in AIToolMode.values) {
    test(
      'a promise to search after tool results is not a final answer in ${mode.name}',
      () async {
        final provider = _ScriptedProvider([
          [
            if (mode == AIToolMode.native)
              const AIStreamToolCalls([
                ToolCall(
                  id: 's',
                  name: 'search_sms',
                  arguments: {'sender': 'BANK'},
                ),
              ])
            else
              const AIStreamText(
                '{"message":"","actions":[{"tool":"search_sms","arguments":{"sender":"BANK"}}]}',
              ),
          ],
          [
            AIStreamText(
              mode == AIToolMode.native
                  ? 'با بازهٔ دقیق‌تر دوباره جست‌وجو می‌کنم.'
                  : '{"message":"با بازهٔ دقیق‌تر دوباره جست‌وجو می‌کنم.","actions":[]}',
            ),
          ],
          [
            AIStreamText(
              mode == AIToolMode.native
                  ? 'فقط یک مورد پیدا شد.'
                  : '{"message":"فقط یک مورد پیدا شد.","actions":[]}',
            ),
          ],
        ]);
        final events = await runSearch(provider, mode);
        expect(
          events.whereType<ChatRunCompleted>().single.text,
          'فقط یک مورد پیدا شد.',
        );
        expect(inbox.reads, 1);
      },
    );
    test(
      'five successive SMS searches return all results before the final answer in ${mode.name}',
      () async {
        final provider = _ScriptedProvider([
          for (var i = 1; i <= 5; i++)
            [
              if (mode == AIToolMode.native) ...[
                const AIStreamText('جست‌وجو می‌کنم'),
                AIStreamToolCalls([
                  ToolCall(
                    id: 'q$i',
                    name: 'search_sms',
                    arguments: {'sender': 'BANK$i'},
                  ),
                ]),
              ] else
                AIStreamText(
                  '{"message":"","actions":[{"tool":"search_sms","arguments":{"sender":"BANK$i"}}]}',
                ),
            ],
          [
            AIStreamText(
              mode == AIToolMode.native
                  ? 'نتیجهٔ پنج مورد'
                  : '{"message":"نتیجهٔ پنج مورد","actions":[]}',
            ),
          ],
        ]);
        final events = await runSearch(provider, mode);
        expect(inbox.reads, 5);
        expect(provider.calls, 6);
        expect(
          events.whereType<ChatRunCompleted>().single.text,
          'نتیجهٔ پنج مورد',
        );
        expect(
          events.whereType<ChatRunStatus>().where(
            (e) => e.label.contains('جست‌وجوی پیامک'),
          ),
          hasLength(5),
        );
        expect(
          provider.lastMessages!.where((m) => m.content.contains('"results"')),
          hasLength(5),
        );
      },
    );
    test('chat limits and feeds back SMS searches in ${mode.name}', () async {
      final args = ['BANK', 'BANK', for (var i = 0; i < 12; i++) 'OTHER$i'];
      final provider = _ScriptedProvider([
        [
          if (mode == AIToolMode.native)
            AIStreamToolCalls([
              for (final (i, s) in args.indexed)
                ToolCall(
                  id: 'q$i',
                  name: 'search_sms',
                  arguments: {'sender': s},
                ),
            ])
          else
            AIStreamText(
              jsonEncode({
                'message': '',
                'actions': [
                  for (final s in args)
                    {
                      'tool': 'search_sms',
                      'arguments': {'sender': s},
                    },
                ],
              }),
            ),
        ],
        [
          AIStreamText(
            mode == AIToolMode.native
                ? 'اسنپ'
                : '{"message":"اسنپ","actions":[]}',
          ),
        ],
      ]);
      final events =
          await AIChatService(
                providers: _FakeRegistry(provider),
                tools: tools,
                executor: executor,
              )
              .run(
                config: config(mode),
                systemPrompt: 'system',
                history: const [],
                userMessage: 'پیامک خرید',
                sessionId: 'session-1',
                defaultCurrency: CurrencyUnit.toman,
              )
              .toList();
      expect(inbox.reads, 10);
      expect(
        provider.lastMessages!.map((m) => m.content).join(),
        contains('اسنپ فود'),
      );
      expect(
        events.whereType<ChatRunCompleted>().single.text,
        contains('اسنپ'),
      );
    });
  }
  test(
    'native tool loop executes the draft and continues the conversation',
    () async {
      final provider = _ScriptedProvider([
        [
          const AIStreamText('ثبت می‌کنم. '),
          AIStreamToolCalls([
            const ToolCall(
              id: 'call-1',
              name: 'add_transaction',
              arguments: {
                'type': 'expense',
                'amount': 250000,
                'amount_unit': 'toman',
                'date': '1405/08/15',
                'category': 'خوراک و رستوران',
                'account': 'ملت',
                'description': 'ناهار',
              },
            ),
          ]),
          const AIStreamDone(finishReason: 'tool_calls'),
        ],
        [
          const AIStreamText('پیش‌نویس ناهار آماده است؛ تأیید می‌کنی؟'),
          const AIStreamDone(finishReason: 'stop'),
        ],
      ]);
      final service = AIChatService(
        providers: _FakeRegistry(provider),
        tools: tools,
        executor: executor,
      );

      final events = await service
          .run(
            config: config(AIToolMode.native),
            systemPrompt: 'system',
            history: const [],
            userMessage: 'امروز ۲۵۰ هزار تومان ناهار خوردم',
            sessionId: 'session-1',
            defaultCurrency: CurrencyUnit.toman,
          )
          .toList();

      final completed = events.whereType<ChatRunCompleted>().single;
      expect(completed.actions, hasLength(1));
      expect(completed.actions.single.actionType, 'add_transaction');
      expect(completed.text, contains('پیش‌نویس ناهار'));
      expect(provider.calls, 2);
      // Still only a draft: no financial rows exist yet.
      expect(await db.select(db.transactions).get(), isEmpty);
    },
  );

  test(
    'last tool round gets a final synthesis without executing more tools',
    () async {
      final provider = _ScriptedProvider([
        for (var i = 0; i < 10; i++)
          [
            AIStreamToolCalls([
              ToolCall(
                id: '$i',
                name: 'search_sms',
                arguments: {'sender': 'S$i'},
              ),
            ]),
          ],
        [const AIStreamText('جمع‌بندی')],
      ]);
      final events = await runSearch(provider, AIToolMode.native);
      expect(events.whereType<ChatRunCompleted>().single.text, 'جمع‌بندی');
      expect(inbox.reads, 10);
      expect(
        provider.lastMessages!.where((m) => m.role == AIRole.tool),
        hasLength(10),
      );
    },
  );

  test(
    'empty reply after a tool retries synthesis without repeating the call',
    () async {
      final provider = _ScriptedProvider([
        [
          const AIStreamToolCalls([
            ToolCall(
              id: '1',
              name: 'search_sms',
              arguments: {'sender': 'BANK'},
            ),
          ]),
        ],
        [const AIStreamDone()],
        [const AIStreamText('اسنپ')],
      ]);
      final events = await runSearch(provider, AIToolMode.native);
      expect(events.whereType<ChatRunCompleted>().single.text, 'اسنپ');
      expect(inbox.reads, 1);
      expect(provider.calls, 3);
    },
  );

  test('quoted replies stay visible in the model history', () async {
    final provider = _ScriptedProvider([
      [const AIStreamText('باشه.'), const AIStreamDone()],
    ]);
    final service = AIChatService(
      providers: _FakeRegistry(provider),
      tools: tools,
      executor: executor,
    );
    final history = [
      ChatMessage(
        id: 'm1',
        sessionId: 'session-1',
        role: ChatRole.user,
        content: 'ناهار ۲۵۰ هزار تومان بود',
        type: ChatMessageType.text,
        metadata: const {'replyToPreview': 'پیش‌نویس ناهار'},
        createdAt: DateTime.utc(2026, 11, 6, 10),
      ),
      ChatMessage(
        id: 'm2',
        sessionId: 'session-1',
        role: ChatRole.user,
        content: 'تأییدش کن',
        type: ChatMessageType.text,
        metadata: const {
          'smsFocusLabel': 'پاسخ به پیشنهاد · پارکینگ',
          'smsReplyTo': 'sms-1',
        },
        createdAt: DateTime.utc(2026, 11, 6, 11),
      ),
    ];

    await service
        .run(
          config: config(AIToolMode.native),
          systemPrompt: 'system',
          history: history,
          userMessage: 'خب؟',
          sessionId: 'session-1',
          defaultCurrency: CurrencyUnit.toman,
        )
        .toList();

    final sent = provider.lastMessages!;
    expect(
      sent.any(
        (message) =>
            message.role == AIRole.user &&
            message.content.contains('«پاسخ به پیام: پیش‌نویس ناهار»'),
      ),
      isTrue,
    );
    expect(
      sent.any(
        (message) => message.content.contains(
          '«پاسخ به کارت پیامکی: پاسخ به پیشنهاد · پارکینگ»',
        ),
      ),
      isTrue,
    );
  });

  test(
    'structured context snapshots are rendered in provider history',
    () async {
      final provider = _ScriptedProvider([
        [const AIStreamText('باشه.'), const AIStreamDone()],
      ]);
      final service = AIChatService(
        providers: _FakeRegistry(provider),
        tools: tools,
        executor: executor,
      );
      final history = [
        ChatMessage(
          id: 'u1',
          sessionId: 'session-1',
          role: ChatRole.user,
          content: 'سؤال قبلی',
          type: ChatMessageType.text,
          metadata: const {
            'replyToContext': 'REPLY_CONTEXT_SNAPSHOT',
            'smsFocusContext': 'SMS_FOCUS_SNAPSHOT',
          },
          createdAt: DateTime.utc(2026, 11, 6, 10),
        ),
        ChatMessage(
          id: 'a1',
          sessionId: 'session-1',
          role: ChatRole.assistant,
          content: 'پاسخ قبلی',
          type: ChatMessageType.text,
          metadata: const {
            'smsSuggestionSummaries': [
              '- suggestion_id: `sms-1` | توضیح: پارکینگ',
            ],
            'pendingActionSummaries': [
              '- action_id: `action-1` | عنوان: هزینه جدید',
            ],
            'reports': [
              {'title': 'گزارش قبلی'},
            ],
          },
          createdAt: DateTime.utc(2026, 11, 6, 11),
        ),
      ];

      await service
          .run(
            config: config(AIToolMode.native),
            systemPrompt: 'system',
            history: history,
            userMessage: 'سؤال جدید',
            sessionId: 'session-1',
            defaultCurrency: CurrencyUnit.toman,
          )
          .toList();

      final sent = provider.lastMessages!;
      expect(sent.map((message) => message.role).toList(), [
        AIRole.system,
        AIRole.user,
        AIRole.assistant,
        AIRole.user,
      ]);
      expect(sent[0].content, 'system');
      expect(sent[1].content, contains('REPLY_CONTEXT_SNAPSHOT'));
      expect(sent[1].content, contains('SMS_FOCUS_SNAPSHOT'));
      expect(sent[1].content, contains('سؤال قبلی'));
      expect(sent[2].content, contains('sms-1'));
      expect(sent[2].content, contains('پارکینگ'));
      expect(sent[2].content, contains('action-1'));
      expect(sent[2].content, contains('هزینه جدید'));
      expect(sent[2].content, contains('گزارش قبلی'));
      expect(sent[3].content, 'سؤال جدید');
    },
  );

  test('consecutive user messages merge into one history message', () async {
    final provider = _ScriptedProvider([
      [const AIStreamText('باشه.'), const AIStreamDone()],
    ]);
    final service = AIChatService(
      providers: _FakeRegistry(provider),
      tools: tools,
      executor: executor,
    );
    final history = [
      ChatMessage(
        id: 'u1',
        sessionId: 'session-1',
        role: ChatRole.user,
        content: 'پیام اول',
        type: ChatMessageType.text,
        metadata: const {'replyToContext': 'REPLY_CONTEXT_ONE'},
        createdAt: DateTime.utc(2026, 11, 6, 10),
      ),
    ];

    await service
        .run(
          config: config(AIToolMode.native),
          systemPrompt: 'system',
          history: history,
          userMessage: 'پیام فعلی',
          sessionId: 'session-1',
          defaultCurrency: CurrencyUnit.toman,
        )
        .toList();

    final sent = provider.lastMessages!;
    expect(sent, hasLength(2));
    expect(sent[0].role, AIRole.system);
    expect(sent[1].role, AIRole.user);
    expect(sent[1].content, contains('REPLY_CONTEXT_ONE'));
    expect(sent[1].content, contains('پیام اول'));
    expect(sent[1].content, contains('پیام فعلی'));
    expect(sent[1].content, contains('پیام اول\n\nپیام فعلی'));
  });

  test('JSON fallback parses the envelope and creates a draft', () async {
    final envelope = {
      'message': 'هزینه ناهار آماده شد؛ تأیید می‌کنی؟',
      'actions': [
        {
          'tool': 'add_transaction',
          'arguments': {
            'type': 'expense',
            'amount': 250000,
            'amount_unit': 'toman',
            'date': '2026-11-06',
            'category': 'خوراک و رستوران',
            'account': 'حساب ملت',
          },
        },
      ],
    };
    final provider = _ScriptedProvider([
      [
        AIStreamText('```json\n${jsonEncode(envelope)}\n```'),
        const AIStreamDone(),
      ],
    ]);
    final service = AIChatService(
      providers: _FakeRegistry(provider),
      tools: tools,
      executor: executor,
    );

    final events = await service
        .run(
          config: config(AIToolMode.json),
          systemPrompt: 'system',
          history: const [],
          userMessage: 'ناهار',
          sessionId: 'session-1',
          defaultCurrency: CurrencyUnit.toman,
        )
        .toList();
    final completed = events.whereType<ChatRunCompleted>().single;
    expect(completed.text, contains('هزینه ناهار'));
    expect(completed.actions, hasLength(1));
    expect(completed.actions.single.payload['amountRial'], 2500000);
  });

  test(
    'JSON returns calculator results to the model before completing',
    () async {
      final provider = _ScriptedProvider([
        [
          const AIStreamText(
            '{"message":"","actions":[{"tool":"calculate","arguments":{"expression":"12+13"}}]}',
          ),
        ],
        [const AIStreamText('{"message":"جواب ۲۵ است","actions":[]}')],
      ]);
      final events = await runSearch(provider, AIToolMode.json);
      expect(provider.calls, 2);
      expect(provider.lastMessages!.last.content, contains('25'));
      expect(events.whereType<ChatRunCompleted>().single.text, contains('۲۵'));
    },
  );

  test('JSON fallback retries once after malformed output', () async {
    final valid = jsonEncode({'message': 'آماده است.', 'actions': const []});
    final provider = _ScriptedProvider([
      [const AIStreamText('this is not json'), const AIStreamDone()],
      [AIStreamText(valid), const AIStreamDone()],
    ]);
    final service = AIChatService(
      providers: _FakeRegistry(provider),
      tools: tools,
      executor: executor,
    );
    final events = await service
        .run(
          config: config(AIToolMode.json),
          systemPrompt: 'system',
          history: const [],
          userMessage: 'سلام',
          sessionId: 'session-1',
          defaultCurrency: CurrencyUnit.toman,
        )
        .toList();
    expect(provider.calls, 2);
    expect(events.whereType<ChatRunCompleted>().single.text, 'آماده است.');
  });

  test('a missing API key fails before any network call', () async {
    final provider = _ScriptedProvider([
      [const AIStreamDone()],
    ]);
    final service = AIChatService(
      providers: _FakeRegistry(provider),
      tools: tools,
      executor: executor,
    );
    final events = await service
        .run(
          config: const AIConfig(
            provider: AIProviderKind.openAICompatible,
            baseUrl: 'https://example.com/v1',
            model: 'test',
            apiKey: '',
          ),
          systemPrompt: 'system',
          history: const [],
          userMessage: 'سلام',
          sessionId: 'session-1',
          defaultCurrency: CurrencyUnit.toman,
        )
        .toList();
    expect(events.single, isA<ChatRunFailed>());
    expect(provider.calls, 0);
  });

  test('native loop forwards SMS suggestion ids for chat cards', () async {
    final account = (await db.select(db.accounts).get()).single;
    await db
        .into(db.smsSuggestions)
        .insert(
          SmsSuggestionsCompanion.insert(
            id: 'sms-ai-1',
            sender: '1001',
            receivedAt: DateTime.utc(2026, 11, 6, 10),
            template: 'برداشت: [n0] ریال',
            payload: jsonEncode({
              'type': 'expense',
              'amountRial': 2000000,
              'accountId': account.id,
              'accountName': account.accountName,
              'categoryId': 'cat_food',
              'categoryName': 'خوراک و رستوران',
              'date': '2026-11-06',
              'description': 'پارکینگ',
            }),
            status: const Value('pending'),
          ),
        );
    final provider = _ScriptedProvider([
      [
        AIStreamToolCalls([
          const ToolCall(
            id: 'sms-call',
            name: 'review_sms_suggestions',
            arguments: {},
          ),
        ]),
        const AIStreamDone(finishReason: 'tool_calls'),
      ],
      [
        const AIStreamText('این پیشنهاد را ببین و بگو تأیید می‌کنی یا نه.'),
        const AIStreamDone(finishReason: 'stop'),
      ],
    ]);
    final service = AIChatService(
      providers: _FakeRegistry(provider),
      tools: tools,
      executor: executor,
    );

    final events = await service
        .run(
          config: config(AIToolMode.native),
          systemPrompt: 'system',
          history: const [],
          userMessage: 'پیامک‌ها را نشانم بده',
          sessionId: 'session-1',
          defaultCurrency: CurrencyUnit.toman,
        )
        .toList();
    final completed = events.whereType<ChatRunCompleted>().single;
    expect(completed.smsSuggestionIds, ['sms-ai-1']);
    expect(completed.text, contains('تأیید'));
    expect(completed.actions, isEmpty);
    expect(await db.select(db.transactions).get(), isEmpty);
  });

  test('review_sms_suggestions filters by date so cards match text', () async {
    final account = (await db.select(db.accounts).get()).single;
    await db
        .into(db.smsSuggestions)
        .insert(
          SmsSuggestionsCompanion.insert(
            id: 'sms-yesterday',
            sender: '1001',
            receivedAt: DateTime.utc(2026, 11, 5, 10),
            template: 'برداشت: [n0] ریال',
            payload: jsonEncode({
              'type': 'expense',
              'amountRial': 1500000,
              'accountId': account.id,
              'accountName': account.accountName,
              'date': '2026-11-05',
              'description': 'خرید دیروز',
            }),
            status: const Value('pending'),
          ),
        );
    await db
        .into(db.smsSuggestions)
        .insert(
          SmsSuggestionsCompanion.insert(
            id: 'sms-today',
            sender: '1001',
            receivedAt: DateTime.utc(2026, 11, 6, 10),
            template: 'برداشت: [n0] ریال',
            payload: jsonEncode({
              'type': 'expense',
              'amountRial': 3000000,
              'accountId': account.id,
              'accountName': account.accountName,
              'date': '2026-11-06',
              'description': 'خرید امروز',
            }),
            status: const Value('pending'),
          ),
        );

    final result = await executor.execute(
      const ToolCall(
        id: 'call-filter',
        name: 'review_sms_suggestions',
        arguments: {'date': '2026-11-05'},
      ),
      sessionId: 'session-1',
      defaultCurrency: CurrencyUnit.toman,
    );
    expect(result.ok, isTrue);
    expect(result.smsSuggestionIds, ['sms-yesterday']);
    final decoded = jsonDecode(result.content) as Map<String, Object?>;
    expect(decoded['count'], 1);
    expect(decoded['total_open'], 2);
  });

  test(
    'native loop streams thinking tokens separately from answer text',
    () async {
      final provider = _ScriptedProvider([
        [
          const AIStreamThinking('ابتدا '),
          const AIStreamThinking('محاسبه می‌کنم.'),
          const AIStreamText('پاسخ نهایی '),
          const AIStreamText('آماده است.'),
          const AIStreamDone(finishReason: 'stop'),
        ],
      ]);
      final service = AIChatService(
        providers: _FakeRegistry(provider),
        tools: tools,
        executor: executor,
      );

      final events = await service
          .run(
            config: config(AIToolMode.native),
            systemPrompt: 'system',
            history: const [],
            userMessage: 'سلام',
            sessionId: 'session-1',
            defaultCurrency: CurrencyUnit.toman,
          )
          .toList();

      final thinking = events
          .whereType<ChatRunThinking>()
          .map((e) => e.text)
          .join();
      final streamed = events
          .whereType<ChatRunText>()
          .map((e) => e.text)
          .join();
      final completed = events.whereType<ChatRunCompleted>().single;
      expect(thinking, 'ابتدا محاسبه می‌کنم.');
      expect(streamed, 'پاسخ نهایی آماده است.');
      expect(completed.thinking, 'ابتدا محاسبه می‌کنم.');
      expect(completed.text, 'پاسخ نهایی آماده است.');
    },
  );

  test(
    'get_market_rates returns live prices and converts accurately',
    () async {
      final fakeNow = DateTime.utc(2026, 12, 5, 12);
      final marketExecutor = ToolExecutor(
        registry: tools,
        accounts: AccountRepository(db, OperationRepository(db)),
        categories: CategoryRepository(db),
        transactions: TransactionRepository(db, OperationRepository(db)),
        loans: LoanRepository(db, OperationRepository(db)),
        analytics: AnalyticsRepository(
          db,
          AccountRepository(db, OperationRepository(db)),
          TransactionRepository(db, OperationRepository(db)),
          LoanRepository(db, OperationRepository(db)),
        ),
        sms: SmsReviewRepository(
          db,
          TransactionRepository(db, OperationRepository(db)),
        ),
        chat: ChatRepository(db),
        assets: AssetRepository(db),
        obligations: ObligationRepository(db),
        transfers: TransferRepository(db, OperationRepository(db)),
        marketSnapshot: ({bool forceRefresh = false}) async => (
          fetchedAt: fakeNow,
          quotes: [
            (
              kind: 'fiat',
              symbol: 'USD',
              priceRial: Rial(800000),
              buyRial: Rial(790000),
              sellRial: Rial(800000),
              updatedAt: fakeNow,
              source: 'bonbast',
            ),
            (
              kind: 'goldGram',
              symbol: 'GOL18',
              priceRial: Rial(50000000),
              buyRial: null,
              sellRial: Rial(50000000),
              updatedAt: fakeNow,
              source: 'bonbast',
            ),
            (
              kind: 'crypto',
              symbol: 'BTC',
              priceRial: Rial(80000000000),
              buyRial: null,
              sellRial: null,
              updatedAt: fakeNow,
              source: 'tetherland',
            ),
          ],
        ),
      );

      final quotesResult = await marketExecutor.execute(
        const ToolCall(
          id: 'rate-1',
          name: 'get_market_rates',
          arguments: {
            'symbols': ['دلار', 'طلای ۱۸ عیار', 'بیت‌کوین'],
          },
        ),
        sessionId: 'session-1',
        defaultCurrency: CurrencyUnit.toman,
      );
      expect(quotesResult.ok, isTrue);
      final quotesJson =
          jsonDecode(quotesResult.content) as Map<String, Object?>;
      final quotes = quotesJson['quotes'] as List<Object?>;
      expect(quotes, hasLength(3));
      expect((quotes.first as Map)['price_display'], '۸۰,۰۰۰ تومان');

      final convResult = await marketExecutor.execute(
        const ToolCall(
          id: 'rate-2',
          name: 'get_market_rates',
          arguments: {
            'convert': {'amount': 0.05, 'from': 'BTC', 'to': 'USD'},
          },
        ),
        sessionId: 'session-1',
        defaultCurrency: CurrencyUnit.toman,
      );
      expect(convResult.ok, isTrue);
      final convJson = jsonDecode(convResult.content) as Map<String, Object?>;
      final conversion = convJson['conversion'] as Map<String, Object?>;
      expect(conversion['converted_amount'], 5000);
      expect(conversion['value_display'], '۴۰۰,۰۰۰,۰۰۰ تومان');

      final tomanToGold = await marketExecutor.execute(
        const ToolCall(
          id: 'rate-3',
          name: 'get_market_rates',
          arguments: {
            'convert': {'amount': 10000000, 'from': 'تومان', 'to': 'طلا'},
          },
        ),
        sessionId: 'session-1',
        defaultCurrency: CurrencyUnit.toman,
      );
      expect(tomanToGold.ok, isTrue);
      final goldConv =
          (jsonDecode(tomanToGold.content) as Map)['conversion'] as Map;
      expect(goldConv['converted_amount'], 2);
    },
  );
}
