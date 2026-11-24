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

  Future<void> sale(int amount, String status, {int daysAgo = 0}) async {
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
}
