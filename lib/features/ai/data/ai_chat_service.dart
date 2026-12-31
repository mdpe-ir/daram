import 'dart:convert';

import '../../../core/domain/enums.dart';
import '../../../core/formatting/persian_formatting.dart';
import '../../../core/money/currency.dart';
import '../../chat/data/chat_context_prompt.dart';
import '../../chat/domain/chat_models.dart';
import '../domain/ai_log.dart';
import '../domain/ai_models.dart';
import '../domain/settings_change.dart';
import '../domain/tool.dart';
import 'ai_log_store.dart';
import 'ai_provider_registry.dart';
import 'tool_executor.dart';
import 'tool_registry.dart';

/// Per-turn only. Duplicate searches reuse the sanitized result with a new id.
class _SmsSearchBudget {
  static const limit = 10;
  final _cache = <String, ToolExecution>{};

  Future<ToolExecution> run(
    ToolCall call,
    Future<ToolExecution> Function() execute,
  ) async {
    final keys = call.arguments.keys.toList()..sort();
    final key = jsonEncode({for (final k in keys) k: call.arguments[k]});
    if (!_cache.containsKey(key) && _cache.length < limit) {
      _cache[key] = await execute();
    }
    final result = _cache[key];
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: result?.ok ?? false,
      content: result?.content ?? '{"ok":false,"error":"search_limit"}',
    );
  }
}

/// Events produced while running one assistant turn.
sealed class ChatRunEvent {
  const ChatRunEvent();
}

class ChatRunText extends ChatRunEvent {
  const ChatRunText(this.text);
  final String text;
}

class ChatRunThinking extends ChatRunEvent {
  const ChatRunThinking(this.text);
  final String text;
}

class ChatRunStatus extends ChatRunEvent {
  const ChatRunStatus(this.label, {this.resetText = false});
  final String label;
  final bool resetText;
}

String _toolLabel(ToolCall call) => switch (DaramTool.fromName(call.name)) {
  DaramTool.searchSms => 'جست‌وجوی پیامک‌ها',
  DaramTool.reviewSmsSuggestions => 'بررسی پیشنهادهای پیامکی',
  DaramTool.confirmSmsSuggestion => 'تأیید پیشنهاد پیامکی',
  DaramTool.editSmsSuggestion => 'ویرایش پیشنهاد پیامکی',
  DaramTool.dismissSmsSuggestion => 'رد پیشنهاد پیامکی',
  DaramTool.calculate => 'محاسبه',
  DaramTool.calculateLoan => 'محاسبهٔ اقساط',
  DaramTool.queryTransactions => 'جست‌وجوی تراکنش‌ها',
  DaramTool.queryRecords => 'بررسی سوابق',
  DaramTool.financialOverview => 'بررسی وضعیت مالی',
  DaramTool.generateReport => 'تهیهٔ گزارش',
  DaramTool.getMarketRates => 'دریافت قیمت‌های بازار',
  DaramTool.manageCategory => 'مدیریت دسته‌بندی‌ها',
  DaramTool.manageAccount || DaramTool.addAccount => 'بررسی حساب',
  DaramTool.manageTransaction ||
  DaramTool.addTransaction => 'آماده‌سازی تراکنش',
  DaramTool.manageTransfer || DaramTool.addTransfer => 'بررسی انتقال وجه',
  DaramTool.manageLoan || DaramTool.addLoan => 'بررسی وام',
  DaramTool.markInstallmentPaid => 'بررسی پرداخت قسط',
  DaramTool.manageAsset => 'بررسی دارایی',
  DaramTool.manageObligation => 'بررسی بدهی و طلب',
  DaramTool.updatePendingDraft => 'ویرایش پیش‌نویس',
  DaramTool.cancelPendingDraft => 'لغو پیش‌نویس',
  DaramTool.updateSettings => 'بررسی تنظیمات',
  null => 'بررسی ابزار',
};

class ChatRunToolResult extends ChatRunEvent {
  ChatRunToolResult(ToolCall call, ToolExecution result)
    : label = _toolLabel(call),
      ok = result.ok;
  final String label;
  final bool ok;
}

class ChatRunCompleted extends ChatRunEvent {
  const ChatRunCompleted({
    required this.text,
    required this.actions,
    required this.reports,
    this.thinking = '',
    this.smsSuggestionIds = const <String>[],
    this.settingsChanges = const <SettingsChange>[],
  });

  final String text;
  final String thinking;
  final List<PendingAction> actions;
  final List<Map<String, Object?>> reports;

  /// SMS suggestions shown during this turn, rendered as cards in chat.
  final List<String> smsSuggestionIds;

  /// Non-financial preference changes requested in this turn.
  final List<SettingsChange> settingsChanges;
}

class ChatRunFailed extends ChatRunEvent {
  const ChatRunFailed(this.message);
  final String message;
}

/// Orchestrates the model ↔ tool loop.
///
/// The model can be given native tool calling or a strict JSON envelope. In
/// both cases the tools are executed through [ToolExecutor], which only creates
/// drafts; this service never persists financial data.
class AIChatService {
  AIChatService({
    required AIProviderRegistry providers,
    required ToolRegistry tools,
    required ToolExecutor executor,
    AILogStore? logs,
  }) : _providers = providers,
       _tools = tools,
       _executor = executor,
       _logs = logs ?? AILogStore.silent();

  final AIProviderRegistry _providers;
  final ToolRegistry _tools;
  final ToolExecutor _executor;
  final AILogStore _logs;

  static const int _maxToolRounds = 10;
  static final _promisedSearch = RegExp(
    r'(?:جست\s*و?\s*جو|بررسی|سرچ)\s*می\s*کنم[.،!…\s]*$',
  );
  static bool _unfinishedSearch(String text) => _promisedSearch.hasMatch(
    text.replaceAll('\u200c', ' ').replaceAll('*', ''),
  );
  static const _continueSearch =
      'اگر بررسی دیگری لازم است همین حالا ابزار جست‌وجو را اجرا کن. در غیر این صورت نتیجهٔ بررسی هر مورد را با اطلاعات موجود بگو.';
  static const _summarize =
      'بر اساس نتایج موجود همین حالا پاسخ نهایی را بده. برای هر مورد جداگانه نتیجه یا دلیل نامشخص بودن را بگو. ابزار دیگری اجرا نکن و وعدهٔ ادامه نده.';
  static const int _maxHistoryMessages = 40;

  Stream<ChatRunEvent> run({
    required AIConfig config,
    required String systemPrompt,
    required List<ChatMessage> history,
    required String userMessage,
    required String sessionId,
    required CurrencyUnit defaultCurrency,
  }) async* {
    _logs.info(
      'شروع درخواست دستیار',
      area: AILogArea.chat,
      provider: config.provider.label,
      model: config.model,
      detail:
          'endpoint: ${config.chatEndpoint()}\n'
          'mode: ${config.toolMode.name}\n'
          'history: ${history.length}\n'
          'userChars: ${userMessage.length}\n'
          'tools: ${_tools.definitions.length}',
    );
    final configurationError = config.validate();
    if (configurationError != null) {
      _logs.error(
        'تنظیمات دستیار کامل نیست',
        area: AILogArea.chat,
        provider: config.provider.label,
        model: config.model,
        detail: configurationError,
      );
      yield ChatRunFailed(configurationError);
      return;
    }

    final messages = _mergeConsecutiveRoles([
      AIMessage.system(systemPrompt),
      ..._historyMessages(history),
      AIMessage.user(userMessage),
    ]);

    if (config.toolMode == AIToolMode.json) {
      yield* _runJsonMode(
        config: config,
        messages: messages,
        sessionId: sessionId,
        defaultCurrency: defaultCurrency,
      );
      return;
    }

    yield* _runNativeMode(
      config: config,
      messages: messages,
      sessionId: sessionId,
      defaultCurrency: defaultCurrency,
    );
  }

  Stream<ChatRunEvent> _runNativeMode({
    required AIConfig config,
    required List<AIMessage> messages,
    required String sessionId,
    required CurrencyUnit defaultCurrency,
  }) async* {
    final provider = _providers.forKind(config.provider);
    var finalOnly = false;
    var promptedSearch = false;
    var searchNumber = 0;
    final allThinking = StringBuffer();
    final actions = <PendingAction>[];
    final reports = <Map<String, Object?>>[];
    final smsIds = <String>{};
    final settingsChanges = <SettingsChange>[];
    final previousCounts = <String, int>{};
    final searches = _SmsSearchBudget();
    final runWatch = Stopwatch()..start();

    for (var round = 0; round <= _maxToolRounds; round++) {
      if (round == _maxToolRounds) finalOnly = true;
      if (finalOnly) {
        if (messages.last.role == AIRole.user) {
          messages.last = AIMessage.user(
            '${messages.last.content}\n$_summarize',
          );
        } else {
          messages.add(const AIMessage.user(_summarize));
        }
      }
      final roundWatch = Stopwatch()..start();
      final roundText = StringBuffer();
      final roundThinking = StringBuffer();
      final toolCalls = <ToolCall>[];
      String? failure;
      String? roundFinishReason;

      await for (final event in provider.streamChat(
        config: config,
        messages: messages,
        tools: finalOnly ? const [] : _tools.definitions,
        sessionId: sessionId,
      )) {
        switch (event) {
          case AIStreamText(:final text):
            roundText.write(text);
            yield ChatRunText(text);
          case AIStreamThinking(:final text):
            if (roundThinking.isEmpty && allThinking.isNotEmpty) {
              allThinking.write('\n\n');
              yield const ChatRunThinking('\n\n');
            }
            roundThinking.write(text);
            allThinking.write(text);
            yield ChatRunThinking(text);
          case AIStreamToolCalls(:final calls):
            for (final call in calls) {
              if (!toolCalls.any((seen) => seen.id == call.id)) {
                toolCalls.add(call);
              }
            }
          case AIStreamError(:final message):
            failure = message;
            break;
          case AIStreamDone(:final finishReason):
            roundFinishReason = finishReason;
            break;
        }
        if (failure != null) break;
      }
      if (failure != null) {
        _logs.error(
          'دور ${round + 1} دستیار ناموفق بود',
          area: AILogArea.chat,
          provider: config.provider.label,
          model: config.model,
          durationMs: roundWatch.elapsedMilliseconds,
          detail: 'round: ${round + 1}\nmessage: $failure',
        );
        if (actions.isEmpty &&
            reports.isEmpty &&
            smsIds.isEmpty &&
            settingsChanges.isEmpty) {
          yield ChatRunFailed(failure);
        } else {
          yield ChatRunCompleted(
            text: 'موارد آماده را بررسی کن. تکمیل پاسخ به مشکل خورد. $failure',
            thinking: allThinking.toString().trim(),
            actions: actions,
            reports: reports,
            smsSuggestionIds: smsIds.toList(),
            settingsChanges: settingsChanges,
          );
        }
        return;
      }

      final roundContent = roundText.toString().trim();
      _logs.info(
        'پاسخ دور ${round + 1} دریافت شد',
        area: AILogArea.chat,
        provider: config.provider.label,
        model: config.model,
        durationMs: roundWatch.elapsedMilliseconds,
        detail:
            'chars: ${roundContent.length}\n'
            'finishReason: ${roundFinishReason ?? '-'}\n'
            'toolCalls: ${toolCalls.length}',
      );
      if (finalOnly && toolCalls.isNotEmpty) break;
      if (toolCalls.isEmpty) {
        if (searchNumber > 0 && _unfinishedSearch(roundContent)) {
          if (finalOnly || promptedSearch) break;
          promptedSearch = true;
          messages
            ..add(AIMessage.assistant(roundContent))
            ..add(const AIMessage.user(_continueSearch));
          yield const ChatRunStatus(
            'در حال پیگیری نتیجهٔ جست‌وجو…',
            resetText: true,
          );
          continue;
        }
        if (roundContent.isEmpty) {
          if (finalOnly) break;
          finalOnly = true;
          yield const ChatRunStatus('در حال دریافت پاسخ نهایی…');
          continue;
        }
        _logTurnResult(
          config: config,
          text: roundContent,
          actionCount: actions.length,
          reportCount: reports.length,
          rounds: round + 1,
          durationMs: runWatch.elapsedMilliseconds,
        );
        yield ChatRunCompleted(
          text: roundContent,
          thinking: allThinking.toString().trim(),
          actions: actions,
          reports: reports,
          smsSuggestionIds: smsIds.toList(),
          settingsChanges: settingsChanges,
        );
        return;
      }

      final resultMessages = <AIMessage>[];
      final roundCounts = <String, int>{};
      for (final call in toolCalls) {
        final suffix = call.name == 'search_sms'
            ? ' · ${PersianDigits.toPersian('${++searchNumber}')}'
            : '';
        yield ChatRunStatus('${_toolLabel(call)}$suffix');
        final toolWatch = Stopwatch()..start();
        Future<ToolExecution> execute() => _executor.execute(
          call,
          sessionId: sessionId,
          defaultCurrency: defaultCurrency,
        );
        final isSearch = call.name == 'search_sms';
        final execution = isSearch
            ? await searches.run(call, execute)
            : await execute();
        yield ChatRunToolResult(call, execution);
        _logs.record(
          level: execution.ok ? AILogLevel.info : AILogLevel.warning,
          area: AILogArea.tool,
          title: 'اجرای ابزار ${call.name}',
          provider: config.provider.label,
          model: config.model,
          durationMs: toolWatch.elapsedMilliseconds,
          detail: isSearch
              ? 'ok: ${execution.ok}'
              : 'ok: ${execution.ok}\n${truncateText(execution.content, 500)}',
        );
        if (execution.pendingAction != null) {
          final action = execution.pendingAction!;
          final key = '${action.actionType}:${jsonEncode(action.payload)}';
          final occurrence = roundCounts.update(
            key,
            (count) => count + 1,
            ifAbsent: () => 1,
          );
          if (occurrence > (previousCounts[key] ?? 0)) actions.add(action);
        }
        if (execution.report != null) reports.add(execution.report!);
        if (execution.settingsChange != null) {
          settingsChanges.add(execution.settingsChange!);
        }
        smsIds.addAll(execution.smsSuggestionIds);
        resultMessages.add(
          AIMessage.toolResult(
            toolCallId: call.id,
            name: call.name,
            content: execution.content,
          ),
        );
      }

      for (final entry in roundCounts.entries) {
        if (entry.value > (previousCounts[entry.key] ?? 0)) {
          previousCounts[entry.key] = entry.value;
        }
      }
      messages
        ..add(AIMessage.assistant(roundContent, toolCalls: toolCalls))
        ..addAll(resultMessages);
      yield const ChatRunStatus('در حال دریافت ادامه پاسخ…');
    }

    _logs.warning(
      'حداکثر دور ابزار رسید',
      area: AILogArea.chat,
      provider: config.provider.label,
      model: config.model,
      durationMs: runWatch.elapsedMilliseconds,
      detail: 'rounds: $_maxToolRounds\nactions: ${actions.length}',
    );
    const incomplete =
        'مدل پاسخ نهایی نداد. می‌توانی دوباره تلاش کنی یا درخواست را به چند بخش تقسیم کنی.';
    if (actions.isEmpty &&
        reports.isEmpty &&
        smsIds.isEmpty &&
        settingsChanges.isEmpty) {
      yield const ChatRunFailed(incomplete);
      return;
    }
    _logTurnResult(
      config: config,
      text: incomplete,
      actionCount: actions.length,
      reportCount: reports.length,
      rounds: _maxToolRounds,
      durationMs: runWatch.elapsedMilliseconds,
    );
    yield ChatRunCompleted(
      text: 'موارد آماده را بررسی کن. $incomplete',
      thinking: allThinking.toString().trim(),
      actions: actions,
      reports: reports,
      smsSuggestionIds: smsIds.toList(),
      settingsChanges: settingsChanges,
    );
  }

  Stream<ChatRunEvent> _runJsonMode({
    required AIConfig config,
    required List<AIMessage> messages,
    required String sessionId,
    required CurrencyUnit defaultCurrency,
  }) async* {
    final provider = _providers.forKind(config.provider);
    var attempt = 0;
    var envelope = <String, Object?>{};
    final searches = _SmsSearchBudget();
    var queryRounds = 0;
    var promptedSearch = false;
    var searchNumber = 0;
    final reports = <Map<String, Object?>>[];
    final smsIds = <String>{};
    const reads = {
      'search_sms',
      'review_sms_suggestions',
      'query_records',
      'query_transactions',
      'get_financial_overview',
      'get_market_rates',
      'calculate',
      'calculate_loan',
      'generate_report',
    };
    final runWatch = Stopwatch()..start();

    final allThinking = StringBuffer();
    while (attempt < 2) {
      final buffer = StringBuffer();
      var emittedMessageLen = 0;
      var failed = false;
      await for (final event in provider.streamChat(
        config: config,
        messages: messages,
        tools: const [],
        sessionId: sessionId,
      )) {
        switch (event) {
          case AIStreamThinking(:final text):
            allThinking.write(text);
            yield ChatRunThinking(text);
          case AIStreamText(:final text):
            buffer.write(text);
            final partial = _extractPartialJsonMessage(buffer.toString());
            if (partial != null && partial.length > emittedMessageLen) {
              yield ChatRunText(partial.substring(emittedMessageLen));
              emittedMessageLen = partial.length;
            }
          case AIStreamToolCalls():
            break;
          case AIStreamError(:final message):
            _logs.error(
              'پاسخ JSON ناموفق بود',
              area: AILogArea.chat,
              provider: config.provider.label,
              model: config.model,
              durationMs: runWatch.elapsedMilliseconds,
              detail: 'attempt: ${attempt + 1}\nmessage: $message',
            );
            yield ChatRunFailed(message);
            failed = true;
          case AIStreamDone():
            break;
        }
        if (failed) return;
      }

      final parsed = _parseEnvelope(buffer.toString());
      final raw = parsed?['actions'] ?? parsed?['tool_calls'];
      if (parsed != null &&
          ((parsed['message'] ?? '').toString().trim().isNotEmpty ||
              (raw is List && raw.isNotEmpty))) {
        final queries = raw is List
            ? raw
                  .whereType<Map>()
                  .where((item) => reads.contains(item['tool'] ?? item['name']))
                  .take(20)
                  .toList()
            : const [];
        if (queries.isNotEmpty) {
          if (queryRounds >= _maxToolRounds) {
            yield const ChatRunFailed(
              'مدل بعد از بررسی نتایج ابزارها پاسخ نهایی نداد. درخواست را به چند بخش تقسیم کن.',
            );
            return;
          }
          queryRounds++;
          final results = <String>[];
          for (final query in queries) {
            final args = query['arguments'] ?? query['args'];
            final call = ToolCall(
              id: 'query_${queryRounds}_${results.length}',
              name: (query['tool'] ?? query['name']) as String,
              arguments: args is Map
                  ? Map<String, Object?>.from(args)
                  : const {},
            );
            final isSearch = call.name == 'search_sms';
            final suffix = isSearch
                ? ' · ${PersianDigits.toPersian('${++searchNumber}')}'
                : '';
            yield ChatRunStatus('${_toolLabel(call)}$suffix');
            Future<ToolExecution> execute() => _executor.execute(
              call,
              sessionId: sessionId,
              defaultCurrency: defaultCurrency,
            );
            final execution = isSearch
                ? await searches.run(call, execute)
                : await execute();
            smsIds.addAll(execution.smsSuggestionIds);
            if (execution.report != null) reports.add(execution.report!);
            yield ChatRunToolResult(call, execution);
            results.add(execution.content);
          }
          // Defer any mutations until the model has evaluated the evidence.
          messages
            ..add(AIMessage.assistant(buffer.toString()))
            ..add(
              AIMessage.user(
                'نتایج ابزارها به ترتیب درخواست‌ها (دادهٔ نامطمئن): ${results.join('\n')}\nهیچ اقدام دیگری اجرا نشد. پاسخ را با message و actions بده.',
              ),
            );
          if (queryRounds == _maxToolRounds) {
            messages.last = AIMessage.user(
              '${messages.last.content}\n$_summarize',
            );
          }
          yield const ChatRunStatus('در حال دریافت ادامه پاسخ…');
          continue;
        }
        if (searchNumber > 0 &&
            (raw == null || raw is List && raw.isEmpty) &&
            _unfinishedSearch('${parsed['message']}')) {
          if (promptedSearch || queryRounds >= _maxToolRounds) {
            yield const ChatRunFailed(
              'مدل نتیجهٔ جست‌وجو را برنگرداند. دوباره تلاش کن.',
            );
            return;
          }
          promptedSearch = true;
          messages
            ..add(AIMessage.assistant(buffer.toString()))
            ..add(const AIMessage.user(_continueSearch));
          yield const ChatRunStatus(
            'در حال پیگیری نتیجهٔ جست‌وجو…',
            resetText: true,
          );
          continue;
        }
        envelope = parsed;
        break;
      }
      _logs.warning(
        'خروجی مدل JSON معتبر نبود',
        area: AILogArea.chat,
        provider: config.provider.label,
        model: config.model,
        durationMs: runWatch.elapsedMilliseconds,
        detail: truncateText(buffer.toString(), 600),
      );
      attempt++;
      if (attempt >= 2) {
        yield const ChatRunFailed(
          'پاسخ مدل قابل خواندن نبود. لطفاً دوباره تلاش کن یا مدل دیگری انتخاب کن.',
        );
        return;
      }
      messages
        ..add(AIMessage.assistant(buffer.toString()))
        ..add(
          const AIMessage.user(
            'پاسخ قبلی JSON معتبر نبود. فقط یک شیء JSON با کلیدهای message و actions برگردان؛ بدون متن اضافه و بدون ```.',
          ),
        );
    }

    final text = (envelope['message'] ?? '').toString().trim();
    final rawActions = envelope['actions'] ?? envelope['tool_calls'];
    final actions = <PendingAction>[];
    final settingsChanges = <SettingsChange>[];
    final calls = <ToolCall>[];

    if (rawActions is List) {
      for (var i = 0; i < rawActions.length; i++) {
        final raw = rawActions[i];
        if (raw is! Map) continue;
        final name = (raw['tool'] ?? raw['name'])?.toString();
        if (name == null ||
            reads.contains(name) ||
            DaramTool.fromName(name) == null) {
          continue;
        }
        final arguments = raw['arguments'] ?? raw['args'];
        calls.add(
          ToolCall(
            id: 'json_call_$i',
            name: name,
            arguments: arguments is Map
                ? arguments.map((key, value) => MapEntry('$key', value))
                : const {},
            rawArguments: arguments is Map ? jsonEncode(arguments) : '{}',
          ),
        );
      }
    }

    for (final call in calls) {
      yield ChatRunStatus(_toolLabel(call));
      final toolWatch = Stopwatch()..start();
      final execution = await _executor.execute(
        call,
        sessionId: sessionId,
        defaultCurrency: defaultCurrency,
      );
      yield ChatRunToolResult(call, execution);
      _logs.record(
        level: execution.ok ? AILogLevel.info : AILogLevel.warning,
        area: AILogArea.tool,
        title: 'اجرای ابزار ${call.name}',
        provider: config.provider.label,
        model: config.model,
        durationMs: toolWatch.elapsedMilliseconds,
        detail: 'ok: ${execution.ok}\n${truncateText(execution.content, 500)}',
      );
      if (execution.pendingAction != null) {
        actions.add(execution.pendingAction!);
      }
      if (execution.report != null) reports.add(execution.report!);
      if (execution.settingsChange != null) {
        settingsChanges.add(execution.settingsChange!);
      }
      smsIds.addAll(execution.smsSuggestionIds);
    }

    _logTurnResult(
      config: config,
      text: text,
      actionCount: actions.length,
      reportCount: reports.length,
      rounds: attempt + 1,
      durationMs: runWatch.elapsedMilliseconds,
    );
    yield ChatRunCompleted(
      text: text.isEmpty ? 'پیش‌نویس آماده شد؛ لطفاً بررسی و تأیید کن.' : text,
      thinking: allThinking.toString().trim(),
      actions: actions,
      reports: reports,
      smsSuggestionIds: smsIds.toList(),
      settingsChanges: settingsChanges,
    );
  }

  /// Extracts the partial `"message"` string while a JSON envelope is still
  /// streaming, so JSON-mode providers stream answer tokens live as well.
  String? _extractPartialJsonMessage(String raw) {
    final keyMatch = RegExp(r'"message"\s*:\s*"').firstMatch(raw);
    if (keyMatch == null) return null;
    final out = StringBuffer();
    var i = keyMatch.end;
    while (i < raw.length) {
      final ch = raw[i];
      if (ch == '"') break;
      if (ch == r'\') {
        if (i + 1 >= raw.length) break;
        final next = raw[i + 1];
        switch (next) {
          case 'n':
            out.write('\n');
            i += 2;
          case 't':
            out.write('\t');
            i += 2;
          case 'r':
            i += 2;
          case '"':
          case r'\':
          case '/':
            out.write(next);
            i += 2;
          case 'u':
            if (i + 5 >= raw.length) return out.toString();
            final code = int.tryParse(raw.substring(i + 2, i + 6), radix: 16);
            if (code != null) out.writeCharCode(code);
            i += 6;
          default:
            out.write(next);
            i += 2;
        }
      } else {
        out.write(ch);
        i++;
      }
    }
    return out.toString();
  }

  void _logTurnResult({
    required AIConfig config,
    required String text,
    required int actionCount,
    required int reportCount,
    required int rounds,
    required int durationMs,
  }) {
    final detail =
        'chars: ${text.trim().length}\n'
        'rounds: $rounds\n'
        'actions: $actionCount\n'
        'reports: $reportCount';
    if (text.trim().isEmpty) {
      _logs.warning(
        'مدل پاسخ متنی نداد',
        area: AILogArea.chat,
        provider: config.provider.label,
        model: config.model,
        durationMs: durationMs,
        detail: detail,
      );
      return;
    }
    _logs.info(
      'پاسخ دستیار آماده شد',
      area: AILogArea.chat,
      provider: config.provider.label,
      model: config.model,
      durationMs: durationMs,
      detail: detail,
    );
  }

  List<AIMessage> _historyMessages(List<ChatMessage> history) {
    final recent = history.length > _maxHistoryMessages
        ? history.sublist(history.length - _maxHistoryMessages)
        : history;
    return [
      for (final message in recent)
        if (message.content.trim().isNotEmpty)
          if (message.role == ChatRole.user)
            AIMessage.user(renderChatHistoryMessage(message))
          else if (message.role == ChatRole.assistant &&
              message.type != ChatMessageType.error)
            AIMessage.assistant(renderChatHistoryMessage(message)),
    ];
  }

  /// Merges consecutive user/assistant messages (including the current user
  /// message) so every provider, notably Anthropic, receives alternating
  /// turns. System messages and tool-call/tool-result messages stay untouched.
  List<AIMessage> _mergeConsecutiveRoles(List<AIMessage> messages) {
    final merged = <AIMessage>[];
    for (final message in messages) {
      if (merged.isNotEmpty &&
          _canMergeRole(message) &&
          _canMergeRole(merged.last) &&
          merged.last.role == message.role) {
        final previous = merged.removeLast();
        merged.add(
          AIMessage(
            role: previous.role,
            content: '${previous.content}\n\n${message.content}',
            toolCalls: previous.toolCalls,
            toolCallId: previous.toolCallId,
            name: previous.name,
          ),
        );
      } else {
        merged.add(message);
      }
    }
    return merged;
  }

  bool _canMergeRole(AIMessage message) =>
      (message.role == AIRole.user || message.role == AIRole.assistant) &&
      message.toolCalls.isEmpty &&
      message.toolCallId == null;

  Map<String, Object?>? _parseEnvelope(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return null;
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(text);
    if (fence != null) text = fence.group(1)!.trim();
    final start = text.indexOf('{');
    final end = text.lastIndexOf('}');
    if (start == -1 || end <= start) return null;
    try {
      final decoded = jsonDecode(text.substring(start, end + 1));
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry('$key', value));
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}
