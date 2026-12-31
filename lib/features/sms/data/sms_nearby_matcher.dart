import '../../../core/money/rial.dart';
import '../domain/sms_message.dart';
import 'sms_inbox.dart';

/// A nearby SMS from any sender whose body contains an amount matching a bank
/// transaction, sanitized for AI context without leaking raw numbers or links.
class MatchedNearbySms {
  const MatchedNearbySms({
    required this.id,
    required this.sender,
    required this.template,
    required this.offsetSeconds,
    this.referenceMatched = false,
  });

  final String id;

  /// Sender identifier when it is a service/shortcode, or null when it looks
  /// like a personal mobile number.
  final String? sender;

  /// Masked template (all numbers replaced with `[n0]` and links with `[link]`).
  final String template;

  /// Signed offset in seconds relative to the bank SMS (`receivedAt`).
  final int offsetSeconds;
  final bool referenceMatched;

  Map<String, Object?> toJson() => {
    if (sender != null) 'sender': sender,
    'template': template,
    'offsetSeconds': offsetSeconds,
    if (referenceMatched) 'referenceMatched': true,
  };
}

/// Finds nearby SMS messages from any sender in the inbox within [window] of a
/// transaction whose body mentions the same amount in Rial or Toman (with
/// Persian, Arabic, or English digits).
class SmsNearbyMatcher {
  const SmsNearbyMatcher._();

  static const defaultWindow = Duration(hours: 1);
  static final _reference = RegExp(
    r'(?:پیگیری|رهگیری|مرجع|rrn)\s*[:#-]?\s*(\d{6,20})\b',
    caseSensitive: false,
  );
  static const defaultMaxMatches = 5;
  static const maxTemplateLength = 500;

  static final _numberToken = RegExp(r'\d+(?:,\d{3})*(?:\.\d+)?');
  static final _scaleAndUnit = RegExp(
    r'^(?:[ \t]*(هزار|میلیون))?[ \t]*(تومان|تومن|ریال|﷼|irr|rial|toman)?',
    caseSensitive: false,
  );
  static final _balance = RegExp(r'موجودی|مانده|balance', caseSensitive: false);
  static final _nonAmountBefore = RegExp(
    r'(?:شناسه|مرجع|پیگیری|'
    r'شماره\s*(?:کارت|حساب|پیگیری|سفارش|تراکنش|تلفن|تماس|موبایل)|'
    r'کد\s*(?:پیگیری|سفارش|ملی|پستی|اشتراک)|'
    r'کارت|حساب|تاریخ|ساعت)\s*[:#=]?\s*[*x×-]*\s*$',
    caseSensitive: false,
  );
  static final _personalMobile = RegExp(r'^(?:09\d{9}|(?:\+?98|0098)9\d{9})$');

  static Future<List<MatchedNearbySms>> findMatches({
    required SmsInbox inbox,
    required String targetId,
    required DateTime receivedAt,
    required Rial amountRial,
    Duration window = defaultWindow,
    int maxMatches = defaultMaxMatches,
  }) async {
    final result = await findBatch(
      inbox: inbox,
      targets: {targetId: (date: receivedAt, amount: amountRial)},
      window: window,
      maxMatches: maxMatches,
    );
    return result[targetId] ?? const [];
  }

  /// Search all senders once per batch. Outside the proximity window require
  /// a shared transaction reference as well as the amount.
  static Future<Map<String, List<MatchedNearbySms>>> findBatch({
    required SmsInbox inbox,
    required Map<String, ({DateTime date, Rial amount})> targets,
    Duration window = defaultWindow,
    int maxMatches = defaultMaxMatches,
  }) async {
    if (targets.isEmpty || maxMatches <= 0) return {};
    final result = <String, List<MatchedNearbySms>>{};
    final refs = <String, String>{};
    var from = targets.values.first.date;
    var to = from;
    for (final entry in targets.entries) {
      final date = entry.value.date;
      if (date.isBefore(from)) from = date;
      if (date.isAfter(to)) to = date;
      final body = await inbox.message(entry.key);
      if (body == null) continue;
      final text = SmsShape(
        InboxSms(id: entry.key, sender: '', body: body, date: date),
      ).text;
      final ref = _reference.firstMatch(text)?.group(1);
      if (ref != null) refs[entry.key] = ref;
    }
    final messages = refs.isEmpty
        ? inbox.readRange(from.subtract(window), to.add(window))
        : inbox.readSince(DateTime.fromMillisecondsSinceEpoch(0));
    await for (final message in messages) {
      late final shape = SmsShape(message);
      for (final entry in targets.entries) {
        if (message.id == entry.key || entry.value.amount.isZero) continue;
        final diff = message.date.difference(entry.value.date);
        final ref = refs[entry.key];
        if (diff.abs() > window && ref == null) continue;
        if (shape.isAuthentication || shape.isFailed) continue;
        final otherRef = _reference.firstMatch(shape.text)?.group(1);
        if (ref != null && otherRef != null && ref != otherRef) continue;
        if (diff.abs() > window && otherRef != ref) continue;
        if (!containsMatchingAmount(shape.text, entry.value.amount.abs.value)) {
          continue;
        }
        final masked = truncateTemplate(shape.template);
        if (masked == null) continue;
        final matches = result.putIfAbsent(entry.key, () => []);
        matches.add(
          MatchedNearbySms(
            id: message.id,
            sender: sanitizeSender(message.sender),
            template: masked,
            offsetSeconds: diff.inSeconds,
            referenceMatched: ref != null && ref == otherRef,
          ),
        );
        matches.sort((a, b) {
          if (a.referenceMatched != b.referenceMatched) {
            return a.referenceMatched ? -1 : 1;
          }
          final byDistance = a.offsetSeconds.abs().compareTo(
            b.offsetSeconds.abs(),
          );
          if (byDistance != 0) return byDistance;
          return a.id.compareTo(b.id);
        });
        if (matches.length > maxMatches) matches.removeLast();
      }
    }
    return result;
  }

  /// Returns true when [cleanedText] (already normalized via [SmsShape]) has at
  /// least one numeric token that represents [targetRial] in Rial or Toman.
  static bool containsMatchingAmount(String cleanedText, int targetRial) {
    if (targetRial <= 0 || cleanedText.isEmpty) return false;
    for (final match in _numberToken.allMatches(cleanedText)) {
      final lineStart = match.start == 0
          ? -1
          : cleanedText.lastIndexOf('\n', match.start - 1);
      final nextLine = cleanedText.indexOf('\n', match.end);
      final before = cleanedText.substring(lineStart + 1, match.start);
      final after = cleanedText.substring(
        match.end,
        nextLine < 0 ? cleanedText.length : nextLine,
      );

      if (_balance.hasMatch(before) || _nonAmountBefore.hasMatch(before)) {
        continue;
      }

      final suffix = _scaleAndUnit.firstMatch(after);
      final scaleWord = suffix?.group(1);
      final unitWord = suffix?.group(2)?.toLowerCase();

      if (scaleWord == null && unitWord == null) {
        // Skip date/time fragments (e.g. 1405/09/12, 12:30) and alphanumeric IDs.
        if (RegExp(r'^\s*[/:]\s*\d').hasMatch(after) ||
            RegExp(r'\d\s*[/:]\s*$').hasMatch(before) ||
            RegExp(r'[A-Za-z0-9]$').hasMatch(before) ||
            RegExp(r'[A-Za-z0-9][-_]$').hasMatch(before) ||
            RegExp(r'^[A-Za-z]').hasMatch(after)) {
          continue;
        }
      }

      final scaleMultiplier = switch (scaleWord) {
        'هزار' => 1000,
        'میلیون' => 1000000,
        _ => 1,
      };
      final isExplicitToman =
          unitWord != null &&
          (unitWord.contains('توم') ||
              unitWord.contains('تمن') ||
              unitWord == 'toman');
      final isExplicitRial = unitWord != null && !isExplicitToman;

      final raw = match.group(0)!.replaceAll(',', '');
      if (isExplicitRial) {
        if (_exactScaledEquals(raw, scaleMultiplier, targetRial)) return true;
      } else if (isExplicitToman) {
        if (_exactScaledEquals(raw, scaleMultiplier * 10, targetRial)) {
          return true;
        }
      } else {
        // Unit omitted: allow either Rial or Toman interpretation.
        if (_exactScaledEquals(raw, scaleMultiplier, targetRial) ||
            _exactScaledEquals(raw, scaleMultiplier * 10, targetRial)) {
          return true;
        }
      }
    }
    return false;
  }

  /// Checks whether decimal string [raw] * [multiplier] == [targetRial] using
  /// exact integer arithmetic (rejecting non-integer scaled results).
  static bool _exactScaledEquals(String raw, int multiplier, int targetRial) {
    final dot = raw.indexOf('.');
    if (dot < 0) {
      final value = int.tryParse(raw);
      if (value == null || value <= 0) return false;
      if (value > Rial.maxAbsoluteValue ~/ multiplier) return false;
      return value * multiplier == targetRial;
    }

    final wholePart = raw.substring(0, dot);
    final fracPart = raw.substring(dot + 1);
    if (wholePart.isEmpty || fracPart.isEmpty || fracPart.length > 6) {
      return false;
    }
    final whole = int.tryParse(wholePart);
    final frac = int.tryParse(fracPart);
    if (whole == null || frac == null) return false;

    var denom = 1;
    for (var i = 0; i < fracPart.length; i++) {
      denom *= 10;
    }
    // Only allow fractional digits when they scale cleanly into integer Rials.
    if ((frac * multiplier) % denom != 0) return false;
    final fracScaled = (frac * multiplier) ~/ denom;
    if (whole > (Rial.maxAbsoluteValue - fracScaled) ~/ multiplier) {
      return false;
    }
    final total = whole * multiplier + fracScaled;
    return total > 0 && total == targetRial;
  }

  static String? sanitizeSender(String sender) {
    final normalized = sender.trim();
    if (normalized.isEmpty) return null;
    if (_personalMobile.hasMatch(normalized)) return null;
    return normalized;
  }

  static String? truncateTemplate(String template) {
    final trimmed = template.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.runes.length <= maxTemplateLength) return trimmed;
    return String.fromCharCodes(trimmed.runes.take(maxTemplateLength));
  }
}
