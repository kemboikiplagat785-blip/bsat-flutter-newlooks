// Customer rewards kept the same on two phones paired over a real,
// authenticated LAN session on 127.0.0.1. Each phone has its own database.
// Synthetic numbers only.
import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/services/rewards_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/lan_test_support.dart';

void main() {
  const alice = 711000001;
  const bob = 722000002;

  late LanTestPhone phoneA;
  late LanTestPhone phoneB;
  late RewardsSync syncA;
  late RewardsSync syncB;

  RewardsService rewardsOn(LanTestPhone phone) =>
      RewardsService(sqlite: phone.sqlite, send: (_, __) async {});

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    phoneA = await LanTestPhone.create(
      'Phone A',
      inboundHandler: (message, peer, reply) =>
          serveLanDataRequest(message, reply, rewardsSync: syncA),
    );
    phoneB = await LanTestPhone.create(
      'Phone B',
      inboundHandler: (message, peer, reply) =>
          serveLanDataRequest(message, reply, rewardsSync: syncB),
    );
    syncA = RewardsSync(
      sqlite: phoneA.sqlite,
      ownDeviceName: () async => 'Phone A',
      installId: () async => 'idA',
    );
    syncB = RewardsSync(
      sqlite: phoneB.sqlite,
      ownDeviceName: () async => 'Phone B',
      installId: () async => 'idB',
    );
    for (final phone in [phoneA, phoneB]) {
      await phone.service.loadIdentity(createIfAbsent: true);
      await phone.service.startListening();
    }
    await pairPhones(phoneA, phoneB);
  });

  tearDown(() async {
    await phoneA.dispose();
    await phoneB.dispose();
  });

  Future<int> bSyncsWithA() => syncB.syncWith(
      client: phoneB.service, ownDeviceName: 'Phone B', deviceName: 'Phone A');
  Future<int> aSyncsWithB() => syncA.syncWith(
      client: phoneA.service, ownDeviceName: 'Phone A', deviceName: 'Phone B');

  test('both phones end up with one balance per customer', () async {
    final a = rewardsOn(phoneA);
    final b = rewardsOn(phoneB);
    await a.adjust(alice, 7);
    await a.adjust(bob, 3);
    final code = await a.codeFor(alice);
    await b.adjust(alice, 5);

    expect(await bSyncsWithA(), 3, reason: 'two rows and a code');
    expect(await aSyncsWithB(), 1, reason: 'B\'s row; A\'s own skipped');

    for (final phone in [a, b]) {
      expect(await phone.balanceOf(alice), 12);
      expect(await phone.balanceOf(bob), 3);
    }
    expect(await b.numberOfCode(code), alice);

    // Nothing new: nothing added.
    expect(await bSyncsWithA(), 0);
    expect(await aSyncsWithB(), 0);
    expect(await b.balanceOf(alice), 12);
  });

  test('a long history arrives in several downloads', () async {
    final db = await phoneA.sqlite.database;
    await RewardsService.ensureTables(db);
    const rows = RewardsSync.pageSize + 150;
    await db.transaction((txn) async {
      for (var i = 0; i < rows; i++) {
        await txn.insert('rewardPoints', {
          'number': alice,
          'points': 1,
          'kind': 'purchase',
          'ref': 'buy:$i',
          'createdAt': 1000 + i,
        });
      }
    });

    expect(await bSyncsWithA(), rows);
    expect(await rewardsOn(phoneB).balanceOf(alice), rows);
    expect(await bSyncsWithA(), 0);
  });
}
