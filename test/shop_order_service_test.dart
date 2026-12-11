import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/shop_order_service.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Synthetic M-PESA messages (formats as in the other tests).
const _plain = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
    'JOHN DOE 0712345678 on 14/11/26 at 9:15 AM';
const _masked = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
    'JOHN DOE 0712***678 on 14/11/26 at 9:15 AM';
const _intl = 'SJK1ABCD23 Confirmed. Ksh50.00 received from JOHN DOE '
    '254712345678 on 1/1/26 at 8:00 AM.';
const _maskedIntl = 'SJK1ABCD23 Confirmed. Ksh50.00 received from '
    '2547******678 JOHN DOE on 1/1/26 at 8:00 AM.';

void main() {
  group('replacePayerNumber', () {
    test('plain number is replaced by the recipient', () {
      final out =
          ShopOrderService.replacePayerNumber(_plain, '0712345678', '0798765432');
      expect(out, contains('JOHN DOE 0798765432 on 14/11/26'));
      expect(out, isNot(contains('0712345678')));
      expect(extract9DigitNumber(out), 798765432);
    });

    test('masked number is replaced by the recipient', () {
      final out = ShopOrderService.replacePayerNumber(
          _masked, '0712345678', '0110000001');
      expect(out, contains('JOHN DOE 0110000001 on'));
      expect(out, isNot(contains('***')));
      expect(extract9DigitNumber(out), 110000001);
    });

    test('254 and masked 254 forms are replaced', () {
      expect(
        extract9DigitNumber(ShopOrderService.replacePayerNumber(
            _intl, '0712345678', '0798765432')),
        798765432,
      );
      final masked = ShopOrderService.replacePayerNumber(
          _maskedIntl, '0712345678', '0798765432');
      expect(masked, contains('from 0798765432 JOHN DOE'));
      expect(extract9DigitNumber(masked), 798765432);
    });

    test('a single number that does not look like the payer is still replaced',
        () {
      final out =
          ShopOrderService.replacePayerNumber(_plain, '0700000000', '0798765432');
      expect(extract9DigitNumber(out), 798765432);
    });

    test('M-PESA code, amount and date are left alone', () {
      final out =
          ShopOrderService.replacePayerNumber(_plain, '0712345678', '0798765432');
      expect(getMpesaCode(out), 'SJK1ABC234');
      expect(getAmount(out), 50);
      expect(out, contains('14/11/26 at 9:15 AM'));
    });

    test('no number in the SMS: the recipient is added', () {
      const body = 'SJK1ABC234 Confirmed. You have received Ksh50.00 from '
          'JOHN DOE on 14/11/26 at 9:15 AM';
      final out =
          ShopOrderService.replacePayerNumber(body, '0712345678', '0798765432');
      expect(extract9DigitNumber(out), 798765432);
    });
  });

  group('samePhone', () {
    test('full and masked forms match the full number', () {
      for (final shown in [
        '0712345678',
        '254712345678',
        '0712***678',
        '2547******678',
        '254712***678',
      ]) {
        expect(ShopOrderService.samePhone(shown, '254712345678'), isTrue,
            reason: shown);
      }
    });

    test('a different number does not match', () {
      expect(ShopOrderService.samePhone('0712***679', '0712345678'), isFalse);
      expect(ShopOrderService.samePhone('0713***678', '0712345678'), isFalse);
      expect(ShopOrderService.samePhone('0712345679', '0712345678'), isFalse);
      // Too little is visible to tell.
      expect(ShopOrderService.samePhone('07*******78', '0712345678'), isFalse);
    });

    test('the payer is found among several numbers', () {
      const body = 'SJK1ABC234 Confirmed. Ksh50.00 received from JOHN DOE '
          '0712***678 for account 0799111222 on 14/11/26';
      final out =
          ShopOrderService.replacePayerNumber(body, '0712345678', '0798765432');
      expect(out, contains('JOHN DOE 0798765432 for account 0799111222'));
    });
  });

  group('payerHintOf', () {
    test('returns the payer number as shown, in 0 form', () {
      expect(ShopOrderService.payerHintOf(_plain), '0712345678');
      expect(ShopOrderService.payerHintOf(_masked), '0712***678');
      expect(ShopOrderService.payerHintOf(_intl), '0712345678');
      expect(ShopOrderService.payerHintOf(_maskedIntl), '07******678');
    });

    test('null when the SMS has no number', () {
      expect(
        ShopOrderService.payerHintOf(
            'SJK1ABC234 Confirmed. Ksh50.00 received from JOHN DOE'),
        isNull,
      );
    });
  });

  group('server trouble', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('a claim that timed out is asked again and still delivers the order',
        () async {
      await ShopOrderService.rememberShopEnabled(true);
      final backend = _FakeBackend(slowClaims: 1);
      final match = await ShopOrderService(backend: backend)
          .matchIncoming(_plain, 'SJK1ABC234');
      expect(backend.claims, 2);
      expect(match?.order.recipient, '0798765432');
    });

    test('an unreachable server is not asked again for every payment',
        () async {
      final backend = _FakeBackend(configFails: true);
      final service = ShopOrderService(backend: backend);
      await service.shopPaymentsEnabled();
      await service.shopPaymentsEnabled();
      expect(backend.configChecks, 1);
    });
  });
}

class _FakeBackend extends BackendService {
  _FakeBackend({this.slowClaims = 0, this.configFails = false});

  final int slowClaims;
  final bool configFails;
  int claims = 0;
  int configChecks = 0;

  @override
  Future<Map<String, dynamic>> get(String endpoint) async {
    configChecks++;
    return configFails
        ? {'success': false, 'message': 'offline'}
        : {
            'success': true,
            'data': {'configured': true, 'enabled': true},
          };
  }

  @override
  Future<Map<String, dynamic>> post(String endpoint,
      {Map<String, dynamic>? body}) async {
    if (endpoint.contains('shop/claim')) {
      if (claims++ < slowClaims) {
        await Future<void>.delayed(const Duration(seconds: 9));
      }
      return {
        'success': true,
        'data': {
          'order': {
            'id': 'order-1',
            'recipientPhone': '0798765432',
            'payerPhone': '0712345678',
          },
        },
      };
    }
    return {'success': true};
  }
}
