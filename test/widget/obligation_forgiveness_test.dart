import 'package:daram/app/app_providers.dart';
import 'package:daram/app/theme/daram_theme.dart';
import 'package:daram/core/money/rial.dart';
import 'package:daram/data/database/app_database.dart';
import 'package:daram/features/assets/domain/asset_quantity.dart';
import 'package:daram/features/obligations/presentation/obligations_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<ProviderContainer> pumpObligations(
    WidgetTester tester, {
    Rial? amount,
    AssetKind? assetKind,
    AssetQuantity? quantity,
  }) async {
    tester.view.physicalSize = const Size(393, 851);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final db = AppDatabase.memory();
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    await container
        .read(obligationRepositoryProvider)
        .save(
          counterparty: 'رضا',
          isReceivable: false,
          amount: amount,
          assetKind: assetKind,
          quantity: quantity,
        );

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: DaramTheme.dark(),
          home: const Scaffold(body: ObligationsSection()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> enterField(
    WidgetTester tester,
    String label,
    String value,
  ) async {
    final field = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.decoration?.labelText == label,
    );
    await tester.ensureVisible(field);
    await tester.enterText(field, value);
    await tester.pump();
  }

  Future<void> openPaymentEditor(WidgetTester tester) async {
    await tester.ensureVisible(find.text('پرداخت‌ها'));
    await tester.tap(find.text('پرداخت‌ها'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ثبت پرداخت'));
    await tester.pumpAndSettle();
  }

  testWidgets('records payment and forgiveness and shows both in history', (
    tester,
  ) async {
    await pumpObligations(tester, amount: Rial.fromToman(75000000));
    await openPaymentEditor(tester);

    await enterField(tester, 'مبلغ', '۷۰۰۰۰۰۰۰');
    await enterField(tester, 'بخشودگی یا تخفیف (اختیاری)', '۵۰۰۰۰۰۰');
    final save = find.widgetWithText(TextButton, 'ثبت پرداخت').last;
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(find.text('تسویه شده'), findsOneWidget);
    expect(find.text('بخشودگی'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('max amount button subtracts the entered forgiveness', (
    tester,
  ) async {
    await pumpObligations(tester, amount: Rial.fromToman(10000000));
    await openPaymentEditor(tester);

    await enterField(tester, 'بخشودگی یا تخفیف (اختیاری)', '۲۰۰۰۰۰۰');
    await tester.ensureVisible(find.text('حداکثر مبلغ'));
    await tester.tap(find.text('حداکثر مبلغ'));
    await tester.pump();

    final paymentField = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.decoration?.labelText == 'مبلغ',
    );
    expect(
      tester.widget<TextField>(paymentField).controller?.text,
      '۸,۰۰۰,۰۰۰',
    );
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'asset payment and forgiveness support max amount, history and delete label',
    (tester) async {
      await pumpObligations(
        tester,
        assetKind: AssetKind.gold,
        quantity: AssetQuantity.tryParse('10')!,
      );
      await openPaymentEditor(tester);

      await enterField(tester, 'بخشودگی یا تخفیف (اختیاری)', '1.5');
      await tester.ensureVisible(find.text('حداکثر مبلغ'));
      await tester.tap(find.text('حداکثر مبلغ'));
      await tester.pump();

      final paymentField = find.byWidgetPredicate(
        (widget) =>
            widget is TextField && widget.decoration?.labelText == 'مقدار (گرم)',
      );
      expect(
        tester.widget<TextField>(paymentField).controller?.text,
        '8.5',
      );
      await enterField(tester, 'مقدار (گرم)', '7');
      final save = find.widgetWithText(TextButton, 'ثبت پرداخت').last;
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();

      expect(find.text('بخشودگی'), findsWidgets);
      expect(find.byTooltip('حذف بخشودگی'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
}
