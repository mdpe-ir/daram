import 'package:daram/app/app_providers.dart';
import 'package:daram/app/theme/daram_theme.dart';
import 'package:daram/features/settings/presentation/about_screen.dart';
import 'package:daram/features/settings/presentation/project_links_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

void main() {
  testWidgets('project links open the channel, repository and issue form', (
    tester,
  ) async {
    final opened = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: DaramTheme.dark(),
        home: Scaffold(
          body: Directionality(
            textDirection: TextDirection.rtl,
            child: SizedBox(
              width: 320,
              child: ProjectLinksCard(
                openLink: (uri) async {
                  opened.add(uri.toString());
                  return opened.length < 3;
                },
              ),
            ),
          ),
        ),
      ),
    );
    for (final label in ['کانال تلگرام', 'پروژه در گیت‌هاب', 'گزارش مشکل']) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    expect(opened, [
      'https://t.me/MdDaily',
      'https://github.com/mdpe-ir/daram',
      'https://github.com/mdpe-ir/daram/issues/new',
    ]);
    expect(find.text('کپی لینک'), findsOneWidget);
  });

  testWidgets('About shows the package version name and build code', (
    tester,
  ) async {
    final info = PackageInfo(
      appName: 'DARAM',
      packageName: 'ir.daram.daram',
      version: '1.2.3',
      buildNumber: '42',
      buildSignature: '',
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [packageInfoProvider.overrideWith((ref) async => info)],
        child: MaterialApp(theme: DaramTheme.dark(), home: const AboutScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('DARAM · 1.2.3 (42)'), findsOneWidget);
    expect(find.text('نسخه ۱.۲.۳ · کد ساخت ۴۲'), findsOneWidget);
    expect(find.textContaining('Md Daily'), findsWidgets);
    expect(find.text('کانال تلگرام'), findsOneWidget);
    expect(find.text('گزارش مشکل'), findsOneWidget);
    expect(find.text('پروژه در گیت‌هاب'), findsOneWidget);
    await tester.scrollUntilVisible(find.textContaining('جدول اقساط'), 220);
    expect(find.textContaining('جدول اقساط'), findsOneWidget);
    expect(find.textContaining('همهٔ سرشماره‌ها'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.textContaining('متن کامل پیامک‌های مالی'),
      250,
    );
    expect(find.textContaining('فقط نام پذیرنده'), findsOneWidget);
    expect(find.textContaining('سرویس هوش مصنوعی'), findsWidgets);
    expect(find.textContaining('فاز یک'), findsNothing);
  });
}
