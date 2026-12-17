import 'dart:convert';

import 'package:daram/app/app_providers.dart';
import 'package:daram/core/domain/enums.dart';
import 'package:daram/core/money/currency.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/accounts/domain/account.dart';
import 'package:daram/features/ai/data/ai_chat_service.dart';
import 'package:daram/features/ai/data/prompt_builder.dart';
import 'package:daram/features/ai/domain/ai_models.dart';
import 'package:daram/features/chat/data/chat_context_prompt.dart';
import 'package:daram/features/chat/data/chat_repository.dart';
import 'package:daram/features/chat/domain/chat_models.dart';
import 'package:daram/features/chat/domain/sms_chat_focus.dart';
import 'package:daram/features/chat/presentation/chat_controller.dart';
import 'package:daram/features/settings/data/settings_repository.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/test_key_store.dart';

class _RecordingChatService extends AIChatService {
  _RecordingChatService({
    required super.providers,
    required super.tools,
    required super.executor,
  });

  String? systemPrompt;
  List<ChatMessage>? history;
  String? userMessage;
  ChatRunCompleted completion = const ChatRunCompleted(
    text: 'انجام شد.',
    actions: [],
    reports: [],
  );

  @override
  Stream<ChatRunEvent> run({
    required AIConfig config,
    required String systemPrompt,
    required List<ChatMessage> history,
    required String userMessage,
    required String sessionId,
    required CurrencyUnit defaultCurrency,
  }) async* {
    this.systemPrompt = systemPrompt;
    this.history = history;
    this.userMessage = userMessage;
    yield completion;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late ChatRepository chat;
  late ProviderContainer container;
  late _RecordingChatService service;
  late String sessionId;
  late String firstId;
  late String secondId;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'settings.onboarding_complete': true,
      'settings.currency_unit': 'toman',
      'ai.model': 'test-model',
    });
    final prefs = await SharedPreferences.getInstance();
    db = AppDatabase.memory();
    chat = ChatRepository(db);
    final settings = SettingsRepository(prefs, TestKeyStore('sk-test'));
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        settingsRepositoryProvider.overrideWithValue(settings),
        promptBuilderProvider.overrideWith(
          (ref) => PromptBuilder(template: 'base prompt', examples: const []),
        ),
        aiChatServiceProvider.overrideWith((ref) async => service),
      ],
    );
    service = _RecordingChatService(
      providers: container.read(aiProviderRegistryProvider),
      tools: await container.read(toolRegistryProvider.future),
      executor: await container.read(toolExecutorProvider.future),
    );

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
    final session = await chat.createSession(title: 'sms context');
    sessionId = session.id;
    firstId = 'sms-1';
    secondId = 'sms-2';
    await _seed(
      db,
      account: account,
      id: firstId,
      description: 'پارکینگ',
      amountRial: 2000000,
    );
    await _seed(
      db,
      account: account,
      id: secondId,
      description: 'تاکسی',
      amountRial: 600000,
    );
    await chat.addMessage(
      sessionId: sessionId,
      role: ChatRole.assistant,
      content: 'این پیشنهادها را ببین.',
      type: ChatMessageType.text,
      metadata: {
        'smsSuggestionIds': [firstId, secondId],
      },
    );
    await container.read(settingsControllerProvider.future);
    await container.read(chatControllerProvider.notifier).initialize();
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  test('reply focus reaches the model with the exact suggestion id', () async {
    await container
        .read(chatControllerProvider.notifier)
        .send('تأییدش کن', smsFocus: const SmsChatFocus(replyToId: 'sms-1'));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(service.systemPrompt, contains('پیشنهادهای پیامکی انتخاب‌شده'));
    expect(service.systemPrompt, contains('`sms-1`'));
    expect(service.systemPrompt, isNot(contains('`sms-2`')));
    expect(service.systemPrompt, contains('پاسخ'));
    expect(service.systemPrompt, contains('confirm_sms_suggestion'));

    final messages = await chat.messages(sessionId);
    final user = messages.lastWhere((message) => message.isUser);
    expect(user.metadata['smsReplyTo'], 'sms-1');
    expect('${user.metadata['smsFocusLabel']}', contains('پاسخ به پیشنهاد'));
    expect('${user.metadata['smsFocusLabel']}', contains('پارکینگ'));
    expect(container.read(chatControllerProvider).streaming, isFalse);
  });

  test('group focus lists every selected id for one instruction', () async {
    await container
        .read(chatControllerProvider.notifier)
        .send(
          'هر دو را تأیید کن',
          smsFocus: const SmsChatFocus(selectedIds: {'sms-1', 'sms-2'}),
        );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(service.systemPrompt, contains('2 پیشنهاد پیامکی'));
    expect(service.systemPrompt, contains('`sms-1`'));
    expect(service.systemPrompt, contains('`sms-2`'));
    expect(service.systemPrompt, contains('confirm_sms_suggestion'));

    final messages = await chat.messages(sessionId);
    final user = messages.lastWhere((message) => message.isUser);
    expect(user.metadata['smsSelection'], ['sms-1', 'sms-2']);
    expect(
      '${user.metadata['smsFocusLabel']}',
      contains('۲ پیشنهاد انتخاب‌شده'),
    );
  });

  test(
    'reply to a message with SMS cards stores full replyToContext',
    () async {
      final controller = container.read(chatControllerProvider.notifier);
      final assistant = (await chat.messages(sessionId))
          .lastWhere((message) => message.isAssistant);
      controller.replyTo(assistant);
      await controller.send('این پارکینگ چیه؟', replyToMessageId: assistant.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final messages = await chat.messages(sessionId);
      final user = messages.lastWhere((message) => message.isUser);
      final context = '${user.metadata['replyToContext']}';
      expect(context, contains('sms-1'));
      expect(context, contains('sms-2'));
      expect(context, contains('پارکینگ'));
      expect(context, contains('۲ پیشنهاد'));
      expect(context, contains('200,000 تومان'));
      expect(service.userMessage, contains('sms-1'));
      expect(service.userMessage, contains('پارکینگ'));
      expect(service.userMessage, contains('این پارکینگ چیه؟'));
      expect(renderChatHistoryMessage(user), contains('sms-1'));
      expect(renderChatHistoryMessage(user), contains('پارکینگ'));
      expect(container.read(chatControllerProvider).replyTo, isNull);

      // A later turn receives the earlier user message in history, with the
      // stored structured context rendered into it.
      await controller.send('ادامه بده');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(service.history, isNotNull);
      final renderedHistory = service.history!
          .map(renderChatHistoryMessage)
          .join('\n');
      expect(renderedHistory, contains('sms-1'));
      expect(renderedHistory, contains('این پارکینگ چیه؟'));
    },
  );

  test(
    'reply to a message with a pending action includes action id and title',
    () async {
      final action = PendingAction(
        id: 'action-reply-1',
        sessionId: sessionId,
        actionType: 'add_transaction',
        payload: const {
          'type': 'expense',
          'amountRial': 2500000,
          'accountId': 'account-reply-1',
          'accountName': 'حساب ملت',
          'categoryId': 'cat_food',
          'categoryName': 'خوراک و رستوران',
          'date': '2026-11-06',
          'description': 'ناهار',
        },
        status: PendingActionStatus.pending,
        operationId: 'op-reply-1',
        createdAt: DateTime.utc(2026, 11, 6, 10),
      );
      final assistant = await chat.addMessage(
        sessionId: sessionId,
        role: ChatRole.assistant,
        content: 'این پیش‌نویس آماده است.',
        type: ChatMessageType.draft,
        metadata: {
          'pendingActionIds': [action.id],
        },
      );
      await chat.addPendingActions([
        action.copyWith(messageId: assistant.id, sessionId: sessionId),
      ]);
      final controller = container.read(chatControllerProvider.notifier);
      await controller.refresh();
      controller.replyTo(assistant);
      await controller.send('جزئیاتش را بگو', replyToMessageId: assistant.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final messages = await chat.messages(sessionId);
      final user = messages.lastWhere((message) => message.isUser);
      final context = '${user.metadata['replyToContext']}';
      expect(context, contains('action-reply-1'));
      expect(context, contains('add_transaction'));
      expect(context, contains('هزینه جدید'));
      expect(context, contains('در انتظار تأیید'));
      expect(context, contains('این پیش‌نویس آماده است.'));
      expect(service.userMessage, contains('action-reply-1'));
    },
  );

  test('SMS focus snapshot is stored on the user message', () async {
    final controller = container.read(chatControllerProvider.notifier);
    await controller.send(
      'این را ثبت کن',
      smsFocus: const SmsChatFocus(replyToId: 'sms-1'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final messages = await chat.messages(sessionId);
    final user = messages.lastWhere((message) => message.isUser);
    final context = '${user.metadata['smsFocusContext']}';
    expect(context, contains('sms-1'));
    expect(context, contains('پارکینگ'));
    expect(context, contains('200,000 تومان'));
    expect(context, contains('برداشت: [n0] ریال'));
    expect(renderChatHistoryMessage(user), contains('sms-1'));
    expect(renderChatHistoryMessage(user), isNot(contains('sms-2')));
  });

  test('missing SMS focus rows are stored as unavailable snapshot', () async {
    final controller = container.read(chatControllerProvider.notifier);
    await controller.send(
      'تأییدش کن',
      smsFocus: const SmsChatFocus(replyToId: 'sms-missing'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final messages = await chat.messages(sessionId);
    final user = messages.lastWhere((message) => message.isUser);
    expect('${user.metadata['smsFocusContext']}', contains('در دسترس نیست'));
  });

  test('assistant reply stores summaries of actions and SMS cards', () async {
    final action = PendingAction(
      id: 'action-summary-1',
      sessionId: sessionId,
      actionType: 'add_transaction',
      payload: const {
        'type': 'expense',
        'amountRial': 2500000,
        'accountId': 'account-summary-1',
        'accountName': 'حساب ملت',
        'categoryId': 'cat_food',
        'categoryName': 'خوراک و رستوران',
        'date': '2026-11-06',
        'description': 'ناهار',
      },
      status: PendingActionStatus.pending,
      operationId: 'op-summary-1',
      createdAt: DateTime.utc(2026, 11, 6, 10),
    );
    service.completion = ChatRunCompleted(
      text: 'این‌ها آماده‌اند.',
      actions: [action],
      reports: const [],
      smsSuggestionIds: const ['sms-1', 'sms-missing'],
    );

    final controller = container.read(chatControllerProvider.notifier);
    await controller.send('همه را نشانم بده');
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final messages = await chat.messages(sessionId);
    final reply = messages.lastWhere((message) => message.isAssistant);
    final actionSummaries = (reply.metadata['pendingActionSummaries'] as List)
        .map((item) => '$item')
        .join('\n');
    expect(actionSummaries, contains('action-summary-1'));
    expect(actionSummaries, contains('add_transaction'));
    expect(actionSummaries, contains('هزینه جدید'));
    expect(actionSummaries, contains('در انتظار تأیید'));

    final smsSummaries = (reply.metadata['smsSuggestionSummaries'] as List)
        .map((item) => '$item')
        .join('\n');
    expect(smsSummaries, contains('sms-1'));
    expect(smsSummaries, contains('پارکینگ'));
    expect(smsSummaries, contains('sms-missing'));
    expect(smsSummaries, contains('جزئیات در دسترس نیست'));

    final rendered = renderChatHistoryMessage(reply);
    expect(rendered, contains('action-summary-1'));
    expect(rendered, contains('پارکینگ'));
  });

  test(
    'partial missing SMS focus rows keep missing ids in snapshot and prompt',
    () async {
      final controller = container.read(chatControllerProvider.notifier);
      await controller.send(
        'تأییدش کن',
        smsFocus: const SmsChatFocus(selectedIds: {'sms-1', 'sms-missing'}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final messages = await chat.messages(sessionId);
      final user = messages.lastWhere((message) => message.isUser);
      final context = '${user.metadata['smsFocusContext']}';
      expect(context, contains('۲ پیشنهاد'));
      expect(context, contains('sms-1'));
      expect(context, contains('sms-missing'));
      expect(context, contains('در دسترس نیست'));
      expect(service.systemPrompt, contains('sms-missing'));
      expect(service.systemPrompt, contains('در دسترس نیست'));
      expect(service.userMessage, contains('sms-missing'));
    },
  );

  test('regenerate replays stored replyToContext for the model', () async {
    final controller = container.read(chatControllerProvider.notifier);
    final assistant = (await chat.messages(
      sessionId,
    )).lastWhere((message) => message.isAssistant);
    controller.replyTo(assistant);
    await controller.send('این پارکینگ چیه؟', replyToMessageId: assistant.id);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    service.userMessage = null;
    await controller.regenerate();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(service.userMessage, contains('[پاسخ به این پیام]:'));
    expect(service.userMessage, contains('sms-1'));
    expect(service.userMessage, contains('این پیشنهادها را ببین.'));
    final messages = await chat.messages(sessionId);
    final user = messages.lastWhere((message) => message.isUser);
    expect('${user.metadata['replyToContext']}', contains('sms-1'));
  });
}

Future<void> _seed(
  AppDatabase db, {
  required Account account,
  required String id,
  required String description,
  required int amountRial,
}) => db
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
