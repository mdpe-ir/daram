import 'dart:convert';

import 'package:daram/core/domain/enums.dart';
import 'package:daram/core/errors/app_exception.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/core/time/calendar_date.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/accounts/data/account_repository.dart';
import 'package:daram/features/assets/data/asset_repository.dart';
import 'package:daram/features/assets/domain/asset_quantity.dart';
import 'package:daram/features/categories/data/category_repository.dart';
import 'package:daram/features/dashboard/data/analytics_repository.dart';
import 'package:daram/features/loans/data/loan_repository.dart';
import 'package:daram/features/obligations/data/obligation_repository.dart';
import 'package:daram/features/settings/data/export_service.dart';
import 'package:daram/features/transactions/data/operation_repository.dart';
import 'package:daram/features/transactions/data/transaction_repository.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late AccountRepository accounts;
  late ExportService exporter;

  setUp(() async {
    db = AppDatabase.memory();
    final operations = OperationRepository(db);
    final categories = CategoryRepository(db);
    await categories.ensureDefaults();
    accounts = AccountRepository(db, operations);
    final transactions = TransactionRepository(db, operations);
    final loans = LoanRepository(db, operations);
    final account = await accounts.create(
      bankId: 'mellat',
      bankName: 'بانک ملت',
      accountName: 'حساب ملت',
      accountType: AccountType.bank,
      initialBalance: Rial.fromToman(1000000),
      operationId: 'op-account',
    );
    await transactions.create(
      type: TransactionType.expense,
      amount: Rial.fromToman(250000),
      accountId: account.id,
      categoryId: 'cat_food',
      date: CalendarDate(2026, 11, 6),
      description: 'ناهار',
      operationId: 'op-expense',
    );
    exporter = ExportService(
      db: db,
      transactions: transactions,
      analytics: AnalyticsRepository(db, accounts, transactions, loans),
    );
  });

  tearDown(() async => db.close());

  final range = DateRange(
    CalendarDate(2026, 11, 1),
    CalendarDate(2026, 11, 30),
  );

  test('CSV export contains Persian headers and exact rial amounts', () async {
    final bytes = await exporter.transactionsCsv(range);
    final text = utf8.decode(bytes);
    expect(bytes.take(3).toList(), [0xEF, 0xBB, 0xBF]);
    expect(text, contains('تاریخ شمسی'));
    expect(text, contains('ناهار'));
    expect(text, contains('2500000'));
  });

  test('PDF text is shaped to visual order and drawn LTR', () {
    final text = pdfRtlText('دارام — دستیار مالی هوشمند');
    expect(text.textDirection, pw.TextDirection.ltr);
    final span = text.text as pw.TextSpan;
    expect(span.text, shapePersian('دارام — دستیار مالی هوشمند'));
    expect(span.text, isNot('دارام — دستیار مالی هوشمند'));
  });

  test('PDF export produces a real PDF document', () async {
    final bytes = await exporter.reportPdf(range);
    expect(bytes.length, greaterThan(2000));
    expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
  });

  test('backup round-trip restores all tables', () async {
    final obligations = ObligationRepository(db);
    final assets = AssetRepository(db);
    await obligations.save(
      counterparty: 'رضا',
      isReceivable: false,
      amount: Rial(300000),
    );
    final debt = (await obligations.watch().first).single;
    await obligations.addPayment(debt.id, Rial(50000), range.start);
    await obligations.addForgiveness(debt.id, Rial(30000), range.start);
    await assets.save(
      name: 'طلای پس‌انداز',
      kind: AssetKind.gold,
      quantity: AssetQuantity.tryParse('۲٫۲۵')!,
      rate: Rial(100000),
      rateDate: range.start.stored,
      isMarketRate: true,
    );
    await db
        .into(db.smsSenderDismissals)
        .insert(const SmsSenderDismissal(sender: '1001'));
    final bytes = await exporter.backupJson();
    final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    expect(decoded['format'], 'daram-backup');
    expect(decoded['version'], 1);
    final tables = decoded['tables']! as Map<String, Object?>;
    expect(tables['accounts'], hasLength(1));
    expect(tables['transactions'], hasLength(1));
    final paymentRows = tables['obligation_payments']! as List<dynamic>;
    expect(
      paymentRows.map((row) => (row as Map)['kind']),
      unorderedEquals(['payment', 'forgiveness']),
    );

    await accounts.create(
      bankId: 'blue',
      bankName: 'بلو بانک',
      accountName: 'حساب موقت',
      accountType: AccountType.bank,
      initialBalance: Rial.zero,
      operationId: 'op-temp',
    );
    expect(await accounts.list(), hasLength(2));

    await obligations.delete(debt.id);
    await assets.delete((await assets.watch().first).single.id);
    await db.delete(db.smsSenderDismissals).go();
    final summary = await exporter.restore(bytes);
    expect(summary.rowCounts['accounts'], 1);
    expect(await accounts.list(), hasLength(1));
    final rows = await db.select(db.transactions).get();
    expect(rows.single.description, 'ناهار');
    expect((await obligations.watch().first).single.remaining, Rial(220000));
    final restoredPayments = await obligations.watchPayments(debt.id).first;
    expect(restoredPayments, hasLength(2));
    expect(
      restoredPayments.map((row) => row.kind),
      unorderedEquals(['payment', 'forgiveness']),
    );
    final asset = (await assets.watch().first).single;
    expect(asset.isMarketRate, isTrue);
    expect(
      AssetQuantity.fromMicros(asset.quantityMicros)
          .valueAt(Rial(asset.rateRial!)),
      Rial(225000),
    );
    expect(
      (await db.select(db.smsSenderDismissals).get()).single.sender,
      '1001',
    );

    // Legacy backups omit `kind`; those rows restore as payments.
    final legacy = jsonDecode(jsonEncode(decoded)) as Map<String, Object?>;
    final legacyTables = legacy['tables']! as Map<String, Object?>;
    for (final row in legacyTables['obligation_payments']! as List<dynamic>) {
      (row as Map).remove('kind');
    }
    await exporter.restore(utf8.encode(jsonEncode(legacy)));
    final legacyPayments = await db.select(db.obligationPayments).get();
    expect(legacyPayments, hasLength(2));
    expect(legacyPayments.map((row) => row.kind), everyElement('payment'));
    expect((await obligations.watch().first).single.remaining, Rial(220000));

    // Invalid kinds are rejected without changing existing rows.
    final invalidKind = jsonDecode(jsonEncode(decoded)) as Map<String, Object?>;
    final invalidTables = invalidKind['tables']! as Map<String, Object?>;
    ((invalidTables['obligation_payments']! as List<dynamic>).first
            as Map)['kind'] =
        'refund';
    await expectLater(
      exporter.restore(utf8.encode(jsonEncode(invalidKind))),
      throwsA(isA<ValidationException>()),
    );
    expect((await obligations.watch().first).single.remaining, Rial(220000));

    // An explicitly null kind is invalid, not a legacy omission.
    final nullKind = jsonDecode(jsonEncode(decoded)) as Map<String, Object?>;
    final nullTables = nullKind['tables']! as Map<String, Object?>;
    ((nullTables['obligation_payments']! as List<dynamic>).first
            as Map)['kind'] =
        null;
    await expectLater(
      exporter.restore(utf8.encode(jsonEncode(nullKind))),
      throwsA(isA<ValidationException>()),
    );
    expect((await obligations.watch().first).single.remaining, Rial(220000));

    tables.remove('obligations');
    tables.remove('obligation_payments');
    tables.remove('asset_holdings');
    tables.remove('sms_sender_dismissals');
    await exporter.restore(utf8.encode(jsonEncode(decoded)));
    expect(await obligations.watch().first, isEmpty);
    expect(await assets.watch().first, isEmpty);
    expect(await accounts.list(), hasLength(1));
  });

  test(
    'backup round-trip restores asset obligation payment and forgiveness',
    () async {
      final obligations = ObligationRepository(db);
      await obligations.save(
        counterparty: 'سارا',
        isReceivable: true,
        assetKind: AssetKind.gold,
        quantity: AssetQuantity.tryParse('2.25')!,
      );
      final assetDebt = (await obligations.watch().first).single;
      await obligations.addAssetPayment(
        assetDebt.id,
        AssetQuantity.tryParse('0.5')!,
        range.start,
      );
      await obligations.addAssetForgiveness(
        assetDebt.id,
        AssetQuantity.tryParse('0.25')!,
        range.start,
      );

      final bytes = await exporter.backupJson();
      final decoded = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
      final tables = decoded['tables']! as Map<String, Object?>;
      final obligationRows = tables['obligations']! as List<dynamic>;
      expect(obligationRows, hasLength(1));
      final obligationRow = obligationRows.single as Map;
      expect(obligationRow['amount_rial'], isNull);
      expect(
        obligationRow['quantity_micros'],
        AssetQuantity.tryParse('2.25')!.micros,
      );
      final paymentRows = tables['obligation_payments']! as List<dynamic>;
      expect(paymentRows, hasLength(2));
      expect(
        paymentRows.map((row) => (row as Map)['amount_rial']),
        everyElement(isNull),
      );
      expect(
        paymentRows.map((row) => (row as Map)['kind']),
        unorderedEquals(['payment', 'forgiveness']),
      );

      await obligations.delete(assetDebt.id);
      expect(await obligations.watch().first, isEmpty);
      final summary = await exporter.restore(bytes);
      expect(summary.rowCounts['obligations'], 1);
      expect(summary.rowCounts['obligation_payments'], 2);

      final restored = (await obligations.watch().first).single;
      expect(restored.isAsset, isTrue);
      expect(restored.quantity!.micros, AssetQuantity.tryParse('2.25')!.micros);
      expect(
        restored.paidQuantityMicros,
        AssetQuantity.tryParse('0.5')!.micros,
      );
      expect(
        restored.forgivenQuantityMicros,
        AssetQuantity.tryParse('0.25')!.micros,
      );
      expect(
        restored.remainingQuantityMicros,
        AssetQuantity.tryParse('1.5')!.micros,
      );
      final restoredPayments = await obligations
          .watchPayments(restored.id)
          .first;
      expect(restoredPayments, hasLength(2));
      expect(
        restoredPayments.map((row) => row.kind),
        unorderedEquals(['payment', 'forgiveness']),
      );
    },
  );

  test(
    'legacy backup without kind restores asset obligation rows as payments',
    () async {
      final obligations = ObligationRepository(db);
      await obligations.save(
        counterparty: 'سارا',
        isReceivable: true,
        assetKind: AssetKind.currency,
        currencyCode: 'USD',
        quantity: AssetQuantity.tryParse('100')!,
      );
      final debt = (await obligations.watch().first).single;
      await obligations.addAssetPayment(
        debt.id,
        AssetQuantity.tryParse('40')!,
        range.start,
      );
      await obligations.addAssetForgiveness(
        debt.id,
        AssetQuantity.tryParse('10')!,
        range.start,
      );

      final decoded = jsonDecode(
        utf8.decode(await exporter.backupJson()),
      ) as Map<String, Object?>;
      final tables = decoded['tables']! as Map<String, Object?>;
      for (final row in tables['obligation_payments']! as List<dynamic>) {
        (row as Map).remove('kind');
      }
      await obligations.delete(debt.id);
      await exporter.restore(utf8.encode(jsonEncode(decoded)));

      final restored = (await obligations.watch().first).single;
      expect(restored.isAsset, isTrue);
      expect(restored.currencyCode, 'USD');
      expect(restored.paidQuantityMicros, AssetQuantity.tryParse('50')!.micros);
      expect(restored.forgivenQuantityMicros, 0);
      expect(
        restored.remainingQuantityMicros,
        AssetQuantity.tryParse('50')!.micros,
      );
      final rows = await obligations.watchPayments(restored.id).first;
      expect(rows, hasLength(2));
      expect(rows.map((row) => row.kind), everyElement('payment'));
    },
  );

  test(
    'restore validates cash and asset payment rows and rejects mixed rows',
    () async {
      final obligations = ObligationRepository(db);
      await obligations.save(
        counterparty: 'سارا',
        isReceivable: true,
        assetKind: AssetKind.gold,
        quantity: AssetQuantity.tryParse('2')!,
      );
      final assetDebt = (await obligations.watch().first).single;
      await obligations.addAssetPayment(
        assetDebt.id,
        AssetQuantity.tryParse('1')!,
        range.start,
      );
      await obligations.save(
        counterparty: 'رضا',
        isReceivable: false,
        amount: Rial(300000),
      );
      final cashDebt = (await obligations.watch().first).singleWhere(
        (row) => row.isCash,
      );
      await obligations.addPayment(cashDebt.id, Rial(100000), range.start);

      final decoded = jsonDecode(
        utf8.decode(await exporter.backupJson()),
      ) as Map<String, Object?>;
      await exporter.restore(utf8.encode(jsonEncode(decoded)));
      expect(
        (await obligations.findById(assetDebt.id))!.remainingQuantityMicros,
        AssetQuantity.tryParse('1')!.micros,
      );
      expect(
        (await obligations.findById(cashDebt.id))!.remaining,
        Rial(200000),
      );

      Map<String, Object?> copy() =>
          jsonDecode(jsonEncode(decoded)) as Map<String, Object?>;

      final mixed = copy();
      final mixedTables = mixed['tables']! as Map<String, Object?>;
      final mixedPayments =
          mixedTables['obligation_payments']! as List<dynamic>;
      final assetRow = mixedPayments.firstWhere(
        (row) => (row as Map)['quantity_micros'] != null,
      ) as Map;
      assetRow['amount_rial'] = 1000;
      await expectLater(
        exporter.restore(utf8.encode(jsonEncode(mixed))),
        throwsA(isA<ValidationException>()),
      );
      expect(
        (await obligations.findById(assetDebt.id))!.remainingQuantityMicros,
        AssetQuantity.tryParse('1')!.micros,
      );

      final missing = copy();
      final missingTables = missing['tables']! as Map<String, Object?>;
      final missingPayments =
          missingTables['obligation_payments']! as List<dynamic>;
      final cashRow = missingPayments.firstWhere(
        (row) => (row as Map)['amount_rial'] != null,
      ) as Map;
      cashRow['amount_rial'] = null;
      await expectLater(
        exporter.restore(utf8.encode(jsonEncode(missing))),
        throwsA(isA<ValidationException>()),
      );
      expect(
        (await obligations.findById(cashDebt.id))!.remaining,
        Rial(200000),
      );
    },
  );

  test('invalid backups never touch existing data', () async {
    expect(
      () => exporter.restore(utf8.encode('{"format":"other"}')),
      throwsA(isA<ValidationException>()),
    );
    expect(await accounts.list(), hasLength(1));

    expect(
      () => exporter.restore(
        utf8.encode('{"format":"daram-backup","version":1,"tables":{}}'),
      ),
      throwsA(isA<ValidationException>()),
    );
    expect(await accounts.list(), hasLength(1));
    expect(await db.select(db.transactions).get(), hasLength(1));
  });

  test('table counts reflect the local database', () async {
    final counts = await exporter.tableCounts();
    expect(counts['accounts'], 1);
    expect(counts['transactions'], 1);
    expect(counts['ledger_entries'], 1);
  });
}
