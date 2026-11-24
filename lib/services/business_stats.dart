import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/date_ops.dart';

import 'sqlite_service.dart';

/// One sale this phone dialed successfully.
class Sale {
  final String date;

  /// What the customer paid.
  final int amount;

  /// What the bundle cost in airtime (see [BusinessStats.bundlePrices]).
  final int bundlePrice;

  /// Bingwa bundles (codes starting *180*) earn 10% commission.
  final bool earnsCommission;

  const Sale(this.date, this.amount, this.bundlePrice, this.earnsCommission);

  double get commission => earnsCommission ? bundlePrice * 0.1 : 0;

  /// Paid above the bundle price, e.g. 1 for a 20 bundle sold at 21.
  int get extra => amount - bundlePrice;

  double get profit => commission + extra;
}

/// Totals for Business insights, from the transactions this phone dialed.
class BusinessStats {
  /// Dialed here and gone through. Forwarded jobs are counted on the phone
  /// that dialed them, so a sale is never counted twice.
  static const saleStatuses = [
    TransactionStatuses.done,
    TransactionStatuses.successfulPending,
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.advancedUssd,
  ];

  static String get saleStatusSql =>
      "status IN (${saleStatuses.map((s) => "'$s'").join(', ')})";

  /// Midnight [days] - 1 days ago: with today, [days] calendar days.
  static int startOfDays(int days) {
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day)
        .subtract(Duration(days: days - 1));
    return start.millisecondsSinceEpoch;
  }

  /// The last [days] calendar days as History dates, oldest first.
  static List<String> dates(int days) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return List.generate(
      days,
      (i) => getNormalDate(today.subtract(Duration(days: days - 1 - i))),
    );
  }

  /// The USSD codes of each offer, by offer id.
  static Future<Map<int, Set<String>>> _codesByOffer() async {
    final rows = await SQLiteService().rawQueryInput(
      'SELECT ussdCodeId, code FROM ussdCodeVariants',
      [],
    );
    final codes = <int, Set<String>>{};
    for (final row in rows) {
      final id = int.tryParse(row['ussdCodeId']?.toString() ?? '');
      final code = row['code']?.toString().trim().toLowerCase() ?? '';
      if (id == null || code.isEmpty) continue;
      codes.putIfAbsent(id, () => {}).add(code);
    }
    return codes;
  }

  /// The bundle price for an offer with no price of its own: the cheapest
  /// offer dialing one of the same [codes] (20 for offers of 20, 21 and 25
  /// that dial one code), else [amount] itself.
  static int suggestedPrice({
    required int amount,
    required Set<String> codes,
    required List<({int amount, Set<String> codes})> offers,
  }) {
    var price = amount;
    for (final offer in offers) {
      if (offer.amount > 0 &&
          offer.amount < price &&
          offer.codes.any(codes.contains)) {
        price = offer.amount;
      }
    }
    return price;
  }

  /// The price [suggestedPrice] gives offer [offerId] (its own price aside),
  /// or null when the offer is not found.
  static Future<int?> suggestedPriceFor(int offerId) async {
    final offerRows = await SQLiteService().rawQueryInput(
      'SELECT id, amount FROM ussdCodes',
      [],
    );
    final codesByOffer = await _codesByOffer();
    final offers = [
      for (final row in offerRows)
        (
          amount: int.tryParse(row['amount']?.toString() ?? '') ?? 0,
          codes: codesByOffer[row['id']] ?? const <String>{},
        ),
    ];
    for (var i = 0; i < offerRows.length; i++) {
      if (offerRows[i]['id'] != offerId) continue;
      return suggestedPrice(
        amount: offers[i].amount,
        codes: offers[i].codes,
        offers: offers,
      );
    }
    return null;
  }

  /// Bundle price by offer amount: the price set on the offer, else
  /// [suggestedPrice]. Also whether the offer is a Bingwa (*180*) offer.
  static Future<Map<int, ({int price, bool bingwa})>> bundlePrices() async {
    final offerRows = await SQLiteService().rawQueryInput(
      'SELECT id, amount, bundlePrice FROM ussdCodes',
      [],
    );
    final codesByOffer = await _codesByOffer();
    final offers = [
      for (final row in offerRows)
        (
          amount: int.tryParse(row['amount']?.toString() ?? '') ?? 0,
          codes: codesByOffer[row['id']] ?? const <String>{},
        ),
    ];
    final prices = <int, ({int price, bool bingwa})>{};
    for (var i = 0; i < offerRows.length; i++) {
      final offer = offers[i];
      if (offer.amount <= 0) continue;
      final set = int.tryParse(offerRows[i]['bundlePrice']?.toString() ?? '');
      final price = set != null && set > 0
          ? set
          : suggestedPrice(
              amount: offer.amount, codes: offer.codes, offers: offers);
      final bingwa = offer.codes.any((c) => c.startsWith('*180*'));
      final known = prices[offer.amount];
      // Two offers of one amount (one per SIM): the lower price.
      if (known == null || price < known.price) {
        prices[offer.amount] =
            (price: price, bingwa: bingwa || known?.bingwa == true);
      }
    }
    return prices;
  }

  /// This phone's sales of the last [days] calendar days.
  static Future<List<Sale>> sales(int days) async {
    final prices = await bundlePrices();
    final rows = await SQLiteService().rawQueryInput('''
      SELECT date, amount, ussdDialed
      FROM transactions
      WHERE timeStamp >= ? AND $saleStatusSql
    ''', [startOfDays(days)]);
    return [
      for (final row in rows)
        if (int.tryParse(row['amount']?.toString() ?? '') case final amount?)
          Sale(
            row['date']?.toString() ?? '',
            amount,
            prices[amount]?.price ?? amount,
            (row['ussdDialed']?.toString().trim().startsWith('*180*') ??
                    false) ||
                (prices[amount]?.bingwa ?? false),
          ),
    ];
  }

  /// [value] of each sale summed per date, over the last [days] days.
  static List<Map<String, dynamic>> perDay(
    List<Sale> sales,
    int days,
    num Function(Sale sale) value,
  ) {
    final totals = <String, num>{};
    for (final sale in sales) {
      totals[sale.date] = (totals[sale.date] ?? 0) + value(sale);
    }
    return [
      for (final date in dates(days)) {'date': date, 'total': totals[date] ?? 0}
    ];
  }

  /// [value] summed over the sales of the last [days] days (1 is today).
  static num total(List<Sale> sales, int days, num Function(Sale sale) value) {
    final wanted = dates(days).toSet();
    return sales
        .where((sale) => wanted.contains(sale.date))
        .fold<num>(0, (sum, sale) => sum + value(sale));
  }

  /// [value] summed over yesterday's sales.
  static num yesterday(List<Sale> sales, num Function(Sale sale) value) {
    final date = dates(2).first;
    return sales
        .where((sale) => sale.date == date)
        .fold<num>(0, (sum, sale) => sum + value(sale));
  }
}
