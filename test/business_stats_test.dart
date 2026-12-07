// Business insights: bundle price, profit and the days counted. Synthetic
// data only.
import 'package:bsat/services/business_stats.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  final h = Stage0Harness();

  setUpAll(Stage0Harness.setUpAllOnce);
  tearDownAll(Stage0Harness.tearDownAllOnce);
  setUp(() => h.setUp());
  tearDown(h.tearDown);

  Future<int> offer(int amount, String code, {int? bundlePrice}) async {
    final db = await h.db;
    final id = await db.insert('ussdCodes', {
      'amount': amount,
      'fromSim': -1,
      'dialSim': 0,
      'canRetry': 1,
      'isAdvanced': 0,
      'enabled': 1,
      if (bundlePrice != null) 'bundlePrice': bundlePrice,
    });
    await db.insert('ussdCodeVariants', {'ussdCodeId': id, 'code': code});
    return id;
  }

  Future<void> sale(int amount, String status,
      {int daysAgo = 0, int? repeatFee}) async {
    final now = DateTime.now();
    final day = DateTime(now.year, now.month, now.day, 12)
        .subtract(Duration(days: daysAgo));
    await (await h.db).insert('transactions', {
      'amount': amount,
      'number': 712345678,
      'status': status,
      'ussdDialed': '*180*5*2*0712345678*2*1#',
      'date': getNormalDate(day),
      'timeStamp': day.millisecondsSinceEpoch,
      'repeatFeeAmount': repeatFee,
    });
  }

  test('an offer dialing the code of a cheaper one costs that price',
      () async {
    await offer(20, '*180*5*2*n*2*1#');
    final at21 = await offer(21, '*180*5*2*n*2*1#');
    await offer(49, '*180*5*2*n*4*1#');

    final prices = await BusinessStats.bundlePrices();
    expect(prices[20]?.price, 20);
    expect(prices[21]?.price, 20);
    expect(prices[49]?.price, 49);
    expect(prices[21]?.bingwa, isTrue);
    expect(await BusinessStats.suggestedPriceFor(at21), 20);
  });

  test('a price set on the offer wins', () async {
    await offer(20, '*180*5*2*n*2*1#');
    await offer(25, '*180*5*2*n*2*1#', bundlePrice: 22);

    expect((await BusinessStats.bundlePrices())[25]?.price, 22);
  });

  test('profit is 10% of the bundle price plus what was paid above it',
      () async {
    await offer(20, '*180*5*2*n*2*1#');
    await offer(21, '*180*5*2*n*2*1#');
    await sale(21, TransactionStatuses.successfulPending);
    await sale(20, TransactionStatuses.doneConfirmed);

    final sales = await BusinessStats.sales(7);
    final at21 = sales.singleWhere((s) => s.amount == 21);
    expect(at21.bundlePrice, 20);
    expect(at21.commission, 2);
    expect(at21.extra, 1);
    expect(at21.profit, 3);
    expect(BusinessStats.total(sales, 1, (s) => s.profit), 5);
    expect(BusinessStats.total(sales, 1, (s) => s.bundlePrice), 40);
  });

  test('only sales dialed here and gone through are counted', () async {
    await offer(20, '*180*5*2*n*2*1#');
    await sale(20, TransactionStatuses.successfulPending);
    await sale(20, TransactionStatuses.error);
    await sale(20, TransactionStatuses.secondAttempt);
    await sale(20, TransactionStatuses.forwardedConfirmed);

    expect(await BusinessStats.sales(7), hasLength(1));
  });

  test('Pata Twice is a sale that uses airtime but earns no commission',
      () async {
    await offer(20, '*180*5*2*n*2*1#');
    await sale(20, TransactionStatuses.doneConfirmed);
    await sale(20, TransactionStatuses.pataTwice);

    final sales = await BusinessStats.sales(1);
    final totals = SalesTotals.of(sales);
    expect(totals.count, 2);
    expect(totals.airtime, 40);
    expect(totals.commission, 2);
    expect(totals.commissionMissed, 2);
  });

  test('a forwarded Pata Twice counts on the phone that dialed it', () async {
    await offer(20, '*180*5*2*n*2*1#');
    await sale(20, TransactionStatuses.pataTwice);
    await (await h.db).update(
        'transactions', {'forwardingRecipientDeviceName': 'Phone B'});

    expect(await BusinessStats.sales(1), isEmpty);
  });

  test('Pata Twice per bundle price, with the repeat fees paid', () async {
    await offer(20, '*180*5*2*n*2*1#');
    await offer(55, '*180*5*2*n*6*1#');
    await sale(20, TransactionStatuses.pataTwice, repeatFee: 1);
    await sale(20, TransactionStatuses.pataTwice);
    await sale(55, TransactionStatuses.pataTwice, repeatFee: 3);
    await sale(20, TransactionStatuses.doneConfirmed);

    final rows = BusinessStats.pataTwiceByBundle(await BusinessStats.sales(1));
    expect([for (final r in rows) r.bundlePrice], [20, 55]);
    expect(rows[0].totals.count, 2);
    expect(rows[0].totals.airtime, 40);
    expect(rows[0].totals.repeatFees, 1);
    expect(rows[0].totals.commissionMissed, 4);
    expect(rows[1].totals.repeatFees, 3);
  });

  test('a repeat fee is paid by the customer and is profit', () async {
    await offer(20, '*180*5*2*n*2*1#');
    await sale(20, TransactionStatuses.pataTwice, repeatFee: 2);

    final totals = SalesTotals.of(await BusinessStats.sales(1));
    expect(totals.paid, 22);
    expect(totals.repeatFees, 2);
    expect(totals.salesProfit, 2);
  });

  test('airtime bought at 90 per 100 earns 10% of the airtime used',
      () async {
    await offer(20, '*180*5*2*n*2*1#');
    await offer(21, '*180*5*2*n*2*1#');
    await BusinessStats.setPurchaseRate(90);
    await sale(21, TransactionStatuses.done);
    await sale(20, TransactionStatuses.done);

    final totals = SalesTotals.of(await BusinessStats.sales(1));
    expect(totals.airtime, 40);
    expect(totals.airtimeCost, closeTo(36, 1e-9));
    expect(totals.rateProfit, closeTo(4, 1e-9));
    expect(totals.commission, 4);
    expect(totals.extra, 1);
    expect(totals.salesProfit, 5);
    expect(totals.profit, closeTo(9, 1e-9));
  });

  test('each day is costed at the rate in force on it', () async {
    await offer(20, '*180*5*2*n*2*1#');
    final now = DateTime.now();
    await BusinessStats.setPurchaseRate(90,
        from: DateTime(now.year, now.month, now.day - 1));
    await BusinessStats.setPurchaseRate(95, from: now);
    await sale(20, TransactionStatuses.done, daysAgo: 2); // before any rate
    await sale(20, TransactionStatuses.done, daysAgo: 1);
    await sale(20, TransactionStatuses.done);

    final sales = await BusinessStats.sales(3);
    final byRate = {for (final s in sales) s.date: s.rateProfit};
    expect(byRate[BusinessStats.dates(3)[0]], 0);
    expect(byRate[BusinessStats.dates(3)[1]], closeTo(2, 1e-9));
    expect(byRate[BusinessStats.dates(3)[2]], closeTo(1, 1e-9));

    // Setting a rate again for the same day replaces it.
    await BusinessStats.setPurchaseRate(80, from: now);
    expect((await BusinessStats.purchaseRates()).map((r) => r.costPer100),
        [90, 80]);
  });

  test('Daily shows one day by hour, and the day before to compare',
      () async {
    await offer(20, '*180*5*2*n*2*1#');
    await sale(20, TransactionStatuses.done); // today, 12:00
    await sale(20, TransactionStatuses.done);
    await sale(20, TransactionStatuses.done, daysAgo: 1);

    final today = Period.current(Timeframe.day);
    final sales = await BusinessStats.salesOf(today);
    expect(sales.current, hasLength(2));
    expect(sales.previous, hasLength(1));
    final buckets = BusinessStats.perBucket(sales.current, today);
    expect(buckets, hasLength(24));
    expect(buckets[12].count, 2);
    expect(buckets[12].airtime, 40);

    final yesterday = today.previous;
    expect(yesterday.title, 'Yesterday');
    expect(yesterday.next, today);
    expect(today.next, isNull);
    expect((await BusinessStats.salesOf(yesterday)).current, hasLength(1));
  });

  test('week, month and year periods step without gaps', () {
    final end = DateTime(2026, 3, 10);
    final week = Period(Timeframe.week, end);
    expect(week.start, DateTime(2026, 3, 4));
    expect(week.previous.end, DateTime(2026, 3, 3));
    expect(week.bucketOf(Sale('04/03/2026', 20, 20, false)), 0);
    expect(week.bucketOf(Sale('10/03/2026', 20, 20, false)), 6);
    expect(week.bucketOf(Sale('03/03/2026', 20, 20, false)), isNull);

    final year = Period(Timeframe.year, end);
    expect(year.start, DateTime(2025, 4, 1));
    expect(year.bucketOf(Sale('15/04/2025', 20, 20, false)), 0);
    expect(year.bucketOf(Sale('01/03/2026', 20, 20, false)), 11);
    expect(year.previous.end, DateTime(2025, 3, 31));
  });

  test('the week is today and the 6 days before; the month 30 days',
      () async {
    await offer(20, '*180*5*2*n*2*1#');
    await sale(20, TransactionStatuses.done, daysAgo: 1);
    await sale(20, TransactionStatuses.done, daysAgo: 6);
    await sale(20, TransactionStatuses.done, daysAgo: 7);
    await sale(20, TransactionStatuses.done, daysAgo: 29);
    await sale(20, TransactionStatuses.done, daysAgo: 30);

    final sales = await BusinessStats.sales(30);
    num count(Sale _) => 1;
    expect(BusinessStats.yesterday(sales, count), 1);
    expect(BusinessStats.total(sales, 7, count), 2);
    expect(BusinessStats.total(sales, 30, count), 4);
  });

  group('new clients', () {
    Future<void> buy(int number, int amount, DateTime at,
        {String status = TransactionStatuses.doneConfirmed,
        String source = 'JANE WANJIKU'}) async {
      await (await h.db).insert('transactions', {
        'amount': amount,
        'number': number,
        'status': status,
        'source': source,
        'ussdDialed': '*180*5*2*0$number*2*1#',
        'date': getNormalDate(at),
        'timeStamp': at.millisecondsSinceEpoch,
      });
    }

    Future<void> client(int number, DateTime createdAt) async {
      await (await h.db).insert('clients', {
        'firstName': 'Old',
        'lastName': 'Client',
        'phoneNumber': '$number',
        'createdAt': createdAt.millisecondsSinceEpoch,
        'noOfPurchases': 3,
      });
    }

    test('first purchase in the period, with the bundle bought', () async {
      final offerId = await offer(20, '*180*5*2*n*2*1#');
      await (await h.db).update('ussdCodes', {'offerName': '1GB 1hr'},
          where: 'id = ?', whereArgs: [offerId]);
      final today = Period.current(Timeframe.day);
      final noon = DateTime(today.end.year, today.end.month, today.end.day, 12);
      final yesterday = noon.subtract(const Duration(days: 1));

      await buy(711111111, 20, noon); // new today
      await buy(711111111, 50, noon.add(const Duration(hours: 1)));
      await buy(722222222, 50, yesterday); // new yesterday, again today
      await buy(722222222, 20, noon);
      await buy(733333333, 20, noon,
          status: TransactionStatuses.error); // never bought
      // Old client whose earlier sales were deleted from History.
      await client(744444444, noon.subtract(const Duration(days: 40)));
      await buy(744444444, 20, noon);

      final result = await BusinessStats.newClientsOf(today);
      final c = result.current.single;
      expect(c.phone, '0711111111');
      expect(c.amount, 20);
      expect(c.offerName, '1GB 1hr');
      expect(c.name, 'JANE WANJIKU');
      expect(result.previous, 1, reason: '0722222222 was new yesterday');

      final week = await BusinessStats.newClientsOf(
          Period.current(Timeframe.week));
      expect(week.current.map((c) => c.phone),
          unorderedEquals(['0711111111', '0722222222']));
      expect(
          week.current.singleWhere((c) => c.phone == '0722222222').amount, 50);
    });
  });
}
