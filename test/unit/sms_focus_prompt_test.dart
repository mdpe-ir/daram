import 'dart:convert';

import 'package:daram/core/domain/enums.dart';
import 'package:daram/core/money/currency.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/chat/data/sms_focus_prompt.dart';
import 'package:daram/features/chat/domain/chat_models.dart';
import 'package:daram/features/chat/domain/sms_chat_focus.dart';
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

void main() {
  test('reply focus pins the exact suggestion and action rules', () {
    final prompt = buildSmsFocusPrompt(
      focus: const SmsChatFocus(replyToId: 'sms-1'),
      rows: [_row(id: 'sms-1')],
      accountIds: {'acc-1'},
      categoryIds: {'cat_food'},
      currency: CurrencyUnit.toman,
    );

    expect(prompt, contains('پاسخ'));
    expect(prompt, contains('sms-1'));
    expect(prompt, contains('200,000 تومان'));
    expect(prompt, contains('2026-11-06'));
    expect(prompt, contains('15 آبان 1405'));
    expect(prompt, contains('آماده تأیید: بله'));
    expect(prompt, contains('confirm_sms_suggestion'));
    expect(prompt, contains('edit_sms_suggestion'));
    expect(prompt, contains('dismiss_sms_suggestion'));
    expect(prompt, contains('review_sms_suggestions'));
  });

  test('group focus lists every selected suggestion and its status', () {
    final prompt = buildSmsFocusPrompt(
      focus: const SmsChatFocus(selectedIds: {'sms-1', 'sms-2'}),
      rows: [
        _row(id: 'sms-1'),
        _row(
          id: 'sms-2',
          description: 'تاکسی',
          amountRial: 0,
          status: 'needsReview',
        ),
      ],
      accountIds: {'acc-1'},
      categoryIds: {'cat_food'},
      currency: CurrencyUnit.toman,
    );

    expect(prompt, contains('2 پیشنهاد پیامکی'));
    expect(prompt, contains('sms-1'));
    expect(prompt, contains('sms-2'));
    expect(prompt, contains('مبلغ: نامشخص'));
    expect(prompt, contains('نیازمند بررسی'));
    expect(prompt, contains('آماده تأیید: خیر'));
    expect(prompt, contains('برای هر مورد یک فراخوانی جدا'));
  });

  test('no focus means no hidden prompt block', () {
    expect(
      buildSmsFocusPrompt(
        focus: const SmsChatFocus(),
        rows: [_row(id: 'sms-1')],
        accountIds: const {'acc-1'},
        categoryIds: const {'cat_food'},
        currency: CurrencyUnit.toman,
      ),
      isEmpty,
    );
  });

  test('unavailable rows tell the model not to invent an action', () {
    final prompt = buildSmsFocusPrompt(
      focus: const SmsChatFocus(replyToId: 'sms-missing'),
      rows: const [],
      accountIds: const {},
      categoryIds: const {},
      currency: CurrencyUnit.toman,
    );
    expect(prompt, contains('دیگر در دسترس نیستند'));
    expect(prompt, contains('هیچ ابزاری صدا نزن'));
  });

  test('partial selection lists missing ids in hidden prompt and user message', () {
    final prompt = buildSmsFocusPrompt(
      focus: const SmsChatFocus(selectedIds: {'sms-1', 'sms-missing'}),
      rows: [_row(id: 'sms-1')],
      accountIds: const {'acc-1'},
      categoryIds: const {'cat_food'},
      currency: CurrencyUnit.toman,
    );
    expect(prompt, contains('2 پیشنهاد پیامکی'));
    expect(prompt, contains('sms-1'));
    expect(prompt, contains('sms-missing'));
    expect(prompt, contains('در دسترس نیست'));

    final text = buildUserMessageWithContext(
      userText: 'تأییدش کن',
      smsFocus: const SmsChatFocus(selectedIds: {'sms-1', 'sms-missing'}),
      smsRows: [_row(id: 'sms-1')],
      accountIds: const {'acc-1'},
      categoryIds: const {'cat_food'},
      currency: CurrencyUnit.toman,
    );
    expect(text, contains('2 پیشنهاد پیامکی'));
    expect(text, contains('sms-1'));
    expect(text, contains('sms-missing'));
    expect(text, contains('در دسترس نیست'));
  });

  test('user message context embeds replied SMS details and template', () {
    final text = buildUserMessageWithContext(
      userText: 'این هزینه چی بود؟',
      smsFocus: const SmsChatFocus(replyToId: 'sms-1'),
      smsRows: [_row(id: 'sms-1')],
      accountIds: const {'acc-1'},
      categoryIds: const {'cat_food'},
      currency: CurrencyUnit.toman,
    );

    expect(text, contains('sms-1'));
    expect(text, contains('پارکینگ'));
    expect(text, contains('200,000 تومان'));
    expect(text, contains('الگوی پیامک: برداشت: [n0] ریال'));
    expect(text, contains('این هزینه چی بود؟'));
  });

  test('formatSmsContextRow exposes the shared suggestion details', () {
    final formatted = formatSmsContextRow(
      row: _row(id: 'sms-1'),
      accountIds: const {'acc-1'},
      categoryIds: const {'cat_food'},
      currency: CurrencyUnit.toman,
    );

    expect(formatted, contains('suggestion_id: `sms-1`'));
    expect(formatted, contains('2026-11-06T10:00:00.000Z'));
    expect(formatted, contains('200,000 تومان'));
    expect(formatted, contains('2026-11-06'));
    expect(formatted, contains('15 آبان 1405'));
    expect(formatted, contains('الگوی پیامک: برداشت: [n0] ریال'));
    expect(formatted, contains('وضعیت: در انتظار تأیید'));
    expect(formatted, contains('آماده تأیید: بله'));
  });

  test('user message context includes quoted chat message when replying', () {
    final replyTo = ChatMessage(
      id: 'm1',
      sessionId: 's1',
      role: ChatRole.assistant,
      content: 'جمع هزینه دیروز ۲۵۰ هزار تومان بود.',
      type: ChatMessageType.text,
      metadata: const {},
      createdAt: DateTime.utc(2026, 11, 6),
    );
    final text = buildUserMessageWithContext(
      userText: 'جزئیاتش رو بگو',
      smsFocus: const SmsChatFocus(),
      smsRows: const [],
      accountIds: const {},
      categoryIds: const {},
      currency: CurrencyUnit.toman,
      replyTo: replyTo,
    );

    expect(text, contains('پاسخ به پیام قبلی دستیار'));
    expect(text, contains('۲۵۰ هزار تومان'));
    expect(text, contains('جزئیاتش رو بگو'));
  });

  test('user message context prefers structured replyContext', () {
    final replyTo = ChatMessage(
      id: 'm1',
      sessionId: 's1',
      role: ChatRole.assistant,
      content: 'متن قدیمی پیام',
      type: ChatMessageType.text,
      metadata: const {},
      createdAt: DateTime.utc(2026, 11, 6),
    );
    const context =
        '[کانتکست پیام مرجع]\nنقش فرستنده: دستیار\nمتن پیام:\n«گزارش کامل»';

    final text = buildUserMessageWithContext(
      userText: 'جزئیاتش رو بگو',
      smsFocus: const SmsChatFocus(),
      smsRows: const [],
      accountIds: const {},
      categoryIds: const {},
      currency: CurrencyUnit.toman,
      replyTo: replyTo,
      replyContext: context,
    );

    expect(text, contains('[پاسخ به این پیام]:'));
    expect(text, contains('گزارش کامل'));
    expect(text, contains('جزئیاتش رو بگو'));
    expect(text, isNot(contains('متن قدیمی پیام')));
  });

  test('blank replyContext keeps the legacy quoted message path', () {
    final replyTo = ChatMessage(
      id: 'm1',
      sessionId: 's1',
      role: ChatRole.assistant,
      content: 'پاسخ قبلی',
      type: ChatMessageType.text,
      metadata: const {},
      createdAt: DateTime.utc(2026, 11, 6),
    );

    final text = buildUserMessageWithContext(
      userText: 'ادامه بده',
      smsFocus: const SmsChatFocus(),
      smsRows: const [],
      accountIds: const {},
      categoryIds: const {},
      currency: CurrencyUnit.toman,
      replyTo: replyTo,
      replyContext: '   ',
    );

    expect(text, contains('پاسخ به پیام قبلی دستیار'));
    expect(text, contains('پاسخ قبلی'));
    expect(text, isNot(contains('[پاسخ به این پیام]')));
  });
}
