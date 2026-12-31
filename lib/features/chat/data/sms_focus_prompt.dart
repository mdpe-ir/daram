import '../../../core/formatting/persian_formatting.dart';
import '../../../core/money/currency.dart';
import '../../../core/time/jalali_text.dart';
import '../../../data/database/app_database.dart';
import '../../sms/data/sms_review_repository.dart';
import '../domain/chat_models.dart';
import '../domain/sms_chat_focus.dart';

/// Formats the user message sent to the AI model with explicit inline reply
/// and selected-SMS context so models never overlook quoted items.
String buildUserMessageWithContext({
  required String userText,
  required SmsChatFocus smsFocus,
  required List<SmsSuggestionRow> smsRows,
  required Set<String> accountIds,
  required Set<String> categoryIds,
  required CurrencyUnit currency,
  ChatMessage? replyTo,
  String? replyContext,
}) {
  final sections = <String>[];
  final replyContextText = replyContext?.trim();
  if (replyContextText != null && replyContextText.isNotEmpty) {
    sections.add('[پاسخ به این پیام]:\n$replyContextText');
  } else if (replyTo != null) {
    final preview = replyTo.content.trim();
    if (preview.isNotEmpty) {
      final truncated = preview.length <= 700
          ? preview
          : '${preview.substring(0, 700)}…';
      sections.add(
        '[پاسخ به پیام ${replyTo.isUser ? 'قبلی کاربر' : 'قبلی دستیار'}]:\n«$truncated»',
      );
    }
  }
  if (smsFocus.hasContent) {
    final ids = _focusIds(smsFocus);
    final rowsById = {for (final row in smsRows) row.id: row};
    if (rowsById.isEmpty) {
      sections.add(
        '[پیشنهاد پیامکی انتخاب‌شده]: این پیشنهاد دیگر در دسترس نیست؛ ابزاری صدا نزن و به کاربر اطلاع بده.',
      );
    } else {
      final count = ids.isNotEmpty ? ids.length : smsRows.length;
      final header = smsFocus.hasReply
          ? '[کاربر به این پیشنهاد پیامکی ریپلای کرده و پیام زیر فقط دربارهٔ همین مورد است]:'
          : '[کاربر این $count پیشنهاد پیامکی را انتخاب کرده و پیام زیر فقط دربارهٔ همین موارد است]:';
      final lines = <String>[header];
      final renderIds = ids.isNotEmpty
          ? ids
          : [for (final row in smsRows) row.id];
      for (final id in renderIds) {
        final row = rowsById[id];
        if (row == null) {
          lines.add('- suggestion_id: `$id` | در دسترس نیست');
          continue;
        }
        lines.add(
          formatSmsContextRow(
            row: row,
            accountIds: accountIds,
            categoryIds: categoryIds,
            currency: currency,
          ),
        );
      }
      sections.add(lines.join('\n'));
    }
  }
  if (sections.isEmpty) return userText;
  return '${sections.join('\n\n')}\n\nپیام کاربر:\n$userText';
}

List<String> _focusIds(SmsChatFocus focus) => [
  ?focus.replyToId,
  if (!focus.hasReply) ...focus.selectedIds,
];

/// Builds the hidden prompt block that tells the model exactly which SMS
/// suggestions the user replied to or selected in the chat.
///
/// The ids come from cards that were already shown to the user, so the normal
/// "was this suggestion presented?" guard in the tool executor still applies.
String buildSmsFocusPrompt({
  required SmsChatFocus focus,
  required List<SmsSuggestionRow> rows,
  required Set<String> accountIds,
  required Set<String> categoryIds,
  required CurrencyUnit currency,
}) {
  if (!focus.hasContent) return '';
  if (rows.isEmpty) {
    return '''
# پیشنهادهای پیامکی انتخاب‌شده در چت

کاربر به یک یا چند پیشنهاد پیامکی در چت پاسخ داده یا آن‌ها را انتخاب کرده است، اما این پیشنهادها دیگر در دسترس نیستند. هیچ ابزاری صدا نزن؛ به کاربر بگو فهرست پیامک‌ها را دوباره باز کند و پیشنهاد تازه بگیرد.
''';
  }

  final ids = _focusIds(focus);
  final rowsById = {for (final row in rows) row.id: row};
  final count = ids.isNotEmpty ? ids.length : rows.length;
  final buffer = StringBuffer()
    ..writeln('# پیشنهادهای پیامکی انتخاب‌شده در چت')
    ..writeln();

  if (focus.hasReply) {
    buffer.writeln(
      'کاربر با «پاسخ» به این پیشنهاد پیامکی در چت نوشته است. پیام بعدی کاربر فقط دربارهٔ همین پیشنهاد است:',
    );
  } else {
    buffer.writeln(
      'کاربر $count پیشنهاد پیامکی را در چت انتخاب کرده است. پیام بعدی کاربر فقط دربارهٔ همین موارد است:',
    );
  }
  buffer.writeln();

  final renderIds = ids.isNotEmpty
      ? ids
      : [for (final row in rows) row.id];
  for (final id in renderIds) {
    final row = rowsById[id];
    if (row == null) {
      buffer.writeln('- suggestion_id: `$id` | در دسترس نیست');
      continue;
    }
    buffer.writeln(
      formatSmsContextRow(
        row: row,
        accountIds: accountIds,
        categoryIds: categoryIds,
        currency: currency,
      ),
    );
  }

  buffer
    ..writeln()
    ..writeln('قواعد:')
    ..writeln(
      '- این شناسه‌ها قطعی‌اند و از کارت‌های نمایش‌داده‌شده گرفته شده‌اند؛ لازم نیست دوباره review_sms_suggestions را صدا بزنی.',
    )
    ..writeln(
      '- برای تأیید هر مورد `confirm_sms_suggestion`، برای ویرایش `edit_sms_suggestion` و برای رد `dismiss_sms_suggestion` را با همان suggestion_id صدا بزن.',
    )
    ..writeln(
      '- اگر کاربر دربارهٔ چند مورد یک تصمیم گرفت، برای هر مورد یک فراخوانی جدا بزن و نتیجه هر کدام را کوتاه بگو.',
    )
    ..writeln(
      '- فقط وقتی تصمیم را اجرا کن که پیام کاربر صریح باشد. «باشه»، سکوت یا جملهٔ مبهم تأیید نیست؛ اگر معلوم نیست کدام مورد یا چه تغییری، بپرس.',
    )
    ..writeln(
      '- موردی که وضعیت ثبت‌شده یا ردشده دارد را دوباره تغییر نده؛ به کاربر بگو قبلاً تعیین تکلیف شده است.',
    )
    ..writeln(
      '- موردی که آماده تأیید نیست را اول با edit_sms_suggestion اصلاح کن یا بگو چه چیزی کم دارد؛ مبلغ یا حساب را حدس نزن.',
    )
    ..writeln(
      '- اگر پیام کاربر فقط سؤال یا توضیح است و تصمیمی نمی‌خواهد، هیچ ابزاری صدا نزن و از همین اطلاعات جواب بده.',
    );

  return buffer.toString();
}

/// Formats one SMS suggestion row as the shared context line used in prompts
/// and persisted chat context snapshots.
String formatSmsContextRow({
  required SmsSuggestionRow row,
  required Set<String> accountIds,
  required Set<String> categoryIds,
  required CurrencyUnit currency,
}) => _formatSmsRow(
  row,
  formatter: MoneyFormatter(unit: currency, usePersianDigits: false),
  datetime: JalaliText(persianDigits: false),
  accountIds: accountIds,
  categoryIds: categoryIds,
);

String _formatSmsRow(
  SmsSuggestionRow row, {
  required MoneyFormatter formatter,
  required JalaliText datetime,
  required Set<String> accountIds,
  required Set<String> categoryIds,
}) {
  final draft = SmsReviewRepository.draftOf(row);
  final ready = SmsReviewRepository.isReady(
    row,
    accountIds: accountIds,
    categoryIds: categoryIds,
  );
  return '- suggestion_id: `${row.id}`'
      ' | نوع: ${draft.type.labelFa}'
      ' | مبلغ: ${draft.amountRial.isZero ? 'نامشخص' : formatter.format(draft.amountRial)}'
      ' | حساب: ${draft.accountName.isEmpty ? 'نامشخص' : draft.accountName}'
      ' | دسته‌بندی: ${draft.categoryName ?? 'بدون دسته‌بندی'}'
      ' | تاریخ: ${draft.date.toIso()} (${datetime.date(draft.date)})'
      ' | زمان دریافت: ${row.receivedAt.toUtc().toIso8601String()}'
      ' | سرشماره: ${row.sender}'
      ' | توضیح: ${draft.description ?? '—'}'
      ' | الگوی پیامک: ${row.template}'
      ' | وضعیت: ${_statusLabel(row.status)}'
      ' | ویرایش‌شده: ${row.editedAt != null ? 'بله' : 'خیر'}'
      ' | آماده تأیید: ${ready ? 'بله' : 'خیر'}';
}

String _statusLabel(String status) => switch (status) {
  'pending' => 'در انتظار تأیید',
  'needsReview' => 'نیازمند بررسی',
  'possibleDuplicate' => 'شاید تکراری',
  'confirmed' => 'ثبت‌شده',
  'dismissed' => 'ردشده',
  _ => status,
};
