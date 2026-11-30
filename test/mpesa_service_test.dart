import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/mpesa_service.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Records calls and answers from a script instead of the network.
class FakeBackend extends BackendService {
  final List<String> calls = [];
  final Map<String, List<Map<String, dynamic>>> answers;

  FakeBackend(this.answers);

  Map<String, dynamic> _next(String key) {
    calls.add(key);
    final queue = answers[key];
    if (queue == null || queue.isEmpty) {
      return {'success': false, 'message': 'no answer', 'statusCode': 500};
    }
    return queue.length == 1 ? queue.first : queue.removeAt(0);
  }

  @override
  Future<Map<String, dynamic>> get(String endpoint) async =>
      _next('GET $endpoint');

  @override
  Future<Map<String, dynamic>> post(String endpoint,
          {Map<String, dynamic>? body}) async =>
      _next('POST $endpoint ${body ?? ''}'.trim());

  @override
  Future<Map<String, dynamic>> put(String endpoint,
          {Map<String, dynamic>? body}) async =>
      _next('PUT $endpoint');
}

Map<String, dynamic> ok(Map<String, dynamic> data) =>
    {'success': true, 'data': data, 'statusCode': 200};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('normalizePhone', () {
    test('accepts Safaricom formats', () {
      expect(MpesaService.normalizePhone('0712345678'), '254712345678');
      expect(MpesaService.normalizePhone('0112 345 678'), '254112345678');
      expect(MpesaService.normalizePhone('+254712345678'), '254712345678');
      expect(MpesaService.normalizePhone('254-712-345-678'), '254712345678');
      expect(MpesaService.normalizePhone('712345678'), '254712345678');
    });
    test('rejects other numbers', () {
      expect(MpesaService.normalizePhone('0812345678'), isNull);
      expect(MpesaService.normalizePhone('071234567'), isNull);
      expect(MpesaService.normalizePhone(''), isNull);
    });
  });

  test('startSubscription sends normalized phone and remembers it', () async {
    final backend = FakeBackend({
      'POST /api/mpesa/subscription/stk {planId: 3, phone: 254712345678}': [
        ok({'success': true, 'paymentId': 'p1'})
      ],
    });
    final s = MpesaService(backend: backend);
    final r = await s.startSubscription(planId: 3, phone: '+254 712 345 678');
    expect(r, {'success': true, 'paymentId': 'p1'});
    expect(await s.lastUsedPhone(), '0712345678');
  });

  test('startSubscription explains sign-in and old-server errors', () async {
    final s = MpesaService(
        backend: FakeBackend({
      'POST /api/mpesa/subscription/stk {planId: 3, phone: 254712345678}': [
        {'success': false, 'message': 'No token', 'statusCode': 401},
        {'success': false, 'message': 'x', 'statusCode': 404},
      ],
    }));
    expect(
        (await s.startSubscription(planId: 3, phone: '0712345678'))['message'],
        contains('Sign in'));
    expect(
        (await s.startSubscription(planId: 3, phone: '0712345678'))['message'],
        contains('not available yet'));
    expect(
        (await s.startSubscription(planId: 3, phone: '0812345678'))['message'],
        contains('valid Safaricom'));
  });

  test('waitForPayment returns cancelled after pending', () async {
    final backend = FakeBackend({
      'GET /api/mpesa/payments/p1': [
        ok({
          'payment': {
            'id': 'p1',
            'purpose': 'subscription',
            'status': 'pending'
          }
        }),
        ok({
          'payment': {
            'id': 'p1',
            'purpose': 'subscription',
            'status': 'cancelled'
          }
        }),
      ],
    });
    final r = await MpesaService(backend: backend)
        .waitForPayment('p1', interval: Duration.zero);
    expect(r.state, MpesaPaymentState.cancelled);
    expect(backend.calls.where((c) => c.startsWith('GET')).length, 2);
    expect(backend.calls.any((c) => c.contains('/claim')), isFalse);
  });

  test('waitForPayment times out while M-Pesa is silent', () async {
    final backend = FakeBackend({
      'GET /api/mpesa/payments/p1': [
        ok({
          'payment': {
            'id': 'p1',
            'purpose': 'subscription',
            'status': 'pending'
          }
        }),
      ],
    });
    final r = await MpesaService(backend: backend).waitForPayment('p1',
        timeout: const Duration(milliseconds: 50),
        interval: const Duration(milliseconds: 10));
    expect(r.state, MpesaPaymentState.timeout);
  });

  test(
      'a payment already applied on this phone is only claimed, not re-applied',
      () async {
    SharedPreferences.setMockInitialValues({
      'mpesa_applied_payment_ids': ['p9'],
    });
    final backend = FakeBackend({
      'GET /api/mpesa/subscription/unclaimed': [
        ok({
          'payments': [
            {
              'id': 'p9',
              'purpose': 'subscription',
              'status': 'paid',
              'amount': 20,
              'days': 1,
              'planId': 3,
              'tier': 'Online'
            }
          ]
        })
      ],
      'POST /api/mpesa/payments/p9/claim': [
        ok({'claimed': true})
      ],
    });
    final applied =
        await MpesaService(backend: backend).applyPaidSubscriptions();
    expect(applied, 0);
    expect(backend.calls, contains('POST /api/mpesa/payments/p9/claim'));
  });
  group('token packs', () {
    test('startTokens sends the pack id, not a price', () async {
      final backend = FakeBackend({
        'POST /api/mpesa/tokens/stk {packId: 1, phone: 254712345678}': [
          ok({'success': true, 'paymentId': 't1'})
        ],
      });
      final r = await MpesaService(backend: backend)
          .startTokens(packId: 1, phone: '0712345678');
      expect(r, {'success': true, 'paymentId': 't1'});
    });

    test('a paid pack adds its tokens once and is claimed', () async {
      SharedPreferences.setMockInitialValues({});
      await SharedPreferencesService().setDeliveryTokens(5);
      final backend = FakeBackend({
        'GET /api/mpesa/payments/t1': [
          ok({
            'payment': {
              'id': 't1',
              'purpose': 'tokens',
              'status': 'paid',
              'amount': 30,
              'planId': 1,
              'tokens': 250
            }
          }),
        ],
        'POST /api/mpesa/payments/t1/claim': [
          ok({'claimed': true})
        ],
      });
      final mpesa = MpesaService(backend: backend);
      final r = await mpesa.waitForPayment('t1', interval: Duration.zero);
      expect(r.state, MpesaPaymentState.paid);
      expect(await SharedPreferencesService().getDeliveryTokens(), 255);
      expect(backend.calls, contains('POST /api/mpesa/payments/t1/claim'));

      // Seen again (e.g. claim call failed): not added a second time.
      await mpesa.waitForPayment('t1', interval: Duration.zero);
      expect(await SharedPreferencesService().getDeliveryTokens(), 255);
    });
  });

  group('auto-renew with M-Pesa', () {
    test('asks for a number when none is saved', () async {
      final backend = FakeBackend({
        'GET /api/mpesa/subscription/unclaimed': [
          ok({'payments': []})
        ],
      });
      final r = await PaymentOps()
          .autoRenewWithMpesa(3, 20, service: MpesaService(backend: backend));
      expect(r[1], TransactionStatuses.error);
      expect(r[0], contains('M-Pesa number'));
      expect(backend.calls.any((c) => c.contains('/stk')), isFalse);
    });

    test('sends one prompt; an unpaid prompt is not repeated for 10 min',
        () async {
      SharedPreferences.setMockInitialValues(
          {'mpesa_last_phone': '0712345678'});
      final backend = FakeBackend({
        'GET /api/mpesa/subscription/unclaimed': [
          ok({'payments': []})
        ],
        'POST /api/mpesa/subscription/stk {planId: 3, phone: 254712345678}': [
          ok({'success': true, 'paymentId': 'r1'})
        ],
        'GET /api/mpesa/payments/r1': [
          ok({
            'payment': {
              'id': 'r1',
              'purpose': 'subscription',
              'status': 'cancelled'
            }
          }),
        ],
      });
      final mpesa = MpesaService(backend: backend);
      final first =
          await PaymentOps().autoRenewWithMpesa(3, 20, service: mpesa);
      expect(first[1], TransactionStatuses.error);
      expect(first[0], contains('cancelled'));
      final second =
          await PaymentOps().autoRenewWithMpesa(3, 20, service: mpesa);
      expect(second[0], contains('not paid'));
      expect(backend.calls.where((c) => c.contains('/stk')).length, 1);
    });
  });

  group('buying for another phone', () {
    test('the chosen phone is sent with the plan', () async {
      final backend = FakeBackend({
        'POST /api/mpesa/subscription/stk {planId: 3, forDeviceName: Shop B, phone: 254712345678}':
            [ok({'success': true, 'paymentId': 'p9'})],
      });
      final r = await MpesaService(backend: backend).startSubscription(
          planId: 3, phone: '0712345678', forDeviceName: ' Shop B ');
      expect(r['paymentId'], 'p9');
    });

    test('the paying phone does not apply or claim it', () async {
      final backend = FakeBackend({
        'GET /api/mpesa/payments/p9': [
          ok({
            'payment': {
              'id': 'p9',
              'purpose': 'subscription',
              'status': 'paid',
              'amount': 20,
              'days': 1,
              'planId': 3,
              'tier': 'Online',
              'forAnotherDevice': true,
            }
          }),
        ],
      });
      final r = await MpesaService(backend: backend)
          .waitForPayment('p9', interval: Duration.zero);
      expect(r.state, MpesaPaymentState.paid);
      expect(backend.calls.any((c) => c.contains('/claim')), isFalse);
    });

    test('the phone it was bought for asks with its device name', () async {
      await SharedPreferencesService().setDeviceId('SP1A.210812.016');
      await SharedPreferencesService().setDeviceName('Shop B');
      final backend = FakeBackend({
        'GET /api/mpesa/subscription/unclaimed?deviceName=Shop+B': [
          ok({'payments': []})
        ],
      });
      await MpesaService(backend: backend).applyGiftsIfDue();
      await MpesaService(backend: backend).applyGiftsIfDue(); // not due yet
      expect(backend.calls,
          ['GET /api/mpesa/subscription/unclaimed?deviceName=Shop+B']);
    });

    test('a purchase for another phone is tracked until that phone claims it',
        () async {
      final backend = FakeBackend({
        'POST /api/mpesa/subscription/stk {planId: 3, forDeviceName: Shop B, phone: 254712345678}':
            [ok({'success': true, 'paymentId': 'p9'})],
        'GET /api/mpesa/payments/p9': [
          ok({
            'payment': {
              'id': 'p9',
              'purpose': 'subscription',
              'status': 'paid',
              'amount': 20,
              'days': 1,
              'planId': 3,
              'tier': 'Online',
              'receipt': 'ABC123',
              'claimed': false,
              'forAnotherDevice': true,
            }
          }),
          ok({
            'payment': {
              'id': 'p9',
              'purpose': 'subscription',
              'status': 'paid',
              'amount': 20,
              'days': 1,
              'planId': 3,
              'tier': 'Online',
              'claimed': true,
              'claimedAt': 1700000000000,
              'forAnotherDevice': true,
            }
          }),
        ],
      });
      final mpesa = MpesaService(backend: backend);
      await mpesa.startSubscription(
          planId: 3, phone: '0712345678', forDeviceName: 'Shop B');

      var gifts = await mpesa.giftPurchases();
      expect(gifts.single.deviceName, 'Shop B');
      expect(gifts.single.state, MpesaPaymentState.pending);

      // The dialog's wait records that M-Pesa took the money.
      await mpesa.waitForPayment('p9', interval: Duration.zero);
      gifts = await mpesa.giftPurchases();
      expect(gifts.single.state, MpesaPaymentState.paid);
      expect(gifts.single.claimed, isFalse);
      expect(gifts.single.label, 'Online · 1 day');
      expect(gifts.single.receipt, 'ABC123');

      // Later Shop B claims it.
      final r = await mpesa.refreshGiftPurchases();
      expect(r.complete, isTrue);
      expect(r.gifts.single.claimed, isTrue);
      expect(r.gifts.single.claimedAtMillis, 1700000000000);
      expect(r.gifts.single.receipt, 'ABC123'); // kept from earlier

      // Claimed: not asked about again.
      backend.calls.clear();
      await mpesa.refreshGiftPurchases();
      expect(backend.calls, isEmpty);
    });

    test('purchases for this phone are not tracked as gifts', () async {
      final backend = FakeBackend({
        'POST /api/mpesa/tokens/stk {packId: 1, phone: 254712345678}': [
          ok({'success': true, 'paymentId': 't1'})
        ],
      });
      final mpesa = MpesaService(backend: backend);
      await mpesa.startTokens(packId: 1, phone: '0712345678');
      expect(await mpesa.giftPurchases(), isEmpty);
    });

    test('offline: the last known state is kept and reported incomplete',
        () async {
      final backend = FakeBackend({
        'POST /api/mpesa/tokens/stk {packId: 1, forDeviceName: Shop B, phone: 254712345678}':
            [ok({'success': true, 'paymentId': 't9'})],
        'GET /api/mpesa/payments/t9': [
          {'success': false, 'message': 'Network error', 'statusCode': 0}
        ],
      });
      final mpesa = MpesaService(backend: backend);
      await mpesa.startTokens(
          packId: 1, phone: '0712345678', forDeviceName: 'Shop B');
      final r = await mpesa.refreshGiftPurchases();
      expect(r.complete, isFalse);
      expect(r.gifts.single.state, MpesaPaymentState.pending);
      expect(r.gifts.single.label, 'Tokens');
    });

    test('a phone not registered Online does not ask', () async {
      await SharedPreferencesService().setDeviceName('Shop B');
      final backend = FakeBackend({});
      await MpesaService(backend: backend).applyGiftsIfDue();
      expect(backend.calls, isEmpty);
    });
  });
}
