import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/app_providers.dart';
import '../../../core/errors/app_exception.dart';
import '../../../data/database/app_database.dart';
import '../data/sms_auto_suggest_service.dart';
import '../data/sms_inbox.dart';
import '../data/sms_search.dart';
import '../data/sms_nearby_matcher.dart';
import '../data/sms_review_repository.dart';
import '../domain/sms_message.dart';
import 'sms_controller.dart';

const _notConfigured =
    'برای پیشنهاد خودکار اول سرویس هوش مصنوعی را در تنظیمات فعال کن.';

/// Asks the configured AI provider for a type/category/description suggestion
/// for [row] and saves it on the suggestion's draft.
///
/// Only masked templates and local summaries leave the device; the SMS body,
/// amounts, accounts and card numbers are never sent to the model.
Future<void> applySmsAutoSuggestion(WidgetRef ref, SmsSuggestionRow row) async {
  final settings = ref.read(settingsControllerProvider).value;
  if (settings == null || !settings.isAIConfigured) {
    throw const ValidationException(_notConfigured);
  }
  final config = settings.aiConfig;
  final repository = ref.read(smsReviewRepositoryProvider);
  final categoryRepository = ref.read(categoryRepositoryProvider);
  final inbox = ref.read(smsInboxProvider);
  final providerRegistry = ref.read(aiProviderRegistryProvider);
  final registry = await ref.read(toolRegistryProvider.future);
  final categories = await categoryRepository.list();
  final categoryMap = {
    for (final category in categories)
      category.id: '${category.type.name} / ${category.name}',
  };
  final history = <Map<String, Object?>>[];
  for (final item in await repository.confirmedHistory()) {
    final draft = SmsReviewRepository.draftOf(item);
    history.add({
      'template': item.template,
      'type': draft.type.name,
      if (draft.categoryId != null) 'categoryId': draft.categoryId,
      if (draft.description != null) 'description': draft.description,
      'sender': item.sender,
    });
  }

  Future<String?> readMaskedTemplate(String sourceId) async {
    try {
      final body = await inbox.message(sourceId);
      if (body == null) return null;
      final shape = SmsShape(
        InboxSms(
          id: sourceId,
          sender: row.sender,
          body: body,
          date: row.receivedAt,
        ),
      );
      if (shape.isAuthentication) return null;
      return SmsNearbyMatcher.truncateTemplate(shape.template);
    } on Object {
      return null;
    }
  }

  final draft = SmsReviewRepository.draftOf(row);
  var template = row.template;
  String? contextTemplate;
  var relatedMessages = const <Map<String, Object?>>[];
  if (SmsInbox.supported &&
      await inbox.hasPermission().catchError((Object _) => false)) {
    template = await readMaskedTemplate(row.id) ?? row.template;
    var nearby = const <MatchedNearbySms>[];
    try {
      nearby = await SmsNearbyMatcher.findMatches(
        inbox: inbox,
        targetId: row.id,
        receivedAt: row.receivedAt,
        amountRial: draft.amountRial,
      );
    } on Object {
      nearby = const [];
    }
    relatedMessages = [for (final item in nearby) item.toJson()];
    final matchedIds = {for (final item in nearby) item.id};
    if (row.contextMessageId case final receipt?
        when !matchedIds.contains(receipt)) {
      contextTemplate = await readMaskedTemplate(receipt);
    }
  }

  final service = SmsAutoSuggestService(
    providerRegistry.forKind(config.provider),
    config,
  );
  final suggestion = await service.suggest(
    search: SmsSearch(inbox),
    searchTool: registry.byName('search_sms'),
    receivedAt: row.receivedAt,
    amountRial: draft.amountRial.value,
    currentType: draft.type,
    currentCategoryId: draft.categoryId,
    currentDescription: draft.description,
    template: template,
    contextTemplate: contextTemplate,
    relatedMessages: relatedMessages,
    categories: categoryMap,
    history: history,
  );
  final updated = applySmsAutoSuggestionToDraft(
    draft: draft,
    suggestion: suggestion,
    categories: categories,
  );
  await repository.updateDraft(row.id, updated);
}

/// Runs [applySmsAutoSuggestion] and shows the shared success/failure feedback.
Future<bool> runSmsAutoSuggestion(
  BuildContext context,
  WidgetRef ref,
  SmsSuggestionRow row,
) async {
  try {
    await applySmsAutoSuggestion(ref, row);
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('پیشنهاد خودکار اعمال شد.')),
        );
    }
    return true;
  } on AppException catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(error.message)));
    }
    return false;
  } on Object {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('پیشنهاد خودکار انجام نشد. دوباره تلاش کن.'),
          ),
        );
    }
    return false;
  }
}
