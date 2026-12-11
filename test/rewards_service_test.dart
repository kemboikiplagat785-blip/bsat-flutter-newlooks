// Customer rewards: codes, referrals, purchase points, free bundles and
// expiry. Synthetic numbers only.
import 'package:bsat/services/business_stats.dart';
import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  const alice = 711000001; // the referrer
  const bob = 722000002; // the new friend

  late DateTime now;
  late List<(int, String)> sent;
  late List<(int, int)> dialed;
  late String? dialStatus;
  late bool boughtToday;
  late int offerId;

  RewardsService service() => RewardsService(
        clock: () => now,
        send: (number, message) async => sent.add((number, message)),
        dial: (number, offer) async {
          dialed.add((number, offer));
          return (transactionId: 99, status: dialStatus);
        },
        boughtToday: (number, offer) async => boughtToday,
        canDial: () async => true,
      );

  Future<int> sale(
    int number, {
    int amount = 20,
    String status = TransactionStatuses.doneConfirmed,
    Duration ago = const Duration(minutes: 30),
    String? source,
    String? sender,
    String? recipient,
  }) async {
    final at = now.subtract(ago);
    return (await h.db).insert('transactions', {
      'number': number,
      'amount': amount,
      'status': status,
      'ussdDialed': '*180*5*2*0$number*2*1#',
      'date': getNormalDate(at),
      'timeStamp': at.millisecondsSinceEpoch,
      'source': source ?? 'JOHN DOE',
      'forwardingSenderDeviceName': sender ?? '',
      'forwardingRecipientDeviceName': recipient,
    });
  }

  Future<void> turnOn({int threshold = 50, int startedAgoDays = 10}) async {
    await service().saveSettings(RewardsSettings(
      enabled: true,
      rewardOfferId: offerId,
      redeemThreshold: threshold,
    ));
    // Rewards were on before the sales the tests make.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('rewards_started_at',
        now.subtract(Duration(days: startedAgoDays)).millisecondsSinceEpoch);
  }

  setUp(() async {
    now = DateTime(2026, 12, 8, 14);
    sent = [];
    dialed = [];
    dialStatus = TransactionStatuses.doneConfirmed;
    boughtToday = false;
    offerId = await (await h.db).insert('ussdCodes', {
      'amount': 20,
      'fromSim': -1,
      'dialSim': 0,
      'canRetry': 1,
      'isAdvanced': 0,
      'enabled': 1,
      'offerName': '1GB 1hr',
    });
    await turnOn();
  });

  test('codes are read however the customer types them', () {
    expect(RewardsService.codeIn('BS4821'), 'BS4821');
    expect(RewardsService.codeIn('my friend code bs 4821'), 'BS4821');
    expect(RewardsService.codeIn('BS-48210'), 'BS48210');
    expect(RewardsService.codeIn('hello'), isNull);
  });

  test('each customer keeps one code', () async {
    final first = await service().codeFor(alice);
    expect(first, matches(RegExp(r'^BS\d{4}$')));
    expect(await service().codeFor(alice), first);
    expect(await service().numberOfCode(first.toLowerCase()), alice);
  });

  test('a new friend\'s first purchase earns the referrer points', () async {
    final code = await service().codeFor(alice);
    expect(await service().handleCustomerText('+254$bob', code), isTrue);
    expect(sent.single.$1, bob);
    expect(sent.single.$2, contains('saved'));

    // Bought after texting the code; settled once it is old enough.
    await sale(bob, ago: const Duration(minutes: 5));
    expect(await service().settleReferrals(), 0);
    now = now.add(const Duration(minutes: 10));
    expect(await service().settleReferrals(), 1);

    expect(await service().balanceOf(alice), 10);
    expect(sent.last.$1, alice);
    expect(sent.last.$2, contains('+10 points'));
    expect(sent.last.$2, isNot(contains('0$bob')), reason: 'masked');
    // Never twice.
    expect(await service().settleReferrals(), 0);
    expect(await service().balanceOf(alice), 10);
  });

  test('a code texted soon after the first purchase still counts', () async {
    await sale(bob, ago: const Duration(hours: 3));
    await service().handleCustomerText('0$bob', await service().codeFor(alice));
    expect(await service().settleReferrals(), 1);
    expect(await service().balanceOf(alice), 10);
  });

  test('old customers, own codes and unknown codes earn nothing', () async {
    final code = await service().codeFor(alice);

    await sale(bob, ago: const Duration(days: 3));
    await service().handleCustomerText('0$bob', code);
    expect(sent.last.$2, contains('new customers only'));

    await service().handleCustomerText('0$alice', code);
    expect(sent.last.$2, contains('your own code'));

    await service().handleCustomerText('0733000003', 'BS0000');
    expect(sent.last.$2, contains('not found'));

    expect(await service().settleReferrals(), 0);
    expect(await service().balanceOf(alice), 0);
  });

  test('a small first purchase does not count, a later bigger one does',
      () async {
    await service().handleCustomerText('0$bob', await service().codeFor(alice));
    await sale(bob, amount: 10, ago: const Duration(minutes: 40));
    expect(await service().settleReferrals(), 0);
    await sale(bob, amount: 20, ago: const Duration(minutes: 20));
    expect(await service().settleReferrals(), 1);
  });

  test('one customer brings at most the daily number of friends', () async {
    await service().saveSettings(RewardsSettings(
        enabled: true, rewardOfferId: offerId, dailyReferralCap: 2));
    final code = await service().codeFor(alice);
    for (final friend in [733000001, 733000002, 733000003]) {
      await service().handleCustomerText('0$friend', code);
    }
    expect(sent.last.$2, contains('tomorrow'));
    expect((await service().referrals()).length, 2);
  });

  test('purchases that earned commission give points, once', () async {
    await sale(bob);
    await sale(bob, status: TransactionStatuses.forwardedConfirmed);
    await sale(bob, status: TransactionStatuses.pataTwice);
    await sale(bob, source: 'reward');
    await sale(bob, sender: 'Phone A', status: TransactionStatuses.done);
    await sale(bob, status: TransactionStatuses.error);
    await sale(bob, ago: const Duration(days: 30)); // before rewards
    await sale(bob, ago: const Duration(minutes: 2)); // not settled yet

    expect(await service().settlePurchases(), 2);
    expect(await service().settlePurchases(), 0);
    expect(await service().balanceOf(bob), 2);
  });

  test('a sale this phone forwarded to a paired phone gives points here',
      () async {
    // This phone is the sender of its own forwarded job; the paired phone
    // that dialed it is the recipient.
    await sale(bob,
        status: TransactionStatuses.forwardedConfirmed,
        sender: 'Phone A',
        recipient: 'Phone B');
    // The same job on Phone B: sent by Phone A, counted there, not here.
    await sale(bob, status: TransactionStatuses.done, sender: 'Phone A');

    expect(await service().settlePurchases(), 1);
    expect(await service().balanceOf(bob), 1);
  });

  test('reward SMS greet the customer and name the friend from My clients',
      () async {
    final named = RewardsService(
      clock: () => now,
      send: (number, message) async => sent.add((number, message)),
      canDial: () async => true,
      nameOf: (number) async => number == alice
          ? 'HABIBA'
          : number == bob
              ? 'JOHN'
              : null,
    );
    await named.handleCustomerText('0$bob', await named.codeFor(alice));
    expect(sent.last.$2, startsWith('Hi John, code '));
    await sale(bob, ago: const Duration(minutes: 20));
    expect(await named.settleReferrals(), 1);
    expect(sent.last.$1, alice);
    expect(sent.last.$2, startsWith('Hi Habiba, your friend John (0'));
  });

  test('POINTS answers known customers only', () async {
    await service().adjust(bob, 12);
    await service().handleCustomerText('0$bob', 'Points');
    expect(sent.single.$2, contains('You have 12 points'));
    expect(sent.single.$2, contains('38 more'));

    await service().handleCustomerText('0733999999', 'POINTS');
    expect(sent, hasLength(1));
  });

  test('nothing is answered while rewards are off', () async {
    await service().saveSettings(const RewardsSettings(enabled: false));
    expect(await service().handleCustomerText('0$bob', 'REDEEM'), isFalse);
    expect(sent, isEmpty);
  });

  test('REDEEM with enough points dials the free bundle', () async {
    await service().adjust(bob, 55);
    await service().handleCustomerText('0$bob', 'redeem');

    expect(dialed.single, (bob, offerId));
    expect(await service().balanceOf(bob), 5);
    expect(sent.last.$2, contains('free bundle'));
    final r = (await service().redemptions()).single;
    expect(r['status'], RewardsService.given);
    expect(r['transactionRowId'], 99);
  });

  test('REDEEM without enough points says how many are missing', () async {
    await service().adjust(bob, 20);
    await service().handleCustomerText('0$bob', 'REDEEM');
    expect(dialed, isEmpty);
    expect(sent.single.$2, contains('30 more'));
    expect(await service().balanceOf(bob), 20);
  });

  test('a free bundle already bought today waits for midnight', () async {
    await service().adjust(bob, 50);
    boughtToday = true;
    await service().handleCustomerText('0$bob', 'REDEEM');
    expect(dialed, isEmpty);
    expect(sent.last.$2, contains('after midnight'));
    expect(await service().balanceOf(bob), 0, reason: 'points held');

    // A second REDEEM does not take more points.
    await service().handleCustomerText('0$bob', 'REDEEM');
    expect(sent.last.$2, contains('on its way'));

    expect(await service().processDueRedemptions(), 0);
    now = DateTime(2026, 12, 9, 0, 6);
    expect(await service().processDueRedemptions(), 1);
    expect(dialed.single.$1, bob);
  });

  test('a free bundle that keeps failing gives the points back', () async {
    await service().adjust(bob, 50);
    dialStatus = TransactionStatuses.error;
    await service().handleCustomerText('0$bob', 'REDEEM');
    for (var i = 1; i < RewardsService.maxDialAttempts; i++) {
      now = now.add(const Duration(minutes: 31));
      await service().processDueRedemptions();
    }
    expect(dialed, hasLength(RewardsService.maxDialAttempts));
    expect((await service().redemptions()).single['status'],
        RewardsService.failed);
    expect(await service().balanceOf(bob), 50);
    expect(sent.last.$2, contains('points are back'));
  });

  test('the owner can cancel a waiting free bundle', () async {
    await service().adjust(bob, 50);
    boughtToday = true;
    await service().handleCustomerText('0$bob', 'REDEEM');
    final id = (await service().redemptions()).single['id'] as int;
    await service().settleRedemptionByHand(id, sent: false);
    expect(await service().balanceOf(bob), 50);
    expect(await service().processDueRedemptions(), 0);
  });

  test('points expire after the set days without earning', () async {
    await service().adjust(bob, 30);
    await service().adjust(alice, 5);
    now = now.add(const Duration(days: 61));
    await service().adjust(alice, 1);
    expect(await service().expirePoints(), 1);
    expect(await service().balanceOf(bob), 0);
    expect(await service().balanceOf(alice), 6);
    expect(await service().expirePoints(), 0);
  });

  test('the share line is added once ever, never again', () async {
    final first = await service().shareLineFor(bob);
    expect(first!.line, contains(await service().codeFor(bob)));
    expect(await service().shareLineFor(bob), isNull);
    now = now.add(const Duration(days: 400));
    expect(await service().shareLineFor(bob), isNull);
  });

  test('a code share whose reply failed is given back', () async {
    final first = await service().shareLineFor(bob);
    await service().unclaimCodeShare(bob, first!.claimedAt);
    expect(await service().codeWasShared(bob), isFalse);
    expect(await service().shareLineFor(bob), isNotNull);
  });

  test('reply placeholders: the code the first time, then never', () async {
    await service().adjust(bob, 7);
    final first = await service().fillPlaceholders('Code refc?, pnts? pts', bob);
    expect(first.text, 'Code ${await service().codeFor(bob)}, 7 pts');
    expect(first.claimedAt, isNotNull);

    const template = 'grti? fnam?, your Ksh amnt? bundle has been sent. '
        'Share your code refc? with a friend: when they buy, you earn '
        'points. You have pnts? points.';
    final later = await service().fillPlaceholders(template, bob);
    expect(later.text,
        'grti? fnam?, your Ksh amnt? bundle has been sent. You have 7 points.');
    expect(later.claimedAt, isNull);
    expect(await service().shareLineFor(bob), isNull,
        reason: 'the placeholder already told them');
  });

  test('sentences with refc? are left out, the rest kept', () {
    String w(String t) => RewardsService.withoutCodeSentences(t);
    expect(
        w('Thank you fnam?! Your rewards code is refc?: ask a friend. '
            'You have pnts? points.'),
        'Thank you fnam?! You have pnts? points.');
    expect(w('grti? fnam?, sent.\nShare code refc? now!\nBye'),
        'grti? fnam?, sent.\nBye');
    expect(w('Only refc?'), '');
  });

  test('a free bundle is a cost in Business Insights', () async {
    final today = DateTime.now();
    await (await h.db).insert('transactions', {
      'amount': 20,
      'number': bob,
      'status': TransactionStatuses.doneConfirmed,
      'ussdDialed': '*180*5*2*0$bob*2*1#',
      'date': getNormalDate(today),
      'timeStamp': today.millisecondsSinceEpoch,
      'source': 'reward',
    });
    await (await h.db).insert(
        'ussdCodeVariants', {'ussdCodeId': offerId, 'code': '*180*5*2*n*2*1#'});

    final totals = SalesTotals.of(await BusinessStats.sales(1));
    expect(totals.rewards, 1);
    expect(totals.rewardsCost, 20);
    expect(totals.paid, 0);
    expect(totals.extra, 0);
    expect(totals.salesProfit, closeTo(2 - 20, 0.001));
  });
}
