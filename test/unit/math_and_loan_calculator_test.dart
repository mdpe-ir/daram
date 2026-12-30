import 'dart:convert';

import 'package:daram/core/errors/app_exception.dart';
import 'package:daram/core/money/currency.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/core/time/calendar_date.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/accounts/data/account_repository.dart';
import 'package:daram/features/ai/data/argument_parser.dart';
import 'package:daram/features/ai/data/tool_executor.dart';
import 'package:daram/features/ai/data/tool_registry.dart';
import 'package:daram/features/ai/domain/ai_models.dart';
import 'package:daram/features/ai/domain/math_evaluator.dart';
import 'package:daram/features/assets/data/asset_repository.dart';
import 'package:daram/features/categories/data/category_repository.dart';
import 'package:daram/features/chat/data/chat_repository.dart';
import 'package:daram/features/chat/data/confirmation_service.dart';
import 'package:daram/features/dashboard/data/analytics_repository.dart';
import 'package:daram/features/loans/data/loan_repository.dart';
import 'package:daram/features/loans/domain/loan_calculator.dart';
import 'package:daram/features/obligations/data/obligation_repository.dart';
import 'package:daram/features/sms/data/sms_review_repository.dart';
import 'package:daram/features/transactions/data/operation_repository.dart';
import 'package:daram/features/transactions/data/transaction_repository.dart';
import 'package:daram/features/transactions/data/transfer_repository.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MathEvaluator', () {
    test('evaluates arithmetic with precedence and parentheses', () {
      expect(MathEvaluator.evaluate('2 + 3 * 4'), 14);
      expect(MathEvaluator.evaluate('(2 + 3) * 4'), 20);
      expect(MathEvaluator.evaluate('10 - 3 - 2'), 5);
      expect(MathEvaluator.evaluate('-5 + 12'), 7);
      expect(MathEvaluator.evaluate('2 ^ 3 ^ 2'), 512);
      expect(MathEvaluator.evaluate('2 ** 10'), 1024);
      expect(MathEvaluator.evaluate('17 % 5'), 2);
    });

    test('supports percentages, Persian digits, separators, and functions', () {
      expect(MathEvaluator.evaluate('10000000 * 23%'), 2300000);
      expect(MathEvaluator.evaluate('۱۰٬۰۰۰٬۰۰۰ × ۲۳٪ ÷ ۱۲'), closeTo(191666.6667, 0.01));
      expect(MathEvaluator.evaluate('round(10000000 / 3)'), 3333333);
      expect(MathEvaluator.evaluate('round(10 / 3, 2)'), 3.33);
      expect(MathEvaluator.evaluate('floor(9.9) + ceil(1.1)'), 11);
      expect(MathEvaluator.evaluate('abs(-42) + sqrt(81)'), 51);
      expect(MathEvaluator.evaluate('min(10, 4, 7) + max(1, 9)'), 13);
      expect(MathEvaluator.evaluate('pow(1 + 0.23/12, 2)'), closeTo(1.038700694, 1e-6));
    });

    test('rejects division by zero and invalid expressions', () {
      expect(() => MathEvaluator.evaluate('10 / 0'), throwsA(isA<ValidationException>()));
      expect(() => MathEvaluator.evaluate(''), throwsA(isA<ValidationException>()));
      expect(() => MathEvaluator.evaluate('(1 + 2'), throwsA(isA<ValidationException>()));
      expect(() => MathEvaluator.evaluate('unknown(5)'), throwsA(isA<ValidationException>()));
    });
  });

  group('LoanCalculator bank interest methods', () {
    final principal = Rial.fromToman(10000000); // 100,000,000 Rial
    final start = CalendarDate(2026, 12, 30);

    test('calculates 10M Toman, 23% annual, 2 months with annuity (default)', () {
      final result = LoanCalculator.calculate(
        principal: principal,
        installmentCount: 2,
        annualInterestRate: 23,
        method: LoanInterestMethod.annuity,
        startDate: start,
      );

      expect(result.schedule, hasLength(2));
      final sumPrincipal = Rial.sum(result.schedule.map((e) => e.principalRial));
      final sumInterest = Rial.sum(result.schedule.map((e) => e.interestRial));
      expect(sumPrincipal, principal);
      expect(sumInterest, result.totalInterest);
      expect(result.totalRepayment, principal + result.totalInterest);
      // ~288,410 Toman = ~2,884,100 Rial total interest
      expect(result.totalInterest.toTomanTruncated(), closeTo(288410, 50));
      // ~5,144,210 Toman per installment
      expect(result.baseInstallment.toTomanTruncated(), closeTo(5144210, 50));
    });

    test('calculates 10M Toman, 23% annual, 2 months with iranianOld formula', () {
      final result = LoanCalculator.calculate(
        principal: principal,
        installmentCount: 2,
        annualInterestRate: 23,
        method: LoanInterestMethod.iranianOld,
        startDate: start,
      );

      // 100,000,000 * 23 * (2 + 1) / 2400 = 2,875,000 Rial = 287,500 Toman
      expect(result.totalInterest, Rial.fromToman(287500));
      expect(result.baseInstallment, Rial.fromToman(5143750));
      expect(Rial.sum(result.schedule.map((e) => e.principalRial)), principal);
    });

    test('calculates flatAnnual and flatTotal methods', () {
      final flatAnnual = LoanCalculator.calculate(
        principal: principal,
        installmentCount: 2,
        annualInterestRate: 23,
        method: LoanInterestMethod.flatAnnual,
        startDate: start,
      );
      expect(flatAnnual.totalInterest.value, 3833333);

      final flatTotal = LoanCalculator.calculate(
        principal: principal,
        installmentCount: 2,
        annualInterestRate: 23,
        method: LoanInterestMethod.flatTotal,
        startDate: start,
      );
      expect(flatTotal.totalInterest, Rial.fromToman(2300000));
      expect(flatTotal.baseInstallment, Rial.fromToman(6150000));
    });

    test('derives interest and estimated annual rate from installment amount', () {
      final result = LoanCalculator.calculateFromInstallment(
        principal: principal,
        installmentCount: 2,
        installmentAmount: Rial.fromToman(5144210),
        startDate: start,
      );

      expect(result.totalInterest, Rial.fromToman(288420));
      expect(result.totalRepayment, Rial.fromToman(10288420));
      expect(result.annualInterestRate, closeTo(23.0, 0.05));
    });

    test('rejects installment amount whose total is less than principal', () {
      expect(
        () => LoanCalculator.calculateFromInstallment(
          principal: principal,
          installmentCount: 2,
          installmentAmount: Rial.fromToman(4000000),
        ),
        throwsA(isA<ValidationException>()),
      );
    });
  });

  group('AI tools: calculate, calculate_loan, and add_loan with interest', () {
    late AppDatabase db;
    late ToolExecutor executor;
    late ConfirmationService confirmation;
    late LoanRepository loans;
    late ChatRepository chat;
    late String sessionId;

    setUp(() async {
      db = AppDatabase.memory();
      final operations = OperationRepository(db);
      final accounts = AccountRepository(db, operations);
      final categories = CategoryRepository(db);
      final transactions = TransactionRepository(db, operations);
      final transfers = TransferRepository(db, operations);
      loans = LoanRepository(db, operations);
      final assets = AssetRepository(db);
      final obligations = ObligationRepository(db);
      final analytics = AnalyticsRepository(db, accounts, transactions, loans);
      final sms = SmsReviewRepository(db, transactions);
      chat = ChatRepository(db);
      final registry = await ToolRegistry.load(rootBundle);

      executor = ToolExecutor(
        registry: registry,
        accounts: accounts,
        categories: categories,
        transactions: transactions,
        loans: loans,
        analytics: analytics,
        sms: sms,
        chat: chat,
        assets: assets,
        obligations: obligations,
        transfers: transfers,
        parser: ArgumentParser(today: CalendarDate(2026, 12, 30)),
      );
      confirmation = ConfirmationService(
        db: db,
        chat: chat,
        accounts: accounts,
        transactions: transactions,
        transfers: transfers,
        loans: loans,
        assets: assets,
        obligations: obligations,
        operations: operations,
      );
      final session = await chat.createSession(title: 'test');
      sessionId = session.id;
    });

    tearDown(() => db.close());

    Future<ToolExecution> run(String name, Map<String, Object?> args) =>
        executor.execute(
          ToolCall(id: 'c-$name', name: name, arguments: args),
          sessionId: sessionId,
          defaultCurrency: CurrencyUnit.toman,
        );

    test('calculate tool evaluates single and batch expressions', () async {
      final single = await run('calculate', {
        'expression': '(10000000 * 23%) / 12',
        'round_decimals': 0,
        'amount_unit': 'toman',
      });
      expect(single.ok, isTrue);
      final singleBody = jsonDecode(single.content) as Map<String, Object?>;
      expect(singleBody['result'], 191667);
      expect(singleBody['amount_display'], contains('تومان'));

      final batch = await run('calculate', {
        'expressions': [
          {'label': 'سود', 'expression': '10000000 * 23%'},
          {'label': 'نصف', 'expression': '10000000 / 2'},
        ],
      });
      expect(batch.ok, isTrue);
      final batchBody = jsonDecode(batch.content) as Map<String, Object?>;
      final results = batchBody['results'] as List;
      expect(results, hasLength(2));
      expect((results[0] as Map)['result'], 2300000);
      expect((results[1] as Map)['result'], 5000000);
    });

    test('calculate_loan computes 10M 23% 2-month loan deterministically', () async {
      final res = await run('calculate_loan', {
        'principal_amount': 10000000,
        'amount_unit': 'toman',
        'installment_count': 2,
        'annual_interest_rate': 23,
      });
      expect(res.ok, isTrue);
      final body = jsonDecode(res.content) as Map<String, Object?>;
      expect(body['method'], 'annuity');
      expect((body['total_interest_in_unit'] as num).round(), closeTo(288410, 50));
      expect((body['installment_amount_in_unit'] as num).round(), closeTo(5144210, 50));
      expect(body['schedule_preview'], hasLength(2));
    });

    test('add_loan with annual_interest_rate creates and confirms without mismatch', () async {
      final exec = await run('add_loan', {
        'title': 'وام بانکی ۱۰ میلیونی',
        'principal_amount': 10000000,
        'amount_unit': 'toman',
        'installment_count': 2,
        // Even if the model guesses an imprecise installment_amount, the
        // deterministic rate calculation overrides it cleanly.
        'installment_amount': 6150000,
        'start_date': '2026-12-30',
        'installment_due_dates': ['2027-01-30', '2027-02-28'],
        'interest_information': {
          'annual_interest_rate': 23,
          'interest_method': 'annuity',
        },
      });
      expect(exec.ok, isTrue, reason: exec.content);
      expect(exec.pendingAction, isNotNull);

      await chat.addPendingActions([exec.pendingAction!]);
      await confirmation.confirm(exec.pendingAction!.id);

      final savedLoans = await loans.list();
      expect(savedLoans, hasLength(1));
      final saved = savedLoans.first;
      expect(saved.principalAmountRial, Rial.fromToman(10000000));
      expect(saved.interestAmountRial.toTomanTruncated(), closeTo(288410, 50));

      final installments = await loans.installmentsOf(saved.id);
      expect(installments, hasLength(2));
      expect(
        Rial.sum(installments.map((i) => i.principalRial)),
        Rial.fromToman(10000000),
      );
      expect(
        Rial.sum(installments.map((i) => i.interestRial)),
        saved.interestAmountRial,
      );
    });

    test('add_loan derives interest automatically from installment_amount', () async {
      final exec = await run('add_loan', {
        'title': 'وام ۲ ماهه',
        'principal_amount': 10000000,
        'amount_unit': 'toman',
        'installment_count': 2,
        'installment_amount': 5144210,
        'start_date': '2026-12-30',
        'installment_due_dates': ['2027-01-30', '2027-02-28'],
      });
      expect(exec.ok, isTrue, reason: exec.content);
      expect(exec.pendingAction, isNotNull);

      await chat.addPendingActions([exec.pendingAction!]);
      await confirmation.confirm(exec.pendingAction!.id);

      final savedLoans = await loans.list();
      expect(savedLoans, hasLength(1));
      expect(savedLoans.first.interestAmountRial, Rial.fromToman(288420));
      expect(savedLoans.first.installmentAmountRial, Rial.fromToman(5144210));
    });
  });
}
