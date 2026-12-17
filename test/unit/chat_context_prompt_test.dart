import 'dart:convert';

import 'package:daram/core/domain/enums.dart';
import 'package:daram/core/money/currency.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/chat/data/chat_context_prompt.dart';
import 'package:daram/features/chat/data/sms_focus_prompt.dart';
import 'package:daram/features/chat/domain/chat_models.dart';
import 'package:flutter_test/flutter_test.dart';

SmsSuggestionRow _row({
  required String id,
  String description = 'پارکینگ',
  int amountRial = 2000000,
  String status = 'pending',
}) => SmsSuggestionRow(
  id: id,
  sender: '1001',
  receivedAt: DateTime.utc(2026, 11, 6, 10),
  template: 'برداشت: [n0] ریال',
  payload: jsonEncode({
    'type': 'expense',
    'amountRial': amountRial,
    'accountId': 'acc-1',
    'accountName': 'حساب ملت',
    'categoryId': 'cat_food',
    'categoryName': 'خوراک و رستوران',
    'date': '2026-11-06',
    'description': description,
  }),
  status: status,
);

ChatMessage _message({
  required ChatRole role,
  required String content,
  Map<String, Object?> metadata = const {},
}) => ChatMessage(
  id: 'm1',
  sessionId: 's1',
  role: role,
  content: content,
  type: ChatMessageType.text,
  metadata: metadata,
  createdAt: DateTime.utc(2026, 11, 6),
);

PendingAction _action({
  String id = 'action-1',
  String actionType = 'add_transaction',
  PendingActionStatus status = PendingActionStatus.pending,
}) => PendingAction(
  id: id,
  sessionId: 's1',
  actionType: actionType,
  payload: const {
    'type': 'expense',
    'amountRial': 2500000,
    'accountId': 'acc-1',
    'accountName': 'حساب ملت',
    'categoryId': 'cat_food',
    'categoryName': 'خوراک و رستوران',
    'date': '2026-11-06',
    'description': 'ناهار',
  },
  status: status,
  operationId: 'op-1',
  createdAt: DateTime.utc(2026, 11, 6),
);

void main() {
  test(
    'reply target context renders sender, actions, linked SMS rows and reports',
    () {
      final row = _row(id: 'sms-1');
      final target = _message(
        role: ChatRole.assistant,
        content: 'این پیامک را ببین.',
        metadata: const {
          'smsSuggestionIds': ['sms-1', 'sms-missing'],
          'reports': [
            {'title': 'گزارش تست'},
          ],
        },
      );

      final context = buildReplyTargetContext(
        target: target,
        actions: [_action()],
        smsRows: [row],
        accountIds: const {'acc-1'},
        categoryIds: const {'cat_food'},
        currency: CurrencyUnit.toman,
      );

      expect(context, contains('دستیار'));
      expect(context, contains('این پیامک را ببین.'));
      expect(context, contains('شناسه: `action-1`'));
      expect(context, contains('add_transaction'));
      expect(context, contains('هزینه جدید'));
      expect(context, contains('در انتظار تأیید'));
      expect(context, contains('sms-1'));
      expect(context, contains('۲ پیشنهاد'));
      expect(
        context,
        contains(
          formatSmsContextRow(
            row: row,
            accountIds: const {'acc-1'},
            categoryIds: const {'cat_food'},
            currency: CurrencyUnit.toman,
          ),
        ),
      );
      expect(context, contains('sms-missing'));
      expect(context, contains('در دسترس نیست'));
      expect(context, contains('گزارش تست'));
    },
  );

  test(
    'reply target context ignores smsRows when target has no suggestion ids',
    () {
      final row = _row(id: 'sms-1');
      final target = _message(
        role: ChatRole.assistant,
        content: 'پاسخ بدون کارت پیامکی',
        metadata: const {},
      );

      final context = buildReplyTargetContext(
        target: target,
        actions: const [],
        smsRows: [row],
        accountIds: const {'acc-1'},
        categoryIds: const {'cat_food'},
        currency: CurrencyUnit.toman,
      );

      expect(context, contains('پاسخ بدون کارت پیامکی'));
      expect(context, isNot(contains('پیشنهادهای پیامکی پیوست')));
      expect(context, isNot(contains('suggestion_id')));
      expect(context, isNot(contains('sms-1')));
    },
  );

  test('reply target context truncates long message text and report JSON', () {
    final longText = 'x' * 1500;
    final target = _message(
      role: ChatRole.user,
      content: longText,
      metadata: {
        'reports': [
          {'note': 'a' * 2000},
        ],
      },
    );

    final context = buildReplyTargetContext(
      target: target,
      actions: const [],
      smsRows: const [],
      accountIds: const {},
      categoryIds: const {},
      currency: CurrencyUnit.toman,
    );

    expect(context, contains('کاربر'));
    expect(context, contains('${'x' * 999}…'));
    expect(context, isNot(contains('x' * 1000)));
    final encodedReports = jsonEncode([
      {'note': 'a' * 2000},
    ]);
    expect(context, contains('${encodedReports.substring(0, 1199)}…'));
    expect(context, isNot(contains('a' * 1200)));
  });

  test(
    'SMS focus snapshot renders every selected row with shared row format',
    () {
      final first = _row(id: 'sms-1');
      final second = _row(id: 'sms-2', description: 'تاکسی', amountRial: 0);
      final snapshot = buildSmsFocusSnapshot(
        rows: [first, second],
        accountIds: const {'acc-1'},
        categoryIds: const {'cat_food'},
        currency: CurrencyUnit.toman,
      );

      expect(snapshot, contains('۲ پیشنهاد'));
      expect(
        snapshot,
        contains(
          formatSmsContextRow(
            row: first,
            accountIds: const {'acc-1'},
            categoryIds: const {'cat_food'},
            currency: CurrencyUnit.toman,
          ),
        ),
      );
      expect(
        snapshot,
        contains(
          formatSmsContextRow(
            row: second,
            accountIds: const {'acc-1'},
            categoryIds: const {'cat_food'},
            currency: CurrencyUnit.toman,
          ),
        ),
      );
      expect(snapshot, contains('sms-2'));
      expect(snapshot, contains('تاکسی'));
    },
  );

  test('empty SMS focus snapshot explains the rows are unavailable', () {
    final snapshot = buildSmsFocusSnapshot(
      rows: const [],
      accountIds: const {},
      categoryIds: const {},
      currency: CurrencyUnit.toman,
    );
    expect(snapshot, contains('در دسترس نیست'));
  });

  test('partial SMS focus snapshot lists missing ids and keeps full count', () {
    final first = _row(id: 'sms-1');
    final snapshot = buildSmsFocusSnapshot(
      rows: [first],
      ids: const ['sms-1', 'sms-missing'],
      accountIds: const {'acc-1'},
      categoryIds: const {'cat_food'},
      currency: CurrencyUnit.toman,
    );

    expect(snapshot, contains('۲ پیشنهاد'));
    expect(snapshot, contains('sms-1'));
    expect(snapshot, contains('sms-missing'));
    expect(snapshot, contains('در دسترس نیست'));
  });

  test('history user message prefers structured reply and SMS context', () {
    final message = _message(
      role: ChatRole.user,
      content: 'این را خلاصه کن',
      metadata: const {
        'replyToContext': 'REPLY_CONTEXT_SNAPSHOT',
        'smsFocusContext': 'SMS_FOCUS_SNAPSHOT',
      },
    );

    final rendered = renderChatHistoryMessage(message);
    expect(rendered, contains('REPLY_CONTEXT_SNAPSHOT'));
    expect(rendered, contains('SMS_FOCUS_SNAPSHOT'));
    expect(rendered, contains('این را خلاصه کن'));
  });

  test('history user message supports only structured reply context', () {
    final message = _message(
      role: ChatRole.user,
      content: 'فقط پاسخ',
      metadata: const {'replyToContext': 'ONLY_REPLY_CONTEXT'},
    );

    final rendered = renderChatHistoryMessage(message);
    expect(rendered, contains('ONLY_REPLY_CONTEXT'));
    expect(rendered, contains('فقط پاسخ'));
    expect(rendered, isNot(contains('SMS_FOCUS')));
  });

  test('history user message supports only structured SMS focus context', () {
    final message = _message(
      role: ChatRole.user,
      content: 'فقط پیامک',
      metadata: const {'smsFocusContext': 'ONLY_SMS_FOCUS_CONTEXT'},
    );

    final rendered = renderChatHistoryMessage(message);
    expect(rendered, contains('ONLY_SMS_FOCUS_CONTEXT'));
    expect(rendered, contains('فقط پیامک'));
    expect(rendered, isNot(contains('REPLY_CONTEXT')));
  });

  test(
    'history user message prefers structured context over legacy labels',
    () {
      final message = _message(
        role: ChatRole.user,
        content: 'کانتکست جدید',
        metadata: const {
          'replyToContext': 'STRUCTURED_REPLY_CONTEXT',
          'smsFocusContext': 'STRUCTURED_SMS_CONTEXT',
          'replyToPreview': 'پیش‌نمایش قدیمی',
          'smsFocusLabel': 'برچسب قدیمی پیامک',
          'smsReplyTo': 'sms-1',
        },
      );

      final rendered = renderChatHistoryMessage(message);
      expect(rendered, contains('STRUCTURED_REPLY_CONTEXT'));
      expect(rendered, contains('STRUCTURED_SMS_CONTEXT'));
      expect(rendered, contains('کانتکست جدید'));
      expect(rendered, isNot(contains('پیش‌نمایش قدیمی')));
      expect(rendered, isNot(contains('برچسب قدیمی پیامک')));
    },
  );

  test('history user message keeps legacy quoted reply and SMS label text', () {
    final reply = _message(
      role: ChatRole.user,
      content: 'ناهار ۲۵۰ هزار تومان بود',
      metadata: const {'replyToPreview': 'پیش‌نویس ناهار'},
    );
    expect(
      renderChatHistoryMessage(reply),
      '«پاسخ به پیام: پیش‌نویس ناهار»\nناهار ۲۵۰ هزار تومان بود',
    );

    final sms = _message(
      role: ChatRole.user,
      content: 'تأییدش کن',
      metadata: const {
        'smsFocusLabel': 'پاسخ به پیشنهاد · پارکینگ',
        'smsReplyTo': 'sms-1',
      },
    );
    expect(
      renderChatHistoryMessage(sms),
      '«پاسخ به کارت پیامکی: پاسخ به پیشنهاد · پارکینگ»\nتأییدش کن',
    );
  });

  test(
    'history assistant message includes structured summaries and reports',
    () {
      final message = _message(
        role: ChatRole.assistant,
        content: 'پاسخ اصلی',
        metadata: const {
          'smsSuggestionSummaries': [
            '- suggestion_id: `sms-1` | توضیح: پارکینگ',
          ],
          'pendingActionSummaries': [
            '- action_id: `action-1` | عنوان: هزینه جدید',
          ],
          'reports': [
            {'title': 'گزارش ماهانه'},
          ],
        },
      );

      final rendered = renderChatHistoryMessage(message);
      expect(rendered, startsWith('پاسخ اصلی'));
      expect(rendered, contains('sms-1'));
      expect(rendered, contains('پارکینگ'));
      expect(rendered, contains('action-1'));
      expect(rendered, contains('هزینه جدید'));
      expect(rendered, contains('گزارش ماهانه'));
    },
  );

  test('history assistant message falls back to listing raw card ids', () {
    final message = _message(
      role: ChatRole.assistant,
      content: 'کارت‌ها آماده‌اند.',
      metadata: const {
        'smsSuggestionIds': ['sms-9'],
        'pendingActionIds': ['action-9'],
      },
    );

    final rendered = renderChatHistoryMessage(message);
    expect(rendered, contains('کارت‌ها آماده‌اند.'));
    expect(rendered, contains('sms-9'));
    expect(rendered, contains('action-9'));
  });
}
