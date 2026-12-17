import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:meta/meta.dart';

import '../../../app/app_providers.dart';
import '../../../core/errors/app_exception.dart';
import '../../settings/domain/app_settings.dart';
import '../domain/market_quote.dart';

@immutable
final class AssetRateRefreshState {
  const AssetRateRefreshState({
    this.refreshing = false,
    this.lastUpdatedAt,
    this.lastUpdatedCount = 0,
    this.error,
  });

  final bool refreshing;
  final DateTime? lastUpdatedAt;
  final int lastUpdatedCount;
  final String? error;

  AssetRateRefreshState copyWith({
    bool? refreshing,
    DateTime? lastUpdatedAt,
    int? lastUpdatedCount,
    String? error,
    bool clearError = false,
  }) => AssetRateRefreshState(
    refreshing: refreshing ?? this.refreshing,
    lastUpdatedAt: lastUpdatedAt ?? this.lastUpdatedAt,
    lastUpdatedCount: lastUpdatedCount ?? this.lastUpdatedCount,
    error: clearError ? null : (error ?? this.error),
  );
}

final assetRateRefreshProvider =
    NotifierProvider<AssetRateRefreshController, AssetRateRefreshState>(
      AssetRateRefreshController.new,
    );

/// Refreshes market-linked asset and obligation rates on demand or when stale.
///
/// Periodic scheduling lives on the app shell widget lifecycle so timers are
/// always bound to a mounted widget tree.
class AssetRateRefreshController extends Notifier<AssetRateRefreshState> {
  Future<int>? _inFlight;

  @override
  AssetRateRefreshState build() => const AssetRateRefreshState();

  /// Refreshes market-linked rates if any holding is older than the configured
  /// interval (or if [force] is true). Silently ignores failures in background.
  Future<void> refreshIfStale({bool force = false}) async {
    if (_inFlight != null) return;
    final settings =
        ref.read(settingsControllerProvider).value ??
        const AppSettings.defaults();
    final intervalMinutes = settings.marketRefreshMinutes;
    if (!force && intervalMinutes <= 0) return;

    try {
      final assets = await ref.read(assetRepositoryProvider).list();
      final obligations = await ref.read(obligationRepositoryProvider).list();
      final market = ref.read(marketPriceServiceProvider);
      final assetTargets = assets.where(
        (asset) =>
            asset.isMarketRate &&
            market.supports(asset.kind, asset.currencyCode),
      );
      final obligationTargets = obligations.where(
        (item) =>
            item.isAsset &&
            item.isMarketRate &&
            market.supports(item.assetKind!, item.currencyCode),
      );
      if (assetTargets.isEmpty && obligationTargets.isEmpty) return;

      final cutoff = DateTime.now().toUtc().subtract(
        Duration(minutes: intervalMinutes > 0 ? intervalMinutes : 15),
      );
      final stale =
          force ||
          assetTargets.any(
            (asset) => asset.rateDate == null || asset.rateDate!.isBefore(cutoff),
          ) ||
          obligationTargets.any(
            (item) => item.rateDate == null || item.rateDate!.isBefore(cutoff),
          );
      if (!stale) return;
      await refreshNow(forceRefresh: true, includeUnrated: false, silent: true);
    } on Object {
      // Background refresh must never crash or disturb the UI.
    }
  }

  /// Fetches fresh market rates once and updates all market-linked assets.
  ///
  /// When [includeUnrated] is true (manual refresh), supported assets that do
  /// not yet have a rate are populated as well; manual rates are never
  /// overwritten.
  Future<int> refreshNow({
    bool forceRefresh = true,
    bool includeUnrated = true,
    bool silent = false,
  }) {
    final running = _inFlight;
    if (running != null) return running;
    final task = _runRefresh(
      forceRefresh: forceRefresh,
      includeUnrated: includeUnrated,
      silent: silent,
    ).whenComplete(() {
      _inFlight = null;
    });
    _inFlight = task;
    return task;
  }

  Future<int> _runRefresh({
    required bool forceRefresh,
    required bool includeUnrated,
    required bool silent,
  }) async {
    state = state.copyWith(refreshing: true, clearError: true);
    try {
      final assetRepo = ref.read(assetRepositoryProvider);
      final obligationRepo = ref.read(obligationRepositoryProvider);
      final market = ref.read(marketPriceServiceProvider);
      final assets = await assetRepo.list();
      final obligations = await obligationRepo.list();
      final assetTargets = assets
          .where(
            (asset) =>
                (asset.isMarketRate ||
                    (includeUnrated && asset.rateRial == null)) &&
                market.supports(asset.kind, asset.currencyCode),
          )
          .toList();
      final obligationTargets = obligations
          .where(
            (item) =>
                item.isAsset &&
                (item.isMarketRate ||
                    (includeUnrated && item.rateRial == null)) &&
                market.supports(item.assetKind!, item.currencyCode),
          )
          .toList();

      if (assetTargets.isEmpty && obligationTargets.isEmpty) {
        state = state.copyWith(
          refreshing: false,
          lastUpdatedAt: DateTime.now().toUtc(),
          lastUpdatedCount: 0,
        );
        return 0;
      }

      final MarketSnapshot snapshot = await market.snapshot(
        forceRefresh: forceRefresh,
      );
      var updated = 0;
      for (final asset in assetTargets) {
        final quote = market.quoteFromSnapshot(
          snapshot,
          asset.kind,
          code: asset.currencyCode,
        );
        if (quote == null) continue;
        await assetRepo.save(
          id: asset.id,
          name: asset.name,
          kind: asset.kind,
          currencyCode: asset.currencyCode,
          quantity: asset.quantity,
          rate: quote.rate,
          rateDate: quote.updatedAt,
          isMarketRate: true,
        );
        updated++;
      }
      for (final item in obligationTargets) {
        final quote = market.quoteFromSnapshot(
          snapshot,
          item.assetKind!,
          code: item.currencyCode,
        );
        if (quote == null) continue;
        await obligationRepo.save(
          id: item.id,
          counterparty: item.counterparty,
          isReceivable: item.isReceivable,
          assetKind: item.assetKind,
          currencyCode: item.currencyCode,
          quantity: item.quantity,
          rate: quote.rate,
          rateDate: quote.updatedAt,
          isMarketRate: true,
          dueDate: item.dueDate,
          note: item.note,
        );
        updated++;
      }

      state = state.copyWith(
        refreshing: false,
        lastUpdatedAt: DateTime.now().toUtc(),
        lastUpdatedCount: updated,
      );
      return updated;
    } on AppException catch (error) {
      state = state.copyWith(
        refreshing: false,
        error: silent ? null : error.message,
      );
      if (!silent) rethrow;
      return 0;
    } on Object {
      const msg = 'به‌روزرسانی نرخ‌ها از بازار انجام نشد.';
      state = state.copyWith(refreshing: false, error: silent ? null : msg);
      if (!silent) throw const ValidationException(msg);
      return 0;
    }
  }
}
