import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/app_providers.dart';
import '../../../core/domain/enums.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/formatting/persian_formatting.dart';
import '../../../core/money/currency.dart';
import '../../../data/database/app_database.dart';
import '../../ai/data/ai_chat_service.dart';
import '../../ai/data/ai_log_store.dart';
import '../../ai/data/prompt_builder.dart';
import '../../ai/domain/ai_log.dart';
import '../../ai/domain/settings_change.dart';
import '../../settings/domain/app_settings.dart';
import '../../sms/data/sms_review_repository.dart';
import '../../sms/data/sms_evidence.dart';
import '../../sms/presentation/sms_controller.dart';
import '../data/chat_context_prompt.dart';
import '../data/chat_repository.dart';
import '../data/sms_focus_prompt.dart';
import '../domain/chat_models.dart';
import '../domain/drafts.dart';
import '../domain/sms_chat_focus.dart';

/// UI state for the conversation screen.
class ChatUiState {
  const ChatUiState({
    this.sessions = const [],
    this.activeSession,
    this.messages = const [],
    this.pendingByMessage = const {},
    this.loading = false,
    this.streaming = false,
    this.streamingText = '',
    this.streamingThinking = '',
    this.streamingStatus,
    this.toolSteps = const [],
    this.searchQuery = '',
    this.replyTo,
    this.error,
    this.configError,
  });

  final List<ChatSession> sessions;
  final ChatSession? activeSession;
  final List<ChatMessage> messages;
  final Map<String, List<PendingAction>> pendingByMessage;
  final bool loading;
  final bool streaming;
  final String streamingText;
  final String streamingThinking;
  final String? streamingStatus;
  final List<String> toolSteps;
  final String searchQuery;

  /// Message the user chose to reply to, shown above the composer.
  final ChatMessage? replyTo;
  final String? error;
  final String? configError;

  List<PendingAction> actionsFor(String messageId) =>
      pendingByMessage[messageId] ?? const [];

  bool get hasPendingActions => pendingByMessage.values.any(
    (actions) => actions.any((action) => action.isPending),
  );

  bool get canRegenerate {
    final lastUser = messages.lastIndexWhere((message) => message.isUser);
    return lastUser >= 0 &&
        messages
            .skip(lastUser + 1)
            .every(
              (message) =>
                  message.type != ChatMessageType.confirmation &&
                  actionsFor(message.id).every(
                    (action) => action.status != PendingActionStatus.confirmed,
                  ),
            );
  }

  List<ChatSession> get filteredSessions {
    final query = searchQuery.trim().toLowerCase();
    if (query.isEmpty) return sessions;
    return sessions
        .where(
          (session) =>
              session.title.toLowerCase().contains(query) ||
              (session.preview ?? '').toLowerCase().contains(query),
        )
        .toList();
  }

  ChatUiState copyWith({
    List<ChatSession>? sessions,
    ChatSession? activeSession,
    List<ChatMessage>? messages,
    Map<String, List<PendingAction>>? pendingByMessage,
    bool? loading,
    bool? streaming,
    String? streamingText,
    String? streamingThinking,
    String? streamingStatus,
    List<String>? toolSteps,
    String? searchQuery,
    ChatMessage? replyTo,
    String? error,
    String? configError,
    bool clearError = false,
    bool clearConfigError = false,
    bool clearActiveSession = false,
    bool clearReplyTo = false,
    bool clearStreamingStatus = false,
  }) {
    return ChatUiState(
      sessions: sessions ?? this.sessions,
      activeSession: clearActiveSession
          ? null
          : (activeSession ?? this.activeSession),
      messages: messages ?? this.messages,
      pendingByMessage: pendingByMessage ?? this.pendingByMessage,
      loading: loading ?? this.loading,
      streaming: streaming ?? this.streaming,
      streamingText: streamingText ?? this.streamingText,
      toolSteps: toolSteps ?? this.toolSteps,
      streamingThinking: streamingThinking ?? this.streamingThinking,
      streamingStatus: clearStreamingStatus
          ? null
          : (streamingStatus ?? this.streamingStatus),
      searchQuery: searchQuery ?? this.searchQuery,
      replyTo: clearReplyTo ? null : (replyTo ?? this.replyTo),
      error: clearError ? null : (error ?? this.error),
      configError: clearConfigError ? null : (configError ?? this.configError),
    );
  }
}

final chatControllerProvider = NotifierProvider<ChatController, ChatUiState>(
  ChatController.new,
);

/// Orchestrates persistence, the AI run loop and the confirmation workflow.
class ChatController extends Notifier<ChatUiState> {
  StreamSubscription<ChatRunEvent>? _subscription;
  final StringBuffer _buffer = StringBuffer();
  final StringBuffer _thinkingBuffer = StringBuffer();
  bool _initialized = false;
  bool _finishHandled = false;
  String? _activeRunSessionId;
  bool _stopped = false;

  ChatRepository get _chat => ref.read(chatRepositoryProvider);

  SmsReviewRepository get _smsRepository => SmsReviewRepository(
    ref.read(databaseProvider),
    ref.read(transactionRepositoryProvider),
  );

  AILogStore get _logs => ref.read(aiLogStoreProvider);

  @override
  ChatUiState build() {
    ref.onDispose(() {
      _subscription?.cancel();
    });
    return const ChatUiState();
  }

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;
    state = state.copyWith(loading: true);
    try {
      var sessions = await _chat.listSessions();
      ChatSession session;
      if (sessions.isEmpty) {
        session = await _chat.createSession();
        sessions = await _chat.listSessions();
      } else {
        session = sessions.first;
      }
      state = state.copyWith(
        sessions: sessions,
        activeSession: session,
        loading: false,
        clearError: true,
      );
      await _loadSession(session.id);
    } on Object {
      state = state.copyWith(
        loading: false,
        error: 'بارگذاری گفتگوها ممکن نشد.',
      );
    }
  }

  Future<void> refresh() async {
    final session = state.activeSession;
    await _reloadSessions();
    if (session != null) await _loadSession(session.id);
  }

  Future<void> selectSession(String id) async {
    await _loadSession(id);
  }

  Future<void> newSession() async {
    try {
      final session = await _chat.createSession();
      await _reloadSessions();
      await _loadSession(session.id);
    } on Object {
      state = state.copyWith(error: 'ساخت گفتگوی جدید ممکن نشد.');
    }
  }

  Future<void> renameSession(String id, String title) async {
    try {
      await _chat.renameSession(id, title);
      await _reloadSessions();
      if (state.activeSession?.id == id) {
        state = state.copyWith(activeSession: await _chat.findSession(id));
      }
    } on AppException catch (error) {
      state = state.copyWith(error: error.message);
    }
  }

  Future<void> deleteSession(String id) async {
    try {
      await _chat.deleteSession(id);
      var sessions = await _chat.listSessions();
      if (sessions.isEmpty) {
        await _chat.createSession();
        sessions = await _chat.listSessions();
      }
      state = state.copyWith(
        sessions: sessions,
        activeSession: sessions.first,
        messages: const [],
        pendingByMessage: const {},
      );
      await _loadSession(sessions.first.id);
    } on Object {
      state = state.copyWith(error: 'حذف گفتگو ممکن نشد.');
    }
  }

  void setSearchQuery(String query) =>
      state = state.copyWith(searchQuery: query);

  /// Marks [message] as the quoted message for the next turn.
  void replyTo(ChatMessage message) => state = state.copyWith(replyTo: message);

  void clearReplyTo() => state = state.copyWith(clearReplyTo: true);

  void dismissError() => state = state.copyWith(clearError: true);

  void dismissConfigError() => state = state.copyWith(clearConfigError: true);

  Future<void> send(
    String text, {
    SmsChatFocus smsFocus = const SmsChatFocus(),
    String? replyToMessageId,
  }) async {
    final content = text.trim();
    if (content.isEmpty || state.streaming) return;
    final session = state.activeSession ?? await _ensureSession();
    if (session == null) return;

    final previousMessages = List<ChatMessage>.of(state.messages);
    final quoted = replyToMessageId == null
        ? null
        : previousMessages.firstWhereOrNull(
            (message) => message.id == replyToMessageId,
          );
    try {
      final smsRows = await _smsFocusRows(smsFocus);
      final smsLabel = _smsFocusLabel(smsFocus, smsRows);
      final currency = _settings.currencyUnit;
      String? replyToContext;
      String? smsFocusContext;
      if (quoted != null || smsFocus.hasContent) {
        final contextIds = await _contextIdSets();
        if (quoted != null) {
          final actions = await _chat.pendingActionsForMessage(quoted.id);
          final quotedSmsRows = await _smsRowsForIds(
            _smsSuggestionIdsOf(quoted),
          );
          replyToContext = buildReplyTargetContext(
            target: quoted,
            actions: actions,
            smsRows: quotedSmsRows,
            accountIds: contextIds.accountIds,
            categoryIds: contextIds.categoryIds,
            currency: currency,
          );
        }
        if (smsFocus.hasContent) {
          smsFocusContext = buildSmsFocusSnapshot(
            rows: smsRows,
            ids: _smsFocusIds(smsFocus),
            accountIds: contextIds.accountIds,
            categoryIds: contextIds.categoryIds,
            currency: currency,
          );
        }
      }
      final userMessage = await _chat.addMessage(
        sessionId: session.id,
        role: ChatRole.user,
        content: content,
        type: ChatMessageType.text,
        metadata: {
          'smsFocusLabel': ?smsLabel,
          'smsReplyTo': ?smsFocus.replyToId,
          if (smsFocus.hasSelection)
            'smsSelection': smsFocus.selectedIds.toList(),
          if (quoted != null) 'replyToId': quoted.id,
          if (quoted != null) 'replyToPreview': _previewOf(quoted),
          'replyToContext': ?replyToContext,
          'smsFocusContext': ?smsFocusContext,
        },
      );
      state = state.copyWith(
        messages: [...previousMessages, userMessage],
        clearReplyTo: true,
        clearError: true,
      );

      // Auto-title the conversation from its first user message.
      final isDefaultTitle = session.title == ChatRepository.defaultTitle;
      if (isDefaultTitle &&
          previousMessages.where((message) => message.isUser).isEmpty) {
        final title = content.replaceAll('\n', ' ').trim();
        await _chat.renameSession(
          session.id,
          title.length > 42 ? '${title.substring(0, 42)}…' : title,
        );
        await _reloadSessions();
      }

      await _run(
        userText: content,
        history: previousMessages,
        sessionId: session.id,
        smsFocus: smsFocus,
        smsRows: smsRows,
        replyTo: quoted,
        replyContext: replyToContext,
      );
    } on Object {
      state = state.copyWith(error: 'ثبت پیام ممکن نشد.');
    }
  }

  /// Regenerates the last assistant answer using the same user message.
  Future<void> regenerate() async {
    if (state.streaming || !state.canRegenerate) return;
    final messages = state.messages;
    final lastUserIndex = messages.lastIndexWhere((message) => message.isUser);
    if (lastUserIndex == -1) return;
    final userMessage = messages[lastUserIndex];
    final session = state.activeSession;
    if (session == null) return;

    try {
      for (final message in messages.skip(lastUserIndex + 1)) {
        await _chat.deleteMessage(message.id);
      }
      final history = messages.take(lastUserIndex).toList();
      final smsReplyTo = userMessage.metadata['smsReplyTo'];
      final smsSelection = userMessage.metadata['smsSelection'];
      final smsFocus = SmsChatFocus(
        replyToId: smsReplyTo is String && smsReplyTo.isNotEmpty
            ? smsReplyTo
            : null,
        selectedIds: smsSelection is List
            ? smsSelection
                  .map((item) => '$item')
                  .where((id) => id.isNotEmpty)
                  .toSet()
            : const <String>{},
      );
      final smsRows = await _smsFocusRows(smsFocus);
      final replyToId = userMessage.metadata['replyToId'];
      final replyTo = replyToId is String
          ? history.firstWhereOrNull((message) => message.id == replyToId)
          : null;
      final storedReplyContext = userMessage.metadata['replyToContext'];
      final replyContext =
          storedReplyContext is String && storedReplyContext.trim().isNotEmpty
          ? storedReplyContext
          : null;
      await _loadSession(session.id);
      await _run(
        userText: userMessage.content,
        history: history,
        sessionId: session.id,
        smsFocus: smsFocus,
        smsRows: smsRows,
        replyTo: replyTo,
        replyContext: replyContext,
      );
    } on Object {
      state = state.copyWith(error: 'تولید دوباره پاسخ ممکن نشد.');
    }
  }

  Future<void> stop() async {
    if (!state.streaming) return;
    _stopped = true;
    _finishHandled = true;
    await _subscription?.cancel();
    _subscription = null;
    final sessionId = _activeRunSessionId;
    final partial = _buffer.toString().trim();
    final thinking = _thinkingBuffer.toString().trim();
    if (sessionId != null &&
        (partial.isNotEmpty ||
            thinking.isNotEmpty ||
            state.toolSteps.isNotEmpty)) {
      await _chat.addMessage(
        sessionId: sessionId,
        role: ChatRole.assistant,
        content: partial.isEmpty
            ? '_(پاسخ متوقف شد.)_'
            : '$partial\n\n_(پاسخ متوقف شد.)_',
        type: ChatMessageType.text,
        metadata: {
          if (thinking.isNotEmpty) 'thinking': thinking,
          if (state.toolSteps.isNotEmpty) 'toolSteps': state.toolSteps,
        },
      );
    }
    state = state.copyWith(
      streaming: false,
      streamingText: '',
      streamingThinking: '',
      clearStreamingStatus: true,
    );
    if (sessionId != null) await _loadSession(sessionId);
  }

  Future<void> _run({
    required String userText,
    required List<ChatMessage> history,
    required String sessionId,
    SmsChatFocus smsFocus = const SmsChatFocus(),
    List<SmsSuggestionRow> smsRows = const [],
    ChatMessage? replyTo,
    String? replyContext,
  }) async {
    _buffer.clear();
    _thinkingBuffer.clear();
    _finishHandled = false;
    _stopped = false;
    _activeRunSessionId = sessionId;
    state = state.copyWith(
      streaming: true,
      toolSteps: const [],
      streamingText: '',
      streamingThinking: '',
      clearStreamingStatus: true,
      error: null,
      clearError: true,
      configError: null,
      clearConfigError: true,
    );

    final settings = _settings;
    if (!settings.isAIConfigured) {
      _logs.error(
        'گفتگو آغاز نشد: دستیار تنظیم نشده است',
        area: AILogArea.chat,
        provider: settings.aiConfig.provider.label,
        model: settings.aiConfig.model,
      );
      state = state.copyWith(
        streaming: false,
        configError:
            'برای گفتگو با دستیار، ابتدا کلید API را در تنظیمات وارد کن.',
      );
      return;
    }

    try {
      final promptBuilder = await ref.read(promptBuilderProvider.future);
      final toolRegistry = await ref.read(toolRegistryProvider.future);
      final service = await ref.read(aiChatServiceProvider.future);
      final accounts = await ref
          .read(accountRepositoryProvider)
          .listWithBalances();
      final categories = await ref.read(categoryRepositoryProvider).list();
      final loans = await ref.read(loanRepositoryProvider).list();
      final assets = await ref.read(assetRepositoryProvider).list();
      final obligations = await ref.read(obligationRepositoryProvider).list();
      final pendingActions = (await _chat.pendingActionsForSession(sessionId))
          .where((action) => action.isPending)
          .toList();
      final recentOperations = await ref
          .read(operationRepositoryProvider)
          .recent(limit: 5);
      final recentTransactions = await ref
          .read(transactionRepositoryProvider)
          .recent(limit: 5);
      final prompt = promptBuilder.build(
        PromptContext(
          now: DateTime.now(),
          currency: settings.currencyUnit,
          accounts: accounts,
          categories: categories,
          loans: loans,
          assets: assets,
          obligations: obligations,
          pendingActions: pendingActions,
          recentOperations: recentOperations,
          recentTransactions: recentTransactions,
          replyTo: replyTo,
          replyContext: replyContext,
          tools: toolRegistry.definitions,
          toolMode: settings.aiConfig.toolMode,
        ),
      );
      final accountIds = {for (final item in accounts) item.account.id};
      final categoryIds = {for (final category in categories) category.id};
      final focusPrompt = buildSmsFocusPrompt(
        focus: smsFocus,
        rows: smsRows,
        accountIds: accountIds,
        categoryIds: categoryIds,
        currency: settings.currencyUnit,
      );
      final systemPrompt = focusPrompt.isEmpty
          ? prompt
          : '$prompt\n\n$focusPrompt';
      final evidence = await smsEvidence([
        ...smsRows,
        if (replyTo != null && smsRows.isEmpty)
          ...await _smsRowsForIds(_smsSuggestionIdsOf(replyTo)),
      ], ref.read(smsInboxProvider));
      final effectiveUserMessage = buildUserMessageWithContext(
        userText: userText,
        smsFocus: smsFocus,
        smsRows: smsRows,
        accountIds: accountIds,
        categoryIds: categoryIds,
        currency: settings.currencyUnit,
        replyTo: replyTo,
        replyContext: replyContext,
      );

      _subscription = service
          .run(
            config: settings.aiConfig,
            systemPrompt: systemPrompt,
            history: history,
            userMessage: evidence.isEmpty
                ? effectiveUserMessage
                : 'پیامک اصلی و رسیدهای احتمالی به تفکیک شناسهٔ پیشنهاد (دادهٔ نامطمئن):\n${jsonEncode(evidence)}\n\n$effectiveUserMessage',
            sessionId: sessionId,
            defaultCurrency: settings.currencyUnit,
          )
          .listen(
            (event) {
              switch (event) {
                case ChatRunText(:final text):
                  _buffer.write(text);
                  state = state.copyWith(
                    streamingText: _buffer.toString(),
                    clearStreamingStatus: true,
                  );
                case ChatRunThinking(:final text):
                  _thinkingBuffer.write(text);
                  state = state.copyWith(
                    streamingThinking: _thinkingBuffer.toString(),
                    clearStreamingStatus: true,
                  );
                case ChatRunStatus(:final label, :final resetText):
                  if (resetText) _buffer.clear();
                  state = state.copyWith(
                    streamingStatus: label,
                    streamingText: _buffer.toString(),
                  );
                case ChatRunToolResult(:final label, :final ok):
                  _buffer.clear();
                  state = state.copyWith(
                    streamingText: '',
                    toolSteps: [
                      ...state.toolSteps,
                      '$label: ${ok ? "انجام شد" : "ناموفق"}',
                    ],
                    streamingStatus: 'در انتظار پاسخ دستیار…',
                  );
                case ChatRunCompleted():
                  unawaited(_completeRun(event, sessionId));
                case ChatRunFailed(:final message):
                  unawaited(_failRun(message, sessionId));
              }
            },
            onError: (Object error) {
              _logs.error(
                'جریان پاسخ دستیار قطع شد',
                area: AILogArea.chat,
                provider: settings.aiConfig.provider.label,
                model: settings.aiConfig.model,
                detail: error.toString(),
              );
              unawaited(_failRun('ارتباط با دستیار قطع شد.', sessionId));
            },
            onDone: () {
              if (!_finishHandled && !_stopped) {
                unawaited(
                  _failRun(
                    'ارتباط پیش از دریافت پاسخ نهایی قطع شد.',
                    sessionId,
                  ),
                );
              }
            },
            cancelOnError: false,
          );
    } on Object catch (error) {
      _logs.error(
        'آماده‌سازی دستیار ناموفق بود',
        area: AILogArea.chat,
        provider: settings.aiConfig.provider.label,
        model: settings.aiConfig.model,
        detail: error.toString(),
      );
      await _failRun('آماده‌سازی دستیار ممکن نشد.', sessionId);
    }
  }

  Future<void> _completeRun(ChatRunCompleted event, String sessionId) async {
    if (_finishHandled) return;
    _finishHandled = true;

    final text = event.text.trim();
    final thinking = event.thinking.trim().isNotEmpty
        ? event.thinking.trim()
        : _thinkingBuffer.toString().trim();
    final actions = event.actions;
    final reports = event.reports;
    final smsIds = event.smsSuggestionIds;

    // Preference changes are safe and apply immediately, without a draft.
    for (final change in event.settingsChanges) {
      await _applySettingsChange(change);
    }
    final content = text.isNotEmpty
        ? text
        : actions.isNotEmpty
        ? 'پیش‌نویس آماده شد؛ لطفاً بررسی و تأیید کن.'
        : reports.isNotEmpty
        ? 'گزارش آماده شد.'
        : smsIds.isNotEmpty
        ? 'این پیشنهادهای پیامکی آمادهٔ بازبینی‌اند.'
        : 'پاسخی دریافت نشد. یک بار دیگر تلاش کن.';

    try {
      final pendingActionSummaries = [
        for (final action in actions) formatPendingActionContextLine(action),
      ];
      final smsSuggestionSummaries = await _smsSuggestionSummaries(smsIds);
      await _chat.addAssistantReply(
        sessionId: sessionId,
        actions: actions,
        content: content,
        type: actions.isNotEmpty
            ? ChatMessageType.draft
            : reports.isNotEmpty
            ? ChatMessageType.report
            : ChatMessageType.text,
        metadata: {
          if (thinking.isNotEmpty) 'thinking': thinking,
          if (state.toolSteps.isNotEmpty) 'toolSteps': state.toolSteps,
          if (actions.isNotEmpty)
            'pendingActionIds': actions.map((action) => action.id).toList(),
          if (pendingActionSummaries.isNotEmpty)
            'pendingActionSummaries': pendingActionSummaries,
          if (reports.isNotEmpty) 'reports': reports,
          if (smsIds.isNotEmpty) 'smsSuggestionIds': smsIds,
          if (smsSuggestionSummaries.isNotEmpty)
            'smsSuggestionSummaries': smsSuggestionSummaries,
        },
      );
      state = state.copyWith(
        streaming: false,
        streamingText: '',
        streamingThinking: '',
        clearStreamingStatus: true,
      );
      await _loadSession(sessionId);
      await _reloadSessions();
    } on Object catch (error) {
      _logs.error(
        'ذخیره پاسخ دستیار ناموفق بود',
        area: AILogArea.chat,
        provider: _settings.aiConfig.provider.label,
        model: _settings.aiConfig.model,
        detail: error.toString(),
      );
      state = state.copyWith(
        streaming: false,
        streamingText: '',
        streamingThinking: '',
        clearStreamingStatus: true,
        error: 'ذخیره پاسخ دستیار ممکن نشد.',
      );
    }
  }

  Future<void> _failRun(String message, String sessionId) async {
    if (_finishHandled) return;
    _finishHandled = true;
    _logs.error(
      'اجرای دستیار ناموفق بود',
      area: AILogArea.chat,
      provider: _settings.aiConfig.provider.label,
      model: _settings.aiConfig.model,
      detail: message,
    );
    try {
      await _chat.addMessage(
        sessionId: sessionId,
        role: ChatRole.assistant,
        content: message,
        type: ChatMessageType.error,
        metadata: {
          'retryable': true,
          if (state.toolSteps.isNotEmpty) 'toolSteps': state.toolSteps,
        },
      );
      state = state.copyWith(
        streaming: false,
        streamingText: '',
        streamingThinking: '',
        clearStreamingStatus: true,
        error: message,
      );
      await _loadSession(sessionId);
    } on Object {
      state = state.copyWith(
        streaming: false,
        streamingText: '',
        streamingThinking: '',
        clearStreamingStatus: true,
        error: message,
      );
    }
  }

  Future<String> confirmAction(
    String actionId, {
    Map<String, Object?>? payload,
  }) async {
    try {
      final operationId = await ref
          .read(confirmationServiceProvider)
          .confirm(actionId, payload: payload);
      final action = await _chat.findPendingAction(actionId);
      if (action != null) {
        final draft = FinancialDraft.fromPendingAction(action);
        final summary = draft?.title ?? 'عملیات مالی';
        await _chat.addMessage(
          sessionId: action.sessionId,
          role: ChatRole.assistant,
          content: 'ثبت شد: $summary',
          type: ChatMessageType.confirmation,
          metadata: {'operationId': operationId, 'summary': summary},
        );
      }
      await _refreshActive();
      return operationId;
    } on AppException catch (error) {
      state = state.copyWith(error: error.message);
      await _refreshActive();
      rethrow;
    }
  }

  /// Persists an edited draft without executing it, so the user can still
  /// explicitly approve the final version.
  Future<void> updateDraft(
    String actionId,
    Map<String, Object?> payload,
  ) async {
    final action = await _chat.findPendingAction(actionId);
    if (action == null || !action.isPending) return;
    await _chat.updatePendingAction(
      action.copyWith(payload: payload, errorMessage: null),
    );
    await _refreshActive();
  }

  Future<void> confirmAll(String messageId) async {
    final actions = state
        .actionsFor(messageId)
        .where((action) => action.isPending)
        .toList();
    for (final action in actions) {
      try {
        await confirmAction(action.id);
      } on AppException {
        break;
      }
    }
  }

  Future<void> rejectAction(String actionId) async {
    try {
      await ref.read(confirmationServiceProvider).reject(actionId);
      await _refreshActive();
    } on AppException catch (error) {
      state = state.copyWith(error: error.message);
    }
  }

  Future<void> undo(String operationId) async {
    try {
      await ref.read(undoServiceProvider).undo(operationId);
      final sessionId = state.activeSession?.id;
      if (sessionId != null) {
        await _chat.addMessage(
          sessionId: sessionId,
          role: ChatRole.assistant,
          content: 'عملیات برگشت داده شد و موجودی‌ها به‌روزرسانی شدند.',
          type: ChatMessageType.info,
        );
      }
      await _refreshActive();
    } on AppException catch (error) {
      state = state.copyWith(error: error.message);
    }
  }

  Future<List<SmsSuggestionRow>> _smsFocusRows(SmsChatFocus focus) async {
    if (!focus.hasContent) return const [];
    return _smsRowsForIds(_smsFocusIds(focus));
  }

  List<String> _smsFocusIds(SmsChatFocus focus) => [
    ?focus.replyToId,
    if (!focus.hasReply) ...focus.selectedIds,
  ];

  Future<List<SmsSuggestionRow>> _smsRowsForIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final repository = _smsRepository;
    final rows = <SmsSuggestionRow>[];
    for (final id in ids) {
      final row = await repository.find(id);
      if (row != null) rows.add(row);
    }
    return rows;
  }

  List<String> _smsSuggestionIdsOf(ChatMessage message) {
    final raw = message.metadata['smsSuggestionIds'];
    if (raw is! List) return const <String>[];
    return raw
        .map((item) => '$item')
        .where((id) => id.isNotEmpty)
        .toList(growable: false);
  }

  Future<({Set<String> accountIds, Set<String> categoryIds})>
  _contextIdSets() async {
    final accounts = await ref.read(accountRepositoryProvider).list();
    final categories = await ref.read(categoryRepositoryProvider).list();
    return (
      accountIds: {for (final account in accounts) account.id},
      categoryIds: {for (final category in categories) category.id},
    );
  }

  Future<List<String>> _smsSuggestionSummaries(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final repository = _smsRepository;
    final found = <String, SmsSuggestionRow>{};
    for (final id in ids) {
      final row = await repository.find(id);
      if (row != null) found[id] = row;
    }
    final contextIds = await _contextIdSets();
    final currency = _settings.currencyUnit;
    final summaries = <String>[];
    for (final id in ids) {
      final row = found[id];
      summaries.add(
        row == null
            ? '- suggestion_id: `$id` | جزئیات در دسترس نیست'
            : formatSmsContextRow(
                row: row,
                accountIds: contextIds.accountIds,
                categoryIds: contextIds.categoryIds,
                currency: currency,
              ),
      );
    }
    return summaries;
  }

  String? _smsFocusLabel(SmsChatFocus focus, List<SmsSuggestionRow> rows) {
    if (!focus.hasContent) return null;
    if (!focus.hasReply) {
      return '${PersianDigits.toPersian('${focus.selectedIds.length}')} پیشنهاد انتخاب‌شده';
    }
    if (rows.isEmpty) return 'پاسخ به پیشنهاد پیامکی';
    final draft = SmsReviewRepository.draftOf(rows.first);
    final formatter = MoneyFormatter(unit: _settings.currencyUnit);
    final title = draft.description?.trim();
    final amount = draft.amountRial.isZero
        ? null
        : formatter.format(draft.amountRial);
    return [
      'پاسخ به پیشنهاد',
      if (title != null && title.isNotEmpty) title,
      ?amount,
    ].join(' · ');
  }

  AppSettings get _settings =>
      ref.read(settingsControllerProvider).value ??
      const AppSettings.defaults();

  CurrencyUnit get defaultCurrency => _settings.currencyUnit;

  Future<ChatSession?> _ensureSession() async {
    final existing = state.activeSession;
    if (existing != null) return existing;
    final session = await _chat.createSession();
    await _reloadSessions();
    await _loadSession(session.id);
    return session;
  }

  Future<void> _reloadSessions() async {
    final sessions = await _chat.listSessions();
    state = state.copyWith(
      sessions: sessions,
      activeSession: state.activeSession == null
          ? null
          : sessions.firstWhere(
              (session) => session.id == state.activeSession!.id,
              orElse: () =>
                  sessions.isEmpty ? state.activeSession! : sessions.first,
            ),
    );
  }

  Future<void> _loadSession(String sessionId) async {
    state = state.copyWith(loading: true);
    try {
      final session = await _chat.findSession(sessionId);
      final messages = await _chat.messages(sessionId);
      final actions = await _chat.pendingActionsForSession(sessionId);
      final grouped = <String, List<PendingAction>>{};
      for (final action in actions) {
        final messageId = action.messageId;
        if (messageId == null) continue;
        grouped.putIfAbsent(messageId, () => []).add(action);
      }
      state = state.copyWith(
        activeSession: session,
        messages: messages,
        pendingByMessage: grouped,
        loading: false,
      );
    } on Object {
      state = state.copyWith(loading: false, error: 'بارگذاری گفتگو ممکن نشد.');
    }
  }

  Future<void> _applySettingsChange(SettingsChange change) async {
    final notifier = ref.read(settingsControllerProvider.notifier);
    try {
      if (change.themeMode != null) {
        await notifier.setThemeMode(change.themeMode!);
      }
      if (change.currencyUnit != null) {
        await notifier.setCurrency(change.currencyUnit!);
      }
      if (change.persianDigits != null) {
        await notifier.setPersianDigits(change.persianDigits!);
      }
    } on Object {
      // A failed preference write must not fail the assistant turn.
    }
  }

  /// Short one-line preview of a quoted message.
  String _previewOf(ChatMessage message) {
    final draftIds = message.pendingActionIds;
    if (draftIds.isNotEmpty) {
      final text = message.content.trim();
      return text.isEmpty ? 'پیش‌نویس مالی' : text;
    }
    final text = message.content.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return 'پیام';
    return text.length <= 160 ? text : '${text.substring(0, 160)}…';
  }

  Future<void> _refreshActive() async {
    final sessionId = state.activeSession?.id;
    await _reloadSessions();
    if (sessionId != null) await _loadSession(sessionId);
  }
}
