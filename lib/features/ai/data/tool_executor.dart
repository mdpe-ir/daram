import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:uuid/uuid.dart';

import '../../../core/constants/category_icons.dart';
import '../../../core/constants/category_styles.dart';
import '../../../core/constants/crypto_assets.dart';
import '../../../core/constants/iranian_banks.dart';
import '../../../core/constants/world_currencies.dart';
import '../../../core/domain/enums.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/formatting/persian_formatting.dart';
import '../../../core/money/currency.dart';
import '../../../core/money/rial.dart';
import '../../../core/time/calendar_date.dart';
import '../../../core/time/jalali_text.dart';
import '../../../core/time/persian_date_parser.dart';
import '../../../data/database/app_database.dart';
import '../../accounts/data/account_repository.dart';
import '../../accounts/domain/account.dart';
import '../../assets/data/asset_repository.dart';
import '../../assets/domain/asset_holding.dart';
import '../../assets/domain/asset_quantity.dart';
import '../../categories/data/category_repository.dart';
import '../../categories/domain/category.dart';
import '../../chat/data/chat_repository.dart';
import '../../chat/domain/chat_models.dart';
import '../../chat/domain/drafts.dart';
import '../../dashboard/data/analytics_repository.dart';
import '../../dashboard/domain/analytics.dart';
import '../../loans/data/loan_repository.dart';
import '../../loans/domain/loan.dart';
import '../../loans/domain/loan_calculator.dart';
import '../domain/math_evaluator.dart';
import '../../obligations/data/obligation_repository.dart';
import '../../obligations/domain/obligation.dart';
import '../../sms/data/sms_review_repository.dart';
import '../../sms/data/sms_evidence.dart';
import '../../sms/data/sms_inbox.dart';
import '../../sms/data/sms_search.dart';
import '../../transactions/data/transaction_repository.dart';
import '../../transactions/data/transfer_repository.dart';
import '../../transactions/domain/transaction_record.dart';
import '../domain/ai_models.dart';
import '../domain/settings_change.dart';
import '../domain/tool.dart';
import 'argument_parser.dart';
import 'tool_registry.dart';

/// Resolves a live market rate for an asset kind/code.
///
/// Injected by the app so the AI layer does not depend on the market feature
/// and tests can run without network access.
typedef AssetRateLookup =
    Future<({Rial rate, DateTime updatedAt, String source})> Function(
      AssetKind kind,
      String? code,
    );

typedef MarketQuoteItem = ({
  String kind,
  String symbol,
  Rial priceRial,
  Rial? buyRial,
  Rial? sellRial,
  DateTime updatedAt,
  String source,
});

typedef MarketSnapshotLookup =
    Future<({DateTime fetchedAt, List<MarketQuoteItem> quotes})> Function({
      bool forceRefresh,
    });

/// Output of executing one tool call.
class ToolExecution {
  const ToolExecution({
    required this.toolCallId,
    required this.toolName,
    required this.ok,
    required this.content,
    this.pendingAction,
    this.report,
    this.smsSuggestionIds = const <String>[],
    this.userMessage,
    this.settingsChange,
  });

  final String toolCallId;
  final String toolName;
  final bool ok;

  /// JSON string sent back to the model as the tool result.
  final String content;

  /// The draft created by a write tool (awaiting user confirmation).
  final PendingAction? pendingAction;

  /// Serialised report attached to the assistant message for the chat card.
  final Map<String, Object?>? report;

  /// SMS suggestions shown by this execution, rendered as cards in chat.
  final List<String> smsSuggestionIds;

  /// Short Persian sentence the UI may show while the model composes its reply.
  final String? userMessage;

  /// A non-financial preference change to apply immediately (theme, unit…).
  final SettingsChange? settingsChange;
}

/// A validated write payload before it becomes a pending action.
class _DraftSpec {
  const _DraftSpec({
    required this.payload,
    required this.summary,
    required this.userMessage,
    this.notes = const <String>[],
  });

  final Map<String, Object?> payload;
  final String summary;
  final String userMessage;
  final List<String> notes;
}

/// Validates tool arguments against the local domain and turns write tools into
/// pending drafts.
///
/// This class is the boundary between "the model proposed something" and
/// "the app is willing to save something". Financial tools only create drafts;
/// SMS decision tools act on a suggestion the user has already seen in the
/// conversation, and can never invent an amount or a target row.
class ToolExecutor {
  ToolExecutor({
    required ToolRegistry registry,
    required AccountRepository accounts,
    required CategoryRepository categories,
    required TransactionRepository transactions,
    required LoanRepository loans,
    required AnalyticsRepository analytics,
    required SmsReviewRepository sms,
    SmsInbox? smsInbox,
    required ChatRepository chat,
    required AssetRepository assets,
    required ObligationRepository obligations,
    required TransferRepository transfers,
    AssetRateLookup? marketRates,
    MarketSnapshotLookup? marketSnapshot,
    ArgumentParser? parser,
  }) : _registry = registry,
       _accounts = accounts,
       _categories = categories,
       _transactions = transactions,
       _loans = loans,
       _analytics = analytics,
       _sms = sms,
       _smsInbox = smsInbox ?? SmsInbox(),
       _chat = chat,
       _assets = assets,
       _obligations = obligations,
       _transfers = transfers,
       _marketRates = marketRates,
       _marketSnapshot = marketSnapshot,
       _parser = parser ?? const ArgumentParser();

  final ToolRegistry _registry;
  final AccountRepository _accounts;
  final CategoryRepository _categories;
  final TransactionRepository _transactions;
  final LoanRepository _loans;
  final AnalyticsRepository _analytics;
  final SmsReviewRepository _sms;
  final SmsInbox _smsInbox;
  final ChatRepository _chat;
  final AssetRepository _assets;
  final ObligationRepository _obligations;
  final TransferRepository _transfers;
  final AssetRateLookup? _marketRates;
  final MarketSnapshotLookup? _marketSnapshot;
  final ArgumentParser _parser;
  static const _uuid = Uuid();

  Future<ToolExecution> execute(
    ToolCall call, {
    required String sessionId,
    required CurrencyUnit defaultCurrency,
  }) async {
    final definition = _registry.byName(call.name);
    if (definition == null) {
      return _error(call, 'ابزار «${call.name}» در دسترس نیست.');
    }
    final validation = _registry.validateArguments(call.name, call.arguments);
    if (validation != null) {
      return _error(call, validation);
    }

    try {
      return await switch (DaramTool.fromName(call.name)) {
        DaramTool.manageCategory => _manageCategory(call),
        DaramTool.addAccount => _addAccount(call, sessionId, defaultCurrency),
        DaramTool.addTransaction => _addTransaction(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.addTransfer => _addTransfer(call, sessionId, defaultCurrency),
        DaramTool.addLoan => _addLoan(call, sessionId, defaultCurrency),
        DaramTool.markInstallmentPaid => _markInstallmentPaid(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.queryTransactions => _queryTransactions(
          call,
          defaultCurrency,
        ),
        DaramTool.queryRecords => _queryRecords(call, defaultCurrency),
        DaramTool.financialOverview => _financialOverview(
          call,
          defaultCurrency,
        ),
        DaramTool.generateReport => _generateReport(call, defaultCurrency),
        DaramTool.searchSms => _searchSms(call),
        DaramTool.reviewSmsSuggestions => _reviewSmsSuggestions(
          call,
          defaultCurrency,
        ),
        DaramTool.confirmSmsSuggestion => _confirmSmsSuggestion(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.editSmsSuggestion => _editSmsSuggestion(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.dismissSmsSuggestion => _dismissSmsSuggestion(
          call,
          sessionId,
        ),
        DaramTool.updatePendingDraft => _updatePendingDraft(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.cancelPendingDraft => _cancelPendingDraft(call, sessionId),
        DaramTool.manageAccount => _manageAccount(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.manageTransaction => _manageTransaction(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.manageTransfer => _manageTransfer(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.manageLoan => _manageLoan(call, sessionId),
        DaramTool.manageAsset => _manageAsset(call, sessionId, defaultCurrency),
        DaramTool.manageObligation => _manageObligation(
          call,
          sessionId,
          defaultCurrency,
        ),
        DaramTool.getMarketRates => _getMarketRates(call, defaultCurrency),
        DaramTool.calculate => _calculate(call, defaultCurrency),
        DaramTool.calculateLoan => _calculateLoan(call, defaultCurrency),
        DaramTool.updateSettings => _updateSettings(call),
        null => _error(call, 'ابزار «${call.name}» شناخته نشد.'),
      };
    } on AppException catch (error) {
      return _error(call, error.message);
    } on MoneyException catch (error) {
      return _error(call, error.message);
    } on FormatException catch (error) {
      return _error(call, 'اطلاعات ارسالی معتبر نیست: ${error.message}');
    } on Object {
      return _error(
        call,
        'پردازش این درخواست ممکن نشد. لطفاً اطلاعات را دقیق‌تر بگو.',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Categories
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _manageCategory(ToolCall call) async {
    final args = call.arguments;
    final type = args['type'] == 'income'
        ? CategoryType.income
        : CategoryType.expense;
    final action = args['action'] as String;
    final icon = _categoryIconSlug(args['icon']);
    final colorHex = _categoryColor(args['color_hex']);
    Category? category;
    if (action == 'create') {
      final name = _parser.requireString(args['name'], field: 'نام دسته‌بندی');
      final existing = await _categories.list(type: type);
      final suggestion = suggestCategoryStyle(
        name,
        type,
        usedColors: existing.map((item) => item.colorHex),
      );
      // The model can omit the style or fall back to the old tag/purple
      // defaults. For a topic we understand, prefer the semantic suggestion so
      // every new category does not look identical.
      var resolvedIcon = suggestion.icon;
      if (icon != null && !(suggestion.semantic && icon == 'tag')) {
        resolvedIcon = icon;
      }
      var resolvedColor = suggestion.colorHex;
      if (colorHex != null &&
          !(suggestion.semantic && colorHex.toUpperCase() == '#8B5CF6')) {
        resolvedColor = colorHex;
      }
      category = await _categories.create(
        name: name,
        type: type,
        icon: resolvedIcon,
        colorHex: resolvedColor,
      );
    } else {
      final id = _parser.requireString(
        args['category_id'],
        field: 'شناسه دسته‌بندی',
      );
      category = await _categories.findById(id);
      if (category == null || category.type != type) {
        throw const ValidationException(
          'دسته‌بندی با این شناسه و نوع پیدا نشد.',
        );
      }
      if (action == 'rename') {
        final name = _parser.requireString(
          args['name'],
          field: 'نام دسته‌بندی',
        );
        final existing = await _categories.list(type: type);
        final suggestion = suggestCategoryStyle(
          name,
          type,
          usedColors: existing.map((item) => item.colorHex),
        );
        final current = category;
        final resolvedIcon = icon == null
            ? current.icon
            : suggestion.semantic && icon == 'tag'
            ? suggestion.icon
            : icon;
        final resolvedColor = colorHex == null
            ? current.colorHex
            : suggestion.semantic && colorHex.toUpperCase() == '#8B5CF6'
            ? suggestion.colorHex
            : colorHex;
        category = current.copyWith(
          name: name,
          icon: resolvedIcon,
          colorHex: resolvedColor,
        );
        await _categories.update(category);
      } else {
        await _categories.delete(category.id);
      }
    }
    final categories = await _categories.list();
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'status': 'completed',
        'action': action,
        'category_id': category.id,
        'name': category.name,
        'icon': category.icon,
        'color_hex': category.colorHex,
        'categories': [
          for (final item in categories)
            {
              'id': item.id,
              'name': item.name,
              'type': item.type.name,
              'icon': item.icon,
              'color_hex': item.colorHex,
            },
        ],
      }),
    );
  }

  /// Validates a model-supplied icon slug; `null` means "keep the default".
  String? _categoryIconSlug(Object? value) {
    final raw = _optionalString(value);
    if (raw == null) return null;
    if (!categoryIconCatalog.containsKey(raw)) {
      throw ValidationException(
        'آیکون «$raw» معتبر نیست. یکی از آیکون‌های فهرست دسته‌بندی را بفرست.',
      );
    }
    return raw;
  }

  /// Validates a model-supplied colour; `null` means "keep the default".
  String? _categoryColor(Object? value) {
    final raw = _optionalString(value);
    if (raw == null) return null;
    final normalized = raw.startsWith('#') ? raw : '#$raw';
    if (!RegExp(r'^#[0-9A-Fa-f]{6}$').hasMatch(normalized)) {
      throw const ValidationException(
        'رنگ دسته‌بندی باید به شکل #RRGGBB باشد.',
      );
    }
    return normalized.toUpperCase();
  }

  // ---------------------------------------------------------------------------
  // Add tools (draft builders)
  // ---------------------------------------------------------------------------

  Future<_DraftSpec> _buildAccountDraft(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final bankName = _parser.requireString(
      args['bank_name'],
      field: 'نام بانک',
    );
    final knownBank = bankByName(bankName);
    final bankId = knownBank?.id ?? 'other';
    final resolvedBankName = knownBank?.nameFa ?? bankName;
    final accountName = _parser.requireString(
      args['account_name'],
      field: 'نام حساب',
    );
    final type = _accountType(args['account_type']);
    if (args['initial_balance'] == null) {
      throw const ValidationException(
        'موجودی اولیه حساب مشخص نیست؛ لطفاً موجودی فعلی حساب را بگویید.',
      );
    }
    final balance = _parser.parseMoney(
      args['initial_balance'],
      args['amount_unit'],
      fallbackUnit: defaultCurrency,
      field: 'موجودی اولیه',
      allowZero: true,
    );
    final card = _optionalString(args['card_last_four_digits']);
    if (card != null && !RegExp(r'^\d{4}$').hasMatch(card)) {
      throw const ValidationException(
        'چهار رقم آخر کارت باید دقیقاً چهار رقم باشد.',
      );
    }
    return _DraftSpec(
      payload: <String, Object?>{
        'bankId': bankId,
        'bankName': resolvedBankName,
        'accountName': accountName,
        'accountType': type.name,
        'initialBalanceRial': balance.value,
        'cardLastFour': card,
        'description': _optionalString(args['description']),
      },
      summary: 'حساب «$accountName» در $resolvedBankName',
      userMessage: 'حساب جدید آماده تأیید است.',
    );
  }

  Future<_DraftSpec> _buildTransactionDraft(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final type = TransactionType.tryParse(args['type']);
    if (type == null) {
      throw const ValidationException('نوع تراکنش باید درآمد یا هزینه باشد.');
    }
    final amount = _parser.parseMoney(
      args['amount'],
      args['amount_unit'],
      fallbackUnit: defaultCurrency,
    );
    final date = _parser.parseDate(args['date'], field: 'تاریخ تراکنش');
    final account = await _resolveAccount(
      _parser.requireString(args['account'], field: 'حساب'),
    );

    var assumedCategory = false;
    final categoryName = _optionalString(args['category']);
    Category? category;
    if (categoryName != null) {
      category = await _categories.resolve(
        categoryName,
        type == TransactionType.income
            ? CategoryType.income
            : CategoryType.expense,
      );
    }
    if (category == null) {
      assumedCategory = true;
      final fallbackId = type == TransactionType.income
          ? 'cat_other_income'
          : 'cat_other_expense';
      category =
          await _categories.findById(fallbackId) ??
          (await _categories.list(
            type: type == TransactionType.income
                ? CategoryType.income
                : CategoryType.expense,
          )).firstOrNull;
    }

    return _DraftSpec(
      payload: <String, Object?>{
        'type': type.name,
        'amountRial': amount.value,
        'accountId': account.id,
        'accountName': account.accountName,
        'categoryId': category?.id,
        'categoryName': category?.name,
        'date': date.date.toIso(),
        'description': _optionalString(args['description']),
        'assumedCategory': assumedCategory,
        'assumedDate': date.ambiguous,
      },
      summary: '${type.labelFa} ${amount.value} ریال در ${account.accountName}',
      userMessage: 'پیش‌نویس ${type.labelFa} آماده تأیید است.',
      notes: [
        if (assumedCategory && categoryName != null)
          'دسته‌بندی «$categoryName» پیدا نشد و دسته پیش‌فرض انتخاب شد.',
        if (date.ambiguous)
          'سال تاریخ ذکر نشده بود؛ نزدیک‌ترین تاریخ گذشته انتخاب شد.',
      ],
    );
  }

  Future<_DraftSpec> _buildTransferDraft(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final source = await _resolveAccount(
      _parser.requireString(args['source_account'], field: 'حساب مبدأ'),
    );
    final destination = await _resolveAccount(
      _parser.requireString(args['destination_account'], field: 'حساب مقصد'),
    );
    if (source.id == destination.id) {
      throw const ValidationException('حساب مبدأ و مقصد باید متفاوت باشند.');
    }
    final amount = _parser.parseMoney(
      args['amount'],
      args['amount_unit'],
      fallbackUnit: defaultCurrency,
    );
    final date = _parser.parseDate(args['date'], field: 'تاریخ انتقال');
    final fee = args['fee_amount'] == null
        ? Rial.zero
        : _parser.parseMoney(
            args['fee_amount'],
            args['amount_unit'],
            fallbackUnit: defaultCurrency,
            field: 'کارمزد',
            allowZero: true,
          );
    return _DraftSpec(
      payload: <String, Object?>{
        'sourceAccountId': source.id,
        'sourceAccountName': source.accountName,
        'destinationAccountId': destination.id,
        'destinationAccountName': destination.accountName,
        'amountRial': amount.value,
        'feeRial': fee.value,
        'date': date.date.toIso(),
        'description': _optionalString(args['description']),
      },
      summary:
          'انتقال ${amount.value} ریال از ${source.accountName} به ${destination.accountName}',
      userMessage: 'پیش‌نویس انتقال آماده تأیید است.',
    );
  }

  Future<_DraftSpec> _buildLoanDraft(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final title = _parser.requireString(args['title'], field: 'عنوان وام');
    final principal = _parser.parseMoney(
      args['principal_amount'],
      args['amount_unit'],
      fallbackUnit: defaultCurrency,
    );
    final count = _parser.parseInteger(
      args['installment_count'],
      field: 'تعداد اقساط',
      min: 1,
      max: 360,
    );
    final start = _parser.parseDate(
      args['start_date'],
      field: 'تاریخ دریافت وام',
    );

    final rawDates = args['installment_due_dates'];
    if (rawDates is! List || rawDates.isEmpty) {
      throw const ValidationException(
        'تاریخ سررسید اقساط مشخص نیست؛ تاریخ اولین قسط را بگویید.',
      );
    }
    final dueDates = <CalendarDate>[];
    for (var i = 0; i < rawDates.length; i++) {
      dueDates.add(
        _parser.parseDate(rawDates[i], field: 'تاریخ قسط ${i + 1}').date,
      );
    }
    if (dueDates.length != count) {
      throw ValidationException(
        'تعداد تاریخ‌های سررسید (${dueDates.length}) با تعداد اقساط ($count) برابر نیست.',
      );
    }
    for (var i = 1; i < dueDates.length; i++) {
      if (!dueDates[i].isAfter(dueDates[i - 1])) {
        throw const ValidationException('تاریخ سررسید اقساط باید صعودی باشد.');
      }
    }

    Account? account;
    final accountRef = _optionalString(args['account']);
    if (accountRef != null) {
      account = await _resolveAccount(accountRef);
    }

    var interest = Rial.zero;
    double? annualRate;
    LoanInterestMethod? interestMethod;
    var hasExplicitTotalInterest = false;
    final interestInfo = args['interest_information'];
    if (interestInfo is Map) {
      final info = interestInfo.map((key, value) => MapEntry('$key', value));
      final rawRate = info['annual_interest_rate'];
      if (rawRate != null) {
        annualRate = _parseRate(rawRate);
        interestMethod = LoanInterestMethod.tryParse(info['interest_method']);
      }
      final total = info['total_interest_amount'];
      if (total != null) {
        interest = _parser.parseMoney(
          total,
          info['amount_unit'] ?? args['amount_unit'],
          fallbackUnit: defaultCurrency,
          field: 'مبلغ سود',
          allowZero: true,
        );
        hasExplicitTotalInterest = true;
      }
    }

    Rial? expectedInstallment;
    if (args['installment_amount'] != null) {
      expectedInstallment = _parser.parseMoney(
        args['installment_amount'],
        args['amount_unit'],
        fallbackUnit: defaultCurrency,
        field: 'مبلغ قسط',
        allowZero: true,
      );
    }

    if (annualRate != null && annualRate > 0) {
      final calc = LoanCalculator.calculate(
        principal: principal,
        installmentCount: count,
        annualInterestRate: annualRate,
        method: interestMethod ?? LoanInterestMethod.annuity,
        startDate: start.date,
        dueDates: dueDates,
      );
      interest = calc.totalInterest;
      // Use the deterministic calculated installment so a model-guessed
      // installment_amount cannot trigger a mismatch error on confirmation.
      expectedInstallment = calc.baseInstallment;
    } else if (!hasExplicitTotalInterest &&
        expectedInstallment != null &&
        expectedInstallment > Rial.zero) {
      // Derive total interest from the user-provided installment amount.
      final totalRepayment = expectedInstallment.value * count;
      if (totalRepayment < principal.value) {
        throw const ValidationException(
          'مجموع اقساط از اصل وام کمتر است؛ مبلغ قسط یا تعداد اقساط را بررسی کنید.',
        );
      }
      interest = Rial(totalRepayment - principal.value);
    } else if (hasExplicitTotalInterest &&
        expectedInstallment != null &&
        expectedInstallment > Rial.zero) {
      final base = LoanCalculator.baseInstallment(
        principal: principal,
        interest: interest,
        installmentCount: count,
      );
      final tolerance = count > 1000 ? count : 1000;
      if ((base - expectedInstallment).abs.value > tolerance) {
        throw ValidationException(
          'مبلغ قسط با تقسیم اصل و سود هم‌خوانی ندارد؛ مبلغ محاسبه‌شده ${MoneyFormatter(unit: defaultCurrency).format(base)} است.',
        );
      }
    }

    final displayFormatter = MoneyFormatter(unit: defaultCurrency);
    final calculatedBase =
        expectedInstallment ??
        LoanCalculator.baseInstallment(
          principal: principal,
          interest: interest,
          installmentCount: count,
        );
    final summaryParts = <String>[
      'وام «$title» با $count قسط',
      'هر قسط ${displayFormatter.format(calculatedBase)}',
      if (interest > Rial.zero) 'سود کل ${displayFormatter.format(interest)}',
    ];

    return _DraftSpec(
      payload: <String, Object?>{
        'title': title,
        'principalRial': principal.value,
        'interestRial': interest.value,
        'annualInterestRate': ?annualRate,
        'interestMethod': ?interestMethod?.wireName,
        'installmentCount': count,
        'installmentAmountRial': expectedInstallment?.value,
        'accountId': account?.id,
        'accountName': account?.accountName,
        'startDate': start.date.toIso(),
        'dueDates': dueDates.map((date) => date.toIso()).toList(),
        'description': _optionalString(args['description']),
      },
      summary: summaryParts.join(' — '),
      userMessage: 'پیش‌نویس وام و جدول اقساط آماده تأیید است.',
    );
  }

  Future<_DraftSpec> _buildInstallmentPaymentDraft(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final loanRef = _parser.requireString(args['loan_id'], field: 'وام');
    final installmentRef = _parser.requireString(
      args['installment_id'],
      field: 'قسط',
    );
    final paymentDate = _parser.parseDate(
      args['payment_date'],
      field: 'تاریخ پرداخت',
    );

    final loan = await _resolveLoan(loanRef);
    final installments = await _loans.installmentsOf(loan.id);
    if (installments.isEmpty) {
      throw const ValidationException('برای این وام قسطی ثبت نشده است.');
    }
    Installment? installment;
    final asNumber = int.tryParse(
      installmentRef.replaceAll(RegExp('[^0-9]'), ''),
    );
    for (final item in installments) {
      if (item.id == installmentRef) installment = item;
    }
    if (installment == null && asNumber != null) {
      for (final item in installments) {
        if (item.number == asNumber) {
          installment = item;
          break;
        }
      }
    }
    if (installment == null) {
      throw const ValidationException(
        'قسط مورد نظر پیدا نشد؛ شماره قسط را از جدول اقساط بگو.',
      );
    }
    if (installment.isPaid) {
      throw const ValidationException('این قسط قبلاً پرداخت شده است.');
    }

    final paid = args['paid_amount'] == null
        ? installment.amountRial
        : _parser.parseMoney(
            args['paid_amount'],
            args['amount_unit'],
            fallbackUnit: defaultCurrency,
            field: 'مبلغ پرداختی',
          );

    return _DraftSpec(
      payload: <String, Object?>{
        'loanId': loan.id,
        'loanTitle': loan.title,
        'installmentId': installment.id,
        'installmentNumber': installment.number,
        'paymentDate': paymentDate.date.toIso(),
        'paidAmountRial': paid.value,
        'scheduledAmountRial': installment.amountRial.value,
        'dueDate': CalendarDate.fromStored(installment.dueDate).toIso(),
      },
      summary: 'پرداخت قسط ${installment.number} وام «${loan.title}»',
      userMessage: 'پیش‌نویس پرداخت قسط آماده تأیید است.',
    );
  }

  Future<ToolExecution> _addAccount(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildAccountDraft(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.addAccount, spec);
  }

  Future<ToolExecution> _addTransaction(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildTransactionDraft(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.addTransaction, spec);
  }

  Future<ToolExecution> _addTransfer(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildTransferDraft(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.addTransfer, spec);
  }

  Future<ToolExecution> _addLoan(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildLoanDraft(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.addLoan, spec);
  }

  Future<ToolExecution> _markInstallmentPaid(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildInstallmentPaymentDraft(
      call.arguments,
      defaultCurrency,
    );
    return _propose(call, sessionId, DaramTool.markInstallmentPaid, spec);
  }

  // ---------------------------------------------------------------------------
  // Manage tools (edit / delete existing records)
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _manageAccount(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildManagedAccount(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.manageAccount, spec);
  }

  Future<ToolExecution> _manageTransaction(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildManagedTransaction(
      call.arguments,
      defaultCurrency,
    );
    return _propose(call, sessionId, DaramTool.manageTransaction, spec);
  }

  Future<ToolExecution> _manageTransfer(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildManagedTransfer(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.manageTransfer, spec);
  }

  Future<ToolExecution> _manageLoan(ToolCall call, String sessionId) async {
    final spec = await _buildManagedLoan(call.arguments);
    return _propose(call, sessionId, DaramTool.manageLoan, spec);
  }

  Future<ToolExecution> _manageAsset(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildManagedAsset(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.manageAsset, spec);
  }

  Future<ToolExecution> _manageObligation(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final spec = await _buildManagedObligation(call.arguments, defaultCurrency);
    return _propose(call, sessionId, DaramTool.manageObligation, spec);
  }

  Future<_DraftSpec> _buildManagedAccount(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final action = _parser.requireString(args['action'], field: 'عملیات');
    final accountId = _parser.requireString(
      args['account_id'],
      field: 'شناسه حساب',
    );
    final account = await _accounts.findById(accountId);
    if (account == null) {
      throw const NotFoundException('حسابی با این شناسه پیدا نشد.');
    }
    if (action == 'archive' || action == 'unarchive') {
      return _DraftSpec(
        payload: {
          'recordType': 'account',
          'action': action,
          'recordId': account.id,
          'summary': action == 'archive'
              ? 'بایگانی حساب «${account.accountName}»'
              : 'بازگردانی حساب «${account.accountName}»',
          'fields': const <String, Object?>{},
        },
        summary: action == 'archive'
            ? 'بایگانی حساب «${account.accountName}»'
            : 'بازگردانی حساب «${account.accountName}»',
        userMessage: 'پیش‌نویس تغییر حساب آماده تأیید است.',
      );
    }

    final name = args.containsKey('account_name')
        ? _parser.requireString(args['account_name'], field: 'نام حساب')
        : account.accountName;
    var bankId = account.bankId;
    var bankName = account.bankName;
    if (args.containsKey('bank_name')) {
      final raw = _parser.requireString(args['bank_name'], field: 'نام بانک');
      final known = bankByName(raw);
      bankId = known?.id ?? 'other';
      bankName = known?.nameFa ?? raw;
    }
    final type = args.containsKey('account_type')
        ? _accountType(args['account_type'])
        : account.accountType;
    final card = args.containsKey('card_last_four_digits')
        ? _optionalString(args['card_last_four_digits'])
        : account.cardLastFour;
    if (card != null && !RegExp(r'^\d{4}$').hasMatch(card)) {
      throw const ValidationException(
        'چهار رقم آخر کارت باید دقیقاً چهار رقم باشد.',
      );
    }
    final description = args.containsKey('description')
        ? _optionalString(args['description'])
        : account.description;
    return _DraftSpec(
      payload: {
        'recordType': 'account',
        'action': 'update',
        'recordId': account.id,
        'summary': 'ویرایش حساب «$name»',
        'fields': <String, Object?>{
          'accountName': name,
          'bankId': bankId,
          'bankName': bankName,
          'accountType': type.name,
          'cardLastFour': card,
          'description': description,
        },
      },
      summary: 'ویرایش حساب «$name»',
      userMessage: 'پیش‌نویس ویرایش حساب آماده تأیید است.',
    );
  }

  Future<_DraftSpec> _buildManagedTransaction(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final action = _parser.requireString(args['action'], field: 'عملیات');
    final current = await _resolveTransaction(args);
    final formatter = MoneyFormatter(unit: defaultCurrency);
    if (action == 'delete') {
      final summary =
          'حذف ${current.type.labelFa} ${formatter.format(current.amountRial)}'
          '${current.description == null ? '' : ' — ${current.description}'}';
      return _DraftSpec(
        payload: {
          'recordType': 'transaction',
          'action': 'delete',
          'recordId': current.id,
          'summary': summary,
          'fields': <String, Object?>{
            'type': current.type.name,
            'amountRial': current.amountRial.value,
            'accountName': current.accountName,
            'categoryName': current.categoryName,
            'date': CalendarDate.fromStored(current.transactionDate).toIso(),
            'description': current.description,
          },
        },
        summary: summary,
        userMessage: 'پیش‌نویس حذف تراکنش آماده تأیید است.',
      );
    }

    final type = args.containsKey('type')
        ? (TransactionType.tryParse(args['type']) ??
              (throw const ValidationException(
                'نوع تراکنش باید درآمد یا هزینه باشد.',
              )))
        : current.type;
    final amount = args['amount'] == null
        ? current.amountRial
        : _parser.parseMoney(
            args['amount'],
            args['amount_unit'],
            fallbackUnit: defaultCurrency,
          );
    final date = args['date'] == null
        ? CalendarDate.fromStored(current.transactionDate)
        : _parser.parseDate(args['date'], field: 'تاریخ تراکنش').date;
    Account? account;
    if (args['account'] != null) {
      account = await _resolveAccount(
        _parser.requireString(args['account'], field: 'حساب'),
      );
    } else {
      account = await _accounts.findById(current.accountId);
      if (account == null) {
        throw const NotFoundException('حساب این تراکنش پیدا نشد.');
      }
    }

    final categoryType = type == TransactionType.income
        ? CategoryType.income
        : CategoryType.expense;
    Category? category;
    if (args['clear_category'] == true) {
      category = null;
    } else if (args['category'] != null) {
      final name = _parser.requireString(args['category'], field: 'دسته‌بندی');
      if (name.replaceAll(' ', '') == 'بدوندسته' ||
          name.replaceAll(' ', '') == 'بدوندسته‌بندی') {
        category = null;
      } else {
        category = await _categories.resolve(name, categoryType);
        if (category == null) {
          throw ValidationException(
            'دسته‌بندی «$name» برای این نوع تراکنش پیدا نشد.',
          );
        }
      }
    } else if (current.categoryId != null) {
      final existing = await _categories.findById(current.categoryId!);
      if (existing != null && existing.type == categoryType) {
        category = existing;
      }
    }
    final description = args.containsKey('description')
        ? _optionalString(args['description'])
        : current.description;
    final summary =
        'ویرایش ${type.labelFa} ${formatter.format(amount)}'
        '${description == null ? '' : ' — $description'}';
    return _DraftSpec(
      payload: {
        'recordType': 'transaction',
        'action': 'update',
        'recordId': current.id,
        'summary': summary,
        'fields': <String, Object?>{
          'type': type.name,
          'amountRial': amount.value,
          'accountId': account.id,
          'accountName': account.accountName,
          'categoryId': category?.id,
          'categoryName': category?.name,
          'date': date.toIso(),
          'description': description,
        },
      },
      summary: summary,
      userMessage: 'پیش‌نویس ویرایش تراکنش آماده تأیید است.',
      notes: [
        if (current.type != type)
          'نوع تراکنش از ${current.type.labelFa} به ${type.labelFa} تغییر می‌کند.',
      ],
    );
  }

  Future<_DraftSpec> _buildManagedTransfer(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final action = _parser.requireString(args['action'], field: 'عملیات');
    final current = await _resolveTransfer(args, defaultCurrency);
    final formatter = MoneyFormatter(unit: defaultCurrency);
    if (action == 'delete') {
      final summary =
          'حذف انتقال ${formatter.format(current.amountRial)} از '
          '${current.sourceAccountName ?? '—'} به '
          '${current.destinationAccountName ?? '—'}';
      return _DraftSpec(
        payload: {
          'recordType': 'transfer',
          'action': 'delete',
          'recordId': current.id,
          'summary': summary,
          'fields': <String, Object?>{
            'sourceAccountName': current.sourceAccountName,
            'destinationAccountName': current.destinationAccountName,
            'amountRial': current.amountRial.value,
            'feeRial': current.feeRial.value,
            'date': CalendarDate.fromStored(current.transferDate).toIso(),
            'description': current.description,
          },
        },
        summary: summary,
        userMessage: 'پیش‌نویس حذف انتقال آماده تأیید است.',
      );
    }

    var source = await _accounts.findById(current.sourceAccountId);
    var destination = await _accounts.findById(current.destinationAccountId);
    if (args['source_account'] != null) {
      source = await _resolveAccount(
        _parser.requireString(args['source_account'], field: 'حساب مبدأ'),
      );
    }
    if (args['destination_account'] != null) {
      destination = await _resolveAccount(
        _parser.requireString(args['destination_account'], field: 'حساب مقصد'),
      );
    }
    if (source == null || destination == null) {
      throw const NotFoundException('حساب مبدأ یا مقصد پیدا نشد.');
    }
    if (source.id == destination.id) {
      throw const ValidationException('حساب مبدأ و مقصد باید متفاوت باشند.');
    }
    final amount = args['amount'] == null
        ? current.amountRial
        : _parser.parseMoney(
            args['amount'],
            args['amount_unit'],
            fallbackUnit: defaultCurrency,
          );
    final fee = args['fee_amount'] == null
        ? current.feeRial
        : _parser.parseMoney(
            args['fee_amount'],
            args['amount_unit'],
            fallbackUnit: defaultCurrency,
            field: 'کارمزد',
            allowZero: true,
          );
    final date = args['date'] == null
        ? CalendarDate.fromStored(current.transferDate)
        : _parser.parseDate(args['date'], field: 'تاریخ انتقال').date;
    final description = args.containsKey('description')
        ? _optionalString(args['description'])
        : current.description;
    final summary =
        'ویرایش انتقال ${formatter.format(amount)} از ${source.accountName} '
        'به ${destination.accountName}';
    return _DraftSpec(
      payload: {
        'recordType': 'transfer',
        'action': 'update',
        'recordId': current.id,
        'summary': summary,
        'fields': <String, Object?>{
          'sourceAccountId': source.id,
          'sourceAccountName': source.accountName,
          'destinationAccountId': destination.id,
          'destinationAccountName': destination.accountName,
          'amountRial': amount.value,
          'feeRial': fee.value,
          'date': date.toIso(),
          'description': description,
        },
      },
      summary: summary,
      userMessage: 'پیش‌نویس ویرایش انتقال آماده تأیید است.',
    );
  }

  Future<_DraftSpec> _buildManagedLoan(Map<String, Object?> args) async {
    final action = _parser.requireString(args['action'], field: 'عملیات');
    final loanId = _parser.requireString(args['loan_id'], field: 'شناسه وام');
    final loan = await _loans.findById(loanId);
    if (loan == null) {
      throw const NotFoundException('وامی با این شناسه پیدا نشد.');
    }
    if (action == 'delete') {
      return _DraftSpec(
        payload: {
          'recordType': 'loan',
          'action': 'delete',
          'recordId': loan.id,
          'summary': 'حذف وام «${loan.title}» و جدول اقساط',
          'fields': <String, Object?>{'title': loan.title},
        },
        summary: 'حذف وام «${loan.title}» و جدول اقساط',
        userMessage: 'پیش‌نویس حذف وام آماده تأیید است.',
        notes: const [
          'با حذف وام، جدول اقساط و اثر مالی وام از حساب‌ها برداشته می‌شود.',
        ],
      );
    }
    if (action == 'archive') {
      return _DraftSpec(
        payload: {
          'recordType': 'loan',
          'action': 'archive',
          'recordId': loan.id,
          'summary': 'بایگانی وام «${loan.title}»',
          'fields': <String, Object?>{'title': loan.title},
        },
        summary: 'بایگانی وام «${loan.title}»',
        userMessage: 'پیش‌نویس بایگانی وام آماده تأیید است.',
      );
    }
    final title = args.containsKey('title')
        ? _parser.requireString(args['title'], field: 'عنوان وام')
        : loan.title;
    final description = args.containsKey('description')
        ? _optionalString(args['description'])
        : loan.description;
    final status = args.containsKey('status')
        ? LoanStatus.values.firstWhereOrNull(
            (item) => item.name == args['status'],
          )
        : null;
    if (args.containsKey('status') && status == null) {
      throw const ValidationException(
        'وضعیت وام باید active، closed یا archived باشد.',
      );
    }
    return _DraftSpec(
      payload: {
        'recordType': 'loan',
        'action': 'update',
        'recordId': loan.id,
        'summary': 'ویرایش وام «$title»',
        'fields': <String, Object?>{
          'title': title,
          'description': description,
          'status': status?.name,
        },
      },
      summary: 'ویرایش وام «$title»',
      userMessage: 'پیش‌نویس ویرایش وام آماده تأیید است.',
      notes: const ['اصل وام و جدول اقساط با این ابزار تغییر نمی‌کند.'],
    );
  }

  Future<_DraftSpec> _buildManagedAsset(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final action = _parser.requireString(args['action'], field: 'عملیات');
    AssetHolding? current;
    if (action != 'create') {
      final assetId = _parser.requireString(
        args['asset_id'],
        field: 'شناسه دارایی',
      );
      current = await _assets.findById(assetId);
      if (current == null) {
        throw const NotFoundException('دارایی‌ای با این شناسه پیدا نشد.');
      }
    }
    if (action == 'delete') {
      final asset = current!;
      return _DraftSpec(
        payload: {
          'recordType': 'asset',
          'action': 'delete',
          'recordId': asset.id,
          'summary': 'حذف دارایی «${asset.name}»',
          'fields': <String, Object?>{
            'name': asset.name,
            'kind': asset.kind.name,
            'quantityMicros': asset.quantity.micros,
          },
        },
        summary: 'حذف دارایی «${asset.name}»',
        userMessage: 'پیش‌نویس حذف دارایی آماده تأیید است.',
      );
    }

    final kind = args.containsKey('kind')
        ? AssetKind.values.firstWhereOrNull((item) => item.name == args['kind'])
        : current?.kind;
    if (kind == null) {
      throw const ValidationException(
        'نوع دارایی باید gold، silver، currency یا crypto باشد.',
      );
    }
    final code = args.containsKey('currency_code')
        ? _optionalString(args['currency_code'])?.toUpperCase()
        : current?.currencyCode;
    if (kind == AssetKind.currency &&
        (code == null || !RegExp(r'^[A-Z]{3}$').hasMatch(code))) {
      throw const ValidationException('کد سه‌حرفی ارز را وارد کنید.');
    }
    if (kind == AssetKind.crypto &&
        (code == null || !RegExp(r'^[A-Z]{3,10}$').hasMatch(code))) {
      throw const ValidationException('نماد رمزارز را وارد کنید.');
    }
    if ((kind == AssetKind.gold || kind == AssetKind.silver) && code != null) {
      throw const ValidationException('برای طلا و نقره کد ارز نگذار.');
    }
    final name = args.containsKey('name')
        ? _parser.requireString(args['name'], field: 'نام دارایی')
        : current?.name;
    if (name == null) {
      throw const ValidationException('نام دارایی مشخص نیست.');
    }
    AssetQuantity? quantity = current?.quantity;
    if (args.containsKey('quantity')) {
      final raw = args['quantity'];
      quantity = AssetQuantity.tryParse('$raw');
      if (quantity == null) {
        throw const ValidationException(
          'مقدار دارایی باید عدد مثبت با حداکثر شش رقم اعشار باشد.',
        );
      }
    }
    if (quantity == null) {
      throw const ValidationException('مقدار دارایی مشخص نیست.');
    }

    var rate = current?.rateRial;
    var rateDate = current?.rateDate;
    var isMarketRate = current?.isMarketRate ?? false;
    if (args['use_market_rate'] == true) {
      final lookup = _marketRates;
      if (lookup == null) {
        throw const ValidationException(
          'دریافت نرخ زنده در این نسخه در دسترس نیست؛ نرخ را دستی بده.',
        );
      }
      final quote = await lookup(kind, code);
      rate = quote.rate;
      rateDate = quote.updatedAt;
      isMarketRate = true;
    } else if (args.containsKey('rate')) {
      rate = _parser.parseMoney(
        args['rate'],
        args['amount_unit'],
        fallbackUnit: defaultCurrency,
        field: 'نرخ دارایی',
      );
      rateDate = args['rate_date'] == null
          ? CalendarDate.today().stored
          : _parser
                .parseDate(args['rate_date'], field: 'تاریخ نرخ')
                .date
                .stored;
      isMarketRate = false;
    } else if (args.containsKey('rate_date')) {
      rateDate = _parser
          .parseDate(args['rate_date'], field: 'تاریخ نرخ')
          .date
          .stored;
    }
    final summary = action == 'create'
        ? 'ثبت دارایی «$name»'
        : 'ویرایش دارایی «$name»';
    return _DraftSpec(
      payload: {
        'recordType': 'asset',
        'action': action,
        'recordId': current?.id,
        'summary': summary,
        'fields': <String, Object?>{
          'name': name,
          'kind': kind.name,
          'currencyCode': code,
          'quantityMicros': quantity.micros,
          'rateRial': rate?.value,
          'rateDate': rateDate?.toUtc().toIso8601String(),
          'isMarketRate': isMarketRate,
        },
      },
      summary: summary,
      userMessage: action == 'create'
          ? 'پیش‌نویس دارایی جدید آماده تأیید است.'
          : 'پیش‌نویس ویرایش دارایی آماده تأیید است.',
    );
  }

  Future<_DraftSpec> _buildManagedObligation(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final action = _parser.requireString(args['action'], field: 'عملیات');
    Obligation? current;
    if (action != 'create') {
      final id = _parser.requireString(
        args['obligation_id'],
        field: 'شناسه طلب/بدهی',
      );
      current = await _obligations.findById(id);
      if (current == null) {
        throw const NotFoundException('موردی با این شناسه پیدا نشد.');
      }
    }
    final formatter = MoneyFormatter(unit: defaultCurrency);

    if (action == 'delete') {
      final item = current!;
      final summary =
          'حذف ${item.isReceivable ? 'طلب' : 'بدهی'} از ${item.counterparty}';
      return _DraftSpec(
        payload: {
          'recordType': 'obligation',
          'action': 'delete',
          'recordId': item.id,
          'summary': summary,
          'fields': <String, Object?>{
            'counterparty': item.counterparty,
            'isReceivable': item.isReceivable,
            if (item.isCash) 'amountRial': item.amount.value,
            if (item.isAsset) ...{
              'assetKind': item.assetKind!.name,
              if (item.currencyCode != null) 'currencyCode': item.currencyCode,
              if (item.quantity != null)
                'quantityMicros': item.quantity!.micros,
            },
          },
        },
        summary: summary,
        userMessage: 'پیش‌نویس حذف طلب/بدهی آماده تأیید است.',
      );
    }

    if (action == 'add_payment') {
      final item = current!;
      final date = args['payment_date'] == null
          ? CalendarDate.today()
          : _parser.parseDate(args['payment_date'], field: 'تاریخ پرداخت').date;

      if (item.isAsset) {
        final rawQty =
            args['payment_quantity'] ??
            args['quantity'] ??
            args['payment_amount'];
        final payment = _parseOptionalAssetQuantity(
          rawQty,
          field: 'مقدار پرداخت',
        );
        final forgiveness = _parseOptionalAssetQuantity(
          args['forgiveness_quantity'],
          field: 'مقدار بخشودگی',
        );
        final paymentMicros = payment?.micros ?? 0;
        final forgivenessMicros = forgiveness?.micros ?? 0;
        if (paymentMicros <= 0 && forgivenessMicros <= 0) {
          throw const ValidationException(
            'مقدار پرداخت یا بخشودگی باید بیشتر از صفر باشد.',
          );
        }
        final total = paymentMicros + forgivenessMicros;
        if (total > item.remainingQuantityMicros) {
          final remText = item.remainingQuantity?.decimal ?? '0';
          throw ValidationException(
            'مجموع پرداخت و بخشودگی از مانده ($remText ${item.unitLabel}) بیشتر است.',
          );
        }
        final copy = _obligationPaymentCopy(
          counterparty: item.counterparty,
          isReceivable: item.isReceivable,
          paymentText: paymentMicros > 0 ? payment!.decimal : null,
          forgivenessText: forgivenessMicros > 0 ? forgiveness!.decimal : null,
          unitLabel: item.unitLabel,
        );
        return _DraftSpec(
          payload: {
            'recordType': 'obligation',
            'action': 'add_payment',
            'recordId': item.id,
            'summary': copy.summary,
            'fields': <String, Object?>{
              'obligationId': item.id,
              'assetKind': item.assetKind!.name,
              if (item.currencyCode != null) 'currencyCode': item.currencyCode,
              if (paymentMicros > 0) 'quantityMicros': paymentMicros,
              if (forgivenessMicros > 0)
                'forgivenessQuantityMicros': forgivenessMicros,
              'date': date.toIso(),
            },
          },
          summary: copy.summary,
          userMessage: copy.userMessage,
        );
      }

      final payment = args['payment_amount'] == null
          ? null
          : _parser.parseMoney(
              args['payment_amount'],
              args['amount_unit'],
              fallbackUnit: defaultCurrency,
              field: 'مبلغ پرداخت',
              allowZero: true,
            );
      final forgiveness = args['forgiveness_amount'] == null
          ? null
          : _parser.parseMoney(
              args['forgiveness_amount'],
              args['amount_unit'],
              fallbackUnit: defaultCurrency,
              field: 'مبلغ بخشودگی',
              allowZero: true,
            );
      final paymentValue = payment?.value ?? 0;
      final forgivenessValue = forgiveness?.value ?? 0;
      if (paymentValue <= 0 && forgivenessValue <= 0) {
        throw const ValidationException(
          'مبلغ پرداخت یا بخشودگی باید بیشتر از صفر باشد.',
        );
      }
      final total = paymentValue + forgivenessValue;
      if (total > item.remaining.value) {
        throw ValidationException(
          'مجموع پرداخت و بخشودگی از مانده (${formatter.format(item.remaining)}) بیشتر است.',
        );
      }
      final copy = _obligationPaymentCopy(
        counterparty: item.counterparty,
        isReceivable: item.isReceivable,
        paymentText: paymentValue > 0 ? formatter.format(payment!) : null,
        forgivenessText: forgivenessValue > 0
            ? formatter.format(forgiveness!)
            : null,
      );
      return _DraftSpec(
        payload: {
          'recordType': 'obligation',
          'action': 'add_payment',
          'recordId': item.id,
          'summary': copy.summary,
          'fields': <String, Object?>{
            'obligationId': item.id,
            if (paymentValue > 0) 'amountRial': paymentValue,
            if (forgivenessValue > 0) 'forgivenessRial': forgivenessValue,
            'date': date.toIso(),
          },
        },
        summary: copy.summary,
        userMessage: copy.userMessage,
      );
    }

    final counterparty = args.containsKey('counterparty')
        ? _parser.requireString(args['counterparty'], field: 'طرف حساب')
        : current?.counterparty;
    if (counterparty == null) {
      throw const ValidationException('نام طرف حساب مشخص نیست.');
    }
    final isReceivable = args.containsKey('is_receivable')
        ? args['is_receivable'] == true
        : current?.isReceivable;
    if (isReceivable == null) {
      throw const ValidationException(
        'مشخص کن این مورد طلب است (پول به کاربر بدهکارند) یا بدهی.',
      );
    }

    AssetKind? assetKind = current?.assetKind;
    if (args.containsKey('asset_kind')) {
      final rawKind = args['asset_kind'];
      if (rawKind == null) {
        assetKind = null;
      } else {
        assetKind = AssetKind.values.firstWhereOrNull(
          (item) => item.name == rawKind,
        );
        if (assetKind == null) {
          throw const ValidationException(
            'نوع طلب/بدهی غیرریالی باید gold، silver، currency یا crypto باشد.',
          );
        }
      }
    }

    final dueDate = args.containsKey('due_date')
        ? (args['due_date'] == null
              ? null
              : _parser.parseDate(args['due_date'], field: 'تاریخ سررسید').date)
        : current?.dueDate;
    final note = args.containsKey('note')
        ? _optionalString(args['note'])
        : current?.note;

    if (assetKind != null) {
      final code = args.containsKey('currency_code')
          ? _optionalString(args['currency_code'])?.toUpperCase()
          : current?.currencyCode;
      if (assetKind == AssetKind.currency &&
          (code == null || !RegExp(r'^[A-Z]{3}$').hasMatch(code))) {
        throw const ValidationException('کد سه‌حرفی ارز را وارد کنید.');
      }
      if (assetKind == AssetKind.crypto &&
          (code == null || !RegExp(r'^[A-Z]{3,10}$').hasMatch(code))) {
        throw const ValidationException('نماد رمزارز را وارد کنید.');
      }
      if ((assetKind == AssetKind.gold || assetKind == AssetKind.silver) &&
          code != null) {
        throw const ValidationException('برای طلا و نقره کد ارز نگذار.');
      }
      AssetQuantity? quantity = current?.quantity;
      if (args.containsKey('quantity')) {
        quantity = AssetQuantity.tryParse('${args['quantity']}');
        if (quantity == null) {
          throw const ValidationException(
            'مقدار باید عدد مثبت با حداکثر شش رقم اعشار باشد.',
          );
        }
      }
      if (quantity == null) {
        throw const ValidationException('مقدار طلب/بدهی مشخص نیست.');
      }
      if (current != null &&
          quantity.micros <
              current.paidQuantityMicros + current.forgivenQuantityMicros) {
        throw const ValidationException(
          'مقدار کل از مجموع پرداخت‌ها و بخشودگی‌ها کمتر است.',
        );
      }

      var rate = current?.rateRial;
      var rateDate = current?.rateDate;
      var isMarketRate = current?.isMarketRate ?? false;
      if (args['use_market_rate'] == true) {
        final lookup = _marketRates;
        if (lookup == null) {
          throw const ValidationException(
            'دریافت نرخ زنده در این نسخه در دسترس نیست؛ نرخ را دستی بده.',
          );
        }
        final quote = await lookup(assetKind, code);
        rate = quote.rate;
        rateDate = quote.updatedAt;
        isMarketRate = true;
      } else if (args.containsKey('rate')) {
        rate = _parser.parseMoney(
          args['rate'],
          args['amount_unit'],
          fallbackUnit: defaultCurrency,
          field: 'نرخ',
        );
        rateDate = args['rate_date'] == null
            ? CalendarDate.today().stored
            : _parser
                  .parseDate(args['rate_date'], field: 'تاریخ نرخ')
                  .date
                  .stored;
        isMarketRate = false;
      } else if (args.containsKey('rate_date') && rate != null) {
        rateDate = _parser
            .parseDate(args['rate_date'], field: 'تاریخ نرخ')
            .date
            .stored;
      }

      final unitLabel =
          code ?? (assetKind == AssetKind.silver ? 'گرم نقره' : 'گرم طلا');
      final summary = action == 'create'
          ? 'ثبت ${isReceivable ? 'طلب' : 'بدهی'} ${quantity.decimal} $unitLabel از $counterparty'
          : 'ویرایش ${isReceivable ? 'طلب' : 'بدهی'} $counterparty';
      return _DraftSpec(
        payload: {
          'recordType': 'obligation',
          'action': action,
          'recordId': current?.id,
          'summary': summary,
          'fields': <String, Object?>{
            'counterparty': counterparty,
            'isReceivable': isReceivable,
            'assetKind': assetKind.name,
            'currencyCode': ?code,
            'quantityMicros': quantity.micros,
            if (rate != null) 'rateRial': rate.value,
            if (rateDate != null)
              'rateDate': rateDate.toUtc().toIso8601String(),
            if (rate != null) 'isMarketRate': isMarketRate,
            'dueDate': dueDate?.toIso(),
            'note': note,
          },
        },
        summary: summary,
        userMessage: action == 'create'
            ? 'پیش‌نویس طلب/بدهی آماده تأیید است.'
            : 'پیش‌نویس ویرایش طلب/بدهی آماده تأیید است.',
      );
    }

    final amount = args['amount'] == null
        ? (current?.isCash == true ? current?.amount : null)
        : _parser.parseMoney(
            args['amount'],
            args['amount_unit'],
            fallbackUnit: defaultCurrency,
          );
    if (amount == null) {
      throw const ValidationException('مبلغ طلب/بدهی مشخص نیست.');
    }
    if (current != null && amount < current.paid + current.forgiven) {
      throw const ValidationException(
        'مبلغ از مجموع پرداخت‌ها و بخشودگی‌ها کمتر است.',
      );
    }
    final summary = action == 'create'
        ? 'ثبت ${isReceivable ? 'طلب' : 'بدهی'} ${formatter.format(amount)} از $counterparty'
        : 'ویرایش ${isReceivable ? 'طلب' : 'بدهی'} $counterparty';
    return _DraftSpec(
      payload: {
        'recordType': 'obligation',
        'action': action,
        'recordId': current?.id,
        'summary': summary,
        'fields': <String, Object?>{
          'counterparty': counterparty,
          'isReceivable': isReceivable,
          'amountRial': amount.value,
          'dueDate': dueDate?.toIso(),
          'note': note,
        },
      },
      summary: summary,
      userMessage: action == 'create'
          ? 'پیش‌نویس طلب/بدهی آماده تأیید است.'
          : 'پیش‌نویس ویرایش طلب/بدهی آماده تأیید است.',
    );
  }

  // ---------------------------------------------------------------------------
  // Pending-draft management
  // ---------------------------------------------------------------------------

  /// Re-validates and edits an open draft instead of creating a new one.
  Future<ToolExecution> _updatePendingDraft(
    ToolCall call,
    String sessionId,
    CurrencyUnit defaultCurrency,
  ) async {
    final actionId = _parser.requireString(
      call.arguments['action_id'],
      field: 'شناسه پیش‌نویس',
    );
    final action = await _chat.findPendingAction(actionId);
    if (action == null || action.sessionId != sessionId) {
      throw const NotFoundException('پیش‌نویس باز با این شناسه پیدا نشد.');
    }
    if (!action.isPending) {
      throw ValidationException(
        'این پیش‌نویس قبلاً ${action.status.labelFa} شده است.',
      );
    }
    final rawChanges = call.arguments['changes'];
    if (rawChanges is! Map || rawChanges.isEmpty) {
      throw const ValidationException('هیچ تغییری برای اعمال فرستاده نشد.');
    }
    final changes = rawChanges.map((key, value) => MapEntry('$key', value));
    final tool = DaramTool.fromName(action.actionType);
    final spec = await _rebuildDraft(
      tool,
      action.payload,
      changes,
      defaultCurrency,
    );
    await _chat.updatePendingAction(
      action.copyWith(payload: spec.payload, clearError: true),
    );
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'status': 'updated',
        'action_id': action.id,
        'summary': spec.summary,
        'message': 'پیش‌نویس به‌روزرسانی شد و هنوز چیزی ذخیره نشده است. تغییر را کوتاه به کاربر بگو و برای تأیید نهایی منتظر بمان.',
      }),
      userMessage: 'پیش‌نویس به‌روزرسانی شد.',
    );
  }

  Future<ToolExecution> _cancelPendingDraft(
    ToolCall call,
    String sessionId,
  ) async {
    final actionId = _parser.requireString(
      call.arguments['action_id'],
      field: 'شناسه پیش‌نویس',
    );
    final action = await _chat.findPendingAction(actionId);
    if (action == null || action.sessionId != sessionId) {
      throw const NotFoundException('پیش‌نویس باز با این شناسه پیدا نشد.');
    }
    if (!action.isPending) {
      throw ValidationException(
        'این پیش‌نویس قبلاً ${action.status.labelFa} شده است.',
      );
    }
    await _chat.updatePendingAction(
      action.copyWith(
        status: PendingActionStatus.rejected,
        resolvedAt: DateTime.now().toUtc(),
      ),
    );
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'status': 'cancelled',
        'action_id': action.id,
        'message': 'پیش‌نویس لغو شد؛ هیچ رکوردی ذخیره یا حذف نشد.',
      }),
      userMessage: 'پیش‌نویس لغو شد.',
    );
  }

  /// Rebuilds [payload] after applying [changes] using the original tool
  /// validators, so an edited draft can never bypass validation.
  Future<_DraftSpec> _rebuildDraft(
    DaramTool? tool,
    Map<String, Object?> payload,
    Map<String, Object?> changes,
    CurrencyUnit defaultCurrency,
  ) async {
    if (tool == null) {
      throw const ValidationException('این پیش‌نویس قابل ویرایش نیست.');
    }
    switch (tool) {
      case DaramTool.addAccount:
        return _buildAccountDraft(
          _mergeDraftChanges(
            _argsFromAccountPayload(payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.addTransaction:
        return _buildTransactionDraft(
          _mergeDraftChanges(
            _argsFromTransactionPayload(payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.addTransfer:
        return _buildTransferDraft(
          _mergeDraftChanges(
            _argsFromTransferPayload(payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.addLoan:
        return _buildLoanDraft(
          _mergeDraftChanges(
            _argsFromLoanPayload(payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.markInstallmentPaid:
        return _buildInstallmentPaymentDraft(
          _mergeDraftChanges(
            _argsFromInstallmentPayload(payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.manageAccount:
        return _buildManagedAccount(
          _mergeDraftChanges(
            _argsFromManagedPayload(tool, payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.manageTransaction:
        return _buildManagedTransaction(
          _mergeDraftChanges(
            _argsFromManagedPayload(tool, payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.manageTransfer:
        return _buildManagedTransfer(
          _mergeDraftChanges(
            _argsFromManagedPayload(tool, payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.manageLoan:
        return _buildManagedLoan(
          _mergeDraftChanges(
            _argsFromManagedPayload(tool, payload),
            changes,
            defaultCurrency,
          ),
        );
      case DaramTool.manageAsset:
        return _buildManagedAsset(
          _mergeDraftChanges(
            _argsFromManagedPayload(tool, payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.manageObligation:
        return _buildManagedObligation(
          _mergeDraftChanges(
            _argsFromManagedPayload(tool, payload),
            changes,
            defaultCurrency,
          ),
          defaultCurrency,
        );
      case DaramTool.manageCategory ||
          DaramTool.queryTransactions ||
          DaramTool.queryRecords ||
          DaramTool.financialOverview ||
          DaramTool.generateReport ||
          DaramTool.reviewSmsSuggestions ||
          DaramTool.searchSms ||
          DaramTool.confirmSmsSuggestion ||
          DaramTool.editSmsSuggestion ||
          DaramTool.dismissSmsSuggestion ||
          DaramTool.updatePendingDraft ||
          DaramTool.cancelPendingDraft ||
          DaramTool.getMarketRates ||
          DaramTool.calculate ||
          DaramTool.calculateLoan ||
          DaramTool.updateSettings:
        throw const ValidationException('این پیش‌نویس قابل ویرایش نیست.');
    }
  }

  /// Keys whose meaning depends on `amount_unit`.
  static const _unitSensitiveKeys = <String>{
    'amount',
    'fee_amount',
    'payment_amount',
    'forgiveness_amount',
    'initial_balance',
    'principal_amount',
    'installment_amount',
    'paid_amount',
    'rate',
  };

  /// Applies model-supplied [changes] over canonical [base] arguments.
  ///
  /// Canonical payloads carry Rial amounts, so the reconstructed arguments say
  /// `amount_unit: rial`. When the user changes only an amount (for example
  /// «مبلغ رو ۳۰۰ هزار کن») the model usually omits the unit; the stale `rial`
  /// marker must be dropped so the amount is interpreted in the user's display
  /// unit instead of being silently divided by ten.
  Map<String, Object?> _mergeDraftChanges(
    Map<String, Object?> base,
    Map<String, Object?> changes,
    CurrencyUnit defaultCurrency,
  ) {
    final merged = Map<String, Object?>.of(base);
    final changesAnAmount = changes.keys.any(_unitSensitiveKeys.contains);
    final explicitUnit = CurrencyUnit.tryParse(changes['amount_unit']);
    CurrencyUnit? targetUnit;
    if (explicitUnit != null) {
      targetUnit = explicitUnit;
    } else if (changesAnAmount) {
      // The model usually omits the unit when only the amount changes; the
      // stale `rial` marker must go so the display unit applies instead.
      merged.remove('amount_unit');
      targetUnit = defaultCurrency;
    }
    if (targetUnit == CurrencyUnit.toman) {
      // Untouched canonical amounts are Rial. Re-read in Toman they would be
      // divided by ten, so convert them first to keep their value unchanged.
      for (final key in _unitSensitiveKeys) {
        if (changes.containsKey(key)) continue;
        final value = merged[key];
        if (value is int) merged[key] = value / 10;
      }
      final interest = merged['interest_information'];
      if (interest is Map) {
        final nested = interest.map((key, value) => MapEntry('$key', value));
        final total = nested['total_interest_amount'];
        if (total is int) {
          nested['total_interest_amount'] = total / 10;
          nested['amount_unit'] = 'toman';
        }
        merged['interest_information'] = nested;
      }
    }
    if (changes.containsKey('type') && !changes.containsKey('category')) {
      merged.remove('category');
    }
    merged.addAll(changes);
    return merged;
  }

  Map<String, Object?> _argsFromAccountPayload(
    Map<String, Object?> payload,
  ) => {
    'bank_name': payload['bankName'],
    'account_name': payload['accountName'],
    'account_type': payload['accountType'],
    'initial_balance': payload['initialBalanceRial'],
    'amount_unit': 'rial',
    if (payload['cardLastFour'] != null)
      'card_last_four_digits': payload['cardLastFour'],
    if (payload['description'] != null) 'description': payload['description'],
  };

  Map<String, Object?> _argsFromTransactionPayload(
    Map<String, Object?> payload,
  ) => {
    'type': payload['type'],
    'amount': payload['amountRial'],
    'amount_unit': 'rial',
    'date': payload['date'],
    'account': payload['accountId'] ?? payload['accountName'],
    if (payload['categoryName'] != null) 'category': payload['categoryName'],
    if (payload['description'] != null) 'description': payload['description'],
  };

  Map<String, Object?> _argsFromTransferPayload(
    Map<String, Object?> payload,
  ) => {
    'source_account': payload['sourceAccountId'],
    'destination_account': payload['destinationAccountId'],
    'amount': payload['amountRial'],
    'amount_unit': 'rial',
    'date': payload['date'],
    if (payload['feeRial'] != null) 'fee_amount': payload['feeRial'],
    if (payload['description'] != null) 'description': payload['description'],
  };

  Map<String, Object?> _argsFromLoanPayload(Map<String, Object?> payload) => {
    'title': payload['title'],
    'principal_amount': payload['principalRial'],
    'amount_unit': 'rial',
    'installment_count': payload['installmentCount'],
    'start_date': payload['startDate'],
    'installment_due_dates': payload['dueDates'],
    if (payload['installmentAmountRial'] != null)
      'installment_amount': payload['installmentAmountRial'],
    if (payload['accountId'] != null) 'account': payload['accountId'],
    if (payload['interestRial'] != null ||
        payload['annualInterestRate'] != null)
      'interest_information': {
        if (payload['annualInterestRate'] != null)
          'annual_interest_rate': payload['annualInterestRate'],
        if (payload['interestMethod'] != null)
          'interest_method': payload['interestMethod'],
        if (payload['annualInterestRate'] == null &&
            payload['interestRial'] != null) ...{
          'total_interest_amount': payload['interestRial'],
          'amount_unit': 'rial',
        },
      },
    if (payload['description'] != null) 'description': payload['description'],
  };

  Map<String, Object?> _argsFromInstallmentPayload(
    Map<String, Object?> payload,
  ) => {
    'loan_id': payload['loanId'],
    'installment_id': payload['installmentId'],
    'payment_date': payload['paymentDate'],
    'paid_amount': payload['paidAmountRial'],
    'amount_unit': 'rial',
  };

  /// Reconstructs tool arguments from a `manage_*` draft payload.
  Map<String, Object?> _argsFromManagedPayload(
    DaramTool tool,
    Map<String, Object?> payload,
  ) {
    final fields = payload['fields'] is Map
        ? (payload['fields'] as Map).map(
            (key, value) => MapEntry('$key', value),
          )
        : <String, Object?>{};
    final base = <String, Object?>{
      'action': payload['action'],
      if (payload['recordId'] != null)
        ...switch (tool) {
          DaramTool.manageAccount => {'account_id': payload['recordId']},
          DaramTool.manageTransaction => {
            'transaction_id': payload['recordId'],
          },
          DaramTool.manageTransfer => {'transfer_id': payload['recordId']},
          DaramTool.manageLoan => {'loan_id': payload['recordId']},
          DaramTool.manageAsset => {'asset_id': payload['recordId']},
          DaramTool.manageObligation => {'obligation_id': payload['recordId']},
          _ => const <String, Object?>{},
        },
    };
    switch (tool) {
      case DaramTool.manageAccount:
        return {
          ...base,
          if (fields['accountName'] != null)
            'account_name': fields['accountName'],
          if (fields['bankName'] != null) 'bank_name': fields['bankName'],
          if (fields['accountType'] != null)
            'account_type': fields['accountType'],
          if (fields['cardLastFour'] != null)
            'card_last_four_digits': fields['cardLastFour'],
          if (fields['description'] != null)
            'description': fields['description'],
        };
      case DaramTool.manageTransaction:
        return {
          ...base,
          if (fields['type'] != null) 'type': fields['type'],
          if (fields['amountRial'] != null) ...{
            'amount': fields['amountRial'],
            'amount_unit': 'rial',
          },
          if (fields['date'] != null) 'date': fields['date'],
          if (fields['accountId'] != null) 'account': fields['accountId'],
          if (fields['categoryName'] != null)
            'category': fields['categoryName'],
          if (fields['description'] != null)
            'description': fields['description'],
        };
      case DaramTool.manageTransfer:
        return {
          ...base,
          if (fields['sourceAccountId'] != null)
            'source_account': fields['sourceAccountId'],
          if (fields['destinationAccountId'] != null)
            'destination_account': fields['destinationAccountId'],
          if (fields['amountRial'] != null) ...{
            'amount': fields['amountRial'],
            'amount_unit': 'rial',
          },
          if (fields['feeRial'] != null) ...{
            'fee_amount': fields['feeRial'],
            'amount_unit': 'rial',
          },
          if (fields['date'] != null) 'date': fields['date'],
          if (fields['description'] != null)
            'description': fields['description'],
        };
      case DaramTool.manageLoan:
        return {
          ...base,
          if (fields['title'] != null) 'title': fields['title'],
          if (fields['description'] != null)
            'description': fields['description'],
          if (fields['status'] != null) 'status': fields['status'],
        };
      case DaramTool.manageAsset:
        return {
          ...base,
          if (fields['name'] != null) 'name': fields['name'],
          if (fields['kind'] != null) 'kind': fields['kind'],
          if (fields['currencyCode'] != null)
            'currency_code': fields['currencyCode'],
          if (fields['quantityMicros'] != null)
            'quantity': AssetQuantity.fromMicros(
              fields['quantityMicros'] as int,
            ).decimal,
          if (fields['rateRial'] != null) ...{
            'rate': fields['rateRial'],
            'amount_unit': 'rial',
          },
          if (fields['rateDate'] != null)
            'rate_date': '${fields['rateDate']}'.split('T').first,
        };
      case DaramTool.manageObligation:
        return {
          ...base,
          if (fields['counterparty'] != null)
            'counterparty': fields['counterparty'],
          if (fields['isReceivable'] != null)
            'is_receivable': fields['isReceivable'],
          if (fields['amountRial'] != null) ...{
            'amount': fields['amountRial'],
            'amount_unit': 'rial',
          },
          if (fields['dueDate'] != null) 'due_date': fields['dueDate'],
          if (fields['note'] != null) 'note': fields['note'],
          if (payload['action'] == 'add_payment') ...{
            if (fields['amountRial'] != null)
              'payment_amount': fields['amountRial'],
            if (fields['forgivenessRial'] != null) ...{
              'forgiveness_amount': fields['forgivenessRial'],
              'amount_unit': 'rial',
            },
            if (fields['quantityMicros'] != null)
              'payment_quantity': AssetQuantity.fromMicros(
                fields['quantityMicros'] as int,
              ).decimal,
            if (fields['forgivenessQuantityMicros'] != null)
              'forgiveness_quantity': AssetQuantity.fromMicros(
                fields['forgivenessQuantityMicros'] as int,
              ).decimal,
            if (fields['date'] != null) 'payment_date': fields['date'],
          },
        };
      default:
        return base;
    }
  }

  // ---------------------------------------------------------------------------
  // Query tools
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _queryTransactions(
    ToolCall call,
    CurrencyUnit displayCurrency,
  ) async {
    final formatter = MoneyFormatter(unit: displayCurrency);
    final args = call.arguments;
    final range = _resolveRange(args['date_range']);
    final type = TransactionType.tryParse(args['transaction_type']);
    Account? account;
    final accountRef = _optionalString(args['account_filter']);
    if (accountRef != null) account = await _resolveAccount(accountRef);
    Category? category;
    final categoryRef = _optionalString(args['category_filter']);
    if (categoryRef != null) {
      category =
          await _categories.resolve(categoryRef, CategoryType.expense) ??
          await _categories.resolve(categoryRef, CategoryType.income);
    }

    final limit = args['limit'] is num
        ? _parser.parseInteger(
            args['limit'],
            field: 'تعداد نتایج',
            min: 1,
            max: 100,
          )
        : 50;

    final rows = await _transactions.list(
      TransactionFilter(
        start: range.start.stored,
        end: range.end.stored,
        type: type,
        accountId: account?.id,
        categoryId: category?.id,
        searchQuery: _optionalString(args['search_query']),
        limit: limit,
      ),
    );
    final income = Rial.sum(
      rows.where((row) => row.isIncome).map((row) => row.amountRial),
    );
    final expense = Rial.sum(
      rows.where((row) => row.isExpense).map((row) => row.amountRial),
    );

    final jalali = JalaliText();
    final content = {
      'ok': true,
      'date_range': {
        'start': range.start.toIso(),
        'end': range.end.toIso(),
        'start_jalali': const JalaliText(persianDigits: false)
            .numeric(range.start),
        'end_jalali': const JalaliText(persianDigits: false).numeric(range.end),
        'label_numeric_fa':
            '${jalali.numeric(range.start)} تا ${jalali.numeric(range.end)}',
        'label_fa': '${jalali.date(range.start)} تا ${jalali.date(range.end)}',
      },
      'display_currency': displayCurrency.name,
      'totals': {
        'income_display': formatter.format(income),
        'expense_display': formatter.format(expense),
        'net_display': formatter.format(income - expense),
        'income_rial': income.value,
        'expense_rial': expense.value,
        'net_rial': (income - expense).value,
        'count': rows.length,
      },
      'items': [
        for (final row in rows.take(limit))
          {
            'id': row.id,
            'date': CalendarDate.fromStored(row.transactionDate).toIso(),
            'date_jalali': const JalaliText(persianDigits: false)
                .numeric(CalendarDate.fromStored(row.transactionDate)),
            'date_label_fa': jalali.date(
              CalendarDate.fromStored(row.transactionDate),
            ),
            'type': row.type.name,
            'amount_rial': row.amountRial.value,
            'amount_display': formatter.format(row.amountRial),
            'category': row.categoryName ?? 'بدون دسته‌بندی',
            'account': row.accountName,
            'description': row.description,
          },
      ],
      'note': 'این اعداد مستقیماً از پایگاه داده محلی محاسبه شده‌اند.',
    };
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode(content),
      userMessage: 'اطلاعات ذخیره‌شده بررسی شد.',
    );
  }

  Future<ToolExecution> _queryRecords(
    ToolCall call,
    CurrencyUnit displayCurrency,
  ) async {
    final args = call.arguments;
    final recordType = _parser.requireString(
      args['record_type'],
      field: 'نوع رکورد',
    );
    final limit = args['limit'] is num
        ? _parser.parseInteger(
            args['limit'],
            field: 'تعداد نتایج',
            min: 1,
            max: 100,
          )
        : 50;
    final formatter = MoneyFormatter(unit: displayCurrency);
    final jalali = JalaliText();
    final range = _resolveRange(args['date_range']);

    final content = <String, Object?>{
      'ok': true,
      'record_type': recordType,
      'display_currency': displayCurrency.name,
    };

    switch (recordType) {
      case 'accounts':
        final rows = await _accounts.listWithBalances(includeArchived: true);
        content['items'] = [
          for (final item in rows)
            {
              'id': item.account.id,
              'name': item.account.accountName,
              'bank': item.account.bankName,
              'type': item.account.accountType.name,
              'balance_rial': item.balance.value,
              'balance_display': formatter.format(item.balance),
              'card_last_four': item.account.cardLastFour,
              'archived': item.account.archivedAt != null,
            },
        ];
        content['total_balance_rial'] = Rial.sum(
          rows
              .where((item) => item.account.archivedAt == null)
              .map((item) => item.balance),
        ).value;
      case 'transactions':
        Account? account;
        final accountRef = _optionalString(args['account']);
        if (accountRef != null) account = await _resolveAccount(accountRef);
        Category? category;
        final categoryRef = _optionalString(args['category']);
        if (categoryRef != null) {
          category =
              await _categories.resolve(categoryRef, CategoryType.expense) ??
              await _categories.resolve(categoryRef, CategoryType.income);
        }
        final rows = await _transactions.list(
          TransactionFilter(
            start: range.start.stored,
            end: range.end.stored,
            type: TransactionType.tryParse(args['transaction_type']),
            accountId: account?.id,
            categoryId: category?.id,
            searchQuery: _optionalString(args['search_query']),
            limit: limit,
          ),
        );
        final income = Rial.sum(
          rows.where((row) => row.isIncome).map((row) => row.amountRial),
        );
        final expense = Rial.sum(
          rows.where((row) => row.isExpense).map((row) => row.amountRial),
        );
        content['range'] = {
          'start': range.start.toIso(),
          'end': range.end.toIso(),
          'label_fa':
              '${jalali.date(range.start)} تا ${jalali.date(range.end)}',
        };
        content['totals'] = {
          'income_rial': income.value,
          'expense_rial': expense.value,
          'net_rial': (income - expense).value,
          'income_display': formatter.format(income),
          'expense_display': formatter.format(expense),
          'net_display': formatter.format(income - expense),
          'count': rows.length,
        };
        content['items'] = [
          for (final row in rows) _transactionJson(row, formatter, jalali),
        ];
      case 'transfers':
        final rows = (await _transfers.list(limit: 200))
            .where(
              (row) =>
                  !row.transferDate.isBefore(range.start.stored) &&
                  !row.transferDate.isAfter(range.end.stored),
            )
            .take(limit)
            .toList();
        content['items'] = [
          for (final row in rows)
            {
              'id': row.id,
              'date': CalendarDate.fromStored(row.transferDate).toIso(),
              'date_label_fa': jalali.date(
                CalendarDate.fromStored(row.transferDate),
              ),
              'from': row.sourceAccountName,
              'to': row.destinationAccountName,
              'amount_rial': row.amountRial.value,
              'amount_display': formatter.format(row.amountRial),
              'fee_rial': row.feeRial.value,
              'fee_display': formatter.format(row.feeRial),
              'description': row.description,
            },
        ];
      case 'loans':
        final status = args['loan_status'] == null
            ? null
            : LoanStatus.values.firstWhereOrNull(
                (item) => item.name == args['loan_status'],
              );
        final rows = (await _loans.list())
            .where((loan) => status == null || loan.status == status)
            .take(limit)
            .toList();
        content['items'] = [
          for (final loan in rows)
            {
              'id': loan.id,
              'title': loan.title,
              'status': loan.status.name,
              'status_label': loan.status.labelFa,
              'principal_rial': loan.principalAmountRial.value,
              'principal_display': formatter.format(loan.principalAmountRial),
              'installment_count': loan.installmentCount,
              'installment_amount_display': formatter.format(
                loan.installmentAmountRial,
              ),
              'paid_installments': loan.paidInstallments,
              'outstanding_rial': loan.outstandingRial.value,
              'outstanding_display': formatter.format(loan.outstandingRial),
              'account': loan.accountName,
              'next_due': loan.nextDueDate == null
                  ? null
                  : CalendarDate.fromStored(loan.nextDueDate!).toIso(),
            },
        ];
        content['total_outstanding_display'] = formatter.format(
          Rial.sum(
            rows
                .where((loan) => loan.status == LoanStatus.active)
                .map((loan) => loan.outstandingRial),
          ),
        );
      case 'installments':
        final loans = await _loans.list();
        final titles = {for (final loan in loans) loan.id: loan.title};
        final items = <Map<String, Object?>>[];
        for (final loan in loans) {
          for (final installment in await _loans.installmentsOf(loan.id)) {
            if (installment.isPaid) continue;
            items.add({
              'id': installment.id,
              'loan_id': loan.id,
              'loan_title': titles[loan.id],
              'number': installment.number,
              'due_date': CalendarDate.fromStored(installment.dueDate).toIso(),
              'due_date_label_fa': jalali.date(
                CalendarDate.fromStored(installment.dueDate),
              ),
              'amount_rial': installment.amountRial.value,
              'amount_display': formatter.format(installment.amountRial),
              'overdue': installment.isOverdue,
            });
          }
        }
        items.sort((a, b) => '${a['due_date']}'.compareTo('${b['due_date']}'));
        content['items'] = items.take(limit).toList();
      case 'assets':
        final rows = await _assets.list();
        content['items'] = [
          for (final asset in rows) _assetJson(asset, formatter),
        ];
        content['total_value_display'] = formatter.format(
          Rial.sum(rows.map((asset) => asset.estimatedValue).whereType<Rial>()),
        );
        content['valued_count'] = rows.where((asset) => asset.hasRate).length;
        content['count'] = rows.length;
      case 'obligations':
        final direction = args['obligation_direction'];
        final rows = (await _obligations.list())
            .where(
              (item) =>
                  direction == null ||
                  (direction == 'receivable' && item.isReceivable) ||
                  (direction == 'payable' && !item.isReceivable),
            )
            .take(limit)
            .toList();
        content['items'] = [
          for (final item in rows) _obligationJson(item, formatter),
        ];
        content['receivable_display'] = formatter.format(
          Rial.sum(
            rows
                .where((item) => item.isReceivable)
                .map((item) => item.remainingEstimatedRial ?? Rial.zero),
          ),
        );
        content['payable_display'] = formatter.format(
          Rial.sum(
            rows
                .where((item) => !item.isReceivable)
                .map((item) => item.remainingEstimatedRial ?? Rial.zero),
          ),
        );
      case 'categories':
        final rows = await _categories.list();
        content['items'] = [
          for (final item in rows)
            {
              'id': item.id,
              'name': item.name,
              'type': item.type.name,
              'icon': item.icon,
              'color_hex': item.colorHex,
              'is_default': item.isDefault,
            },
        ];
      default:
        throw const ValidationException('نوع رکورد شناخته نشد.');
    }

    content['note'] = 'این داده‌ها مستقیماً از پایگاه داده محلی خوانده شده‌اند. برای ویرایش یا حذف از ابزارهای manage_* و شناسه همین رکوردها استفاده کن.';
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode(content),
      userMessage: 'اطلاعات بررسی شد.',
    );
  }

  // ---------------------------------------------------------------------------
  // Financial overview & roadmap
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _financialOverview(
    ToolCall call,
    CurrencyUnit displayCurrency,
  ) async {
    final args = call.arguments;
    final months = args['months'] is num
        ? _parser.parseInteger(
            args['months'],
            field: 'تعداد ماه',
            min: 1,
            max: 12,
          )
        : 6;
    final includeAssets = args['include_assets'] != false;
    final formatter = MoneyFormatter(unit: displayCurrency);
    final jalali = JalaliText();
    final today = CalendarDate.today();

    final accounts = await _accounts.listWithBalances();
    final balance = Rial.sum(accounts.map((item) => item.balance));
    final assets = await _assets.list();
    final obligations = await _obligations.list();
    final loans = await _loans.list();
    final activeLoans = loans.where((loan) => loan.status == LoanStatus.active);
    final loanOutstanding = Rial.sum(
      activeLoans.map((loan) => loan.outstandingRial),
    );
    var payables = Rial.zero;
    var receivables = Rial.zero;
    final obligationJson = <Map<String, Object?>>[];
    for (final item in obligations) {
      var effective = item;
      if (item.isAsset && item.rateRial == null && !item.isSettled) {
        final lookup = _marketRates;
        if (lookup != null) {
          try {
            final quote = await lookup(item.assetKind!, item.currencyCode);
            effective = Obligation(
              id: item.id,
              counterparty: item.counterparty,
              isReceivable: item.isReceivable,
              amount: item.amount,
              paid: item.paid,
              forgiven: item.forgiven,
              assetKind: item.assetKind,
              currencyCode: item.currencyCode,
              quantity: item.quantity,
              paidQuantityMicros: item.paidQuantityMicros,
              forgivenQuantityMicros: item.forgivenQuantityMicros,
              rateRial: quote.rate,
              rateDate: quote.updatedAt,
              isMarketRate: true,
              dueDate: item.dueDate,
              note: item.note,
            );
          } on Object {
            // Keep unvalued if live quote is unavailable.
          }
        }
      }
      final remRial = effective.remainingEstimatedRial ?? Rial.zero;
      if (effective.isReceivable) {
        receivables = receivables + remRial;
      } else {
        payables = payables + remRial;
      }
      obligationJson.add(_obligationJson(effective, formatter));
    }

    // Value holdings. A missing rate is filled from the live market when the
    // app provides a lookup; failures fall back to "unvalued".
    final assetJson = <Map<String, Object?>>[];
    var assetsTotal = Rial.zero;
    var unvalued = 0;
    for (final asset in includeAssets ? assets : const <AssetHolding>[]) {
      var rate = asset.rateRial;
      var rateAt = asset.rateDate;
      var source = asset.isMarketRate ? 'نرخ بازار (ذخیره‌شده)' : 'نرخ دستی';
      var live = false;
      if (includeAssets && rate == null) {
        final lookup = _marketRates;
        if (lookup != null) {
          try {
            final quote = await lookup(asset.kind, asset.currencyCode);
            rate = quote.rate;
            rateAt = quote.updatedAt;
            source = quote.source;
            live = true;
          } on Object {
            // A failed lookup must not break the whole overview.
          }
        }
      }
      final value = rate == null ? null : asset.quantity.valueAt(rate);
      if (value != null) assetsTotal = assetsTotal + value;
      if (value == null) unvalued++;
      assetJson.add({
        ..._assetJson(asset, formatter),
        'rate_source': source,
        'rate_at': rateAt?.toUtc().toIso8601String(),
        'live_rate': live,
        if (value != null) ...{
          'value_rial': value.value,
          'value_display': formatter.format(value),
        },
      });
    }

    final netWorth =
        balance + assetsTotal + receivables - loanOutstanding - payables;
    final totalAssets = balance + assetsTotal + receivables;

    final monthly = await _analytics.monthly(months: months, today: today);
    final totalIncome = Rial.sum(monthly.map((point) => point.income));
    final totalExpense = Rial.sum(monthly.map((point) => point.expense));
    final monthsWithData = monthly
        .where((point) => point.income.value > 0 || point.expense.value > 0)
        .length;
    final divisor = monthsWithData == 0 ? months : monthsWithData;
    final avgIncome = Rial(totalIncome.value ~/ divisor);
    final avgExpense = Rial(totalExpense.value ~/ divisor);
    final savingsRate = totalIncome.value == 0
        ? 0.0
        : (totalIncome.value - totalExpense.value) / totalIncome.value;
    final emergencyMonths = avgExpense.value == 0
        ? null
        : balance.value / avgExpense.value;
    final debtRatio = totalAssets.value == 0
        ? (loanOutstanding.value + payables.value == 0 ? 0.0 : 1.0)
        : (loanOutstanding.value + payables.value) / totalAssets.value;

    final currentMonthRange = DateRange(today.startOfJalaliMonth, today);
    final monthSummary = await _analytics.summary(currentMonthRange);
    final breakdown = await _analytics.categoryBreakdown(
      currentMonthRange,
      type: TransactionType.expense,
    );
    final topCategories = breakdown.take(5).toList();
    final upcoming = await _loans.upcoming(limit: 5);

    final roadmap = <Map<String, Object?>>[];
    void addPriority(
      String severity,
      String title,
      String detail,
      String actionHint,
    ) {
      roadmap.add({
        'priority': severity,
        'title': title,
        'detail': detail,
        'action_hint': actionHint,
      });
    }

    if (accounts.isEmpty) {
      addPriority(
        'high',
        'اول حساب اصلی‌ات را ثبت کن',
        'بدون حساب، موجودی و جریان نقدی قابل محاسبه نیست.',
        'add_account',
      );
    }
    if (emergencyMonths != null && emergencyMonths < 1) {
      addPriority(
        'high',
        'صندوق اضطراری بساز',
        'ذخیره نقدی فعلی حدود ${_oneDecimal(emergencyMonths)} ماه هزینه را پوشش می‌دهد؛ هدف حداقل ۳ ماه است.',
        'پس‌انداز ماهانه',
      );
    } else if (emergencyMonths != null && emergencyMonths < 3) {
      addPriority(
        'medium',
        'صندوق اضطراری را کامل کن',
        'پوشش فعلی ${_oneDecimal(emergencyMonths)} ماه است؛ تا ۳ تا ۶ ماه هزینه ادامه بده.',
        'پس‌انداز ماهانه',
      );
    }
    if (savingsRate < 0) {
      addPriority(
        'high',
        'هزینه‌ها از درآمد جلو زده',
        'در ${_fa(divisor)} ماه اخیر به‌طور میانگین ${formatter.format(avgExpense - avgIncome)} بیشتر از درآمد خرج شده است.',
        'generate_report',
      );
    } else if (savingsRate < 0.1) {
      addPriority(
        'medium',
        'نرخ پس‌انداز را بالا ببر',
        'نرخ پس‌انداز حدود ${_fa((savingsRate * 100).round())}٪ است؛ هدف رایج ۱۰٪ تا ۲۰٪ درآمد است.',
        'generate_report',
      );
    }
    if (loanOutstanding.value > 0 || payables.value > 0) {
      addPriority(
        'medium',
        'بدهی‌ها را اولویت‌بندی کن',
        'مجموع بدهی ${formatter.format(loanOutstanding + payables)} است؛ اقساط نزدیک و بدهی گران‌تر را اول تسویه کن.',
        'query_records',
      );
    }
    if (unvalued > 0) {
      addPriority(
        'low',
        'نرخ دارایی‌ها را کامل کن',
        '${_fa(unvalued)} دارایی بدون نرخ است و در ارزش خالص لحاظ نشده.',
        'manage_asset',
      );
    }
    if (topCategories.isNotEmpty && topCategories.first.share > 0.35) {
      addPriority(
        'low',
        'بازبینی بزرگ‌ترین دسته هزینه',
        '«${topCategories.first.name}» حدود ${_fa((topCategories.first.share * 100).round())}٪ هزینه این ماه را ساخته است.',
        'generate_report',
      );
    }
    if (roadmap.isEmpty) {
      addPriority(
        'low',
        'مسیر پایدار است؛ یک هدف پس‌انداز تعریف کن',
        'برای رشد، مبلغ مشخصی از مازاد ماهانه را هدف‌گذاری کن و پیشرفت را ماهانه بسنج.',
        'generate_report',
      );
    }

    // Health score: savings, buffer, debt and data completeness.
    final savingsScore = (savingsRate.clamp(0.0, 0.3) / 0.3) * 35;
    final bufferScore = emergencyMonths == null
        ? 15.0
        : (emergencyMonths.clamp(0.0, 6.0) / 6.0) * 25;
    final debtScore = (1 - debtRatio.clamp(0.0, 1.0)) * 25;
    final dataScore = assets.isEmpty
        ? (accounts.isEmpty ? 0.0 : 10.0)
        : 10.0 * (assets.length - unvalued) / assets.length;
    final healthScore = (savingsScore + bufferScore + debtScore + dataScore)
        .round()
        .clamp(0, 100);
    final healthLabel = healthScore >= 80
        ? 'عالی'
        : healthScore >= 60
        ? 'خوب'
        : healthScore >= 40
        ? 'متوسط'
        : 'نیازمند توجه';

    final overview = <String, Object?>{
      'as_of': today.toIso(),
      'as_of_label_fa': jalali.date(today),
      'net_worth_rial': netWorth.value,
      'net_worth_display': formatter.format(netWorth),
      'cash_rial': balance.value,
      'cash_display': formatter.format(balance),
      'assets_rial': assetsTotal.value,
      'assets_display': formatter.format(assetsTotal),
      'receivables_rial': receivables.value,
      'receivables_display': formatter.format(receivables),
      'loans_outstanding_rial': loanOutstanding.value,
      'loans_outstanding_display': formatter.format(loanOutstanding),
      'payables_rial': payables.value,
      'payables_display': formatter.format(payables),
      'cashflow': {
        'months': months,
        'total_income_rial': totalIncome.value,
        'total_expense_rial': totalExpense.value,
        'total_income_display': formatter.format(totalIncome),
        'total_expense_display': formatter.format(totalExpense),
        'avg_income_display': formatter.format(avgIncome),
        'avg_expense_display': formatter.format(avgExpense),
        'savings_rate_percent': (savingsRate * 100).round(),
        'monthly': [
          for (final point in monthly)
            {
              'label': point.label,
              'income_display': formatter.format(point.income),
              'expense_display': formatter.format(point.expense),
              'income_rial': point.income.value,
              'expense_rial': point.expense.value,
            },
        ],
      },
      'current_month': {
        'income_display': formatter.format(monthSummary.income),
        'expense_display': formatter.format(monthSummary.expense),
        'net_display': formatter.format(monthSummary.net),
        'count': monthSummary.transactionCount,
      },
      'emergency_fund_months': emergencyMonths == null
          ? null
          : _oneDecimal(emergencyMonths),
      'debt_ratio_percent': (debtRatio * 100).round(),
      'health': {
        'score': healthScore,
        'label': healthLabel,
        'savings_rate_percent': (savingsRate * 100).round(),
        'emergency_months': emergencyMonths == null
            ? null
            : _oneDecimal(emergencyMonths),
        'debt_ratio_percent': (debtRatio * 100).round(),
      },
      'accounts': [
        for (final item in accounts)
          {
            'id': item.account.id,
            'name': item.account.accountName,
            'bank': item.account.bankName,
            'balance_display': formatter.format(item.balance),
          },
      ],
      'assets': assetJson,
      'obligations': obligationJson,
      'loans': [
        for (final loan in activeLoans)
          {
            'id': loan.id,
            'title': loan.title,
            'outstanding_display': formatter.format(loan.outstandingRial),
            'installment_amount_display': formatter.format(
              loan.installmentAmountRial,
            ),
            'paid_installments': loan.paidInstallments,
            'installment_count': loan.installmentCount,
            'next_due': loan.nextDueDate == null
                ? null
                : CalendarDate.fromStored(loan.nextDueDate!).toIso(),
          },
      ],
      'upcoming_installments': [
        for (final item in upcoming)
          {
            'id': item.id,
            'loan_id': item.loanId,
            'loan_title': item.loanTitle,
            'number': item.number,
            'due_date_label_fa': jalali.date(
              CalendarDate.fromStored(item.dueDate),
            ),
            'amount_display': formatter.format(item.amountRial),
          },
      ],
      'top_expense_categories': [
        for (final item in topCategories)
          {
            'name': item.name,
            'amount_display': formatter.format(item.amount),
            'share_percent': (item.share * 100).round(),
            'color_hex': item.colorHex,
          },
      ],
      'roadmap': roadmap,
    };

    final content = {
      'ok': true,
      'display_currency': displayCurrency.name,
      'overview': overview,
      'note': 'همه اعداد و اولویت‌ها توسط برنامه محاسبه شده‌اند؛ آن‌ها را تغییر نده و دوباره جمع نزن. برای متن پاسخ، مبالغ را از فیلدهای _display نقل کن و برای تاریخ‌ها از label_fa استفاده کن.',
    };

    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode(content),
      report: {'kind': 'financial_overview', ...overview},
      userMessage: 'وضعیت مالی محاسبه شد.',
    );
  }

  // ---------------------------------------------------------------------------
  // Settings
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _updateSettings(ToolCall call) async {
    final args = call.arguments;
    final themeRaw = _optionalString(args['theme_mode']);
    final theme = switch (themeRaw) {
      'system' => ThemeMode.system,
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      null => null,
      _ => throw const ValidationException(
        'حالت ظاهری باید system، light یا dark باشد.',
      ),
    };
    final unitRaw = _optionalString(args['currency_unit']);
    final unit = unitRaw == null
        ? null
        : (CurrencyUnit.tryParse(unitRaw) ??
              (throw const ValidationException(
                'واحد نمایش باید toman یا rial باشد.',
              )));
    final digits = args['persian_digits'] is bool
        ? args['persian_digits'] as bool
        : null;
    final change = SettingsChange(
      themeMode: theme,
      currencyUnit: unit,
      persianDigits: digits,
    );
    if (change.isEmpty) {
      throw const ValidationException('هیچ تنظیمی برای تغییر فرستاده نشد.');
    }
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'status': 'completed',
        'changed': change.summaryFa,
        'message': 'تنظیمات اعمال شد. تغییر را کوتاه به کاربر بگو.',
      }),
      userMessage: 'تنظیمات اعمال شد.',
      settingsChange: change,
    );
  }

  // ---------------------------------------------------------------------------
  // Reports
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _generateReport(
    ToolCall call,
    CurrencyUnit displayCurrency,
  ) async {
    final args = call.arguments;
    final start = _parser
        .parseDate(args['start_date'], field: 'تاریخ شروع')
        .date;
    final end = _parser.parseDate(args['end_date'], field: 'تاریخ پایان').date;
    if (end.isBefore(start)) {
      throw const ValidationException(
        'تاریخ پایان نمی‌تواند قبل از تاریخ شروع باشد.',
      );
    }
    final range = DateRange(start, end);

    Account? account;
    final accountRef = _optionalString(args['account_filter']);
    if (accountRef != null) account = await _resolveAccount(accountRef);
    Category? category;
    final categoryRef = _optionalString(args['category_filter']);
    if (categoryRef != null) {
      category =
          await _categories.resolve(categoryRef, CategoryType.expense) ??
          await _categories.resolve(categoryRef, CategoryType.income);
    }
    final grouping = _optionalString(args['grouping']) ?? 'category';

    final report = await _analytics.buildReport(
      range: range,
      accountId: account?.id,
      categoryId: category?.id,
      grouping: grouping,
    );

    final metadata = _serializeReport(report);
    final money = MoneyFormatter(unit: displayCurrency);
    final rangeText = JalaliText();
    final content = {
      'ok': true,
      'display_currency': displayCurrency.name,
      'report': {
        'date_range': {
          'start': start.toIso(),
          'end': end.toIso(),
          'start_jalali': const JalaliText(persianDigits: false).numeric(start),
          'end_jalali': const JalaliText(persianDigits: false).numeric(end),
          'label_numeric_fa':
              '${rangeText.numeric(start)} تا ${rangeText.numeric(end)}',
          'label_fa': '${rangeText.date(start)} تا ${rangeText.date(end)}',
        },
        'income_rial': report.summary.income.value,
        'expense_rial': report.summary.expense.value,
        'net_rial': report.summary.net.value,
        'income_display': money.format(report.summary.income),
        'expense_display': money.format(report.summary.expense),
        'net_display': money.format(report.summary.net),
        'transaction_count': report.summary.transactionCount,
        'transaction_count_display': PersianDigits.toPersian(
          '${report.summary.transactionCount}',
        ),
        'categories': [
          for (final item in report.categories.take(10))
            {
              'name': item.name,
              'amount_rial': item.amount.value,
              'amount_display': money.format(item.amount),
              'share_percent': (item.share * 100).toStringAsFixed(1),
              'share_display': PersianDigits.toPersian(
                '${(item.share * 100).round()}٪',
              ),
            },
        ],
      },
      'note': 'جمع‌ها توسط برنامه محاسبه شده‌اند؛ آن‌ها را تغییر نده. بازه و مبالغ نمایشی را از label_fa و *_display نقل کن.',
    };

    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode(content),
      report: metadata,
      userMessage: 'گزارش مالی آماده شد.',
    );
  }

  // ---------------------------------------------------------------------------
  // SMS suggestions
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _searchSms(ToolCall call) async {
    final result = await SmsSearch(_smsInbox).query(call.arguments);
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: result['ok'] == true,
      content: jsonEncode(result),
    );
  }

  Future<ToolExecution> _reviewSmsSuggestions(
    ToolCall call,
    CurrencyUnit displayCurrency,
  ) async {
    final args = call.arguments;
    final limit = args['limit'] == null
        ? 10
        : _parser.parseInteger(
            args['limit'],
            field: 'تعداد پیشنهادها',
            min: 1,
            max: 20,
          );
    DateRange? range;
    if (args['date_range'] != null) {
      range = _resolveRange(args['date_range']);
    } else if (args['date'] != null) {
      final single = _parser.parseDate(args['date'], field: 'تاریخ').date;
      range = DateRange(single, single);
    }
    final typeArg = args['transaction_type'];
    final typeFilter = typeArg == null || typeArg == 'all'
        ? null
        : TransactionType.tryParse(typeArg);
    final accountFilter = _optionalString(args['account'])?.toLowerCase();
    final senderFilter = _optionalString(args['sender'])?.toLowerCase();

    final rows = await _sms.open();
    final filtered = <SmsSuggestionRow>[];
    for (final row in rows) {
      final draft = SmsReviewRepository.draftOf(row);
      if (range != null &&
          (draft.date.isBefore(range.start) || draft.date.isAfter(range.end))) {
        continue;
      }
      if (typeFilter != null && draft.type != typeFilter) continue;
      if (accountFilter != null) {
        final matchId = draft.accountId.toLowerCase() == accountFilter;
        final matchName = draft.accountName.toLowerCase().contains(
          accountFilter,
        );
        if (!matchId && !matchName) continue;
      }
      if (senderFilter != null &&
          !row.sender.toLowerCase().contains(senderFilter)) {
        continue;
      }
      filtered.add(row);
    }

    final accounts = await _accounts.list();
    final categories = await _categories.list();
    final accountIds = {for (final account in accounts) account.id};
    final categoryIds = {for (final category in categories) category.id};
    final formatter = MoneyFormatter(unit: displayCurrency);
    final jalali = JalaliText(persianDigits: false);
    final shown = filtered.take(limit).toList();
    final evidence = await smsEvidence(shown, _smsInbox);

    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'total_open': rows.length,
        'count': filtered.length,
        'shown': shown.length,
        if (range != null)
          'date_range': {
            'start': range.start.toIso(),
            'end': range.end.toIso(),
            'label_fa': range.start == range.end
                ? jalali.date(range.start)
                : '${jalali.date(range.start)} تا ${jalali.date(range.end)}',
          },
        'display_currency': displayCurrency.name,
        'suggestions': [
          for (final row in shown)
            {
              'template': row.template,
              if (evidence.containsKey(row.id))
                'related_messages': evidence[row.id],
              ..._smsSuggestionJson(
                row,
                formatter: formatter,
                accountIds: accountIds,
                categoryIds: categoryIds,
              ),
            },
        ],
        'note': filtered.isEmpty
            ? (rows.isEmpty
                  ? 'هیچ پیشنهاد پیامکی در انتظار بازبینی روی دستگاه نیست.'
                  : 'هیچ پیشنهاد پیامکی مطابق فیلترهای خواسته‌شده پیدا نشد.')
            : 'این فهرست مستقیماً از پیشنهادهای پیامکی دستگاه خوانده شده است و فقط همین موارد فیلترشده در گفتگو به‌صورت کارت نمایش داده می‌شوند. برای تأیید یا رد، فقط وقتی کاربر صریحاً خواست از ابزارهای confirm_sms_suggestion یا dismiss_sms_suggestion با همین suggestion_id استفاده کن. برای تغییر جزئیات از edit_sms_suggestion استفاده کن و هرگز شناسه نساز.',
      }),
      smsSuggestionIds: [for (final row in shown) row.id],
      userMessage: filtered.isEmpty
          ? 'پیشنهاد پیامکی مطابق درخواست پیدا نشد.'
          : 'پیشنهادهای پیامکی بررسی شد.',
    );
  }

  Map<String, Object?> _smsSuggestionJson(
    SmsSuggestionRow row, {
    required MoneyFormatter formatter,
    required Set<String> accountIds,
    required Set<String> categoryIds,
  }) {
    final draft = SmsReviewRepository.draftOf(row);
    return {
      'suggestion_id': row.id,
      'sender': row.sender,
      'received_at': row.receivedAt.toUtc().toIso8601String(),
      'type': draft.type.name,
      'amount_rial': draft.amountRial.value,
      'amount_display': draft.amountRial.isZero
          ? null
          : formatter.format(draft.amountRial),
      'account': draft.accountName.isEmpty ? null : draft.accountName,
      'account_id': draft.accountId.isEmpty ? null : draft.accountId,
      'category': draft.categoryName,
      'description': draft.description,
      'date': draft.date.toIso(),
      'date_jalali': JalaliText(persianDigits: false).date(draft.date),
      'status': row.status,
      'edited': row.editedAt != null,
      'ready_to_confirm': SmsReviewRepository.isReady(
        row,
        accountIds: accountIds,
        categoryIds: categoryIds,
      ),
    };
  }

  /// Resolves an open SMS suggestion by its exact id.
  ///
  /// Editing a draft is allowed before the cards are persisted (for example in
  /// the same turn as a review); only confirm/dismiss require prior display.
  Future<SmsSuggestionRow> _smsTarget(ToolCall call) async {
    final id = _parser.requireString(
      call.arguments['suggestion_id'],
      field: 'شناسه پیشنهاد پیامکی',
    );
    final row = await _sms.find(id);
    if (row == null) {
      throw const NotFoundException('پیشنهاد پیامکی با این شناسه پیدا نشد.');
    }
    if (!SmsReviewRepository.openStatuses.contains(row.status)) {
      throw const ValidationException(
        'این پیشنهاد دیگر در انتظار بازبینی نیست.',
      );
    }
    return row;
  }

  /// Resolves an SMS suggestion that the user has already seen in chat.
  Future<SmsSuggestionRow> _presentedSmsTarget(
    ToolCall call,
    String sessionId,
  ) async {
    final row = await _smsTarget(call);
    if (!await _chat.hasPresentedSmsSuggestion(
      sessionId: sessionId,
      suggestionId: row.id,
    )) {
      throw const ValidationException(
        'این پیشنهاد هنوز در گفتگو نمایش داده نشده است. اول با review_sms_suggestions فهرست را نشان بده و بعد از دیدن و تأیید صریح کاربر اقدام کن.',
      );
    }
    return row;
  }

  Future<ToolExecution> _confirmSmsSuggestion(
    ToolCall call,
    String sessionId,
    CurrencyUnit displayCurrency,
  ) async {
    final row = await _presentedSmsTarget(call, sessionId);
    final draft = SmsReviewRepository.draftOf(row);
    if (row.status != 'pending' ||
        draft.accountId.isEmpty ||
        draft.amountRial.isZero) {
      throw const ValidationException(
        'این پیشنهاد هنوز مبلغ یا حساب معتبر ندارد؛ اول با edit_sms_suggestion اصلاحش کن.',
      );
    }
    await _sms.confirm(row.id);
    final formatter = MoneyFormatter(unit: displayCurrency);
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'status': 'confirmed',
        'suggestion_id': row.id,
        'summary': _smsSummary(draft, formatter),
        'message': 'این پیشنهاد به‌عنوان تراکنش ثبت شد و پول واقعی جابه‌جا نشده است؛ فقط رکورد مالی ساخته شد. حالا کوتاه به کاربر خبر بده.',
      }),
      userMessage: 'پیشنهاد پیامکی ثبت شد.',
    );
  }

  Future<ToolExecution> _editSmsSuggestion(
    ToolCall call,
    String sessionId,
    CurrencyUnit displayCurrency,
  ) async {
    final row = await _smsTarget(call);
    final current = SmsReviewRepository.draftOf(row);
    final args = call.arguments;

    var type = current.type;
    if (args['type'] != null) {
      type =
          TransactionType.tryParse(args['type']) ??
          (throw const ValidationException(
            'نوع تراکنش باید درآمد یا هزینه باشد.',
          ));
    }
    var amount = current.amountRial;
    if (args['amount'] != null) {
      amount = _parser.parseMoney(
        args['amount'],
        args['amount_unit'],
        fallbackUnit: displayCurrency,
      );
    }
    var date = current.date;
    if (args['date'] != null) {
      date = _parser.parseDate(args['date'], field: 'تاریخ تراکنش').date;
    }
    var accountId = current.accountId;
    var accountName = current.accountName;
    if (args['account'] != null) {
      final account = await _resolveAccount(
        _parser.requireString(args['account'], field: 'حساب'),
      );
      accountId = account.id;
      accountName = account.accountName;
    }

    final categoryType = type == TransactionType.income
        ? CategoryType.income
        : CategoryType.expense;
    Category? category;
    if (args['category'] != null) {
      final name = _parser.requireString(args['category'], field: 'دسته‌بندی');
      category = await _categories.resolve(name, categoryType);
      if (category == null) {
        throw ValidationException(
          'دسته‌بندی «$name» برای این نوع تراکنش پیدا نشد.',
        );
      }
    } else if (current.categoryId != null) {
      final existing = await _categories.findById(current.categoryId!);
      if (existing != null && existing.type == categoryType) {
        category = existing;
      }
    }

    var description = current.description;
    if (args.containsKey('description')) {
      description = _optionalString(args['description']);
    }

    final draft = TransactionDraft(
      type: type,
      amountRial: amount,
      accountId: accountId,
      accountName: accountName,
      categoryId: category?.id,
      categoryName: category?.name,
      date: date,
      description: description,
    );
    await _sms.updateDraft(row.id, draft);
    final formatter = MoneyFormatter(unit: displayCurrency);
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'status': 'updated',
        'suggestion_id': row.id,
        'summary': _smsSummary(draft, formatter),
        'amount_display': amount.isZero ? null : formatter.format(amount),
        'ready_to_confirm': accountId.isNotEmpty && !amount.isZero,
        'message': 'پیش‌نویس پیامکی به‌روزرسانی شد و هنوز چیزی ثبت نشده است. تغییرات را کوتاه به کاربر بگو و برای ثبت نهایی منتظر تأیید صریح بمان.',
      }),
      userMessage: 'پیش‌نویس پیامکی ویرایش شد.',
    );
  }

  Future<ToolExecution> _dismissSmsSuggestion(
    ToolCall call,
    String sessionId,
  ) async {
    final row = await _presentedSmsTarget(call, sessionId);
    final ignorePattern = call.arguments['ignore_pattern'] == true;
    await _sms.dismiss(row.id, ignorePattern: ignorePattern);
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'status': 'dismissed',
        'suggestion_id': row.id,
        'message': ignorePattern
            ? 'این پیشنهاد و قالب‌های مشابه همان سرشماره رد شدند.'
            : 'این پیشنهاد رد شد.',
      }),
      userMessage: 'پیشنهاد پیامکی رد شد.',
    );
  }

  String _smsSummary(TransactionDraft draft, MoneyFormatter formatter) =>
      '${draft.type.labelFa} ${formatter.format(draft.amountRial)} در '
      '${draft.accountName.isEmpty ? 'حساب نامشخص' : draft.accountName}';

  // ---------------------------------------------------------------------------
  // Shared helpers
  // ---------------------------------------------------------------------------

  Map<String, Object?> _transactionJson(
    TransactionRecord row,
    MoneyFormatter formatter,
    JalaliText jalali,
  ) => {
    'id': row.id,
    'date': CalendarDate.fromStored(row.transactionDate).toIso(),
    'date_label_fa': jalali.date(CalendarDate.fromStored(row.transactionDate)),
    'type': row.type.name,
    'amount_rial': row.amountRial.value,
    'amount_display': formatter.format(row.amountRial),
    'category': row.categoryName ?? 'بدون دسته‌بندی',
    'account': row.accountName,
    'description': row.description,
  };

  Map<String, Object?> _assetJson(
    AssetHolding asset,
    MoneyFormatter formatter,
  ) {
    final value = asset.estimatedValue;
    return {
      'id': asset.id,
      'name': asset.name,
      'kind': asset.kind.name,
      'currency_code': asset.currencyCode,
      'quantity': asset.quantity.decimal,
      'quantity_micros': asset.quantity.micros,
      'rate_rial': asset.rateRial?.value,
      'rate_display': asset.rateRial == null
          ? null
          : formatter.format(asset.rateRial!),
      'rate_date': asset.rateDate?.toUtc().toIso8601String(),
      'is_market_rate': asset.isMarketRate,
      'value_rial': value?.value,
      'value_display': value == null ? null : formatter.format(value),
    };
  }

  Map<String, Object?> _obligationJson(
    Obligation item,
    MoneyFormatter formatter,
  ) {
    final estRem = item.remainingEstimatedRial;
    return {
      'id': item.id,
      'counterparty': item.counterparty,
      'is_receivable': item.isReceivable,
      'direction': item.isReceivable ? 'receivable' : 'payable',
      if (item.isCash) ...{
        'amount_rial': item.amount.value,
        'amount_display': formatter.format(item.amount),
        'paid_rial': item.paid.value,
        'paid_display': formatter.format(item.paid),
        'forgiven_rial': item.forgiven.value,
        'forgiven_display': formatter.format(item.forgiven),
        'remaining_rial': item.remaining.value,
        'remaining_display': formatter.format(item.remaining),
      } else ...{
        'asset_kind': item.assetKind!.name,
        'currency_code': item.currencyCode,
        'unit_label': item.unitLabel,
        'quantity': item.quantity?.decimal,
        'quantity_micros': item.quantity?.micros,
        'paid_quantity': item.paidQuantity?.decimal ?? '0',
        'forgiven_quantity': item.forgivenQuantity?.decimal ?? '0',
        'remaining_quantity': item.remainingQuantity?.decimal ?? '0',
        'rate_rial': item.rateRial?.value,
        'rate_display': item.rateRial == null
            ? null
            : formatter.format(item.rateRial!),
        'estimated_remaining_rial': estRem?.value,
        'estimated_remaining_display': estRem == null
            ? null
            : formatter.format(estRem),
      },
      'due_date': item.dueDate?.toIso(),
      'due_date_label_fa': item.dueDate == null
          ? null
          : JalaliText(persianDigits: false).date(item.dueDate!),
      'note': item.note,
    };
  }

  Map<String, Object?> _serializeReport(ReportData report) => {
    'range': {
      'start': report.range.start.toIso(),
      'end': report.range.end.toIso(),
    },
    'summary': {
      'incomeRial': report.summary.income.value,
      'expenseRial': report.summary.expense.value,
      'netRial': report.summary.net.value,
      'count': report.summary.transactionCount,
    },
    'categories': [
      for (final item in report.categories)
        {
          'name': item.name,
          'amountRial': item.amount.value,
          'share': item.share,
          'colorHex': item.colorHex,
          'icon': item.icon,
        },
    ],
    'transactions': [
      for (final row in report.transactions.take(100))
        {
          'date': CalendarDate.fromStored(row.transactionDate).toIso(),
          'type': row.type.name,
          'amountRial': row.amountRial.value,
          'category': row.categoryName,
          'account': row.accountName,
          'description': row.description,
        },
    ],
    'grouping': report.grouping,
    'type': report.transactionType?.name ?? 'expense',
  };

  DateRange _resolveRange(Object? raw) {
    if (raw is Map) {
      final map = raw.map((key, value) => MapEntry('$key', value));
      final start = map['start'];
      final end = map['end'];
      if (start != null && end != null) {
        final from = _parser.parseDate(start, field: 'شروع بازه').date;
        final to = _parser.parseDate(end, field: 'پایان بازه').date;
        return from.isAfter(to) ? DateRange(to, from) : DateRange(from, to);
      }
    }
    if (raw is String && raw.trim().isNotEmpty) {
      final range = PersianDateParser().parseRange(raw);
      if (range != null && range.start.date != null && range.end.date != null) {
        return DateRange(range.start.date!, range.end.date!);
      }
      final single = _parser.parseDate(raw, field: 'بازه');
      return DateRange(single.date, single.date);
    }
    final today = CalendarDate.today();
    return DateRange(today.startOfJalaliMonth, today);
  }

  ToolExecution _propose(
    ToolCall call,
    String sessionId,
    DaramTool tool,
    _DraftSpec spec,
  ) {
    final actionId = _uuid.v4();
    final operationId = _uuid.v4();
    final payload = spec.notes.isEmpty
        ? spec.payload
        : {...spec.payload, 'notes': spec.notes};
    final action = PendingAction(
      id: actionId,
      sessionId: sessionId,
      actionType: tool.toolName,
      payload: payload,
      status: PendingActionStatus.pending,
      operationId: operationId,
      createdAt: DateTime.now().toUtc(),
    );
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'status': 'pending_user_confirmation',
        'action_id': actionId,
        'summary': spec.summary,
        'message': 'پیش‌نویس ساخته شد و در انتظار تأیید صریح کاربر است. هنوز هیچ چیزی ذخیره نشده است.',
      }),
      pendingAction: action,
      userMessage: spec.userMessage,
    );
  }

  ToolExecution _error(ToolCall call, String message) => ToolExecution(
    toolCallId: call.id,
    toolName: call.name,
    ok: false,
    content: jsonEncode({
      'ok': false,
      'error': message,
      'instruction': 'عملیات انجام نشد. اگر اطلاعات ضروری کم است، یک سؤال کوتاه از کاربر بپرس. مقادیر را حدس نزن.',
    }),
  );

  Future<Account> _resolveAccount(String reference) async {
    final direct = await _accounts.resolve(reference);
    if (direct != null) return direct;

    final normalized = _normalize(reference);
    final accounts = await _accounts.list();
    final generic = <String>{
      'حسابم',
      'کارتم',
      'حساب',
      'کارت',
      'حساباصلی',
    }.any((word) => normalized.contains(word));
    if (generic && accounts.length == 1) return accounts.first;

    final matches = accounts.where((account) {
      final name = _normalize(account.accountName);
      final bank = _normalize(account.bankName);
      return name.contains(normalized) ||
          normalized.contains(name) ||
          bank.contains(normalized) ||
          normalized.contains(bank);
    }).toList();
    if (matches.length == 1) return matches.first;
    if (matches.length > 1) {
      throw ValidationException(
        'چند حساب با «$reference» پیدا شد (${matches.map((account) => account.accountName).join('، ')}). کدام حساب؟',
      );
    }

    final available = accounts.isEmpty
        ? 'هنوز حسابی ثبت نشده است.'
        : 'حساب‌های موجود: ${accounts.map((account) => account.accountName).join('، ')}.';
    throw ValidationException('حسابی با «$reference» پیدا نشد. $available');
  }

  Future<Loan> _resolveLoan(String reference) async {
    final loans = await _loans.list();
    for (final loan in loans) {
      if (loan.id == reference) return loan;
    }
    final normalized = _normalize(reference);
    final matches = loans
        .where(
          (loan) =>
              _normalize(loan.title).contains(normalized) ||
              normalized.contains(_normalize(loan.title)),
        )
        .toList();
    if (matches.length == 1) return matches.first;
    if (matches.isEmpty) {
      throw ValidationException(
        loans.isEmpty
            ? 'هنوز وامی ثبت نشده است.'
            : 'وامی با «$reference» پیدا نشد. وام‌های موجود: ${loans.map((loan) => loan.title).join('، ')}.',
      );
    }
    throw ValidationException(
      'چند وام با این عنوان پیدا شد: ${matches.map((loan) => loan.title).join('، ')}. کدام یکی؟',
    );
  }

  /// Resolves the transaction targeted by a `manage_transaction` call.
  Future<TransactionRecord> _resolveTransaction(
    Map<String, Object?> args,
  ) async {
    final id = _optionalString(args['transaction_id']);
    if (id != null) {
      final row = await _transactions.findById(id);
      if (row == null) {
        throw const NotFoundException('تراکنشی با این شناسه پیدا نشد.');
      }
      return row;
    }
    final description = _optionalString(args['match_description']);
    final dateRaw = _optionalString(args['match_date']);
    if (description == null && dateRaw == null) {
      throw const ValidationException(
        'برای پیدا کردن تراکنش، شناسه یا توضیح/تاریخ آن را بده.',
      );
    }
    final CalendarDate? date = dateRaw == null
        ? null
        : _parser.parseDate(dateRaw, field: 'تاریخ تراکنش').date;
    final rows = await _transactions.list(
      TransactionFilter(
        start: date?.stored,
        end: date?.stored,
        searchQuery: description,
        limit: 10,
      ),
    );
    if (rows.length == 1) return rows.first;
    if (rows.isEmpty) {
      throw const ValidationException(
        'تراکنشی با این مشخصات پیدا نشد. با query_records فهرست تراکنش‌ها را ببین.',
      );
    }
    throw ValidationException(
      'چند تراکنش با این مشخصات پیدا شد: '
      '${rows.take(5).map((row) => '${row.description ?? row.type.labelFa} (${row.amountRial.value} ریال، ${CalendarDate.fromStored(row.transactionDate).toIso()})').join('، ')}. کدام یکی؟',
    );
  }

  /// Resolves the transfer targeted by a `manage_transfer` call.
  Future<TransferRecord> _resolveTransfer(
    Map<String, Object?> args,
    CurrencyUnit defaultCurrency,
  ) async {
    final id = _optionalString(args['transfer_id']);
    if (id != null) {
      final row = await _transfers.findById(id);
      if (row == null) {
        throw const NotFoundException('انتقالی با این شناسه پیدا نشد.');
      }
      return row;
    }
    final amountRaw = args['match_amount'];
    final dateRaw = _optionalString(args['match_date']);
    if (amountRaw == null && dateRaw == null) {
      throw const ValidationException(
        'برای پیدا کردن انتقال، شناسه یا مبلغ/تاریخ آن را بده.',
      );
    }
    final amount = amountRaw == null
        ? null
        : _parser.parseMoney(
            amountRaw,
            args['match_amount_unit'],
            fallbackUnit: defaultCurrency,
            field: 'مبلغ انتقال',
          );
    final date = dateRaw == null
        ? null
        : _parser.parseDate(dateRaw, field: 'تاریخ انتقال').date;
    final rows = (await _transfers.list(limit: 200)).where((row) {
      if (amount != null && row.amountRial != amount) return false;
      if (date != null && CalendarDate.fromStored(row.transferDate) != date) {
        return false;
      }
      return true;
    }).toList();
    if (rows.length == 1) return rows.first;
    if (rows.isEmpty) {
      throw const ValidationException(
        'انتقالی با این مشخصات پیدا نشد. با query_records فهرست انتقال‌ها را ببین.',
      );
    }
    throw ValidationException(
      'چند انتقال با این مشخصات پیدا شد (${rows.length} مورد). شناسه دقیق را از query_records بردار.',
    );
  }

  AccountType _accountType(Object? value) {
    final raw = value is String ? value.trim() : '';
    return switch (raw) {
      'bank' || 'بانکی' || 'حساب بانکی' => AccountType.bank,
      'cash' || 'نقدی' => AccountType.cash,
      'digitalWallet' ||
      'کیف پول' ||
      'کیف پول دیجیتال' => AccountType.digitalWallet,
      'savings' || 'پس‌انداز' => AccountType.savings,
      _ => AccountType.other,
    };
  }

  String? _optionalString(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  ({String summary, String userMessage}) _obligationPaymentCopy({
    required String counterparty,
    required bool isReceivable,
    required String? paymentText,
    required String? forgivenessText,
    String? unitLabel,
  }) {
    final direction = isReceivable ? 'طلب' : 'بدهی';
    final unit = unitLabel == null ? '' : ' $unitLabel';
    final String summary;
    if (paymentText != null && forgivenessText != null) {
      summary =
          'ثبت پرداخت $paymentText و بخشودگی $forgivenessText$unit '
          'برای $direction $counterparty';
    } else if (forgivenessText != null) {
      summary =
          'ثبت بخشودگی $forgivenessText$unit برای $direction $counterparty';
    } else {
      summary = 'ثبت پرداخت $paymentText$unit برای $direction $counterparty';
    }
    final userMessage = paymentText != null && forgivenessText != null
        ? 'پیش‌نویس ثبت پرداخت و بخشودگی آماده تأیید است.'
        : forgivenessText != null
        ? 'پیش‌نویس ثبت بخشودگی آماده تأیید است.'
        : 'پیش‌نویس ثبت پرداخت آماده تأیید است.';
    return (summary: summary, userMessage: userMessage);
  }

  /// Parses an optional asset quantity argument; null, empty and zero values
  /// mean "not provided".
  AssetQuantity? _parseOptionalAssetQuantity(
    Object? raw, {
    required String field,
  }) {
    if (raw == null) return null;
    final text = '$raw'.trim();
    if (text.isEmpty) return null;
    final quantity = AssetQuantity.tryParse(text);
    if (quantity != null) return quantity;
    final numeric = num.tryParse(text);
    if (numeric != null && numeric == 0) return null;
    throw ValidationException(
      '$field باید عدد مثبت با حداکثر شش رقم اعشار باشد.',
    );
  }

  String _normalize(String value) => value
      .replaceAll('بانک', '')
      .replaceAll('حساب', '')
      .replaceAll('‌', '')
      .replaceAll('ي', 'ی')
      .replaceAll('ك', 'ک')
      .replaceAll(' ', '')
      .trim();

  String _fa(int value) => PersianDigits.toPersian('$value');

  String _oneDecimal(double value) {
    final text = value.toStringAsFixed(1);
    return PersianDigits.toPersian(text);
  }

  // ---------------------------------------------------------------------------
  // Live market rates & conversion
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _getMarketRates(
    ToolCall call,
    CurrencyUnit displayCurrency,
  ) async {
    final snapshotLookup = _marketSnapshot;
    if (snapshotLookup == null && _marketRates == null) {
      throw const ValidationException(
        'دریافت نرخ زنده بازار در این محیط در دسترس نیست.',
      );
    }

    final args = call.arguments;
    final forceRefresh = args['force_refresh'] == true;
    final category = _optionalString(args['category']) ?? 'all';
    final rawSymbols = args['symbols'];
    final requestedSymbols = <String>[
      if (rawSymbols is List)
        for (final item in rawSymbols)
          if (item is String && item.trim().isNotEmpty) item.trim(),
    ];

    final formatter = MoneyFormatter(unit: displayCurrency);
    final jalali = JalaliText(persianDigits: false);

    final quotesBySymbol = <String, MarketQuoteItem>{};
    DateTime fetchedAt = DateTime.now().toUtc();

    if (snapshotLookup != null) {
      final snapshot = await snapshotLookup(forceRefresh: forceRefresh);
      fetchedAt = snapshot.fetchedAt;
      for (final quote in snapshot.quotes) {
        quotesBySymbol[quote.symbol.toUpperCase()] = quote;
      }
    } else if (_marketRates != null) {
      final targets = <(AssetKind, String?, String)>[
        if (requestedSymbols.isEmpty) ...[
          (AssetKind.currency, 'USD', 'USD'),
          (AssetKind.currency, 'EUR', 'EUR'),
          (AssetKind.gold, null, 'GOL18'),
          (AssetKind.silver, null, 'XAG'),
          (AssetKind.crypto, 'BTC', 'BTC'),
          (AssetKind.crypto, 'USDT', 'USDT'),
        ] else
          for (final raw in requestedSymbols) ?_assetTargetForMarketAlias(raw),
      ];
      for (final (kind, code, canonical) in targets) {
        try {
          final quote = await _marketRates(kind, code);
          quotesBySymbol[canonical] = (
            kind: switch (kind) {
              AssetKind.gold => 'goldGram',
              AssetKind.silver => 'silver',
              AssetKind.currency => 'fiat',
              AssetKind.crypto => 'crypto',
            },
            symbol: canonical,
            priceRial: quote.rate,
            buyRial: null,
            sellRial: kind == AssetKind.crypto ? null : quote.rate,
            updatedAt: quote.updatedAt,
            source: quote.source,
          );
          fetchedAt = quote.updatedAt;
        } on Object {
          // Ignore unavailable symbol in fallback mode.
        }
      }
    }

    final resolvedQuotes = <Map<String, Object?>>[];
    final missingSymbols = <String>[];

    if (requestedSymbols.isNotEmpty) {
      final seen = <String>{};
      for (final raw in requestedSymbols) {
        final canonical = _resolveMarketSymbol(raw);
        final quote = canonical == null ? null : quotesBySymbol[canonical];
        if (quote == null) {
          missingSymbols.add(raw);
          continue;
        }
        if (seen.add(quote.symbol)) {
          resolvedQuotes.add(_marketQuoteJson(quote, formatter, jalali));
        }
      }
    } else {
      const popular = <String>{
        'USD',
        'EUR',
        'GBP',
        'AED',
        'TRY',
        'GOL18',
        'MITHQAL',
        'EMAMI',
        'AZADI',
        'AZADI_HALF',
        'AZADI_QUARTER',
        'XAG',
        'BTC',
        'ETH',
        'USDT',
        'TON',
        'SOL',
      };
      for (final quote in quotesBySymbol.values) {
        if (!_matchesMarketCategory(quote.kind, category)) continue;
        if (category == 'all' && !popular.contains(quote.symbol)) continue;
        resolvedQuotes.add(_marketQuoteJson(quote, formatter, jalali));
      }
    }

    Map<String, Object?>? conversion;
    final rawConvert = args['convert'];
    if (rawConvert is Map) {
      final conv = rawConvert.map((key, value) => MapEntry('$key', value));
      final amount = (conv['amount'] as num?)?.toDouble();
      if (amount == null || amount < 0 || amount.isNaN || amount.isInfinite) {
        throw const ValidationException('مقدار تبدیل معتبر نیست.');
      }
      final fromRaw = _parser.requireString(conv['from'], field: 'واحد مبدأ');
      final toRaw =
          _optionalString(conv['to']) ??
          (displayCurrency == CurrencyUnit.toman ? 'TOMAN' : 'RIAL');

      final fromUnit = _resolveRateInRial(
        fromRaw,
        quotesBySymbol,
        fallbackLookup: _marketRates,
      );
      final toUnit = _resolveRateInRial(
        toRaw,
        quotesBySymbol,
        fallbackLookup: _marketRates,
      );
      final fromResolved = await fromUnit;
      final toResolved = await toUnit;

      final valueInRial = amount * fromResolved.rialPerUnit;
      final converted = valueInRial / toResolved.rialPerUnit;
      final valueRialRounded = Rial(valueInRial.round());

      final formattedOutput =
          toResolved.symbol == 'TOMAN' || toResolved.symbol == 'RIAL'
          ? MoneyFormatter(
              unit: toResolved.symbol == 'TOMAN'
                  ? CurrencyUnit.toman
                  : CurrencyUnit.rial,
            ).format(valueRialRounded)
          : '${_formatConvertedNumber(converted)} ${toResolved.labelFa}';

      conversion = {
        'input_amount': amount,
        'from_symbol': fromResolved.symbol,
        'from_label_fa': fromResolved.labelFa,
        'from_rate_display': formatter.format(
          Rial(fromResolved.rialPerUnit.round()),
        ),
        'to_symbol': toResolved.symbol,
        'to_label_fa': toResolved.labelFa,
        'to_rate_display': formatter.format(
          Rial(toResolved.rialPerUnit.round()),
        ),
        'value_rial': valueRialRounded.value,
        'value_display': formatter.format(valueRialRounded),
        'converted_amount': double.parse(converted.toStringAsFixed(6)),
        'converted_display': formattedOutput,
      };
    }

    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'display_currency': displayCurrency.name,
        'fetched_at': fetchedAt.toUtc().toIso8601String(),
        'fetched_at_label_fa': jalali.date(
          CalendarDate.fromDateTime(fetchedAt.toLocal()),
        ),
        'quotes': resolvedQuotes,
        if (missingSymbols.isNotEmpty) 'missing_symbols': missingSymbols,
        'conversion': ?conversion,
        'note': 'نرخ‌ها مستقیماً از منابع زنده بازار دریافت شده و تبدیل توسط برنامه محاسبه شده است. دقیقاً همین اعداد و نرخ‌ها را نقل کن.',
      }),
      userMessage: 'نرخ‌های بازار دریافت شد.',
    );
  }

  Map<String, Object?> _marketQuoteJson(
    MarketQuoteItem quote,
    MoneyFormatter formatter,
    JalaliText jalali,
  ) {
    final primary = quote.kind == 'crypto'
        ? quote.priceRial
        : quote.sellRial ?? quote.priceRial;
    return {
      'symbol': quote.symbol,
      'label_fa': _marketSymbolLabelFa(quote.symbol),
      'kind': quote.kind,
      'price_rial': primary.value,
      'price_display': formatter.format(primary),
      if (quote.buyRial != null) ...{
        'buy_rial': quote.buyRial!.value,
        'buy_display': formatter.format(quote.buyRial!),
      },
      if (quote.sellRial != null) ...{
        'sell_rial': quote.sellRial!.value,
        'sell_display': formatter.format(quote.sellRial!),
      },
      'source': quote.source,
      'updated_at': quote.updatedAt.toUtc().toIso8601String(),
      'updated_at_label_fa': jalali.date(
        CalendarDate.fromDateTime(quote.updatedAt.toLocal()),
      ),
    };
  }

  Future<({String symbol, String labelFa, double rialPerUnit})>
  _resolveRateInRial(
    String raw,
    Map<String, MarketQuoteItem> quotesBySymbol, {
    AssetRateLookup? fallbackLookup,
  }) async {
    final normalized = _resolveMarketSymbol(raw);
    if (normalized == 'TOMAN') {
      return (symbol: 'TOMAN', labelFa: 'تومان', rialPerUnit: 10.0);
    }
    if (normalized == 'RIAL') {
      return (symbol: 'RIAL', labelFa: 'ریال', rialPerUnit: 1.0);
    }
    if (normalized != null) {
      final quote = quotesBySymbol[normalized];
      if (quote != null) {
        final rate = quote.kind == 'crypto'
            ? quote.priceRial
            : quote.sellRial ?? quote.priceRial;
        if (rate.value > 0) {
          return (
            symbol: normalized,
            labelFa: _marketSymbolLabelFa(normalized),
            rialPerUnit: rate.value.toDouble(),
          );
        }
      }
      if (fallbackLookup != null) {
        final target = _assetTargetForMarketAlias(normalized);
        if (target != null) {
          final quote = await fallbackLookup(target.$1, target.$2);
          return (
            symbol: normalized,
            labelFa: _marketSymbolLabelFa(normalized),
            rialPerUnit: quote.rate.value.toDouble(),
          );
        }
      }
    }
    throw ValidationException('نرخ زنده برای «$raw» در بازار در دسترس نیست.');
  }

  bool _matchesMarketCategory(String kind, String category) =>
      switch (category) {
        'fiat' => kind == 'fiat',
        'crypto' => kind == 'crypto',
        'gold' => kind == 'goldGram' || kind == 'goldCoin',
        'silver' => kind == 'silver',
        _ => true,
      };

  (AssetKind, String?, String)? _assetTargetForMarketAlias(String raw) {
    final canonical = _resolveMarketSymbol(raw);
    if (canonical == null) return null;
    if (canonical == 'GOL18') return (AssetKind.gold, null, 'GOL18');
    if (canonical == 'XAG') return (AssetKind.silver, null, 'XAG');
    if (cryptoBySymbol(canonical) != null) {
      return (AssetKind.crypto, canonical, canonical);
    }
    if (currencyByCode(canonical) != null) {
      return (AssetKind.currency, canonical, canonical);
    }
    return null;
  }

  String? _resolveMarketSymbol(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final upper = trimmed.toUpperCase();
    final norm = normalizeSearchText(trimmed);

    if (upper == 'TOMAN' ||
        upper == 'IRT' ||
        norm == 'تومان' ||
        norm == 'تومن') {
      return 'TOMAN';
    }
    if (upper == 'RIAL' || upper == 'IRR' || norm == 'ریال') {
      return 'RIAL';
    }

    switch (upper) {
      case 'GOLD' || 'GOL18' || 'GOLD18':
        return 'GOL18';
      case 'MITHQAL':
        return 'MITHQAL';
      case 'EMAMI' || 'SEKE':
        return 'EMAMI';
      case 'AZADI':
        return 'AZADI';
      case 'AZADI_HALF' || 'HALF':
        return 'AZADI_HALF';
      case 'AZADI_QUARTER' || 'QUARTER':
        return 'AZADI_QUARTER';
      case 'GERAMI':
        return 'GERAMI';
      case 'SILVER' || 'XAG':
        return 'XAG';
    }

    if (norm == 'طلا' ||
        norm == 'طلای۱۸' ||
        norm == 'طلای۱۸عیار' ||
        norm == 'گرمطلا' ||
        norm == 'گرمطلای۱۸' ||
        norm == 'طلا۱۸' ||
        norm == 'طلا۱۸عیار') {
      return 'GOL18';
    }
    if (norm == 'مثقال' || norm == 'مثقالطلا') return 'MITHQAL';
    if (norm == 'سکه' || norm == 'سکهامامی' || norm == 'امامی') {
      return 'EMAMI';
    }
    if (norm == 'بهارازادی' || norm == 'سکهبهارازادی') return 'AZADI';
    if (norm == 'نیمسکه' || norm == 'نیم') return 'AZADI_HALF';
    if (norm == 'ربعسکه' || norm == 'ربع') return 'AZADI_QUARTER';
    if (norm == 'سکهگرمی' || norm == 'گرمی') return 'GERAMI';
    if (norm == 'نقره' || norm == 'گرمنقره' || norm == 'نقرهخالص') {
      return 'XAG';
    }
    if (norm == 'دلار' || norm == 'دلارامریکا') return 'USD';
    if (norm == 'یورو') return 'EUR';
    if (norm == 'پوند') return 'GBP';
    if (norm == 'درهم' || norm == 'درهمامارات') return 'AED';
    if (norm == 'لیر' || norm == 'لیرترکیه') return 'TRY';
    if (norm == 'تتر') return 'USDT';
    if (norm == 'بیتکوین') return 'BTC';
    if (norm == 'اتریوم') return 'ETH';
    if (norm == 'سولانا') return 'SOL';
    if (norm == 'تون' || norm == 'تونکوین') return 'TON';
    if (norm == 'ترون') return 'TRX';
    if (norm == 'دوجکوین' || norm == 'دوج') return 'DOGE';
    if (norm == 'ریپل') return 'XRP';
    if (norm == 'لایتکوین') return 'LTC';
    if (norm == 'بایننس' || norm == 'بایننسکوین') return 'BNB';

    if (currencyByCode(upper) != null) return upper;
    if (cryptoBySymbol(upper) != null) return upper;

    for (final currency in worldCurrencies) {
      if (currency.matches(trimmed)) return currency.code;
    }
    for (final coin in cryptoAssets) {
      if (coin.matches(trimmed)) return coin.symbol;
    }
    return upper;
  }

  String _marketSymbolLabelFa(String symbol) => switch (symbol) {
    'GOL18' => 'هر گرم طلای ۱۸ عیار',
    'MITHQAL' => 'هر مثقال طلا',
    'EMAMI' => 'سکه امامی',
    'AZADI' => 'سکه بهار آزادی',
    'AZADI_HALF' => 'نیم‌سکه',
    'AZADI_QUARTER' => 'ربع‌سکه',
    'GERAMI' => 'سکه گرمی',
    'XAG' => 'هر گرم نقره خالص',
    'TOMAN' => 'تومان',
    'RIAL' => 'ریال',
    _ =>
      currencyByCode(symbol)?.nameFa ??
          cryptoBySymbol(symbol)?.nameFa ??
          symbol,
  };

  // ---------------------------------------------------------------------------
  // Deterministic math & bank loan calculators
  // ---------------------------------------------------------------------------

  Future<ToolExecution> _calculate(
    ToolCall call,
    CurrencyUnit defaultCurrency,
  ) async {
    final args = call.arguments;
    final singleExpr = _optionalString(args['expression']);
    final rawBatch = args['expressions'];
    if (singleExpr == null && (rawBatch is! List || rawBatch.isEmpty)) {
      throw const ValidationException(
        'حداقل یکی از expression یا expressions باید ارسال شود.',
      );
    }

    final unit = CurrencyUnit.tryParse(args['amount_unit']);
    final roundDecimals = args['round_decimals'] is num
        ? (args['round_decimals'] as num).toInt()
        : null;
    final formatter = MoneyFormatter(unit: unit ?? defaultCurrency);

    Map<String, Object?> evaluateOne(String expr, {String? label}) {
      var value = MathEvaluator.evaluate(expr);
      if (roundDecimals != null) {
        final factor = _pow10(roundDecimals);
        value = (value * factor).roundToDouble() / factor;
      }
      final roundedInt = value.round();
      final isExactInt = (value - roundedInt).abs() < 1e-9;
      final formattedNumber = isExactInt
          ? PersianDigits.toPersian(_groupInt(roundedInt))
          : PersianDigits.toPersian(_formatConvertedNumber(value));

      String? moneyDisplay;
      if (unit != null) {
        final rialVal = unit == CurrencyUnit.toman
            ? (value * 10).round()
            : value.round();
        moneyDisplay = formatter.format(Rial(rialVal));
      }

      return <String, Object?>{
        if (label != null && label.isNotEmpty) 'label': label,
        'expression': expr,
        'result': isExactInt ? roundedInt : value,
        'rounded': roundedInt,
        'result_fa': formattedNumber,
        'amount_display': ?moneyDisplay,
      };
    }

    if (rawBatch is List && rawBatch.isNotEmpty) {
      final results = <Map<String, Object?>>[];
      for (final item in rawBatch) {
        if (item is! Map) {
          throw const ValidationException(
            'هر مورد در expressions باید آبجکت باشد.',
          );
        }
        final expr = _parser.requireString(
          item['expression'],
          field: 'عبارت ریاضی',
        );
        final label = _optionalString(item['label']);
        results.add(evaluateOne(expr, label: label));
      }
      return ToolExecution(
        toolCallId: call.id,
        toolName: call.name,
        ok: true,
        content: jsonEncode({
          'ok': true,
          'results': results,
          if (unit != null) 'amount_unit': unit.name,
        }),
      );
    }

    final single = evaluateOne(singleExpr!);
    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        ...single,
        if (unit != null) 'amount_unit': unit.name,
      }),
    );
  }

  Future<ToolExecution> _calculateLoan(
    ToolCall call,
    CurrencyUnit defaultCurrency,
  ) async {
    final args = call.arguments;
    final principal = _parser.parseMoney(
      args['principal_amount'],
      args['amount_unit'],
      fallbackUnit: defaultCurrency,
      field: 'مبلغ اصل وام',
    );
    final count = _parser.parseInteger(
      args['installment_count'],
      field: 'تعداد اقساط',
      min: 1,
      max: LoanCalculator.maxInstallments,
    );
    final startDate = args['start_date'] != null
        ? _parser.parseDate(args['start_date'], field: 'تاریخ شروع').date
        : CalendarDate.today();

    final rawRate = args['annual_interest_rate'];
    final rawInstallment = args['installment_amount'];

    final LoanCalculationResult calc;
    if (rawRate != null) {
      final rate = _parseRate(rawRate);
      final method = LoanInterestMethod.tryParse(args['interest_method']);
      calc = LoanCalculator.calculate(
        principal: principal,
        installmentCount: count,
        annualInterestRate: rate,
        method: method,
        startDate: startDate,
      );
    } else if (rawInstallment != null) {
      final installmentAmount = _parser.parseMoney(
        rawInstallment,
        args['amount_unit'],
        fallbackUnit: defaultCurrency,
        field: 'مبلغ قسط',
      );
      calc = LoanCalculator.calculateFromInstallment(
        principal: principal,
        installmentCount: count,
        installmentAmount: installmentAmount,
        startDate: startDate,
      );
    } else {
      calc = LoanCalculator.calculate(
        principal: principal,
        installmentCount: count,
        annualInterestRate: 0,
        startDate: startDate,
      );
    }

    final displayUnit =
        CurrencyUnit.tryParse(args['amount_unit']) ?? defaultCurrency;
    final formatter = MoneyFormatter(unit: displayUnit);
    final dateFormatter = JalaliText();
    final divisor = displayUnit == CurrencyUnit.toman ? 10 : 1;

    // Limit schedule rows in JSON to avoid bloating context on 120+ month loans.
    const maxPreviewRows = 24;
    final schedulePreview = calc.schedule
        .take(maxPreviewRows)
        .map(
          (item) => {
            'number': item.number,
            'due_date': CalendarDate.fromStored(item.dueDate).toIso(),
            'due_date_jalali': dateFormatter.date(
              CalendarDate.fromStored(item.dueDate),
            ),
            'amount_rial': item.amountRial.value,
            'amount_display': formatter.format(item.amountRial),
            'principal_rial': item.principalRial.value,
            'principal_display': formatter.format(item.principalRial),
            'interest_rial': item.interestRial.value,
            'interest_display': formatter.format(item.interestRial),
          },
        )
        .toList();

    return ToolExecution(
      toolCallId: call.id,
      toolName: call.name,
      ok: true,
      content: jsonEncode({
        'ok': true,
        'method': calc.method.wireName,
        'method_label_fa': calc.method.labelFa,
        'annual_interest_rate_percent': double.parse(
          calc.annualInterestRate.toStringAsFixed(2),
        ),
        'amount_unit': displayUnit.name,
        'installment_count': calc.installmentCount,
        'principal_rial': calc.principal.value,
        'principal_in_unit': calc.principal.value / divisor,
        'principal_display': formatter.format(calc.principal),
        'total_interest_rial': calc.totalInterest.value,
        'total_interest_in_unit': calc.totalInterest.value / divisor,
        'total_interest_display': formatter.format(calc.totalInterest),
        'total_repayment_rial': calc.totalRepayment.value,
        'total_repayment_in_unit': calc.totalRepayment.value / divisor,
        'total_repayment_display': formatter.format(calc.totalRepayment),
        'installment_amount_rial': calc.baseInstallment.value,
        'installment_amount_in_unit': calc.baseInstallment.value / divisor,
        'installment_amount_display': formatter.format(calc.baseInstallment),
        'last_installment_amount_rial': calc.lastInstallment.value,
        'last_installment_amount_display': formatter.format(
          calc.lastInstallment,
        ),
        'schedule_preview': schedulePreview,
        'schedule_truncated': calc.schedule.length > maxPreviewRows,
      }),
    );
  }

  double _parseRate(Object? raw) {
    if (raw is num) return raw.toDouble();
    if (raw is String) {
      final cleaned = PersianDigits.toLatin(raw)
          .replaceAll('%', '')
          .replaceAll('٪', '')
          .trim();
      final parsed = double.tryParse(cleaned);
      if (parsed != null) return parsed;
    }
    throw const ValidationException('نرخ سود معتبر نیست.');
  }

  double _pow10(int decimals) {
    var result = 1.0;
    for (var i = 0; i < decimals; i++) {
      result *= 10.0;
    }
    return result;
  }

  String _groupInt(int value) {
    final negative = value < 0;
    final digits = value.abs().toString();
    final buffer = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) buffer.write('٬');
      buffer.write(digits[i]);
    }
    return negative ? '-$buffer' : '$buffer';
  }

  String _formatConvertedNumber(double value) {
    if (value == 0) return '0';
    final decimals = value.abs() >= 100
        ? 2
        : value.abs() >= 1
        ? 4
        : 6;
    var text = value.toStringAsFixed(decimals);
    if (text.contains('.')) {
      text = text
          .replaceFirst(RegExp(r'0+$'), '')
          .replaceFirst(RegExp(r'\.$'), '');
    }
    return text;
  }
}
