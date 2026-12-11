// Rewards on the shop page: this phone sends customers' balances and answers
// the requests customers make there, without texting them. Synthetic data.
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/rewards_online.dart';
import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/stage0_harness.dart';

const alice = 712000001;
const bob = 712000002;

class _FakeServer extends BackendService {
  final posts = <(String, Map<String, dynamic>)>[];
  var requests = <Map<String, dynamic>>[];
  var gets = 0;
  var fail = false;
  final endpoints = <String>[];

  @override
  Future<Map<String, dynamic>> get(String endpoint) async {
    gets++;
    endpoints.add(endpoint);
    if (fail) return {'success': false, 'message': 'offline'};
    final out = requests;
    requests = [];
    return {
      'success': true,
      'data': {'requests': out},
    };
  }

  @override
  Future<Map<String, dynamic>> post(String endpoint,
      {Map<String, dynamic>? body}) async {
    if (fail) return {'success': false, 'message': 'offline'};
    posts.add((endpoint, body ?? {}));
    return {'success': true, 'data': {}};
  }

  List<Map<String, dynamic>> get syncedCustomers => [
        for (final p in posts)
          if (p.$1 == '/api/rewards/sync')
            for (final c in (p.$2['customers'] as List))
              Map<String, dynamic>.from(c as Map),
      ];

  Map<String, dynamic> get lastResult =>
      posts.lastWhere((p) => p.$1.endsWith('/result')).$2;
}

void main() {
  final h = Stage0Harness();
  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);

  late DateTime now;
  late List<(int, String)> sms;
  late _FakeServer server;
  late int offerId;

  RewardsService rewards() => RewardsService(
        clock: () => now,
        send: (number, message) async => sms.add((number, message)),
        dial: (number, offer) async =>
            (transactionId: 1, status: TransactionStatuses.doneConfirmed),
        boughtToday: (number, offer) async => false,
        canDial: () async => true,
        nameOf: (_) async => null,
      );

  RewardsOnline online() => RewardsOnline(
        backend: server,
        rewards: rewards(),
        deviceName: () async => 'Phone A',
        clock: () => now,
      );

  Future<void> sale(int number) async {
    final at = now.subtract(const Duration(minutes: 30));
    await (await h.db).insert('transactions', {
      'number': number,
      'amount': 20,
      'status': TransactionStatuses.doneConfirmed,
      'date': getNormalDate(at),
      'timeStamp': at.millisecondsSinceEpoch,
      'source': 'JOHN DOE',
    });
  }

  setUp(() async {
    await h.setUp();
    now = DateTime(2026, 12, 8, 14);
    sms = [];
    server = _FakeServer();
    offerId = await (await h.db).insert('ussdCodes', {
      'amount': 20,
      'fromSim': -1,
      'dialSim': 0,
      'canRetry': 1,
      'isAdvanced': 0,
      'enabled': 1,
      'offerName': '1GB 1hr',
    });
    await rewards().saveSettings(RewardsSettings(
        enabled: true, rewardOfferId: offerId, redeemThreshold: 20));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('rewards_started_at',
        now.subtract(const Duration(days: 10)).millisecondsSinceEpoch);
  });
  tearDown(h.tearDown);

  test('settings and balances go to the server, then only what changed',
      () async {
    await rewards().adjust(alice, 12);
    final code = await rewards().codeFor(bob);

    await online().tick();
    final settings = server.posts.first.$2['settings'] as Map;
    expect(settings['enabled'], isTrue);
    expect(settings['redeemThreshold'], 20);
    expect(settings['offerName'], '1GB 1hr');
    expect(
      server.syncedCustomers,
      unorderedEquals([
        {'phone': '0$alice', 'points': 12, 'code': null},
        {'phone': '0$bob', 'points': 0, 'code': code},
      ]),
    );

    // A minute later: only Alice's new points.
    server.posts.clear();
    await rewards().adjust(alice, 3);
    now = now.add(const Duration(minutes: 2));
    await online().tick();
    expect(server.syncedCustomers, [
      {'phone': '0$alice', 'points': 15, 'code': null},
    ]);

    // A deleted customer is removed from the page.
    server.posts.clear();
    await rewards().deleteCustomers([alice]);
    now = now.add(const Duration(minutes: 2));
    await online().tick();
    expect(server.syncedCustomers, [
      {'phone': '0$alice', 'points': 0, 'code': null},
    ]);
  });

  test('a free bundle asked for on the page is given and answered there',
      () async {
    await rewards().adjust(alice, 25);
    server.requests = [
      {'id': 'req-1', 'claimToken': 't1', 'kind': 'redeem', 'phone': '254$alice'},
    ];

    await online().tick();

    final result = server.lastResult;
    expect(result['claimToken'], 't1');
    expect(result['status'], 'done');
    expect(result['message'], contains('Enjoy your free bundle'));
    expect((result['customer'] as Map)['points'], 5);
    expect(sms, isEmpty, reason: 'the answer goes to the page, not by SMS');
    expect(await rewards().balanceOf(alice), 5);
  });

  test('listening: the server is asked to wait, the work runs inside the '
      'guard, and new balances go up at once', () async {
    await rewards().adjust(alice, 25);
    server.requests = [
      {'id': 'req-9', 'claimToken': 't9', 'kind': 'redeem', 'phone': '0$alice'},
    ];
    var guarded = 0;

    await online().listenOnce(run: (work) async {
      guarded++;
      await work();
    });

    expect(server.endpoints.last, '/api/rewards/requests?wait=20');
    expect(guarded, 1);
    expect(server.lastResult['status'], 'done');
    expect(server.syncedCustomers.last['points'], 5);

    // Nothing open: the guard is not taken.
    await online().listenOnce(run: (work) async => guarded++);
    expect(guarded, 1);
  });

  test('a request claimed again is answered again, never done twice',
      () async {
    await rewards().adjust(alice, 45);
    final request = RewardsWebRequest.fromJson(
        {'id': 'req-2', 'claimToken': 't1', 'kind': 'redeem', 'phone': '0$alice'})!;
    final s = await rewards().settings();

    await online().answer(request, s);
    await online().answer(request, s);

    expect(await rewards().balanceOf(alice), 25, reason: 'one bundle only');
    expect(
      server.posts.where((p) => p.$1.endsWith('/result')).length,
      2,
    );
  });

  test('a friend\'s code from the page is saved like a texted one', () async {
    final code = await rewards().codeFor(alice);
    server.requests = [
      {
        'id': 'req-3',
        'claimToken': 't1',
        'kind': 'code',
        'phone': '0$bob',
        'code': code,
      },
    ];

    await online().tick();
    expect(server.lastResult['message'], contains('saved'));
    expect(sms, isEmpty);

    await sale(bob);
    expect(await rewards().settleReferrals(), 1);
    expect(await rewards().balanceOf(alice), 10);
  });

  test('server trouble pauses the sync for a while', () async {
    server.fail = true;
    await online().tick();
    final asked = server.gets;
    now = now.add(const Duration(minutes: 5));
    await online().tick();
    expect(server.gets, asked, reason: 'paused');
    server.fail = false;
    now = now.add(const Duration(minutes: 6));
    await online().tick();
    expect(server.gets, asked + 1);
  });

  test('a phone that never had rewards on says nothing', () async {
    await rewards().saveSettings(const RewardsSettings(enabled: false));
    await online().tick();
    expect(server.posts, isEmpty);
    expect(server.gets, 0);
  });
}
