// Customer rewards shared between paired phones. Both phones are simulated
// on one database: a phone's rewards are exported, the tables are emptied,
// and the rows imported as the other phone (another install id). Synthetic
// numbers only.
import 'dart:convert';

import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/services/rewards_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  const alice = 711000001;
  const bob = 722000002;

  RewardsService service() => RewardsService(
        send: (_, __) async {},
        canDial: () async => true,
      );

  RewardsSync sync(String name) =>
      RewardsSync(ownDeviceName: () async => name);

  /// Makes this test's phone the phone [id].
  Future<void> beThePhone(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('rewards_sync_id', id);
  }

  Future<void> emptyRewards() async {
    final db = await h.db;
    await RewardsService.ensureTables(db);
    await db.delete('rewardPoints');
    await db.delete('rewardCodes');
    await db.delete('referrals');
  }

  test('points from a paired phone add to the same balance', () async {
    await beThePhone('phoneA');
    await service().adjust(alice, 12);
    await service().adjust(alice, -2);
    final code = await service().codeFor(alice);
    final fromA = await sync('Phone A').exportSince(null);

    // Phone B: its own points for Alice, then Phone A's arrive.
    await emptyRewards();
    await beThePhone('phoneB');
    await service().adjust(alice, 5);
    final imported = await sync('Phone B').importFrom(fromA, 'Phone A');
    expect(imported.added, 3, reason: 'two rows and one code');
    expect(await service().balanceOf(alice), 15);
    expect(await service().numberOfCode(code), alice);

    // The same download again adds nothing.
    expect((await sync('Phone B').importFrom(fromA, 'Phone A')).added, 0);
    expect(await service().balanceOf(alice), 15);

    // Shown as coming from Phone A.
    final activity = await service().activity(number: alice);
    expect(activity.where((a) => a['fromDevice'] == 'Phone A'), hasLength(2));
  });

  test('a phone\'s own rows coming back are not added again', () async {
    await beThePhone('phoneA');
    await service().adjust(alice, 10);
    final fromA = await sync('Phone A').exportSince(null);

    await beThePhone('phoneB');
    // Phone B has A's row (imported) and passes it on.
    await emptyRewards();
    await sync('Phone B').importFrom(fromA, 'Phone A');
    final fromB = await sync('Phone B').exportSince(null);

    // Phone A recognises its own row by its id and skips it.
    await beThePhone('phoneA');
    final again = await sync('Phone A').importFrom(fromB, 'Phone B');
    expect(again.added, 0);
    expect((jsonDecode(fromB) as Map)['points'].single['u'],
        startsWith('phoneA:'));
  });

  test('the cursor sends only new rows, page by page', () async {
    await beThePhone('phoneA');
    for (var i = 0; i < 5; i++) {
      await service().adjust(alice, 1);
    }
    final first = jsonDecode(await sync('Phone A').exportSince(null)) as Map;
    expect(first['points'], hasLength(5));
    expect(first['more'], isFalse);

    final none =
        jsonDecode(await sync('Phone A').exportSince(first['cursor'])) as Map;
    expect(none['points'], isEmpty);
    expect(none['codes'], isEmpty);

    await service().adjust(bob, 3);
    final next =
        jsonDecode(await sync('Phone A').exportSince(first['cursor'])) as Map;
    expect(next['points'], hasLength(1));
    expect((next['points'] as List).single['n'], bob);
  });

  test('a customer deleted on one phone is deleted on the other', () async {
    await beThePhone('phoneA');
    await service().adjust(alice, 8);
    await service().codeFor(alice);
    final before = await sync('Phone A').exportSince(null);

    // Phone B gets Alice's points.
    await emptyRewards();
    await beThePhone('phoneB');
    await sync('Phone B').importFrom(before, 'Phone A');
    expect(await service().balanceOf(alice), 8);

    // Phone A deletes Alice (a little later).
    await emptyRewards();
    await beThePhone('phoneA');
    await sync('Phone A').importFrom(before, 'Phone A');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await service().deleteCustomers([alice]);
    final after = await sync('Phone A').exportSince(null);
    expect(await service().customers(), isEmpty);

    // On Phone B: deleted too, and the old rows do not come back.
    await beThePhone('phoneB');
    await sync('Phone B').importFrom(after, 'Phone A');
    expect(await service().balanceOf(alice), 0);
    expect(await service().customers(), isEmpty);
    await sync('Phone B').importFrom(before, 'Phone A');
    expect(await service().balanceOf(alice), 0);
  });

  test('both phones expiring the same points take them once', () async {
    final db = await h.db;
    await RewardsService.ensureTables(db);
    // An expiry row as two phones make it: the same uid.
    Map<String, Object?> expiry(String ref) => {
          'number': alice,
          'points': -10,
          'kind': 'expire',
          'ref': ref,
          'createdAt': 1,
          'uid': 'expire:$alice:1',
        };
    await beThePhone('phoneB');
    await service().adjust(alice, 10);
    await db.insert('rewardPoints', expiry('expire:$alice:1'));
    final fromA = jsonEncode({
      'id': 'phoneA',
      'points': [
        {'u': 'expire:$alice:1', 'n': alice, 'p': -10, 'k': 'expire', 'c': 1},
      ],
      'codes': [],
      'cursor': '1,0',
      'more': false,
    });
    expect((await sync('Phone B').importFrom(fromA, 'Phone A')).added, 0);
    expect(await service().balanceOf(alice), 0);
  });
}
