import 'dart:io';

import 'package:daram/core/errors/app_exception.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/core/time/calendar_date.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/assets/domain/asset_quantity.dart';
import 'package:daram/features/obligations/data/obligation_repository.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'records only valid payments and derives the remaining balance',
    () async {
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final repository = ObligationRepository(db);
      const day = CalendarDate(2026, 11, 19);
      await repository.save(
        counterparty: 'رضا',
        isReceivable: true,
        amount: Rial(10000),
        dueDate: day,
      );
      final row = (await repository.watch().first).single;
      expect(row.dueDate, day);
      expect(row.remaining, Rial(10000));

      await repository.addPayment(row.id, Rial(3000), day);
      expect((await repository.watch().first).single.remaining, Rial(7000));
      await expectLater(
        repository.addPayment(row.id, Rial(7001), day),
        throwsA(isA<ValidationException>()),
      );
      await expectLater(
        repository.save(
          id: row.id,
          counterparty: row.counterparty,
          isReceivable: true,
          amount: Rial(2999),
        ),
        throwsA(isA<ValidationException>()),
      );

      await repository.addPayment(row.id, Rial(7000), day);
      expect((await repository.watch().first).single.remaining, Rial.zero);
      final payments = await repository.watchPayments(row.id).first;
      final last = payments.singleWhere(
        (payment) => payment.amountRial == 7000,
      );
      await repository.deletePayment(last.id);
      expect((await repository.watch().first).single.remaining, Rial(7000));
      await repository.delete(row.id);
      expect(await repository.watchPayments(row.id).first, isEmpty);
      expect(await db.select(db.ledgerEntries).get(), isEmpty);
    },
  );

  test('records forgiveness alongside payments and keeps history', () async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final repository = ObligationRepository(db);
    const day = CalendarDate(2026, 11, 19);
    await repository.save(
      counterparty: 'رضا',
      isReceivable: false,
      amount: Rial.fromToman(75000000),
    );
    final debt = (await repository.watch().first).single;

    await repository.recordPayment(
      debt.id,
      payment: Rial.fromToman(70000000),
      forgiveness: Rial.fromToman(5000000),
      date: day,
    );
    final settled = (await repository.watch().first).single;
    expect(settled.paid, Rial.fromToman(70000000));
    expect(settled.forgiven, Rial.fromToman(5000000));
    expect(settled.remaining, Rial.zero);
    expect(settled.isSettled, isTrue);
    final history = await repository.watchPayments(debt.id).first;
    expect(history, hasLength(2));
    expect(
      history.map((row) => row.kind),
      unorderedEquals(['payment', 'forgiveness']),
    );
    expect(
      history.map((row) => row.paidOn.toUtc()),
      everyElement(day.stored),
    );
    await expectLater(
      repository.save(
        id: debt.id,
        counterparty: 'رضا',
        isReceivable: false,
        amount: Rial.fromToman(74999999),
      ),
      throwsA(isA<ValidationException>()),
    );

    final forgivenessRow = history.singleWhere(
      (row) => row.kind == 'forgiveness',
    );
    await repository.deletePayment(forgivenessRow.id);
    final reopened = (await repository.watch().first).single;
    expect(reopened.remaining, Rial.fromToman(5000000));
    expect(reopened.isSettled, isFalse);

    await expectLater(
      repository.recordPayment(
        debt.id,
        payment: Rial.fromToman(3000001),
        forgiveness: Rial.fromToman(2000000),
        date: day,
      ),
      throwsA(isA<ValidationException>()),
    );
    await expectLater(
      repository.recordAssetPayment(
        debt.id,
        forgiveness: AssetQuantity.tryParse('1')!,
        date: day,
      ),
      throwsA(isA<ValidationException>()),
    );
    await expectLater(
      repository.addAssetForgiveness(
        debt.id,
        AssetQuantity.tryParse('1')!,
        day,
      ),
      throwsA(isA<ValidationException>()),
    );
    await expectLater(
      repository.recordPayment(debt.id, payment: Rial.zero, date: day),
      throwsA(isA<ValidationException>()),
    );
    await expectLater(
      repository.recordPayment(debt.id, date: day),
      throwsA(isA<ValidationException>()),
    );

    // Failed requests must not have written partial rows.
    expect(await repository.watchPayments(debt.id).first, hasLength(1));
    expect(
      (await repository.watch().first).single.remaining,
      Rial.fromToman(5000000),
    );

    await repository.addForgiveness(debt.id, Rial.fromToman(5000000), day);
    final finalState = (await repository.watch().first).single;
    expect(finalState.paid, Rial.fromToman(70000000));
    expect(finalState.forgiven, Rial.fromToman(5000000));
    expect(finalState.remaining, Rial.zero);
    expect(finalState.isSettled, isTrue);
    expect(await repository.watchPayments(debt.id).first, hasLength(2));
  });

  test(
    'records asset forgiveness and rejects forgiveness above remaining',
    () async {
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final repository = ObligationRepository(db);
      const day = CalendarDate(2026, 12, 4);
      await repository.save(
        counterparty: 'سارا',
        isReceivable: true,
        assetKind: AssetKind.currency,
        currencyCode: 'USD',
        quantity: AssetQuantity.tryParse('100')!,
      );
      final receivable = (await repository.watch().first).single;

      await repository.recordAssetPayment(
        receivable.id,
        forgiveness: AssetQuantity.tryParse('20')!,
        date: day,
      );
      final updated = await repository.findById(receivable.id);
      expect(updated!.paidQuantityMicros, 0);
      expect(updated.forgivenQuantityMicros, 20000000);
      expect(updated.remainingQuantity!.decimal, '80');
      expect(updated.isSettled, isFalse);
      await expectLater(
        repository.save(
          id: receivable.id,
          counterparty: 'سارا',
          isReceivable: true,
          assetKind: AssetKind.currency,
          currencyCode: 'USD',
          quantity: AssetQuantity.tryParse('19.999999')!,
        ),
        throwsA(isA<ValidationException>()),
      );

      await expectLater(
        repository.recordAssetPayment(
          receivable.id,
          forgiveness: AssetQuantity.tryParse('80.000001')!,
          date: day,
        ),
        throwsA(isA<ValidationException>()),
      );
      await expectLater(
        repository.recordPayment(
          receivable.id,
          forgiveness: Rial(1000),
          date: day,
        ),
        throwsA(isA<ValidationException>()),
      );
      await expectLater(
        repository.recordAssetPayment(receivable.id, date: day),
        throwsA(isA<ValidationException>()),
      );
      await expectLater(
        repository.recordAssetPayment(
          receivable.id,
          payment: AssetQuantity.tryParse('70')!,
          forgiveness: AssetQuantity.tryParse('20.000001')!,
          date: day,
        ),
        throwsA(isA<ValidationException>()),
      );
      expect(await repository.watchPayments(receivable.id).first, hasLength(1));
      expect(
        (await repository.findById(receivable.id))!.remainingQuantity!.decimal,
        '80',
      );

      await repository.addAssetForgiveness(
        receivable.id,
        AssetQuantity.tryParse('20')!,
        day,
      );
      final finalState = await repository.findById(receivable.id);
      expect(finalState!.paidQuantityMicros, 0);
      expect(finalState.remainingQuantity!.decimal, '60');
      expect(finalState.isSettled, isFalse);
    },
  );

  test('serializes competing payments against the same balance', () async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final repository = ObligationRepository(db);
    await repository.save(
      counterparty: 'رضا',
      isReceivable: false,
      amount: Rial(10000),
    );
    final id = (await repository.watch().first).single.id;
    Future<bool> pay() async {
      try {
        await repository.addPayment(id, Rial(7000), CalendarDate.today());
        return true;
      } on ValidationException {
        return false;
      }
    }

    expect(await Future.wait([pay(), pay()]), unorderedEquals([true, false]));
    expect((await repository.watch().first).single.remaining, Rial(3000));
  });

  test('supports currency, crypto, gold, and silver obligations with asset payments', () async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final repository = ObligationRepository(db);
    final today = CalendarDate(2026, 12, 4);

    await repository.save(
      counterparty: 'سارا',
      isReceivable: true,
      assetKind: AssetKind.currency,
      currencyCode: 'USD',
      quantity: AssetQuantity.tryParse('100')!,
      rate: Rial.fromToman(70000),
      rateDate: DateTime.utc(2026, 12, 4),
      isMarketRate: true,
    );
    await repository.save(
      counterparty: 'امیر',
      isReceivable: false,
      assetKind: AssetKind.crypto,
      currencyCode: 'BTC',
      quantity: AssetQuantity.tryParse('0.5')!,
    );
    await repository.save(
      counterparty: 'طلافروشی',
      isReceivable: false,
      assetKind: AssetKind.gold,
      quantity: AssetQuantity.tryParse('2.5')!,
      rate: Rial.fromToman(5000000),
      rateDate: DateTime.utc(2026, 12, 4),
    );
    await repository.save(
      counterparty: 'نقره',
      isReceivable: true,
      assetKind: AssetKind.silver,
      quantity: AssetQuantity.tryParse('10')!,
    );

    final list = await repository.list();
    expect(list, hasLength(4));

    final usd = list.singleWhere((item) => item.currencyCode == 'USD');
    expect(usd.isAsset, isTrue);
    expect(usd.remainingQuantity!.decimal, '100');
    expect(usd.remainingEstimatedRial, Rial.fromToman(7000000));

    await repository.addAssetPayment(
      usd.id,
      AssetQuantity.tryParse('40')!,
      today,
    );
    final updatedUsd = await repository.findById(usd.id);
    expect(updatedUsd!.remainingQuantity!.decimal, '60');
    expect(updatedUsd.remainingEstimatedRial, Rial.fromToman(4200000));
    expect(updatedUsd.isSettled, isFalse);

    await expectLater(
      repository.addAssetPayment(usd.id, AssetQuantity.tryParse('61')!, today),
      throwsA(isA<ValidationException>()),
    );

    await repository.addAssetPayment(
      usd.id,
      AssetQuantity.tryParse('60')!,
      today,
    );
    final settledUsd = await repository.findById(usd.id);
    expect(settledUsd!.isSettled, isTrue);
    expect(settledUsd.remainingEstimatedRial, Rial.zero);
  });

  test(
    'migrates v6 obligations database to v8 while preserving rows',
    () async {
      final directory = await Directory.systemTemp.createTemp('daram-obl-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/daram.sqlite');

      final v6 = AppDatabase(NativeDatabase(file));
      try {
        await v6.customStatement('DROP TABLE obligation_payments');
        await v6.customStatement('DROP TABLE obligations');
        await v6.customStatement('''
        CREATE TABLE obligations (
          id TEXT NOT NULL PRIMARY KEY,
          counterparty TEXT NOT NULL,
          is_receivable INTEGER NOT NULL,
          amount_rial INTEGER NOT NULL CHECK (typeof(amount_rial) = 'integer' AND amount_rial BETWEEN 1 AND 900000000000000000),
          due_date INTEGER NULL,
          note TEXT NULL,
          created_at INTEGER NOT NULL
        )
      ''');
        await v6.customStatement('''
        CREATE TABLE obligation_payments (
          id TEXT NOT NULL PRIMARY KEY,
          obligation_id TEXT NOT NULL REFERENCES obligations(id) ON DELETE CASCADE,
          amount_rial INTEGER NOT NULL CHECK (typeof(amount_rial) = 'integer' AND amount_rial BETWEEN 1 AND 900000000000000000),
          paid_on INTEGER NOT NULL
        )
      ''');
        await v6.customStatement(
          "INSERT INTO obligations VALUES ('o1', 'رضا', 1, 500000, NULL, 'قدیمی', 1730000000)",
        );
        await v6.customStatement(
          "INSERT INTO obligation_payments VALUES ('p1', 'o1', 100000, 1730000000)",
        );
        await v6.customStatement('PRAGMA user_version = 6');
      } finally {
        await v6.close();
      }

      final migrated = AppDatabase(NativeDatabase(file));
      addTearDown(migrated.close);
      final repo = ObligationRepository(migrated);
      final rows = await repo.list();
      expect(rows, hasLength(1));
      expect(rows.single.counterparty, 'رضا');
      expect(rows.single.remaining, Rial(400000));

      await repo.save(
        counterparty: 'مریم',
        isReceivable: false,
        assetKind: AssetKind.gold,
        quantity: AssetQuantity.tryParse('1.5')!,
      );
      expect(await repo.list(), hasLength(2));
    },
  );

  test('migrates v7 obligation payments without kind and keeps old rows as payments', () async {
    final directory = await Directory.systemTemp.createTemp('daram-obl-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/daram.sqlite');

    final probe = AppDatabase(NativeDatabase(file));
    try {
      await probe.customStatement('DROP TABLE obligation_payments');
      await probe.customStatement('''
          CREATE TABLE obligation_payments (
            id TEXT NOT NULL PRIMARY KEY,
            obligation_id TEXT NOT NULL REFERENCES obligations(id) ON DELETE CASCADE,
            amount_rial INTEGER NULL,
            quantity_micros INTEGER NULL,
            paid_on INTEGER NOT NULL
          )
        ''');
      await probe.customStatement(
        "INSERT INTO obligations (id, counterparty, is_receivable, amount_rial, created_at) "
        "VALUES ('o1', 'رضا', 0, 500000, 1730000000)",
      );
      await probe.customStatement(
        "INSERT INTO obligation_payments (id, obligation_id, amount_rial, paid_on) "
        "VALUES ('p1', 'o1', 100000, 1730000000)",
      );
      await probe.customStatement('PRAGMA user_version = 7');
    } finally {
      await probe.close();
    }

    final migrated = AppDatabase(NativeDatabase(file));
    addTearDown(migrated.close);
    final oldRows = await migrated.select(migrated.obligationPayments).get();
    expect(oldRows, hasLength(1));
    expect(oldRows.single.kind, 'payment');

    final repo = ObligationRepository(migrated);
    await repo.recordPayment(
      'o1',
      forgiveness: Rial(50000),
      date: const CalendarDate(2026, 11, 19),
    );
    final rows = await repo.list();
    expect(rows, hasLength(1));
    expect(rows.single.paid, Rial(100000));
    expect(rows.single.forgiven, Rial(50000));
    expect(rows.single.remaining, Rial(350000));
  });

  test(
    'migrates v7 database that already has kind without duplicating the column',
    () async {
      final directory = await Directory.systemTemp.createTemp('daram-obl-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/daram.sqlite');

      final probe = AppDatabase(NativeDatabase(file));
      try {
        await probe.customStatement('DROP TABLE obligation_payments');
        await probe.customStatement('''
          CREATE TABLE obligation_payments (
            id TEXT NOT NULL PRIMARY KEY,
            obligation_id TEXT NOT NULL REFERENCES obligations(id) ON DELETE CASCADE,
            amount_rial INTEGER NULL,
            quantity_micros INTEGER NULL,
            paid_on INTEGER NOT NULL,
            kind TEXT NOT NULL DEFAULT 'payment'
          )
        ''');
        await probe.customStatement(
          "INSERT INTO obligations (id, counterparty, is_receivable, amount_rial, created_at) "
          "VALUES ('o1', 'رضا', 0, 500000, 1730000000)",
        );
        await probe.customStatement(
          "INSERT INTO obligation_payments (id, obligation_id, amount_rial, paid_on, kind) "
          "VALUES ('p1', 'o1', 100000, 1730000000, 'payment')",
        );
        await probe.customStatement('PRAGMA user_version = 7');
      } finally {
        await probe.close();
      }

      final migrated = AppDatabase(NativeDatabase(file));
      addTearDown(migrated.close);
      final repo = ObligationRepository(migrated);
      final rows = await repo.list();
      expect(rows, hasLength(1));
      expect(rows.single.paid, Rial(100000));
      expect(rows.single.forgiven, Rial.zero);
      final history = await migrated.select(migrated.obligationPayments).get();
      expect(history.single.kind, 'payment');
    },
  );
}
