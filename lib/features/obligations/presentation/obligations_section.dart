import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../app/app_providers.dart';
import '../../../app/design_system/crypto_picker.dart';
import '../../../app/design_system/currency_picker.dart';
import '../../../app/design_system/daram_inputs.dart';
import '../../../app/design_system/daram_widgets.dart';
import '../../../app/theme/daram_colors.dart';
import '../../../core/constants/crypto_assets.dart';
import '../../../core/constants/world_currencies.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/formatting/bidi_text.dart';
import '../../../core/formatting/persian_formatting.dart';
import '../../../core/money/rial.dart';
import '../../../core/time/calendar_date.dart';
import '../../../data/database/app_database.dart';
import '../../assets/domain/asset_quantity.dart';
import '../../market/data/asset_rate_refresh_controller.dart';
import '../../records/presentation/record_editor.dart';
import '../domain/obligation.dart';

final _obligationsProvider = StreamProvider.autoDispose(
  (ref) => ref.watch(obligationRepositoryProvider).watch(),
);

final _paymentsProvider = StreamProvider.autoDispose.family(
  (ref, String id) => ref.watch(obligationRepositoryProvider).watchPayments(id),
);

String _digits(DaramFormat format, String value) =>
    format.persianDigits ? PersianDigits.toPersian(value) : value;

String _quantityText(
  DaramFormat format,
  AssetQuantity quantity,
  AssetKind kind,
  String? code,
) {
  final numText = isolateLtr(
    _digits(format, quantity.decimal.replaceAll('.', '٫')),
  );
  final unit = code ?? (kind == AssetKind.silver ? 'گرم نقره' : 'گرم طلا');
  return '$numText ${code == null ? unit : isolateLtr(unit)}';
}

String _quoteTime(DaramFormat format, DateTime timestamp) {
  final tehran = timestamp.toUtc().add(const Duration(hours: 3, minutes: 30));
  final time =
      '${tehran.hour.toString().padLeft(2, '0')}:${tehran.minute.toString().padLeft(2, '0')}';
  return '${format.dates.date(CalendarDate.fromDateTime(tehran))}، '
      '${isolateLtr(_digits(format, time))} تهران';
}

class ObligationsSection extends ConsumerStatefulWidget {
  const ObligationsSection({super.key});

  @override
  ConsumerState<ObligationsSection> createState() => _ObligationsSectionState();
}

class _ObligationsSectionState extends ConsumerState<ObligationsSection> {
  bool _showSettled = false;

  Future<void> _refreshRates(BuildContext context) async {
    try {
      final count = await ref
          .read(assetRateRefreshProvider.notifier)
          .refreshNow(forceRefresh: true, includeUnrated: true);
      if (!context.mounted) return;
      final format = DaramFormat.of(context);
      final msg = count > 0
          ? 'نرخ ${_digits(format, '$count')} مورد از بازار به‌روزرسانی شد.'
          : 'موردی با نرخ بازار برای به‌روزرسانی پیدا نشد.';
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(msg)));
    } on AppException catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(error.message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final format = DaramFormat.of(context);
    final refreshState = ref.watch(assetRateRefreshProvider);
    return ref
        .watch(_obligationsProvider)
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => EmptyState(
            icon: LucideIcons.circleAlert,
            title: 'خواندن بدهی‌ها و طلب‌ها انجام نشد.',
            action: TextButton(
              onPressed: () => ref.invalidate(_obligationsProvider),
              child: const Text('تلاش دوباره'),
            ),
          ),
          data: (rows) {
            if (rows.isEmpty) {
              return EmptyState(
                icon: LucideIcons.handshake,
                title: 'بدهی یا طلبی ثبت نشده است',
                message:
                    'بدهی یا طلب ریالی، ارزی، رمزارزی، طلا یا نقره را ثبت کن.',
                action: FilledButton.icon(
                  onPressed: () => showObligationEditor(context),
                  icon: const Icon(LucideIcons.plus, size: 16),
                  label: const Text('افزودن بدهی یا طلب'),
                ),
              );
            }
            final visible = rows
                .where((row) => row.isSettled == _showSettled)
                .toList();
            final hasAssetObligations = rows.any((row) => row.isAsset);
            final unratedCount = rows
                .where(
                  (row) =>
                      row.isAsset && !row.isSettled && row.rateRial == null,
                )
                .length;
            String total(bool receivable) => formatRecordTotal(
              format,
              rows
                  .where((row) => row.isReceivable == receivable)
                  .map((row) => row.remainingEstimatedRial)
                  .whereType<Rial>(),
            );
            return ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 112),
              itemCount: visible.length + 1,
              itemBuilder: (context, index) {
                if (index != 0) {
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: _ObligationCard(row: visible[index - 1]),
                  );
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    DaramCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: _Balance(
                                    label: 'بدهی باقی‌مانده',
                                    value: total(false),
                                    color: context.daram.expense,
                                  ),
                                ),
                                const VerticalDivider(width: 24),
                                Expanded(
                                  child: _Balance(
                                    label: 'طلب باقی‌مانده',
                                    value: total(true),
                                    color: context.daram.income,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (hasAssetObligations) ...[
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    unratedCount > 0
                                        ? '${_digits(format, '$unratedCount')} مورد غیرریالی بدون نرخ در جمع لحاظ نشده'
                                        : 'موارد ارزی و فلزات با نرخ ثبت‌شده در جمع محاسبه شده‌اند.',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(
                                          color: context.daram.textMuted,
                                        ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OutlinedButton.icon(
                                  onPressed: refreshState.refreshing
                                      ? null
                                      : () => _refreshRates(context),
                                  style: OutlinedButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    minimumSize: const Size(0, 34),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                    ),
                                  ),
                                  icon: refreshState.refreshing
                                      ? const SizedBox(
                                          width: 13,
                                          height: 13,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : const Icon(
                                          LucideIcons.refreshCw,
                                          size: 13,
                                        ),
                                  label: const Text('به‌روزرسانی نرخ'),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Wrap(
                        spacing: 8,
                        children: [
                          ChoiceChip(
                            label: const Text('باز'),
                            selected: !_showSettled,
                            onSelected: (_) =>
                                setState(() => _showSettled = false),
                          ),
                          ChoiceChip(
                            label: const Text('تسویه‌شده'),
                            selected: _showSettled,
                            onSelected: (_) =>
                                setState(() => _showSettled = true),
                          ),
                        ],
                      ),
                    ),
                    if (visible.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          _showSettled
                              ? 'هنوز موردی تسویه نشده است.'
                              : 'همهٔ بدهی‌ها و طلب‌ها تسویه شده‌اند.',
                        ),
                      ),
                  ],
                );
              },
            );
          },
        );
  }
}

class _Balance extends StatelessWidget {
  const _Balance({
    required this.label,
    required this.value,
    required this.color,
  });

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: Theme.of(context).textTheme.bodySmall),
      const SizedBox(height: 4),
      Text(
        value,
        style: Theme.of(context).textTheme.titleMedium?.copyWith(color: color),
      ),
    ],
  );
}

class _ObligationLeadingMark extends StatelessWidget {
  const _ObligationLeadingMark({required this.row});

  final Obligation row;

  @override
  Widget build(BuildContext context) {
    final colors = context.daram;
    final kind = row.assetKind;
    if (kind == null) {
      return Icon(
        row.isReceivable ? LucideIcons.arrowDownLeft : LucideIcons.arrowUpRight,
        color: row.isReceivable ? colors.income : colors.expense,
        size: 20,
      );
    }
    return switch (kind) {
      AssetKind.gold || AssetKind.silver => Icon(
        kind == AssetKind.gold ? LucideIcons.coins : LucideIcons.gem,
        color: row.isReceivable ? colors.income : colors.expense,
        size: 20,
      ),
      AssetKind.currency => CurrencyBadge(
        currency: currencyOrCode(row.currencyCode ?? ''),
        size: 22,
      ),
      AssetKind.crypto => CryptoBadge(
        coin: cryptoOrSymbol(row.currencyCode ?? ''),
        size: 22,
      ),
    };
  }
}

class _ObligationCard extends ConsumerWidget {
  const _ObligationCard({required this.row});

  final Obligation row;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final format = DaramFormat.of(context);
    final colors = context.daram;
    final due = row.dueDate;
    final overdue =
        due != null && !row.isSettled && due.isBefore(CalendarDate.today());
    final estRemaining = row.remainingEstimatedRial;

    return DaramCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _ObligationLeadingMark(row: row),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  row.counterparty,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (row.isAsset)
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: 4),
                  child: StatusPill(
                    label:
                        '${row.isReceivable ? 'طلب' : 'بدهی'} ${row.assetKind!.label}',
                    color: row.isReceivable ? colors.income : colors.expense,
                    compact: true,
                  ),
                ),
              PopupMenuButton<bool>(
                icon: const Icon(LucideIcons.ellipsis),
                tooltip: 'گزینه‌های ${row.counterparty}',
                onSelected: (edit) {
                  if (edit) {
                    showObligationEditor(context, row: row);
                  } else {
                    final repository = ref.read(obligationRepositoryProvider);
                    confirmRecordDeletion(
                      context,
                      title: 'حذف ${row.isReceivable ? 'طلب' : 'بدهی'}',
                      message: 'این مورد و سابقهٔ پرداخت‌هایش حذف می‌شوند.',
                      delete: () => repository.delete(row.id),
                    );
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: true, child: Text('ویرایش')),
                  PopupMenuItem(value: false, child: Text('حذف')),
                ],
              ),
            ],
          ),
          Text(
            row.isSettled
                ? 'تسویه‌شده'
                : row.isReceivable
                ? 'ماندهٔ طلب'
                : 'ماندهٔ بدهی',
          ),
          const SizedBox(height: 4),
          if (row.isCash) ...[
            AmountText(
              row.remaining,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            Text('مبلغ اولیه ${format.money.format(row.amount)}'),
          ] else ...[
            Text(
              row.remainingQuantity == null
                  ? '۰ ${row.unitLabel}'
                  : _quantityText(
                      format,
                      row.remainingQuantity!,
                      row.assetKind!,
                      row.currencyCode,
                    ),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            Text(
              'مقدار اولیه ${_quantityText(format, row.quantity!, row.assetKind!, row.currencyCode)}',
            ),
            if (estRemaining != null && row.rateRial != null) ...[
              const SizedBox(height: 2),
              Text(
                'معادل حدود ${format.money.format(estRemaining)} '
                '(نرخ ${format.money.format(row.rateRial!)})',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: colors.textSecondary),
              ),
              if (row.rateDate != null)
                Text(
                  row.isMarketRate
                      ? 'نرخ زنده بازار · ${_quoteTime(format, row.rateDate!)}'
                      : 'نرخ دستی · ${format.dates.date(CalendarDate.fromStored(row.rateDate!))}',
                  style: Theme.of(context).textTheme.labelSmall
                      ?.copyWith(color: colors.textMuted),
                ),
            ],
          ],
          if (due != null)
            Text(
              '${overdue ? 'سررسید گذشته' : 'سررسید'} · ${format.dates.date(due)}',
              style: TextStyle(
                color: overdue ? colors.expense : colors.textMuted,
              ),
            ),
          if (row.note case final note?)
            Text(note, maxLines: 3, overflow: TextOverflow.ellipsis),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton.icon(
              onPressed: () => showRecordSheet(
                context,
                (_) => _PaymentHistory(id: row.id, title: row.counterparty),
              ),
              icon: const Icon(LucideIcons.list, size: 18),
              label: const Text('پرداخت‌ها'),
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> showObligationEditor(BuildContext context, {Obligation? row}) =>
    showRecordSheet(context, (_) => _ObligationEditor(row: row));

class _ObligationEditor extends ConsumerStatefulWidget {
  const _ObligationEditor({this.row});

  final Obligation? row;

  @override
  ConsumerState<_ObligationEditor> createState() => _ObligationEditorState();
}

class _ObligationEditorState extends ConsumerState<_ObligationEditor> {
  late final _name = TextEditingController(text: widget.row?.counterparty);
  late final _note = TextEditingController(text: widget.row?.note);
  final _amountText = TextEditingController();
  late final _quantityText = TextEditingController(
    text: widget.row?.quantity?.decimal,
  );
  final _rateText = TextEditingController();

  bool _initialized = false;
  late Rial? _amount = widget.row?.isCash == true ? widget.row?.amount : null;
  late bool _receivable = widget.row?.isReceivable ?? false;
  late CalendarDate? _due = widget.row?.dueDate;
  late AssetKind? _assetKind = widget.row?.assetKind;
  late String _currencyCode = widget.row?.assetKind == AssetKind.currency
      ? (widget.row?.currencyCode ?? '').trim().toUpperCase()
      : '';
  late String _cryptoCode = widget.row?.assetKind == AssetKind.crypto
      ? (widget.row?.currencyCode ?? '').trim().toUpperCase()
      : '';
  late Rial? _rate = widget.row?.rateRial;
  late DateTime? _rateDate = widget.row?.rateDate;
  late bool _market = widget.row?.isMarketRate ?? false;
  bool _fetching = false;
  String? _quoteError;
  String? _quoteSource;

  String get _code => switch (_assetKind) {
    AssetKind.currency => _currencyCode,
    AssetKind.crypto => _cryptoCode,
    _ => '',
  };

  bool get _hasPayments {
    final row = widget.row;
    if (row == null) return false;
    return row.isCash
        ? row.paid.value > 0 || row.forgiven.value > 0
        : row.paidQuantityMicros > 0 || row.forgivenQuantityMicros > 0;
  }

  bool get _canFetch {
    final kind = _assetKind;
    if (kind == null) return false;
    if (kind == AssetKind.gold || kind == AssetKind.silver) return true;
    final code = _code.trim();
    if (code.isEmpty) return false;
    return ref.read(marketPriceServiceProvider).supports(kind, code);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final format = DaramFormat.of(context);
    if (_initialized) return;
    _initialized = true;
    if (widget.row != null) {
      if (widget.row!.isCash) {
        _amountText.text = format.money.formatPlain(widget.row!.amount);
      } else if (_rate != null) {
        _rateText.text = format.money.formatPlain(_rate!);
      }
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _note.dispose();
    _amountText.dispose();
    _quantityText.dispose();
    _rateText.dispose();
    super.dispose();
  }

  void _clearRate() {
    _rate = null;
    _rateDate = null;
    _market = false;
    _quoteError = null;
    _quoteSource = null;
    _rateText.clear();
  }

  void _switchKind(AssetKind? kind) {
    if (kind == _assetKind) return;
    setState(() {
      _assetKind = kind;
      _clearRate();
    });
  }

  Future<void> _fetchRate() async {
    final kind = _assetKind;
    if (kind == null || _fetching) return;
    if (kind.hasCode && _code.trim().isEmpty) {
      setState(
        () => _quoteError = kind == AssetKind.crypto
            ? 'اول رمزارز را انتخاب کن تا نرخش را بگیرم.'
            : 'اول ارز را انتخاب کن تا نرخش را بگیرم.',
      );
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _fetching = true;
      _quoteError = null;
    });
    try {
      final quote = await ref
          .read(marketPriceServiceProvider)
          .quoteForAsset(kind, code: _code);
      if (!mounted) return;
      final format = DaramFormat.of(context);
      setState(() {
        _market = true;
        _rate = quote.rate;
        _rateDate = quote.updatedAt;
        _quoteSource = quote.source;
        _rateText.text = format.money.formatPlain(quote.rate);
      });
    } on AppException catch (error) {
      _quoteError = error.message;
    } on Object {
      _quoteError = 'دریافت نرخ از منابع بازار انجام نشد. دوباره تلاش کن.';
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  Future<void> _save() async {
    final kind = _assetKind;
    if (kind == null) {
      final amount = _amount;
      if (amount == null || amount.value <= 0) {
        throw const ValidationException('مبلغ معتبر وارد کنید.');
      }
      await ref
          .read(obligationRepositoryProvider)
          .save(
            id: widget.row?.id,
            counterparty: _name.text,
            isReceivable: _receivable,
            amount: amount,
            dueDate: _due,
            note: _note.text,
          );
      return;
    }

    if (kind == AssetKind.currency &&
        !RegExp(r'^[A-Z]{3}$').hasMatch(_currencyCode)) {
      throw const ValidationException('ارز را از فهرست انتخاب کنید.');
    }
    if (kind == AssetKind.crypto &&
        !RegExp(r'^[A-Z]{3,10}$').hasMatch(_cryptoCode)) {
      throw const ValidationException('رمزارز را انتخاب کنید.');
    }
    final quantity = AssetQuantity.tryParse(_quantityText.text);
    if (quantity == null) {
      throw const ValidationException(
        'مقدار مثبت با حداکثر شش رقم اعشار وارد کنید.',
      );
    }
    if (_rateText.text.trim().isNotEmpty &&
        (_rate == null || _rate!.value <= 0)) {
      throw const ValidationException(
        'نرخ معتبر وارد کنید یا فیلد را خالی بگذارید.',
      );
    }
    final rate = _rateText.text.trim().isEmpty ? null : _rate;
    await ref
        .read(obligationRepositoryProvider)
        .save(
          id: widget.row?.id,
          counterparty: _name.text,
          isReceivable: _receivable,
          assetKind: kind,
          currencyCode: _code,
          quantity: quantity,
          rate: rate,
          rateDate: rate == null ? null : _rateDate,
          isMarketRate: rate != null && _market,
          dueDate: _due,
          note: _note.text,
        );
  }

  @override
  Widget build(BuildContext context) {
    final format = DaramFormat.of(context);
    final kind = _assetKind;
    return RecordEditor(
      title: widget.row == null ? 'ثبت بدهی یا طلب' : 'ویرایش بدهی یا طلب',
      onSave: _fetching ? null : _save,
      fields: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            children: [
              ChoiceChip(
                label: const Text('بدهی'),
                selected: !_receivable,
                onSelected: (_) => setState(() => _receivable = false),
              ),
              ChoiceChip(
                label: const Text('طلب'),
                selected: _receivable,
                onSelected: (_) => setState(() => _receivable = true),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ChoiceChip(
                label: Text(format.unit.label),
                selected: kind == null,
                onSelected: _hasPayments || _fetching
                    ? null
                    : (_) => _switchKind(null),
              ),
              for (final item in AssetKind.values)
                ChoiceChip(
                  label: Text(item.label),
                  selected: kind == item,
                  onSelected: _hasPayments || _fetching
                      ? null
                      : (_) => _switchKind(item),
                ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _name,
            maxLength: 100,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(
              labelText: 'طرف حساب',
              counterText: '',
            ),
          ),
          const SizedBox(height: 12),
          if (kind == null)
            AmountField(
              controller: _amountText,
              unit: format.unit,
              onChanged: (amount) => _amount = amount,
            )
          else ...[
            if (kind == AssetKind.currency) ...[
              CurrencyPickerField(
                code: _currencyCode,
                enabled: !_fetching && !_hasPayments,
                onChanged: (currency) => setState(() {
                  if (currency.code != _currencyCode) {
                    _currencyCode = currency.code;
                    _clearRate();
                  }
                }),
              ),
              const SizedBox(height: 12),
            ],
            if (kind == AssetKind.crypto) ...[
              CryptoPickerField(
                symbol: _cryptoCode,
                enabled: !_fetching && !_hasPayments,
                onChanged: (coin) => setState(() {
                  if (coin.symbol != _cryptoCode) {
                    _cryptoCode = coin.symbol;
                    _clearRate();
                  }
                }),
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              controller: _quantityText,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              textDirection: TextDirection.ltr,
              textAlign: TextAlign.right,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9٠-٩۰-۹,٬٫.]')),
                LengthLimitingTextInputFormatter(25),
              ],
              decoration: InputDecoration(
                labelText: switch (kind) {
                  AssetKind.gold || AssetKind.silver => 'وزن به گرم',
                  AssetKind.currency => 'مقدار ارز',
                  AssetKind.crypto => 'مقدار رمزارز',
                },
              ),
            ),
            const SizedBox(height: 12),
            AbsorbPointer(
              absorbing: _fetching,
              child: AmountField(
                controller: _rateText,
                unit: format.unit,
                label: kind.hasCode
                    ? 'نرخ هر واحد (اختیاری)'
                    : 'نرخ هر گرم (اختیاری)',
                onChanged: (rate) => setState(() {
                  _rate = rate;
                  if (_market || _rateDate == null) {
                    _rateDate = CalendarDate.today().stored;
                  }
                  _market = false;
                  _quoteError = null;
                }),
              ),
            ),
            if (_rate != null && !_market) ...[
              const SizedBox(height: 8),
              JalaliDateField(
                value: CalendarDate.fromStored(_rateDate!),
                lastDate: CalendarDate.today(),
                label: 'تاریخ نرخ دستی',
                onChanged: (day) {
                  if (mounted) setState(() => _rateDate = day.stored);
                },
              ),
            ],
            if (_market && _rateDate != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '${_quoteSource == null ? 'نرخ زنده بازار' : 'نرخ زنده بازار · $_quoteSource'}'
                  ' · ${_quoteTime(format, _rateDate!)}',
                ),
              ),
            if (_quoteError case final error?)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  error,
                  style: TextStyle(color: context.daram.expense),
                ),
              ),
            const SizedBox(height: 8),
            if (_canFetch)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: OutlinedButton.icon(
                  onPressed: _fetching ? null : _fetchRate,
                  icon: const Icon(LucideIcons.refreshCw, size: 16),
                  label: Text(
                    _fetching ? 'در حال دریافت نرخ…' : 'دریافت نرخ از بازار',
                  ),
                ),
              ),
          ],
          const SizedBox(height: 12),
          if (_due case final due?)
            Row(
              children: [
                Expanded(
                  child: JalaliDateField(
                    label: 'سررسید',
                    value: due,
                    onChanged: (date) {
                      if (mounted) setState(() => _due = date);
                    },
                  ),
                ),
                IconButton(
                  tooltip: 'برداشتن سررسید',
                  onPressed: () => setState(() => _due = null),
                  icon: const Icon(LucideIcons.x),
                ),
              ],
            )
          else
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: () async {
                  final date = await showJalaliDatePicker(context);
                  if (date != null && mounted) setState(() => _due = date);
                },
                icon: const Icon(LucideIcons.calendarDays, size: 18),
                label: const Text('افزودن سررسید'),
              ),
            ),
          const SizedBox(height: 12),
          TextField(
            controller: _note,
            maxLength: 500,
            maxLines: 3,
            decoration: const InputDecoration(
              labelText: 'یادداشت (اختیاری)',
              counterText: '',
            ),
          ),
        ],
      ),
    );
  }
}

class _PaymentHistory extends ConsumerWidget {
  const _PaymentHistory({required this.id, required this.title});

  final String id;
  final String title;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final row = ref
        .watch(_obligationsProvider)
        .value
        ?.where((row) => row.id == id)
        .firstOrNull;
    final format = DaramFormat.of(context);
    final payments = ref.watch(_paymentsProvider(id));
    return DaramSheet(
      title: 'پرداخت‌ها',
      subtitle: title,
      actions: [
        if (row != null && !row.isSettled)
          Expanded(
            child: PrimaryButton(
              label: row.isReceivable ? 'ثبت دریافت' : 'ثبت پرداخت',
              onPressed: () =>
                  showRecordSheet(context, (_) => _PaymentEditor(row: row)),
            ),
          ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (row != null) ...[
            Text(
              row.isSettled
                  ? 'تسویه شده'
                  : row.isCash
                  ? 'مانده ${format.money.format(row.remaining)}'
                  : 'مانده ${_quantityText(format, row.remainingQuantity!, row.assetKind!, row.currencyCode)}',
            ),
            if (row.isCash && row.forgiven.value > 0)
              Text('بخشودگی ${format.money.format(row.forgiven)}')
            else if (row.isAsset && row.forgivenQuantityMicros > 0)
              Text(
                'بخشودگی ${_quantityText(format, row.forgivenQuantity!, row.assetKind!, row.currencyCode)}',
              ),
          ],
          const SizedBox(height: 8),
          payments.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (_, _) => TextButton(
              onPressed: () => ref.invalidate(_paymentsProvider(id)),
              child: const Text('تلاش دوباره برای خواندن پرداخت‌ها'),
            ),
            data: (rows) => rows.isEmpty
                ? const Text('پرداختی ثبت نشده است.')
                : Column(
                    children: [
                      for (final payment in rows)
                        _PaymentTile(row: row, payment: payment),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _PaymentTile extends ConsumerWidget {
  const _PaymentTile({required this.row, required this.payment});

  final Obligation? row;
  final ObligationPaymentRow payment;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final format = DaramFormat.of(context);
    final colors = context.daram;
    final isForgiveness = payment.kind == 'forgiveness';
    final isReceivable = row?.isReceivable == true;
    final actionLabel = isForgiveness
        ? 'بخشودگی'
        : (isReceivable ? 'دریافت' : 'پرداخت');
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        isForgiveness
            ? LucideIcons.badgePercent
            : (isReceivable
                  ? LucideIcons.arrowDownLeft
                  : LucideIcons.arrowUpRight),
        size: 20,
        color: isForgiveness
            ? colors.textSecondary
            : (isReceivable ? colors.income : colors.expense),
      ),
      title: payment.quantityMicros != null && row?.assetKind != null
          ? Text(
              _quantityText(
                format,
                AssetQuantity.fromMicros(payment.quantityMicros!),
                row!.assetKind!,
                row!.currencyCode,
              ),
            )
          : AmountText(Rial(payment.amountRial ?? 0)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(actionLabel),
          Text(format.dates.date(CalendarDate.fromStored(payment.paidOn))),
        ],
      ),
      trailing: IconButton(
        icon: const Icon(LucideIcons.trash2, size: 18),
        tooltip: isForgiveness ? 'حذف بخشودگی' : 'حذف پرداخت',
        onPressed: () {
          final repository = ref.read(obligationRepositoryProvider);
          confirmRecordDeletion(
            context,
            title: isForgiveness ? 'حذف بخشودگی' : 'حذف پرداخت',
            message: isForgiveness
                ? 'مبلغ این بخشودگی به مانده برمی‌گردد.'
                : 'مبلغ این پرداخت به مانده برمی‌گردد.',
            delete: () => repository.deletePayment(payment.id),
          );
        },
      ),
    );
  }
}

class _PaymentEditor extends ConsumerStatefulWidget {
  const _PaymentEditor({required this.row});

  final Obligation row;

  @override
  ConsumerState<_PaymentEditor> createState() => _PaymentEditorState();
}

class _PaymentEditorState extends ConsumerState<_PaymentEditor> {
  final _controller = TextEditingController();
  final _forgivenessController = TextEditingController();
  Rial? _amount;
  Rial? _forgiveness;
  CalendarDate _date = CalendarDate.today();

  @override
  void dispose() {
    _controller.dispose();
    _forgivenessController.dispose();
    super.dispose();
  }

  AssetQuantity? _tryParseAssetQuantity(TextEditingController controller) {
    final raw = controller.text.trim();
    if (raw.isEmpty) return null;
    return AssetQuantity.tryParse(raw);
  }

  AssetQuantity? _parseAssetQuantity(TextEditingController controller) {
    final raw = controller.text.trim();
    if (raw.isEmpty) return null;
    final parsed = AssetQuantity.tryParse(raw);
    if (parsed != null) return parsed;
    final normalized = PersianDigits.toLatin(
      raw,
    ).replaceAll(RegExp(r'[,٬]'), '').trim();
    if (RegExp(r'^0+(?:[.٫]0+)?$').hasMatch(normalized)) return null;
    throw const ValidationException(
      'مقدار مثبت با حداکثر شش رقم اعشار وارد کنید.',
    );
  }

  void _fillMax() {
    final row = widget.row;
    if (row.isCash) {
      final amount = row.remaining.value - (_forgiveness?.value ?? 0);
      _amount = amount > 0 ? Rial(amount) : Rial.zero;
      _controller.text = DaramFormat.of(context).money
          .format(_amount!, symbol: '');
      return;
    }
    final remaining = row.remainingQuantityMicros;
    final forgiveness = _tryParseAssetQuantity(_forgivenessController)?.micros ?? 0;
    final micros = remaining - forgiveness;
    if (micros <= 0) {
      _controller.text = '0';
    } else {
      _controller.text = AssetQuantity.fromMicros(micros).decimal;
    }
  }

  @override
  Widget build(BuildContext context) {
    final format = DaramFormat.of(context);
    final label = widget.row.isReceivable ? 'ثبت دریافت' : 'ثبت پرداخت';
    return RecordEditor(
      title: label,
      saveLabel: label,
      onSave: () async {
        final repository = ref.read(obligationRepositoryProvider);
        if (widget.row.isAsset) {
          final payment = _parseAssetQuantity(_controller);
          final forgiveness = _parseAssetQuantity(_forgivenessController);
          if (payment == null && forgiveness == null) {
            throw const ValidationException(
              'مقدار پرداخت یا بخشودگی باید بیشتر از صفر باشد.',
            );
          }
          await repository.recordAssetPayment(
            widget.row.id,
            payment: payment,
            forgiveness: forgiveness,
            date: _date,
          );
          return;
        }
        if (_controller.text.trim().isNotEmpty && _amount == null) {
          throw const ValidationException('مبلغ معتبر وارد کنید.');
        }
        if (_forgivenessController.text.trim().isNotEmpty &&
            _forgiveness == null) {
          throw const ValidationException('مبلغ بخشودگی معتبر وارد کنید.');
        }
        final amount = _amount == null || _amount!.isZero ? null : _amount;
        final forgiveness = _forgiveness == null || _forgiveness!.isZero
            ? null
            : _forgiveness;
        if (amount == null && forgiveness == null) {
          throw const ValidationException('مبلغ معتبر وارد کنید.');
        }
        await repository.recordPayment(
          widget.row.id,
          payment: amount,
          forgiveness: forgiveness,
          date: _date,
        );
      },
      fields: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.row.isCash)
            AmountField(
              controller: _controller,
              unit: format.unit,
              onChanged: (amount) => _amount = amount,
            )
          else
            TextField(
              controller: _controller,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              textDirection: TextDirection.ltr,
              textAlign: TextAlign.right,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9٠-٩۰-۹,٬٫.]')),
                LengthLimitingTextInputFormatter(25),
              ],
              decoration: InputDecoration(
                labelText: 'مقدار (${widget.row.unitLabel})',
              ),
            ),
          const SizedBox(height: 12),
          if (widget.row.isCash)
            AmountField(
              controller: _forgivenessController,
              unit: format.unit,
              label: 'بخشودگی یا تخفیف (اختیاری)',
              onChanged: (amount) => _forgiveness = amount,
            )
          else
            TextField(
              controller: _forgivenessController,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              textDirection: TextDirection.ltr,
              textAlign: TextAlign.right,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9٠-٩۰-۹,٬٫.]')),
                LengthLimitingTextInputFormatter(25),
              ],
              decoration: const InputDecoration(
                labelText: 'بخشودگی یا تخفیف (اختیاری)',
              ),
            ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              onPressed: _fillMax,
              icon: const Icon(LucideIcons.chevronsUp, size: 16),
              label: const Text('حداکثر مبلغ'),
            ),
          ),
          const SizedBox(height: 8),
          JalaliDateField(
            label: 'تاریخ پرداخت',
            value: _date,
            lastDate: CalendarDate.today(),
            onChanged: (date) {
              if (mounted) setState(() => _date = date);
            },
          ),
        ],
      ),
    );
  }
}
