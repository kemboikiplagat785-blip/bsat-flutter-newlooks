// Moving a subscription to a new phone (SubscriptionMoveService and
// server/mpesa/transfer.js). The server is scripted; the phone's payments
// table and token balance are real (temporary database, mock preferences).
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/payments.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/subscription_move_service.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

const _day = 24 * 60 * 60 * 1000;

/// Answers each request with [handler]; records them.
class _ScriptedBackend extends BackendService {
  final calls = <({String method, String path, Map<String, dynamic>? body})>[];
  final Map<String, dynamic> Function(String method, String path,
      Map<String, dynamic>? body) handler;

  _ScriptedBackend(this.handler);

  @override
  Future<Map<String, dynamic>> get(String endpoint) async {
    calls.add((method: 'GET', path: endpoint, body: null));
    return handler('GET', endpoint, null);
  }

  @override
  Future<Map<String, dynamic>> post(String endpoint,
      {Map<String, dynamic>? body}) async {
    calls.add((method: 'POST', path: endpoint, body: body));
    return handler('POST', endpoint, body);
  }

  Iterable<Map<String, dynamic>?> bodiesOf(String path) =>
      calls.where((c) => c.path == path).map((c) => c.body);
}

Map<String, dynamic> _ok(Map<String, dynamic> data) =>
    {'success': true, 'data': data, 'statusCode': 200};

void main() {
  final h = Stage0Harness();
  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);

  setUp(() async {
    await h.setUp(prefs: {'user_device_name': 'New phone'});
  });

  Future<void> addPlan(String tier, int planId, int till, {int? paidAt}) async =>
      (await h.db).insert('payments', {
        'sim': -1,
        'till': till,
        'plan_id': planId,
        'amount': 600,
        'type': tier,
        'payment_date': paidAt ?? DateTime.now().millisecondsSinceEpoch,
      });

  Future<int> tillOf(String tier) async =>
      (await Payment.getPaymentByTier(tier)).till;

  test('reports the running plan per tier and the token balance', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await addPlan('Online', 4, now + 2 * _day);
    await addPlan('Online', 5, now + 20 * _day);
    await addPlan('Offline', 1, now - _day); // ended
    await SharedPreferencesService().setDeliveryTokens(120);

    final backend = _ScriptedBackend((_, __, ___) => _ok({'movedOut': null}));
    await SubscriptionMoveService(backend: backend).report();

    final body = backend.bodiesOf('/api/mpesa/subscription/entitlement').single!;
    expect(body['deviceName'], 'New phone');
    expect(body['tokens'], 120);
    final plans = body['plans'] as List;
    expect(plans, hasLength(1));
    expect(plans.single['tier'], 'Online');
    expect(plans.single['till'], now + 20 * _day);
  });

  test('a move adds the time left after this phone\'s own time, and the '
      'tokens, once', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await addPlan('Online', 4, now + 3 * _day); // this phone's own plan
    await SharedPreferencesService().setDeliveryTokens(10);

    final move = {
      'id': 'm1',
      'fromDeviceName': 'Old phone',
      'plans': [
        {'tier': 'Online', 'planId': 5, 'till': now + 10 * _day},
        {'tier': 'Offline', 'planId': 2, 'till': now + 4 * _day},
      ],
      'tokens': 200,
      'createdAt': now,
    };
    final backend = _ScriptedBackend((method, path, body) {
      if (path == '/api/mpesa/subscription/move') return _ok({'move': move});
      if (path.startsWith('/api/mpesa/subscription/moves/pending')) {
        return _ok({'moves': [move]}); // as if the confirmation got lost
      }
      return _ok({'movedOut': null});
    });
    final service = SubscriptionMoveService(backend: backend);

    await service.move('Old phone');
    await service.applyPendingMoves(); // the same move again: not re-applied

    // 3 days of its own + 10 moved, within a few seconds of test time.
    expect(await tillOf('Online'),
        closeTo(now + 13 * _day, const Duration(seconds: 5).inMilliseconds));
    expect(await tillOf('Offline'),
        closeTo(now + 4 * _day, const Duration(seconds: 5).inMilliseconds));
    expect(await SharedPreferencesService().getDeliveryTokens(), 210);
    expect(await PaymentOps().hasActiveSubscription(), isTrue);
    expect(backend.calls.map((c) => c.path),
        contains('/api/mpesa/subscription/moves/m1/applied'));
    expect(backend.bodiesOf('/api/mpesa/subscription/move').single,
        {'fromDeviceName': 'Old phone', 'toDeviceName': 'New phone'});
  });

  test('the old phone clears what was moved, keeps what it bought after, '
      'and confirms', () async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final movedAt = now - 60 * 1000;
    await addPlan('Online', 5, now + 20 * _day, paidAt: now - 5 * _day);
    await addPlan('Offline', 0, now + _day, paidAt: now); // bought after
    await SharedPreferencesService().setDeliveryTokens(250);

    var reports = 0;
    final backend = _ScriptedBackend((method, path, body) {
      if (path == '/api/mpesa/subscription/entitlement') {
        reports++;
        return _ok({
          'movedOut': {
            'id': 'm1',
            'plans': [
              {'tier': 'Online', 'planId': 5, 'till': now + 20 * _day},
            ],
            'tokens': 200,
            'movedAt': movedAt,
          },
        });
      }
      return _ok({'cleared': true});
    });
    final service = SubscriptionMoveService(backend: backend);

    expect(await service.report(), isTrue);
    // The confirmation was lost: the server says it again. Nothing more is
    // taken.
    expect(await service.report(), isTrue);

    expect(reports, 2);
    expect(await tillOf('Online'), lessThanOrEqualTo(now + 1000));
    expect(await tillOf('Offline'), now + _day);
    expect(await SharedPreferencesService().getDeliveryTokens(), 50);
    expect(
        backend.bodiesOf('/api/mpesa/subscription/entitlement/cleared'),
        everyElement({'deviceName': 'New phone', 'moveId': 'm1'}));
  });

  test('a phone not registered with BSAT Online does nothing', () async {
    await h.setUp();
    final backend = _ScriptedBackend((_, __, ___) => _ok({}));
    await SubscriptionMoveService(backend: backend).sync();
    expect(backend.calls, isEmpty);
    await expectLater(
        SubscriptionMoveService(backend: backend).movablePhones(),
        throwsA(contains('Online Management')));
  });

  test('server refusals reach the user as written', () async {
    final backend = _ScriptedBackend((_, __, ___) => {
          'success': false,
          'message': 'A subscription can be moved once every 30 days.',
          'error': {'success': false},
          'statusCode': 429,
        });
    await expectLater(
        SubscriptionMoveService(backend: backend).move('Old phone'),
        throwsA('A subscription can be moved once every 30 days.'));
  });
}
