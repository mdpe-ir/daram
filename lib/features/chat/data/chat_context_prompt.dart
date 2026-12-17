import 'dart:convert';

import '../../../core/formatting/persian_formatting.dart';
import '../../../core/money/currency.dart';
import '../../../data/database/app_database.dart';
import '../domain/chat_models.dart';
import '../domain/drafts.dart';
import 'sms_focus_prompt.dart';

const int _maxReplyTextLength = 1000;
const int _maxReportJsonLength = 1200;

/// Builds the complete structured summary of the message the user replied to.
///
/// The result is stored in user message metadata (`replyToContext`) and later
/// rendered into chat history so follow-up turns keep the quoted message, its
/// attached drafts, SMS suggestions and reports.
String buildReplyTargetContext({
  required ChatMessage target,
  required List<PendingAction> actions,
  required List<SmsSuggestionRow> smsRows,
  required Set<String> accountIds,
  required Set<String> categoryIds,
  required CurrencyUnit currency,
}) {
  final text = target.content.trim();
  final truncated = _truncate(text, _maxReplyTextLength);
  final buffer = StringBuffer()
    ..writeln('[کانتکست پیام مرجع]')
    ..writeln('نقش فرستنده: ${target.isUser ? 'کاربر' : 'دستیار'}')
    ..writeln('متن پیام:')
    ..writeln('«${truncated.isEmpty ? '—' : truncated}»');

  if (actions.isNotEmpty) {
    buffer
      ..writeln()
      ..writeln(
        'پیش‌نویس‌های پیوست '
        '(${PersianDigits.toPersian('${actions.length}')} مورد):',
      );
    for (final action in actions) {
      buffer.writeln(formatPendingActionContextLine(action));
    }
  }

  final rawIds = target.metadata['smsSuggestionIds'];
  final ids = rawIds is List
      ? rawIds
            .map((item) => '$item')
            .where((id) => id.isNotEmpty)
            .toList(growable: false)
      : const <String>[];
  if (ids.isNotEmpty) {
    final rowsById = {for (final row in smsRows) row.id: row};
    buffer
      ..writeln()
      ..writeln(
        'پیشنهادهای پیامکی پیوست '
        '(${PersianDigits.toPersian('${ids.length}')} پیشنهاد):',
      );
    for (final id in ids) {
      final row = rowsById[id];
      if (row == null) {
        buffer.writeln('- suggestion_id: `$id` | در دسترس نیست');
      } else {
        buffer.writeln(
          formatSmsContextRow(
            row: row,
            accountIds: accountIds,
            categoryIds: categoryIds,
            currency: currency,
          ),
        );
      }
    }
  }

  final reports = target.metadata['reports'];
  if (reports is List && reports.isNotEmpty) {
    buffer
      ..writeln()
      ..writeln('گزارش‌های پیوست:')
      ..writeln(_encodeReports(reports));
  }

  return buffer.toString().trim();
}

/// Formats one pending action as the shared context line used in persisted
/// reply snapshots and assistant card summaries.
String formatPendingActionContextLine(PendingAction action) {
  final draft = FinancialDraft.fromPendingAction(action);
  final summary = action.payload['summary'];
  final title =
      draft?.title ??
      (summary is String && summary.trim().isNotEmpty
          ? summary.trim()
          : action.actionType);
  return '- شناسه: `${action.id}` | ابزار: ${action.actionType}'
      ' | عنوان: $title | وضعیت: ${action.status.labelFa}';
}

/// Builds the complete snapshot of the SMS suggestions the user selected or
/// replied to in the current turn, stored in `smsFocusContext` metadata.
String buildSmsFocusSnapshot({
  required List<SmsSuggestionRow> rows,
  Iterable<String>? ids,
  required Set<String> accountIds,
  required Set<String> categoryIds,
  required CurrencyUnit currency,
}) {
  final expected = ids?.where((id) => id.isNotEmpty).toList(growable: false);
  if (rows.isEmpty && (expected == null || expected.isEmpty)) {
    return 'پیشنهادهای پیامکی انتخاب‌شده در دسترس نیست.';
  }
  final rowsById = {for (final row in rows) row.id: row};
  final renderIds = expected ?? [for (final row in rows) row.id];
  final count = expected?.length ?? rows.length;
  final buffer = StringBuffer()
    ..writeln(
      'پیشنهادهای پیامکی انتخاب‌شده '
      '(${PersianDigits.toPersian('$count')} پیشنهاد):',
    );
  for (final id in renderIds) {
    final row = rowsById[id];
    if (row == null) {
      buffer.writeln('- suggestion_id: `$id` | در دسترس نیست');
    } else {
      buffer.writeln(
        formatSmsContextRow(
          row: row,
          accountIds: accountIds,
          categoryIds: categoryIds,
          currency: currency,
        ),
      );
    }
  }
  return buffer.toString().trim();
}

/// Renders a stored chat message into the history sent to the model.
///
/// User messages prefer the structured `replyToContext`/`smsFocusContext`
/// snapshots and fall back to the legacy short labels when those are absent.
/// Assistant messages keep their main content and append summaries of the
/// cards, drafts and reports attached to that turn.
String renderChatHistoryMessage(ChatMessage message) {
  if (message.isUser) return _renderUserMessage(message);
  if (message.isAssistant) return _renderAssistantMessage(message);
  return message.content;
}

String _renderUserMessage(ChatMessage message) {
  final replyContext = _nonEmptyText(message.metadata['replyToContext']);
  final smsFocusContext = _nonEmptyText(message.metadata['smsFocusContext']);
  final legacyReply = _legacyReplyPart(message.metadata);
  final legacySms = _legacySmsPart(message.metadata);

  // Preserve the exact legacy `_withQuote` behavior for old messages.
  if (replyContext == null && smsFocusContext == null) {
    final parts = <String>[?legacyReply, ?legacySms];
    if (parts.isEmpty) return message.content;
    return '${parts.join(' ')}\n${message.content}';
  }

  final sections = <String>[];
  if (replyContext != null) {
    sections.add(replyContext);
  } else if (legacyReply != null) {
    sections.add(legacyReply);
  }
  if (smsFocusContext != null) {
    sections.add(smsFocusContext);
  } else if (legacySms != null) {
    sections.add(legacySms);
  }
  return '${sections.join('\n\n')}\n${message.content}';
}

String? _legacyReplyPart(Map<String, Object?> metadata) {
  final replyPreview = metadata['replyToPreview'];
  if (replyPreview is String && replyPreview.trim().isNotEmpty) {
    return '«پاسخ به پیام: ${replyPreview.trim()}»';
  }
  return null;
}

String? _legacySmsPart(Map<String, Object?> metadata) {
  final smsLabel = metadata['smsFocusLabel'];
  final smsReply = metadata['smsReplyTo'];
  if (smsLabel is String && smsLabel.trim().isNotEmpty) {
    return '«${smsReply != null ? 'پاسخ به کارت پیامکی' : 'دستور برای پیشنهادهای پیامکی'}: '
        '${smsLabel.trim()}»';
  }
  final selection = metadata['smsSelection'];
  if (selection is List && selection.isNotEmpty) {
    return '«دستور برای ${selection.length} پیشنهاد پیامکی انتخاب‌شده»';
  }
  return null;
}

String _renderAssistantMessage(ChatMessage message) {
  final sections = <String>[];

  final smsSummaries = _summaryLines(
    message.metadata['smsSuggestionSummaries'],
  );
  if (smsSummaries.isNotEmpty) {
    sections.add('پیشنهادهای پیامکی این پاسخ:\n${smsSummaries.join('\n')}');
  } else {
    final smsIds = _idList(message.metadata['smsSuggestionIds']);
    if (smsIds.isNotEmpty) {
      sections.add(
        'پیشنهادهای پیامکی این پاسخ: '
        '${smsIds.map((id) => '`$id`').join('، ')}',
      );
    }
  }

  final actionSummaries = _summaryLines(
    message.metadata['pendingActionSummaries'],
  );
  if (actionSummaries.isNotEmpty) {
    sections.add('پیش‌نویس‌های مالی این پاسخ:\n${actionSummaries.join('\n')}');
  } else {
    final actionIds = _idList(message.metadata['pendingActionIds']);
    if (actionIds.isNotEmpty) {
      sections.add(
        'پیش‌نویس‌های مالی این پاسخ: '
        '${actionIds.map((id) => '`$id`').join('، ')}',
      );
    }
  }

  final reports = message.metadata['reports'];
  if (reports is List && reports.isNotEmpty) {
    sections.add('گزارش‌های این پاسخ:\n${_encodeReports(reports)}');
  }

  if (sections.isEmpty) return message.content;
  final prefix = message.content.trim().isEmpty ? '' : '${message.content}\n\n';
  return '$prefix${sections.join('\n\n')}';
}

String? _nonEmptyText(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String _encodeReports(List<Object?> reports) {
  String encoded;
  try {
    encoded = jsonEncode(reports);
  } on Object {
    encoded = '$reports';
  }
  return _truncate(encoded, _maxReportJsonLength);
}

String _truncate(String text, int limit) =>
    text.length <= limit ? text : '${text.substring(0, limit - 1)}…';

List<String> _idList(Object? value) {
  if (value is! List) return const <String>[];
  return [
    for (final item in value)
      if ('$item'.trim().isNotEmpty) '$item'.trim(),
  ];
}

List<String> _summaryLines(Object? value) {
  if (value is String) {
    final trimmed = value.trim();
    return trimmed.isEmpty ? const <String>[] : [trimmed];
  }
  if (value is! List) return const <String>[];
  final lines = <String>[];
  for (final item in value) {
    final line = _summaryLine(item);
    if (line.isNotEmpty) lines.add(line);
  }
  return lines;
}

String _summaryLine(Object? item) {
  if (item is String) return item.trim();
  if (item is Map) {
    final id =
        item['id'] ??
        item['actionId'] ??
        item['action_id'] ??
        item['suggestionId'] ??
        item['suggestion_id'];
    final tool = item['tool'] ?? item['actionType'] ?? item['type'];
    final title =
        item['title'] ??
        item['summary'] ??
        item['description'] ??
        item['label'];
    final status = item['statusLabel'] ?? item['status'] ?? item['state'];
    final parts = <String>[
      if (id != null && '$id'.trim().isNotEmpty) 'شناسه: `$id`',
      if (tool != null && '$tool'.trim().isNotEmpty) 'ابزار: $tool',
      if (title != null && '$title'.trim().isNotEmpty) 'عنوان: $title',
      if (status != null && '$status'.trim().isNotEmpty) 'وضعیت: $status',
    ];
    if (parts.isNotEmpty) return '- ${parts.join(' | ')}';
  }
  final text = '$item'.trim();
  return text;
}
