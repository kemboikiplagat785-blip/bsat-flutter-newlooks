import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/mpesa_service.dart';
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
    expect((await s.startSubscription(planId: 3, phone: '0712345678'))['message'],
        contains('Sign in'));
    expect((await s.startSubscription(planId: 3, phone: '0712345678'))['message'],
        contains('not available yet'));
    expect((await s.startSubscription(planId: 3, phone: '0812345678'))['message'],
        contains('valid Safaricom'));
  });

  test('waitForPayment returns cancelled after pending', () async {
    final backend = FakeBackend({
      'GET /api/mpesa/payments/p1': [
        ok({'payment': {'id': 'p1', 'purpose': 'subscription', 'status': 'pending'}}),
        ok({'payment': {'id': 'p1', 'purpose': 'subscription', 'status': 'cancelled'}}),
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
        ok({'payment': {'id': 'p1', 'purpose': 'subscription', 'status': 'pending'}}),
      ],
    });
    final r = await MpesaService(backend: backend).waitForPayment('p1',
        timeout: const Duration(milliseconds: 50),
        interval: const Duration(milliseconds: 10));
    expect(r.state, MpesaPaymentState.timeout);
  });

  test('a payment already applied on this phone is only claimed, not re-applied',
      () async {
    SharedPreferences.setMockInitialValues({
      'mpesa_applied_payment_ids': ['p9'],
    });
    final backend = FakeBackend({
      'GET /api/mpesa/subscription/unclaimed': [
        ok({
          'payments': [
            {'id': 'p9', 'purpose': 'subscription', 'status': 'paid', 'amount': 20,
              'days': 1, 'planId': 3, 'tier': 'Online'}
          ]
        })
      ],
      'POST /api/mpesa/payments/p9/claim': [ok({'claimed': true})],
    });
    final applied = await MpesaService(backend: backend).applyPaidSubscriptions();
    expect(applied, 0);
    expect(backend.calls, contains('POST /api/mpesa/payments/p9/claim'));
  });
}
