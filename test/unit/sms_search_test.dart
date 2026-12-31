import 'dart:convert';

import 'package:daram/features/sms/data/sms_inbox.dart';
import 'package:daram/features/sms/data/sms_search.dart';
import 'package:daram/features/sms/domain/sms_message.dart';
import 'package:flutter_test/flutter_test.dart';

class SearchInbox extends SmsInbox {
  bool allowed = true;
  int reads = 0;
  final date = DateTime.utc(2020);
  @override
  Future<bool> hasPermission() async => allowed;
  @override
  Stream<InboxSms> readRange(DateTime since, DateTime until) async* {
    reads++;
    for (final (sender, body) in [
      (
        'BANK',
        'رمز پویا: ۱۲3٤۵۶\nپذیرنده: اسنپ فود\nمبلغ: ۳۵۰٬۰۰۰ تومان\nکارت 6037999999999999',
      ),
      ('LOGIN', 'کد ورود: 123456\nپرداخت ۳۵۰ هزار تومان'),
      ('09123456789', 'سفارش اسنپ 350000 تومان https://example.com/123456'),
      ('OTHER', 'خرید کتاب 200 تومان'),
      (
        'KESHAVARZI',
        'رمز دوم ۹۸۷۶۵۴ برای خرید از پذیرندهٔ اسنپ‌فود به مبلغ ۲۵۰٬۰۰۰ تومان',
      ),
      ('FRIEND', 'امشب اسنپ بگیر'),
    ]) {
      yield InboxSms(id: sender, sender: sender, body: body, date: date);
    }
  }
}

void main() {
  test(
    'search all senders by amount, retain ties and only safe payment context',
    () async {
      final inbox = SearchInbox();
      final search = SmsSearch(inbox);
      final result = await search.query({'amount_rial': 3500000});
      expect(result['results'], hasLength(2));
      final json = jsonEncode(result);
      expect(json, contains('اسنپ فود'));
      for (final value in [
        '123456',
        '۱۲3٤۵۶',
        '603799',
        '09123456789',
        'example.com',
        'LOGIN',
        'رمز',
      ]) {
        expect(json, isNot(contains(value)));
      }
      expect(
        (await search.query({
          'keywords': 'اسنپ',
          'sender': 'bank',
          'from': inbox.date.toIso8601String(),
          'until': inbox.date.toIso8601String(),
        }))['results'],
        hasLength(1),
      );
      expect(
        (await search.query({'keywords': 'اسنپ'}))['results'],
        hasLength(3),
      );
      final inline = await search.query({'amount_rial': 2500000});
      expect(
        (inline['results'] as List).single['payment_request_merchant'],
        'اسنپ فود',
      );
      expect((await search.query({'from': '2025-01-01'}))['results'], isEmpty);
    },
  );
  test('reject invalid or unauthorized searches without reading', () async {
    final inbox = SearchInbox();
    final search = SmsSearch(inbox);
    for (final filters in <Map<String, Object?>>[
      {},
      {'amount_rial': -1},
      {'from': 'bad'},
      {'keywords': '123456'},
    ]) {
      expect((await search.query(filters))['ok'], false);
    }
    inbox.allowed = false;
    expect((await search.query({'sender': 'BANK'}))['ok'], false);
    expect(inbox.reads, 0);
  });
}
