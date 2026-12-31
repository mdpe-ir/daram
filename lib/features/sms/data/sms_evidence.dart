import '../../../data/database/app_database.dart';
import 'sms_inbox.dart';
import 'sms_nearby_matcher.dart';
import 'sms_review_repository.dart';

Future<Map<String, List<Map<String, Object?>>>> smsEvidence(
  Iterable<SmsSuggestionRow> rows,
  SmsInbox inbox,
) async {
  if (rows.isEmpty) return {};
  try {
    if (!await inbox.hasPermission()) return {};
    final matches = await SmsNearbyMatcher.findBatch(
      inbox: inbox,
      targets: {
        for (final row in rows)
          row.id: (
            date: row.receivedAt,
            amount: SmsReviewRepository.draftOf(row).amountRial,
          ),
      },
    );
    return {
      for (final entry in matches.entries)
        entry.key: [for (final match in entry.value) match.toJson()],
    };
  } on Object {
    // Permission may be revoked while paging through the inbox.
    return {};
  }
}
