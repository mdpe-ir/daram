import 'package:daram/features/chat/presentation/chat_activity.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('one compact RTL summary reveals thinking and failed steps', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Directionality(
            textDirection: TextDirection.rtl,
            child: SizedBox(
              width: 280,
              child: ChatActivity(
                thinking: 'بررسی رسیدها',
                steps: ['جست‌وجوی پیامک‌ها: انجام شد', 'محاسبه: ناموفق'],
              ),
            ),
          ),
        ),
      ),
    );
    final title = find.text('۲ مرحله، ۱ ناموفق');
    expect(title, findsOneWidget);
    expect(find.text('بررسی رسیدها'), findsNothing);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.text('محاسبه: ناموفق'), findsOneWidget);
    expect(find.text('بررسی رسیدها'), findsOneWidget);
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(find.text('محاسبه: ناموفق'), findsNothing);
  });

  testWidgets('long live history stays bounded on small screens', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 220,
            child: ChatActivity(
              live: true,
              status: 'در حال بررسی پیامک‌ها…',
              steps: List.filled(50, 'جست‌وجو: انجام شد'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('در حال بررسی پیامک‌ها…'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(ChatActivity)).height, lessThan(400));
  });
}
