import '../../../core/money/rial.dart';
import '../../../core/time/calendar_date.dart';
import '../../assets/domain/asset_quantity.dart';

class Obligation {
  const Obligation({
    required this.id,
    required this.counterparty,
    required this.isReceivable,
    required this.amount,
    required this.paid,
    this.forgiven = Rial.zero,
    this.assetKind,
    this.currencyCode,
    this.quantity,
    this.paidQuantityMicros = 0,
    this.forgivenQuantityMicros = 0,
    this.rateRial,
    this.rateDate,
    this.isMarketRate = false,
    this.dueDate,
    this.note,
  });

  final String id;
  final String counterparty;
  final bool isReceivable;

  /// Cash Rial principal (zero when [isAsset] is true).
  final Rial amount;

  /// Cash Rial paid so far (zero when [isAsset] is true).
  final Rial paid;

  /// Cash Rial forgiven so far (zero when [isAsset] is true).
  final Rial forgiven;

  /// Non-null when this debt/receivable is denominated in gold, silver,
  /// foreign currency, or crypto instead of cash Rial/Toman.
  final AssetKind? assetKind;
  final String? currencyCode;
  final AssetQuantity? quantity;
  final int paidQuantityMicros;
  final int forgivenQuantityMicros;
  final Rial? rateRial;
  final DateTime? rateDate;
  final bool isMarketRate;

  final CalendarDate? dueDate;
  final String? note;

  bool get isAsset => assetKind != null;
  bool get isCash => assetKind == null;

  Rial get remaining => isAsset ? Rial.zero : amount - paid - forgiven;

  int get remainingQuantityMicros {
    final total = quantity?.micros;
    if (total == null) return 0;
    final rem = total - paidQuantityMicros - forgivenQuantityMicros;
    return rem <= 0 ? 0 : rem;
  }

  AssetQuantity? get remainingQuantity {
    final rem = remainingQuantityMicros;
    return rem <= 0 ? null : AssetQuantity.fromMicros(rem);
  }

  AssetQuantity? get paidQuantity => paidQuantityMicros <= 0
      ? null
      : AssetQuantity.fromMicros(paidQuantityMicros);

  AssetQuantity? get forgivenQuantity => forgivenQuantityMicros <= 0
      ? null
      : AssetQuantity.fromMicros(forgivenQuantityMicros);

  bool get isSettled =>
      isAsset ? remainingQuantityMicros == 0 : remaining.isZero;

  String get unitLabel => currencyCode ?? (assetKind == null ? '' : 'گرم');

  Rial? get totalEstimatedRial {
    if (isCash) return amount;
    final rate = rateRial;
    final qty = quantity;
    if (rate == null || qty == null) return null;
    return qty.valueAt(rate);
  }

  Rial? get remainingEstimatedRial {
    if (isCash) return remaining;
    final rate = rateRial;
    if (rate == null) return null;
    final rem = remainingQuantity;
    if (rem == null) return Rial.zero;
    return rem.valueAt(rate);
  }
}
