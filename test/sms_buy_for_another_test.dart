import 'package:bsat/services/sms_buy_for_another.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late DateTime now;
  late SmsBuyForAnother service;

  setUp(() {
    SharedPreferences.setMockInitialValues({SmsBuyForAnother.enabledKey: true});
    now = DateTime(2026, 11, 26, 9);
    service = SmsBuyForAnother(clock: () => now);
  });

  const paidFull =
      'TKQ1AB2CD3 Confirmed. Ksh20.00 received from JOHN DOE 0711222333 '
      'on 26/11/26 at 9:05 AM. New Account balance is Ksh500.00.';
  const paidMasked =
      'TKQ1AB2CD3 Confirmed. Ksh20.00 received from 2547******333 JOHN DOE '
      'on 26/11/26 at 9:05 AM.';

  group('reading the request', () {
    test('the one other number in a short text', () {
      expect(SmsBuyForAnother.recipientIn('0722 000 111', '+254711222333'),
          isNull, reason: 'spaced digits are not one number');
      expect(SmsBuyForAnother.recipientIn('Buy for 0722000111', '0711222333'),
          '0722000111');
      expect(SmsBuyForAnother.recipientIn('254722000111', '+254711222333'),
          '0722000111');
      expect(
          SmsBuyForAnother.recipientIn('+254722000111 pls', '0711222333'),
          '0722000111');
    });

    test('not a request: own number, two numbers, a receipt, a long text',
        () {
      expect(SmsBuyForAnother.recipientIn('0711222333', '+254711222333'),
          isNull);
      expect(
          SmsBuyForAnother.recipientIn(
              '0722000111 or 0733000222', '0711222333'),
          isNull);
      expect(
          SmsBuyForAnother.recipientIn(
              'TKQ1AB2CD3 0722000111', '0711222333'),
          isNull);
      expect(
          SmsBuyForAnother.recipientIn(
              'Hello, yesterday I bought a bundle and it did not arrive, '
              'my other line is 0722000111, kindly check', '0711222333'),
          isNull);
    });
  });

  test('a payment from the texter goes to the texted number, once', () async {
    expect(await service.remember('+254711222333', 'Buy for 0722000111'),
        '0722000111');
    final applied = await service.applyTo(paidFull);
    expect(applied?.recipient, '0722000111');
    expect(applied?.body, contains('JOHN DOE 0722000111'));
    expect(applied?.body, isNot(contains('0711222333')));
    expect(await service.applyTo(paidFull), isNull, reason: 'used up');
  });

  test('a masked payer is matched when only one request fits', () async {
    await service.remember('0711222333', '0722000111');
    final applied = await service.applyTo(paidMasked);
    expect(applied?.recipient, '0722000111');
    expect(applied?.body, contains('from 0722000111 JOHN DOE'));
  });

  test('a masked payer fitting two requests goes nowhere new', () async {
    await service.remember('0711222333', '0722000111');
    await service.remember('0712555333', '0733000222'); // also 07…333
    expect(await service.applyTo(paidMasked), isNull);
    // The full-number payment still finds its own request.
    expect((await service.applyTo(paidFull))?.recipient, '0722000111');
  });

  test('the newest request counts, and requests expire', () async {
    await service.remember('0711222333', '0722000111');
    await service.remember('0711222333', '0733000222');
    expect((await service.applyTo(paidFull))?.recipient, '0733000222');

    await service.remember('0711222333', '0722000111');
    now = now.add(SmsBuyForAnother.validFor + const Duration(minutes: 1));
    expect(await service.applyTo(paidFull), isNull);
  });

  test('nothing changes while the switch is off', () async {
    await service.remember('0711222333', '0722000111');
    await SmsBuyForAnother.setEnabled(false);
    expect(await service.applyTo(paidFull), isNull);
  });
}
