import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/errors/app_exception.dart';
import '../../../core/money/rial.dart';
import '../../../core/time/calendar_date.dart';
import '../../../data/database/app_database.dart';
import '../../assets/domain/asset_quantity.dart';
import '../domain/obligation.dart';

class ObligationRepository {
  ObligationRepository(this._db);

  final AppDatabase _db;

  JoinedSelectStatement<HasResultSet, dynamic> _withPaid() {
    final obligations = _db.obligations;
    final payments = _db.obligationPayments;
    return _db.select(obligations).join([
      leftOuterJoin(
        payments,
        payments.obligationId.equalsExp(obligations.id),
        useColumns: false,
      ),
    ])..groupBy([obligations.id]);
  }

  late final Expression<int> _paidRial = _db.obligationPayments.amountRial.sum(
    filter: _db.obligationPayments.kind.equals('payment'),
  );
  late final Expression<int> _forgivenRial = _db.obligationPayments.amountRial
      .sum(filter: _db.obligationPayments.kind.equals('forgiveness'));
  late final Expression<int> _paidMicros = _db.obligationPayments.quantityMicros
      .sum(filter: _db.obligationPayments.kind.equals('payment'));
  late final Expression<int> _forgivenMicros = _db
      .obligationPayments
      .quantityMicros
      .sum(filter: _db.obligationPayments.kind.equals('forgiveness'));

  Obligation _map(TypedResult result) {
    final row = result.readTable(_db.obligations);
    return Obligation(
      id: row.id,
      counterparty: row.counterparty,
      isReceivable: row.isReceivable,
      amount: Rial(row.amountRial ?? 0),
      paid: Rial(result.read(_paidRial) ?? 0),
      forgiven: Rial(result.read(_forgivenRial) ?? 0),
      assetKind: row.assetKind,
      currencyCode: row.currencyCode,
      quantity: row.quantityMicros == null
          ? null
          : AssetQuantity.fromMicros(row.quantityMicros!),
      paidQuantityMicros: result.read(_paidMicros) ?? 0,
      forgivenQuantityMicros: result.read(_forgivenMicros) ?? 0,
      rateRial: row.rateRial == null ? null : Rial(row.rateRial!),
      rateDate: row.rateDate,
      isMarketRate: row.isMarketRate,
      dueDate: row.dueDate == null
          ? null
          : CalendarDate.fromStored(row.dueDate!),
      note: row.note,
    );
  }

  Stream<List<Obligation>> watch() =>
      (_withPaid()
            ..addColumns([
              _paidRial,
              _forgivenRial,
              _paidMicros,
              _forgivenMicros,
            ])
            ..orderBy([
              OrderingTerm.desc(_db.obligations.createdAt),
              OrderingTerm.asc(_db.obligations.id),
            ]))
          .watch()
          .map((rows) => rows.map(_map).toList());

  /// Snapshot of every obligation, used by the assistant tools.
  Future<List<Obligation>> list() async {
    final rows =
        await (_withPaid()
              ..addColumns([
                _paidRial,
                _forgivenRial,
                _paidMicros,
                _forgivenMicros,
              ])
              ..orderBy([
                OrderingTerm.desc(_db.obligations.createdAt),
                OrderingTerm.asc(_db.obligations.id),
              ]))
            .get();
    return rows.map(_map).toList();
  }

  Future<Obligation?> findById(String id) async {
    final result =
        await (_withPaid()
              ..addColumns([
                _paidRial,
                _forgivenRial,
                _paidMicros,
                _forgivenMicros,
              ])
              ..where(_db.obligations.id.equals(id)))
            .getSingleOrNull();
    return result == null ? null : _map(result);
  }

  Future<Obligation> _get(String id) async {
    final result =
        await (_withPaid()
              ..addColumns([
                _paidRial,
                _forgivenRial,
                _paidMicros,
                _forgivenMicros,
              ])
              ..where(_db.obligations.id.equals(id)))
            .getSingleOrNull();
    if (result == null) {
      throw const NotFoundException('این مورد پیدا نشد.');
    }
    return _map(result);
  }

  Stream<List<ObligationPaymentRow>> watchPayments(String id) =>
      (_db.select(_db.obligationPayments)
            ..where((row) => row.obligationId.equals(id))
            ..orderBy([
              (row) => OrderingTerm.desc(row.paidOn),
              (row) => OrderingTerm.asc(row.id),
            ]))
          .watch();

  Future<void> save({
    String? id,
    required String counterparty,
    required bool isReceivable,
    Rial? amount,
    AssetKind? assetKind,
    String? currencyCode,
    AssetQuantity? quantity,
    Rial? rate,
    DateTime? rateDate,
    bool isMarketRate = false,
    CalendarDate? dueDate,
    String? note,
  }) => _db.transaction(() async {
    final name = counterparty.trim();
    if (name.isEmpty || name.length > 100) {
      throw const ValidationException('نام طرف حساب را وارد کنید.');
    }

    final ObligationsCompanion values;
    if (assetKind == null) {
      if (amount == null || amount.value <= 0) {
        throw const ValidationException('مبلغ باید بیشتر از صفر باشد.');
      }
      if (id != null) {
        final existing = await _get(id);
        if (existing.isAsset &&
            (existing.paidQuantityMicros > 0 ||
                existing.forgivenQuantityMicros > 0)) {
          throw const ValidationException(
            'برای موردی که پرداخت ثبت شده است نمی‌توان نوع واحد را عوض کرد.',
          );
        }
        if (amount < existing.paid + existing.forgiven) {
          throw const ValidationException(
            'مبلغ از مجموع پرداخت‌ها و بخشودگی‌ها کمتر است.',
          );
        }
      }
      values = ObligationsCompanion(
        counterparty: Value(name),
        isReceivable: Value(isReceivable),
        amountRial: Value(amount.value),
        assetKind: const Value(null),
        currencyCode: const Value(null),
        quantityMicros: const Value(null),
        rateRial: const Value(null),
        rateDate: const Value(null),
        isMarketRate: const Value(false),
        dueDate: Value(dueDate?.stored),
        note: Value(note == null || note.trim().isEmpty ? null : note.trim()),
      );
    } else {
      if (quantity == null) {
        throw const ValidationException('مقدار بدهی یا طلب را وارد کنید.');
      }
      final code = assetKind.hasCode
          ? currencyCode?.trim().toUpperCase()
          : null;
      if (assetKind == AssetKind.currency &&
          (code == null || !RegExp(r'^[A-Z]{3}$').hasMatch(code))) {
        throw const ValidationException('کد سه‌حرفی ارز را وارد کنید.');
      }
      if (assetKind == AssetKind.crypto &&
          (code == null || !RegExp(r'^[A-Z]{3,10}$').hasMatch(code))) {
        throw const ValidationException('نماد رمزارز را وارد کنید.');
      }
      if ((rate == null) != (rateDate == null) ||
          (rate != null && rate.value <= 0) ||
          (isMarketRate && rate == null)) {
        throw const ValidationException('نرخ و تاریخ آن را بررسی کنید.');
      }
      if (rate != null) quantity.valueAt(rate);

      if (id != null) {
        final existing = await _get(id);
        final hasPayments = existing.isCash
            ? existing.paid.value > 0 || existing.forgiven.value > 0
            : existing.paidQuantityMicros > 0 ||
                  existing.forgivenQuantityMicros > 0;
        if (hasPayments &&
            (existing.assetKind != assetKind ||
                existing.currencyCode != code)) {
          throw const ValidationException(
            'برای موردی که پرداخت ثبت شده است نمی‌توان نوع ارز/دارایی را عوض کرد.',
          );
        }
        if (quantity.micros <
            existing.paidQuantityMicros + existing.forgivenQuantityMicros) {
          throw const ValidationException(
            'مقدار کل از مجموع پرداخت‌ها و بخشودگی‌ها کمتر است.',
          );
        }
      }

      values = ObligationsCompanion(
        counterparty: Value(name),
        isReceivable: Value(isReceivable),
        amountRial: const Value(null),
        assetKind: Value(assetKind),
        currencyCode: Value(code),
        quantityMicros: Value(quantity.micros),
        rateRial: Value(rate?.value),
        rateDate: Value(rateDate?.toUtc()),
        isMarketRate: Value(isMarketRate),
        dueDate: Value(dueDate?.stored),
        note: Value(note == null || note.trim().isEmpty ? null : note.trim()),
      );
    }

    if (id == null) {
      await _db
          .into(_db.obligations)
          .insert(
            values.copyWith(
              id: Value(const Uuid().v4()),
              createdAt: Value(DateTime.now().toUtc()),
            ),
          );
    } else {
      await (_db.update(
        _db.obligations,
      )..where((row) => row.id.equals(id))).write(values);
    }
  });

  Future<void> recordPayment(
    String id, {
    Rial? payment,
    Rial? forgiveness,
    required CalendarDate date,
  }) => _db.transaction(() async {
    final obligation = await _get(id);
    if (obligation.isAsset) {
      throw const ValidationException(
        'پرداخت این مورد باید با واحد دارایی ثبت شود.',
      );
    }
    final paymentValue = payment?.value ?? 0;
    final forgivenessValue = forgiveness?.value ?? 0;
    if (paymentValue < 0 || forgivenessValue < 0) {
      throw const ValidationException('مبلغ پرداخت و بخشودگی باید مثبت باشد.');
    }
    if (paymentValue == 0 && forgivenessValue == 0) {
      throw const ValidationException(
        'مبلغ پرداخت یا بخشودگی باید بیشتر از صفر باشد.',
      );
    }
    final total = paymentValue + forgivenessValue;
    if (total > obligation.remaining.value) {
      throw const ValidationException(
        'مجموع پرداخت و بخشودگی باید حداکثر برابر مانده باشد.',
      );
    }
    if (paymentValue > 0) {
      await _db
          .into(_db.obligationPayments)
          .insert(
            ObligationPaymentsCompanion.insert(
              id: const Uuid().v4(),
              obligationId: id,
              amountRial: Value(paymentValue),
              kind: const Value('payment'),
              paidOn: date.stored,
            ),
          );
    }
    if (forgivenessValue > 0) {
      await _db
          .into(_db.obligationPayments)
          .insert(
            ObligationPaymentsCompanion.insert(
              id: const Uuid().v4(),
              obligationId: id,
              amountRial: Value(forgivenessValue),
              kind: const Value('forgiveness'),
              paidOn: date.stored,
            ),
          );
    }
  });

  Future<void> recordAssetPayment(
    String id, {
    AssetQuantity? payment,
    AssetQuantity? forgiveness,
    required CalendarDate date,
  }) => _db.transaction(() async {
    final obligation = await _get(id);
    if (!obligation.isAsset) {
      throw const ValidationException('این مورد ریالی است.');
    }
    final paymentMicros = payment?.micros ?? 0;
    final forgivenessMicros = forgiveness?.micros ?? 0;
    if (paymentMicros == 0 && forgivenessMicros == 0) {
      throw const ValidationException(
        'مقدار پرداخت یا بخشودگی باید بیشتر از صفر باشد.',
      );
    }
    final total = paymentMicros + forgivenessMicros;
    if (total > obligation.remainingQuantityMicros) {
      throw const ValidationException(
        'مجموع پرداخت و بخشودگی باید حداکثر برابر مانده باشد.',
      );
    }
    if (paymentMicros > 0) {
      await _db
          .into(_db.obligationPayments)
          .insert(
            ObligationPaymentsCompanion.insert(
              id: const Uuid().v4(),
              obligationId: id,
              quantityMicros: Value(paymentMicros),
              kind: const Value('payment'),
              paidOn: date.stored,
            ),
          );
    }
    if (forgivenessMicros > 0) {
      await _db
          .into(_db.obligationPayments)
          .insert(
            ObligationPaymentsCompanion.insert(
              id: const Uuid().v4(),
              obligationId: id,
              quantityMicros: Value(forgivenessMicros),
              kind: const Value('forgiveness'),
              paidOn: date.stored,
            ),
          );
    }
  });

  Future<void> addPayment(String id, Rial amount, CalendarDate date) =>
      recordPayment(id, payment: amount, date: date);

  Future<void> addForgiveness(String id, Rial amount, CalendarDate date) =>
      recordPayment(id, forgiveness: amount, date: date);

  Future<void> addAssetPayment(
    String id,
    AssetQuantity quantity,
    CalendarDate date,
  ) => recordAssetPayment(id, payment: quantity, date: date);

  Future<void> addAssetForgiveness(
    String id,
    AssetQuantity quantity,
    CalendarDate date,
  ) => recordAssetPayment(id, forgiveness: quantity, date: date);

  Future<void> deletePayment(String id) async {
    await (_db.delete(
      _db.obligationPayments,
    )..where((row) => row.id.equals(id))).go();
  }

  Future<void> delete(String id) async {
    await (_db.delete(_db.obligations)..where((row) => row.id.equals(id))).go();
  }
}
