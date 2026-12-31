import '../domain/sms_message.dart';
import 'sms_inbox.dart';
import 'sms_nearby_matcher.dart';

/// Read-only financial search. Raw SMS and authentication text stay local.
class SmsSearch {
  const SmsSearch(this.inbox);
  final SmsInbox inbox;

  static final _merchant = RegExp(
    r'(?:پذیرنده|فروشگاه|خرید از(?: پذیرنده)?|پرداخت به|merchant)ٔ?[ \t:：=-]+'
    r'([\p{L} ]{2,60}?)(?= (?:به )?مبلغ|$|[\n،,.:؛\-0-9])',
    unicode: true,
    multiLine: true,
    caseSensitive: false,
  );
  static final _amount = RegExp(
    r'(?:مبلغ[ \t:]*|^)(\d[\d,.]*(?:[ \t]*(?:هزار|میلیون))?[ \t]*(?:ریال|تومان|تومن|﷼|irr))',
    multiLine: true,
    caseSensitive: false,
  );
  static final _login = RegExp(
    r'ورود|فعال سازی|احراز هویت|login|activation',
    caseSensitive: false,
  );
  static final _receipt = RegExp(
    r'سفارش|رسید|صورتحساب|کرایه|قبض|عوارض|پذیرنده',
  );
  static final _secret = RegExp(
    r'رمز|کد|محرمانه|otp|pin|password|cvv|verification|passcode',
    caseSensitive: false,
  );
  static final _invalidKeyword = RegExp(r'\d|[\[\]]');

  static String _normalize(String text) => text
      .trim()
      .toLowerCase()
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll('\u200c', ' ')
      .replaceAll(RegExp(r'\s+'), ' ');

  static const _invalid = {'ok': false, 'error': 'invalid_filters'};
  Future<Map<String, Object?>> query(Map<String, Object?> filters) async {
    const keys = {'from', 'until', 'amount_rial', 'sender', 'keywords'};
    if (filters.isEmpty || filters.keys.any((k) => !keys.contains(k))) {
      return _invalid;
    }
    for (final entry in filters.entries) {
      final value = entry.value;
      if (entry.key == 'amount_rial') {
        if (value is! int || value <= 0) return _invalid;
      } else if (value is! String ||
          value.trim().isEmpty ||
          value.length > 100) {
        return _invalid;
      }
    }
    final from = DateTime.tryParse(
      filters['from'] as String? ?? '1970-01-01T00:00:00Z',
    );
    final until = filters.containsKey('until')
        ? DateTime.tryParse(filters['until'] as String)
        : DateTime.now();
    if (from == null || until == null || until.isBefore(from)) return _invalid;
    final sender = InboxSms.normalizeSender(filters['sender'] as String? ?? '');
    if (filters.containsKey('sender') && sender.isEmpty) return _invalid;
    final keywords = _normalize(filters['keywords'] as String? ?? '');
    if (_invalidKeyword.hasMatch(keywords) ||
        RegExp(r'[۰-۹٠-٩]').hasMatch(keywords)) {
      return _invalid;
    }
    final amount = filters['amount_rial'] as int?;
    final hits = <({DateTime date, Map<String, Object?> data})>[];
    try {
      if (!await inbox.hasPermission()) {
        return {'ok': false, 'error': 'sms_permission_required'};
      }
      await for (final sms in inbox.readRange(from, until)) {
        if (sms.date.isBefore(from) || sms.date.isAfter(until)) continue;
        final address = InboxSms.normalizeSender(sms.sender);
        if (sender.isNotEmpty && address != sender) continue;
        final shape = SmsShape(sms);
        if (shape.isFailed || _login.hasMatch(shape.text)) continue;
        final auth = shape.isAuthentication || _secret.hasMatch(shape.text);
        String? excerpt;
        if (auth) {
          // Never search the OTP itself, even as an amount or keyword.
          final merchant = _merchant.firstMatch(shape.text)?.group(1)?.trim();
          if (merchant == null ||
              _secret.hasMatch(merchant) ||
              !shape.hasFinanceCue) {
            continue;
          }
          if (amount != null &&
              !_amount
                  .allMatches(shape.text)
                  .any(
                    (m) =>
                        SmsNearbyMatcher.containsMatchingAmount(m[1]!, amount),
                  )) {
            continue;
          }
          excerpt = merchant;
        } else {
          if (!shape.hasFinanceCue && !_receipt.hasMatch(shape.text)) continue;
          if (amount != null &&
              !SmsNearbyMatcher.containsMatchingAmount(shape.text, amount)) {
            continue;
          }
          excerpt = SmsNearbyMatcher.truncateTemplate(shape.template);
        }
        if (excerpt == null || !_normalize(excerpt).contains(keywords)) {
          continue;
        }
        hits.add((
          date: sms.date,
          data: {
            'received_at': sms.date.toUtc().toIso8601String(),
            'sender': ?SmsNearbyMatcher.sanitizeSender(address),
            if (auth)
              'payment_request_merchant': excerpt
            else
              'template': excerpt,
          },
        ));
        hits.sort((a, b) => b.date.compareTo(a.date));
        if (hits.length > 10) hits.removeLast();
      }
      return {
        'ok': true,
        'results': [for (final hit in hits) hit.data],
      };
    } on Object {
      return {'ok': false, 'error': 'sms_unavailable'};
    }
  }
}
