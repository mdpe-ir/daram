import 'dart:convert';

import 'package:daram/app/app.dart';
import 'package:daram/app/app_providers.dart';
import 'package:daram/app/theme/daram_theme.dart';
import 'package:daram/core/domain/enums.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/ai/data/ai_provider_registry.dart';
import 'package:daram/features/ai/domain/ai_models.dart';
import 'package:daram/features/ai/domain/ai_provider.dart';
import 'package:daram/features/chat/data/chat_repository.dart';
import 'package:daram/features/chat/domain/chat_models.dart';
import 'package:daram/features/chat/presentation/chat_controller.dart';
import 'package:daram/features/chat/presentation/sms_chat_focus_controller.dart';
import 'package:daram/features/chat/presentation/sms_suggestion_cards.dart';
import 'package:daram/features/settings/data/settings_repository.dart';
import 'package:daram/features/sms/presentation/sms_controller.dart';
import 'package:daram/features/transactions/domain/transaction_record.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/test_key_store.dart';

class _AutoSuggestProvider implements AIProvider {
  List<AIMessage>? lastMessages;

  @override
  Stream<AIStreamEvent> streamChat({
    required AIConfig config,
    required List<AIMessage> messages,
    required List<ToolDefinition> tools,
    String? sessionId,
  }) async* {
    lastMessages = messages;
    yield const AIStreamText(
      '{"type":"expense","categoryId":"cat_transport","description":"پارکینگ"}',
    );
    yield const AIStreamDone();
  }

  @override
  Future<AIConnectionResult> testConnection(AIConfig config) async =>
      const AIConnectionResult.success('ok');
}

class _FakeAiRegistry extends AIProviderRegistry {
  _FakeAiRegistry(this.provider) : super(Dio());

  final AIProvider provider;

  @override
  AIProvider forKind(AIProviderKind kind) => provider;
}

void main() {
  testWidgets(
    'reviews and confirms a matched SMS from chat on a small screen',
    (tester) async {
      tester.view.physicalSize = const Size(375, 812);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final now = DateTime.now().millisecondsSinceEpoch;
      final calls = <String>[];
      const channel = MethodChannel('ir.daram.daram/sms');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return switch (call.method) {
          'hasPermission' => true,
          'observe' => null,
          'messages' => [
            {
              'id': 1,
              'sender': '1001',
              'date': now,
              'body': 'برداشت: ۲۰۰٬۰۰۰ ریال',
            },
            {
              'id': 2,
              'sender': '1002',
              'date': now,
              'body': 'صورتحساب پارکینگ: ۲۰٬۰۰۰ تومان',
            },
            {
              'id': 4,
              'sender': '1004',
              'date': now,
              'body': 'بانک ملت\nواریز: ۳۰۰٬۰۰۰ ریال',
            },
            {
              'id': 3,
              'sender': '1001',
              'date': now,
              'body': 'رمز دوم: ۹۹۹۹۹ مبلغ: ۲۰۰٬۰۰۰ ریال',
            },
          ],
          _ => throw MissingPluginException(call.method),
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      SharedPreferences.setMockInitialValues({
        'settings.onboarding_complete': true,
        'sms.enabled': true,
      });
      final settings = SettingsRepository(
        await SharedPreferences.getInstance(),
        TestKeyStore(''),
      );
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          settingsRepositoryProvider.overrideWithValue(settings),
        ],
      );
      addTearDown(container.dispose);
      await container.read(categoryRepositoryProvider).ensureDefaults();
      final account = await container
          .read(accountRepositoryProvider)
          .create(
            bankId: 'mellat',
            bankName: 'بانک ملت',
            accountName: 'ملت',
            accountType: AccountType.bank,
            initialBalance: Rial.zero,
            operationId: 'seed-account',
          );
      await container.read(smsReviewRepositoryProvider).setSenders(account.id, {
        '1001',
      }, includeHistory: true);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const DaramApp(),
        ),
      );
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(calls, containsAll(['observe', 'messages']));

      await tester.tap(find.byTooltip('بازبینی پیامک‌ها'));
      await tester.pumpAndSettle();
      expect(find.text('پارکینگ'), findsOneWidget);
      expect(find.text('با پیامک مرتبط تطبیق داده شد.'), findsOneWidget);
      expect(find.text('تأیید'), findsOneWidget);
      expect(find.text('پیشنهاد خودکار'), findsOneWidget);
      await tester.ensureVisible(find.text('پیشنهاد خودکار'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('پیشنهاد خودکار'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'برای پیشنهاد خودکار اول سرویس هوش مصنوعی را در تنظیمات فعال کن.',
        ),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('تأیید'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('تأیید'));
      await tester.pumpAndSettle();
      expect(find.text('پیشنهاد تازه‌ای برای بازبینی نداری.'), findsOneWidget);
      final records = await container
          .read(transactionRepositoryProvider)
          .list(const TransactionFilter());
      expect(records.single.amountRial, Rial(200000));
      expect(records.single.description, 'پارکینگ');
      final conversation = find.text('گفتگو دربارهٔ سرشماره‌ها');
      await tester.ensureVisible(conversation);
      await tester.tap(conversation);
      await tester.pumpAndSettle();
      final sample = find.text('بانک ملت\nواریز: ۳۰۰٬۰۰۰ ریال');
      expect(sample, findsOneWidget);
      await tester.tap(find.byTooltip('حذف پیشنهاد'));
      await tester.pumpAndSettle();
      expect(sample, findsNothing);

      final previousReads = calls.where((name) => name == 'messages').length;
      await tester.tap(find.text('بررسی دوباره'));
      await tester.pumpAndSettle();
      expect(
        calls.where((name) => name == 'messages'),
        hasLength(previousReads + 1),
      );
      expect(sample, findsNothing);
      expect(
        find.text('فعلاً سرشمارهٔ بانکی تازه‌ای پیدا نکردم.'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'SMS panel keeps several rows compact and confirms from details',
    (tester) async {
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final db = AppDatabase.memory();
      addTearDown(db.close);
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      await container.read(categoryRepositoryProvider).ensureDefaults();
      final account = await container
          .read(accountRepositoryProvider)
          .create(
            bankId: 'mellat',
            bankName: 'بانک ملت',
            accountName: 'حساب ملت',
            accountType: AccountType.bank,
            initialBalance: Rial.zero,
            operationId: 'seed-sms-account',
          );
      Future<void> seed(String id, String description, int amountRial) => db
          .into(db.smsSuggestions)
          .insert(
            SmsSuggestionsCompanion.insert(
              id: id,
              sender: '1001',
              receivedAt: DateTime.utc(2026, 11, 6, 10),
              template: 'برداشت: [n0] ریال',
              payload: jsonEncode({
                'type': 'expense',
                'amountRial': amountRial,
                'accountId': account.id,
                'accountName': account.accountName,
                'categoryId': 'cat_food',
                'categoryName': 'خوراک و رستوران',
                'date': '2026-11-06',
                'description': description,
              }),
              status: const Value('pending'),
            ),
          );
      await seed('sms-chat-1', 'پارکینگ', 2000000);
      await seed('sms-chat-2', 'تاکسی', 600000);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: DaramTheme.dark(),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: SmsSuggestionCards(ids: ['sms-chat-1', 'sms-chat-2']),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('پیشنهادهای پیامکی'), findsOneWidget);
      expect(find.text('۲ مورد'), findsOneWidget);
      expect(find.text('پارکینگ'), findsOneWidget);
      expect(find.text('تاکسی'), findsOneWidget);
      expect(find.byTooltip('پاسخ در چت'), findsNWidgets(2));
      expect(find.byTooltip('پیشنهاد خودکار'), findsNWidgets(2));
      // One compact panel instead of a tall card per suggestion.
      expect(find.text('تأیید'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('پارکینگ'));
      await tester.pumpAndSettle();
      expect(find.text('تأیید'), findsOneWidget);
      expect(find.text('پیشنهاد خودکار'), findsOneWidget);
      await tester.tap(find.text('تأیید'));
      await tester.pumpAndSettle();

      final rows = await db.select(db.transactions).get();
      expect(rows.single.amountRial, 2000000);
      expect(rows.single.description, 'پارکینگ');
      expect(find.text('ثبت شد'), findsWidgets);
      expect(find.text('تأیید'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets('chat composer shows SMS selection context', (tester) async {
    tester.view.physicalSize = const Size(393, 851);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    SharedPreferences.setMockInitialValues(<String, Object>{
      'settings.onboarding_complete': true,
      'settings.currency_unit': 'toman',
      'ai.model': 'test-model',
    });
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final settings = SettingsRepository(prefs, TestKeyStore('sk-test'));
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        settingsRepositoryProvider.overrideWithValue(settings),
      ],
    );
    addTearDown(container.dispose);
    await container.read(categoryRepositoryProvider).ensureDefaults();
    final account = await container
        .read(accountRepositoryProvider)
        .create(
          bankId: 'mellat',
          bankName: 'بانک ملت',
          accountName: 'حساب ملت',
          accountType: AccountType.bank,
          initialBalance: Rial.zero,
          operationId: 'seed-sms-account-3',
        );
    final chat = ChatRepository(db);
    final session = await chat.createSession(title: 'sms focus');
    await db
        .into(db.smsSuggestions)
        .insert(
          SmsSuggestionsCompanion.insert(
            id: 'sms-chat-1',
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
    await chat.addMessage(
      sessionId: session.id,
      role: ChatRole.assistant,
      content: 'این پیشنهاد را ببین.',
      type: ChatMessageType.text,
      metadata: {
        'smsSuggestionIds': ['sms-chat-1'],
      },
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const DaramApp()),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('انتخاب'));
    await tester.tap(find.text('انتخاب'));
    await tester.pump();
    await tester.ensureVisible(find.text('پارکینگ'));
    await tester.tap(find.text('پارکینگ'));
    await tester.pumpAndSettle();

    expect(find.text('۱ پیشنهاد انتخاب‌شده'), findsOneWidget);
    expect(find.text('دستور برای موارد انتخاب‌شده…'), findsOneWidget);
    expect(tester.takeException(), isNull);

    final chatMessage = find.text('این پیشنهاد را ببین.');
    await tester.ensureVisible(chatMessage);
    await tester.longPress(chatMessage);
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNotNull);
    expect(container.read(smsChatFocusProvider).hasContent, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('SMS panel supports reply and group selection', (tester) async {
    tester.view.physicalSize = const Size(375, 812);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final db = AppDatabase.memory();
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    await container.read(categoryRepositoryProvider).ensureDefaults();
    final account = await container
        .read(accountRepositoryProvider)
        .create(
          bankId: 'mellat',
          bankName: 'بانک ملت',
          accountName: 'حساب ملت',
          accountType: AccountType.bank,
          initialBalance: Rial.zero,
          operationId: 'seed-sms-account-2',
        );
    Future<void> seed(String id, String description, int amountRial) => db
        .into(db.smsSuggestions)
        .insert(
          SmsSuggestionsCompanion.insert(
            id: id,
            sender: '1001',
            receivedAt: DateTime.utc(2026, 11, 6, 10),
            template: 'برداشت: [n0] ریال',
            payload: jsonEncode({
              'type': 'expense',
              'amountRial': amountRial,
              'accountId': account.id,
              'accountName': account.accountName,
              'categoryId': 'cat_food',
              'categoryName': 'خوراک و رستوران',
              'date': '2026-11-06',
              'description': description,
            }),
            status: const Value('pending'),
          ),
        );
    await seed('sms-chat-1', 'پارکینگ', 2000000);
    await seed('sms-chat-2', 'تاکسی', 600000);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: DaramTheme.dark(),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: SmsSuggestionCards(ids: ['sms-chat-1', 'sms-chat-2']),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final replyTarget = ChatMessage(
      id: 'row-mutex-message',
      sessionId: 's1',
      role: ChatRole.assistant,
      content: 'پیام قبلی',
      type: ChatMessageType.text,
      metadata: const {},
      createdAt: DateTime.utc(2026, 11, 6),
    );
    container.read(chatControllerProvider.notifier).replyTo(replyTarget);
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNotNull);
    await tester.tap(find.byTooltip('پاسخ در چت').first);
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNull);
    expect(container.read(smsChatFocusProvider).replyToId, 'sms-chat-1');
    expect(container.read(smsChatFocusProvider).selectedIds, isEmpty);

    container.read(smsChatFocusProvider.notifier).clear();
    await tester.pump();
    await tester.tap(find.text('انتخاب'));
    await tester.pump();
    expect(find.text('لغو'), findsOneWidget);

    container.read(chatControllerProvider.notifier).replyTo(replyTarget);
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNotNull);
    await tester.tap(find.text('پارکینگ'));
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNull);
    expect(container.read(smsChatFocusProvider).selectedIds, {'sms-chat-1'});
    expect(
      find.text('برای ۱ مورد انتخاب‌شده در چت دستور بده.'),
      findsOneWidget,
    );

    await tester.tap(find.text('همه'));
    await tester.pump();
    expect(container.read(smsChatFocusProvider).selectedIds, {
      'sms-chat-1',
      'sms-chat-2',
    });
    expect(
      find.text('برای ۲ مورد انتخاب‌شده در چت دستور بده.'),
      findsOneWidget,
    );

    await tester.tap(find.text('تاکسی'));
    await tester.pump();
    expect(container.read(smsChatFocusProvider).selectedIds, {'sms-chat-1'});
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('replying to an SMS suggestion clears the chat reply target', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(375, 812);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final db = AppDatabase.memory();
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    await container.read(categoryRepositoryProvider).ensureDefaults();
    final account = await container
        .read(accountRepositoryProvider)
        .create(
          bankId: 'mellat',
          bankName: 'بانک ملت',
          accountName: 'حساب ملت',
          accountType: AccountType.bank,
          initialBalance: Rial.zero,
          operationId: 'seed-sms-account-mutex',
        );
    await db
        .into(db.smsSuggestions)
        .insert(
          SmsSuggestionsCompanion.insert(
            id: 'sms-mutex-1',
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

    final chatMessage = ChatMessage(
      id: 'chat-message-mutex',
      sessionId: 's1',
      role: ChatRole.assistant,
      content: 'پیام قبلی دستیار',
      type: ChatMessageType.text,
      metadata: const {},
      createdAt: DateTime.utc(2026, 11, 6),
    );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: DaramTheme.dark(),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: SmsSuggestionCards(ids: ['sms-mutex-1']),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    container.read(chatControllerProvider.notifier).replyTo(chatMessage);
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNotNull);

    await tester.tap(find.text('پارکینگ'));
    await tester.pumpAndSettle();
    expect(find.text('پاسخ در چت'), findsOneWidget);
    await tester.tap(find.text('پاسخ در چت'));
    await tester.pumpAndSettle();

    expect(container.read(chatControllerProvider).replyTo, isNull);
    expect(container.read(smsChatFocusProvider).replyToId, 'sms-mutex-1');

    // Starting a group selection also clears any active chat reply target.
    container.read(chatControllerProvider.notifier).replyTo(chatMessage);
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNotNull);
    container.read(smsChatFocusProvider.notifier).clear();
    await tester.pump();
    await tester.tap(find.text('انتخاب'));
    await tester.pump();
    expect(container.read(chatControllerProvider).replyTo, isNull);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'auto-suggest success stores masked changes and shows feedback',
    (tester) async {
      tester.view.physicalSize = const Size(393, 851);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      SharedPreferences.setMockInitialValues(<String, Object>{
        'settings.onboarding_complete': true,
        'settings.currency_unit': 'toman',
        'ai.model': 'test-model',
      });
      const channel = MethodChannel('ir.daram.daram/sms');
      final messenger = tester.binding.defaultBinaryMessenger;
      final receivedAt = DateTime.utc(2026, 11, 6, 10);
      final channelCalls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        channelCalls.add(call.method);
        return switch (call.method) {
          'hasPermission' => true,
          'messages' => [
            {
              'id': 9,
              'sender': 'PARK',
              'date': receivedAt
                  .subtract(const Duration(seconds: 25))
                  .millisecondsSinceEpoch,
              'body': 'پارکینگ برج میلاد\nمبلغ ۲۰۰٬۰۰۰ تومان پرداخت شد',
            },
          ],
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final prefs = await SharedPreferences.getInstance();
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final settings = SettingsRepository(prefs, TestKeyStore('sk-test'));
      final provider = _AutoSuggestProvider();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          settingsRepositoryProvider.overrideWithValue(settings),
          aiProviderRegistryProvider.overrideWithValue(
            _FakeAiRegistry(provider),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(categoryRepositoryProvider).ensureDefaults();
      final account = await container
          .read(accountRepositoryProvider)
          .create(
            bankId: 'mellat',
            bankName: 'بانک ملت',
            accountName: 'حساب ملت',
            accountType: AccountType.bank,
            initialBalance: Rial.zero,
            operationId: 'seed-sms-auto-account',
          );
      await db
          .into(db.smsSuggestions)
          .insert(
            SmsSuggestionsCompanion.insert(
              id: 'sms-auto-1',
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
                'description': 'برداشت بانکی',
              }),
              status: const Value('pending'),
            ),
          );
      await container.read(settingsControllerProvider.future);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: DaramTheme.dark(),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: SmsSuggestionCards(ids: ['sms-auto-1']),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('پیشنهاد خودکار'));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();

      expect(find.text('پیشنهاد خودکار اعمال شد.'), findsOneWidget);
      final request = provider.lastMessages!.last.content;
      final body = jsonDecode(request) as Map<String, Object?>;
      expect(body['template'], 'برداشت: [n0] ریال');
      expect(channelCalls, containsAll(['hasPermission', 'messages']));
      final related = body['related_messages'] as List<Object?>;
      expect(related, hasLength(1));
      final firstRelated = related.single as Map<String, Object?>;
      expect(firstRelated['sender'], 'PARK');
      expect(firstRelated['template'], contains('پارکینگ برج میلاد'));
      expect(firstRelated['template'], contains('[n0]'));
      expect(firstRelated['offsetSeconds'], -25);
      expect(request, isNot(contains('2000000')));
      expect(request, isNot(contains('۲۰۰')));
      expect(request, isNot(contains('حساب ملت')));

      final row = await (db.select(
        db.smsSuggestions,
      )..where((item) => item.id.equals('sms-auto-1'))).getSingle();
      final payload = jsonDecode(row.payload) as Map<String, Object?>;
      expect(payload['description'], 'پارکینگ');
      expect(payload['categoryId'], 'cat_transport');
      expect(payload['amountRial'], 2000000);
      expect(payload['accountId'], account.id);
      expect(payload['date'], '2026-11-06');
      expect(row.editedAt, isNotNull);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
}
