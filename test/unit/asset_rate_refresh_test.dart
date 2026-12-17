import 'package:daram/app/app_providers.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/assets/domain/asset_quantity.dart';
import 'package:daram/features/market/data/asset_rate_refresh_controller.dart';
import 'package:daram/features/market/data/market_price_service.dart';
import 'package:daram/features/market/data/price_provider.dart';
import 'package:daram/features/market/domain/market_quote.dart';
import 'package:daram/features/market/domain/market_symbols.dart';
import 'package:daram/features/settings/data/settings_repository.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/test_key_store.dart';

class _FakePriceProvider implements PriceProvider {
  @override
  String get name => 'fake';

  @override
  Future<List<MarketQuote>> fetch(Dio dio) async => [
    MarketQuote(
      kind: MarketAssetKind.fiat,
      symbol: 'USD',
      priceRial: Rial(800000),
      sellRial: Rial(810000),
      updatedAt: DateTime.utc(2026, 12, 5, 12),
      source: 'fake',
    ),
    MarketQuote(
      kind: MarketAssetKind.goldGram,
      symbol: goldGramSymbol,
      priceRial: Rial(55000000),
      updatedAt: DateTime.utc(2026, 12, 5, 12),
      source: 'fake',
    ),
  ];
}

void main() {
  test(
    'refreshNow updates market assets and market obligations while keeping manual rates',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'settings.onboarding_complete': true,
      });
      final prefs = await SharedPreferences.getInstance();
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final settingsRepo = SettingsRepository(prefs, TestKeyStore());
      final market = MarketPriceService(
        Dio(),
        providers: [_FakePriceProvider()],
      );

      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          settingsRepositoryProvider.overrideWithValue(settingsRepo),
          marketPriceServiceProvider.overrideWithValue(market),
        ],
      );
      addTearDown(container.dispose);
      await container.read(settingsControllerProvider.future);

      final assetRepo = container.read(assetRepositoryProvider);
      await assetRepo.save(
        name: 'دلار بازار',
        kind: AssetKind.currency,
        currencyCode: 'USD',
        quantity: AssetQuantity.tryParse('100')!,
        rate: Rial(700000),
        rateDate: DateTime.utc(2026, 12, 1),
        isMarketRate: true,
      );
      await assetRepo.save(
        name: 'طلای دستی',
        kind: AssetKind.gold,
        quantity: AssetQuantity.tryParse('2')!,
        rate: Rial(40000000),
        rateDate: DateTime.utc(2026, 12, 1),
        isMarketRate: false,
      );

      final obligationRepo = container.read(obligationRepositoryProvider);
      await obligationRepo.save(
        counterparty: 'علی',
        isReceivable: true,
        assetKind: AssetKind.currency,
        currencyCode: 'USD',
        quantity: AssetQuantity.tryParse('50')!,
        rate: Rial(700000),
        rateDate: DateTime.utc(2026, 12, 1),
        isMarketRate: true,
      );

      final updated = await container
          .read(assetRateRefreshProvider.notifier)
          .refreshNow(forceRefresh: true, includeUnrated: true);

      expect(updated, 2);
      final assets = await assetRepo.list();
      final usdAsset = assets.singleWhere((a) => a.name == 'دلار بازار');
      final manualGold = assets.singleWhere((a) => a.name == 'طلای دستی');
      expect(usdAsset.rateRial, Rial(810000));
      expect(manualGold.rateRial, Rial(40000000));

      final obligations = await obligationRepo.list();
      expect(obligations.single.rateRial, Rial(810000));
    },
  );
}
