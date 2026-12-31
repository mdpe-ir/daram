import 'dart:convert';

import 'package:daram/features/sms/data/sms_inbox.dart';
import 'package:daram/features/sms/data/sms_search.dart';
import 'package:daram/features/sms/domain/sms_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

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
      ('LOGIN', 'کد ورود: 765432\nپرداخت ۳۵۰ هزار تومان'),
      ('09123456789', 'سفارش اسنپ 350000 تومان https://example.com/123456'),
      ('OTHER', 'خرید کتاب 200 تومان\nکد پیگیری: 454545'),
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
  TestWidgetsFlutterBinding.ensureInitialized();
  test('transaction reference codes stay available to the model', () async {
    final result = await SmsSearch(SearchInbox()).query({'sender': 'OTHER'});
    expect(
      (result['results'] as List).single['template'],
      'خرید کتاب 200 تومان\nکد پیگیری: 454545',
    );
  });
  test('message lookup requires permission before accessing a body', () async {
    const channel = MethodChannel('ir.daram.daram/sms');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'hasPermission' ? false : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await SmsInbox().message('1-123');
    expect(calls, isNot(contains('message')));
  });
  test('shared masking handles bare links and alphabetic passcodes', () {
    SmsShape shape(String body) => SmsShape(
      InboxSms(id: 'a', sender: 'BANK', body: body, date: DateTime.utc(2020)),
    );
    expect(
      shape('پرداخت 200 تومان pay.app/SecretToken').template,
      isNot(contains('SecretToken')),
    );
    expect(shape('Passcode: ABCDEF\nپرداخت 200 تومان').isAuthentication, true);
  });
  test(
    'search all senders by amount, retain ties and only safe payment context',
    () async {
      final inbox = SearchInbox();
      final search = SmsSearch(inbox);
      final result = await search.query({'amount_rial': 3500000});
      expect(result['results'], hasLength(2));
      final json = jsonEncode(result);
      expect(json, contains('اسنپ فود'));
      expect(
        json,
        contains('سفارش اسنپ 350000 تومان https://example.com/123456'),
      );
      for (final value in [
        '765432',
        '۱۲3٤۵۶',
        '603799',
        '09123456789',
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
