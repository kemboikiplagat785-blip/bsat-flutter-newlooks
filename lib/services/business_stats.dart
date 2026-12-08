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

  /// Sold again to a customer already recommended today (Pata Twice):
  /// Safaricom pays no commission on it.
  final bool pataTwice;

  /// The repeat fee the customer paid on top of [amount] for a Pata Twice
  /// sale (KSh 1 for a 20 bundle sold again at 21); 0 when none.
  final int repeatFee;

  /// A free bundle a customer's rewards points paid for: [amount] is 0, so
  /// its bundle price counts against the profit.
  final bool reward;

  /// When it was dialed; the start of [date] when unknown.
  final DateTime time;

  /// What the user paid for Ksh 100 of airtime on [date] (see
  /// [BusinessStats.purchaseRates]): 100 when no rate is set.
  final double costPer100;

  Sale(
    this.date,
    this.amount,
    this.bundlePrice,
    this.earnsCommission, {
    DateTime? time,
    this.costPer100 = 100,
    this.pataTwice = false,
    this.repeatFee = 0,
    this.reward = false,
  }) : time = time ?? BusinessStats.parseDate(date) ?? DateTime(1970);

  double get commission =>
      earnsCommission && !pataTwice ? bundlePrice * 0.1 : 0;

  /// The commission a Bingwa sale would have earned had it not been Pata
  /// Twice.
  double get commissionMissed =>
      earnsCommission && pataTwice ? bundlePrice * 0.1 : 0;

  /// Paid above the bundle price, e.g. 1 for a 20 bundle sold at 21.
  /// 0 for a free bundle: its cost is [rewardCost].
  int get extra => reward ? 0 : amount - bundlePrice;

  /// What a free bundle cost: its bundle price; 0 for a sale.
  int get rewardCost => reward ? bundlePrice : 0;

  /// What the airtime of this sale cost the user: 18 for a 20 bundle when
  /// Ksh 90 buys Ksh 100 of airtime.
  double get airtimeCost => bundlePrice * costPer100 / 100;

  /// Earned by buying the airtime below its face value: 2 in that example.
  double get rateProfit => bundlePrice - airtimeCost;

  /// Commission, the amount sold above the bundle price, and any repeat
  /// fee.
  double get salesProfit => commission + extra + repeatFee - rewardCost;

  /// Everything the sale earns: [salesProfit] plus [rateProfit]. The same as
  /// what the customer paid, plus commission, less what the airtime cost.
  double get profit => salesProfit + rateProfit;
}

/// A customer whose first purchase from this phone was in the period shown.
class NewClient {
  /// 9 digits, without the leading 0.
  final int number;
  final String name;

  /// What the first purchase was: the amount paid and its offer.
  final int amount;
  final String offerName;
  final DateTime time;

  const NewClient({
    required this.number,
    required this.name,
    required this.amount,
    required this.offerName,
    required this.time,
  });

  String get phone => '0$number';
}

/// A rate the user bought airtime at, from [from] until the next rate.
class AirtimeRate {
  final DateTime from;

  /// Ksh paid for Ksh 100 of airtime: 90 is a 10% discount.
  final double costPer100;

  const AirtimeRate(this.from, this.costPer100);

  double get discountPercent => 100 - costPer100;
}

/// Sums over a set of sales.
class SalesTotals {
  int count = 0;
  double paid = 0;
  double airtime = 0;
  double airtimeCost = 0;
  double commission = 0;
  double commissionMissed = 0;
  double extra = 0;
  double repeatFees = 0;
  double rateProfit = 0;

  /// Free bundles given for rewards points, and their bundle price.
  int rewards = 0;
  double rewardsCost = 0;

  SalesTotals();

  factory SalesTotals.of(Iterable<Sale> sales) {
    final totals = SalesTotals();
    sales.forEach(totals.add);
    return totals;
  }

  factory SalesTotals.sum(Iterable<SalesTotals> parts) {
    final totals = SalesTotals();
    for (final part in parts) {
      totals
        ..count += part.count
        ..paid += part.paid
        ..airtime += part.airtime
        ..airtimeCost += part.airtimeCost
        ..commission += part.commission
        ..commissionMissed += part.commissionMissed
        ..extra += part.extra
        ..repeatFees += part.repeatFees
        ..rateProfit += part.rateProfit
        ..rewards += part.rewards
        ..rewardsCost += part.rewardsCost;
    }
    return totals;
  }

  void add(Sale sale) {
    count++;
    paid += sale.amount + sale.repeatFee;
    airtime += sale.bundlePrice;
    airtimeCost += sale.airtimeCost;
    commission += sale.commission;
    commissionMissed += sale.commissionMissed;
    extra += sale.extra;
    repeatFees += sale.repeatFee;
    rateProfit += sale.rateProfit;
    if (sale.reward) {
      rewards++;
      rewardsCost += sale.bundlePrice;
    }
  }

  double get salesProfit => commission + extra + repeatFees - rewardsCost;
  double get profit => salesProfit + rateProfit;

  /// Profit as a share of what customers paid, in percent.
  double get margin => paid == 0 ? 0 : profit / paid * 100;
}

enum Timeframe { day, week, month, year }

/// The days Business insights shows: one day (by hour), 7 or 30 days (by
/// day) or 12 calendar months (by month), ending on [end].
class Period {
  final Timeframe timeframe;

  /// The last day shown, at midnight.
  final DateTime end;

  Period(this.timeframe, DateTime end)
      : end = DateTime(end.year, end.month, end.day);

  /// The period ending today.
  factory Period.current(Timeframe timeframe) =>
      Period(timeframe, DateTime.now());

  static DateTime get _today {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }

  DateTime get start => switch (timeframe) {
        Timeframe.day => end,
        Timeframe.week => DateTime(end.year, end.month, end.day - 6),
        Timeframe.month => DateTime(end.year, end.month, end.day - 29),
        Timeframe.year => DateTime(end.year, end.month - 11, 1),
      };

  /// Midnight after [end].
  DateTime get endExclusive => DateTime(end.year, end.month, end.day + 1);

  bool get isCurrent => !end.isBefore(_today);

  /// The period of the same length just before this one.
  Period get previous =>
      Period(timeframe, DateTime(start.year, start.month, start.day - 1));

  /// The period after this one, ending today at the latest; null when this
  /// one ends today.
  Period? get next {
    if (isCurrent) return null;
    final shifted = switch (timeframe) {
      Timeframe.day => DateTime(end.year, end.month, end.day + 1),
      Timeframe.week => DateTime(end.year, end.month, end.day + 7),
      Timeframe.month => DateTime(end.year, end.month, end.day + 30),
      // The last day of the month 12 months on.
      Timeframe.year => DateTime(end.year + 1, end.month + 1, 0),
    };
    return Period(timeframe, shifted.isAfter(_today) ? _today : shifted);
  }

  /// The bars of a chart: 24 hours, one per day, or 12 months.
  int get bucketCount => switch (timeframe) {
        Timeframe.day => 24,
        Timeframe.week => 7,
        Timeframe.month => 30,
        Timeframe.year => 12,
      };

  /// The bucket [sale] falls in, or null when outside the period. The date
  /// column decides the day, as in History.
  int? bucketOf(Sale sale) {
    final day = BusinessStats.parseDate(sale.date);
    if (day == null || day.isBefore(start) || !day.isBefore(endExclusive)) {
      return null;
    }
    return switch (timeframe) {
      Timeframe.day => sale.time.hour,
      Timeframe.year => (day.year - start.year) * 12 + day.month - start.month,
      _ => DateTime.utc(day.year, day.month, day.day)
          .difference(DateTime.utc(start.year, start.month, start.day))
          .inDays,
    };
  }

  /// The first moment of bucket [i].
  DateTime bucketStart(int i) => switch (timeframe) {
        Timeframe.day => DateTime(end.year, end.month, end.day, i),
        Timeframe.year => DateTime(start.year, start.month + i, 1),
        _ => DateTime(start.year, start.month, start.day + i),
      };

  /// A short axis label for bucket [i]: 06h, Mon, 25/11 or Nov.
  String bucketLabel(int i) {
    final at = bucketStart(i);
    return switch (timeframe) {
      Timeframe.day => '${at.hour.toString().padLeft(2, '0')}h',
      Timeframe.week => weekdays[at.weekday - 1],
      Timeframe.month => '${at.day}/${at.month}',
      Timeframe.year => months[at.month - 1],
    };
  }

  /// A full name for bucket [i]: 06:00–07:00, Mon 25 Nov or Nov 2026.
  String bucketTitle(int i) {
    final at = bucketStart(i);
    String two(int n) => n.toString().padLeft(2, '0');
    return switch (timeframe) {
      Timeframe.day => '${two(at.hour)}:00–${two((at.hour + 1) % 24)}:00',
      Timeframe.year => '${months[at.month - 1]} ${at.year}',
      _ => '${weekdays[at.weekday - 1]} ${at.day} ${months[at.month - 1]}',
    };
  }

  /// What the period covers: Today, Yesterday, Mon 23 Nov, 19 – 25 Nov or
  /// Dec 2025 – Nov 2026.
  String get title {
    String day(DateTime d) => '${d.day} ${months[d.month - 1]}';
    final today = _today;
    final year = end.year == today.year ? '' : ' ${end.year}';
    switch (timeframe) {
      case Timeframe.day:
        if (end == today) return 'Today';
        if (end == DateTime(today.year, today.month, today.day - 1)) {
          return 'Yesterday';
        }
        return '${weekdays[end.weekday - 1]} ${day(end)}$year';
      case Timeframe.week:
      case Timeframe.month:
        final from = start.month == end.month ? '${start.day}' : day(start);
        return '$from – ${day(end)}$year';
      case Timeframe.year:
        return '${months[start.month - 1]} ${start.year} – '
            '${months[end.month - 1]} ${end.year}';
    }
  }

  /// The period before, as a sentence ends: "vs yesterday".
  String get previousName => switch (timeframe) {
        Timeframe.day => isCurrent ? 'yesterday' : 'the day before',
        Timeframe.week => 'the 7 days before',
        Timeframe.month => 'the 30 days before',
        Timeframe.year => 'the 12 months before',
      };

  static const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  static const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  @override
  bool operator ==(Object other) =>
      other is Period && other.timeframe == timeframe && other.end == end;

  @override
  int get hashCode => Object.hash(timeframe, end);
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

  /// A sale: [saleStatuses], or Pata Twice dialed here (sold without
  /// commission). A Pata Twice row that was forwarded (it names the phone
  /// it went to) is that phone's sale.
  static String get saleStatusSql =>
      "(status IN (${saleStatuses.map((s) => "'$s'").join(', ')}) OR "
      "(status = '${TransactionStatuses.pataTwice}' AND "
      "COALESCE(forwardingRecipientDeviceName, '') = ''))";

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

  /// A History date (dd/MM/yyyy) at midnight, or null when malformed.
  static DateTime? parseDate(String date) {
    final parts = date.split('/');
    if (parts.length != 3) return null;
    final day = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]);
    final year = int.tryParse(parts[2]);
    if (day == null || month == null || year == null) return null;
    return DateTime(year, month, day);
  }

  /// The rates the user bought airtime at, oldest first.
  static Future<List<AirtimeRate>> purchaseRates() async {
    final rows = await SQLiteService().rawQueryInput(
      'SELECT effectiveFrom, costPer100 FROM airtimePurchaseRates '
      'ORDER BY effectiveFrom',
      [],
    );
    return [
      for (final row in rows)
        if ((row['costPer100'] as num?)?.toDouble() case final cost?)
          AirtimeRate(
            DateTime.fromMillisecondsSinceEpoch(
                (row['effectiveFrom'] as num).toInt()),
            cost,
          ),
    ];
  }

  /// Ksh [costPer100] buys Ksh 100 of airtime from [from] (today when null)
  /// until the next rate. A rate already set for that day is replaced.
  static Future<void> setPurchaseRate(double costPer100,
      {DateTime? from}) async {
    if (!(costPer100 > 0 && costPer100 <= 200)) {
      throw ArgumentError.value(costPer100, 'costPer100', 'must be 0–200');
    }
    final day = from ?? DateTime.now();
    final midnight = DateTime(day.year, day.month, day.day);
    final db = await SQLiteService().database;
    await db.rawInsert(
      'INSERT OR REPLACE INTO airtimePurchaseRates '
      '(effectiveFrom, costPer100, createdAt) VALUES (?, ?, ?)',
      [
        midnight.millisecondsSinceEpoch,
        costPer100,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  /// Removes the rate that starts on [from].
  static Future<void> deletePurchaseRate(DateTime from) async {
    final midnight = DateTime(from.year, from.month, from.day);
    final db = await SQLiteService().database;
    await db.rawDelete(
      'DELETE FROM airtimePurchaseRates WHERE effectiveFrom = ?',
      [midnight.millisecondsSinceEpoch],
    );
  }

  /// What Ksh 100 of airtime cost on [day] by [rates] (oldest first): 100,
  /// face value, before the first rate.
  static double costPer100On(List<AirtimeRate> rates, DateTime day) {
    var cost = 100.0;
    for (final rate in rates) {
      if (rate.from.isAfter(day)) break;
      cost = rate.costPer100;
    }
    return cost;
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
  static Future<List<Sale>> sales(int days) =>
      salesBetween(startOfDays(days), null);

  /// This phone's sales from [startMs] until [endMs] (none: now), each
  /// costed at the airtime rate of its day.
  static Future<List<Sale>> salesBetween(int startMs, int? endMs) async {
    final prices = await bundlePrices();
    final rates = await purchaseRates();
    final rows = await SQLiteService().rawQueryInput('''
      SELECT date, amount, ussdDialed, timeStamp, status, repeatFeeAmount,
        source
      FROM transactions
      WHERE timeStamp >= ? ${endMs == null ? '' : 'AND timeStamp < ?'}
        AND $saleStatusSql
    ''', [startMs, if (endMs != null) endMs]);
    final sales = <Sale>[];
    for (final row in rows) {
      final amount = int.tryParse(row['amount']?.toString() ?? '');
      if (amount == null) continue;
      final date = row['date']?.toString() ?? '';
      final stamp = int.tryParse(row['timeStamp']?.toString() ?? '');
      final time =
          stamp == null ? null : DateTime.fromMillisecondsSinceEpoch(stamp);
      // A free bundle: the customer paid nothing for it.
      final reward = row['source'] == 'reward';
      sales.add(Sale(
        date,
        reward ? 0 : amount,
        prices[amount]?.price ?? amount,
        (row['ussdDialed']?.toString().trim().startsWith('*180*') ?? false) ||
            (prices[amount]?.bingwa ?? false),
        time: time,
        costPer100:
            costPer100On(rates, parseDate(date) ?? time ?? DateTime(1970)),
        pataTwice: row['status'] == TransactionStatuses.pataTwice,
        repeatFee: row['status'] == TransactionStatuses.pataTwice
            ? int.tryParse(row['repeatFeeAmount']?.toString() ?? '') ?? 0
            : 0,
        reward: reward,
      ));
    }
    return sales;
  }

  /// The Pata Twice sales among [sales], totalled per bundle price (20, 55
  /// and every other *180* bundle sold), cheapest first.
  static List<({int bundlePrice, SalesTotals totals})> pataTwiceByBundle(
      Iterable<Sale> sales) {
    final byPrice = <int, SalesTotals>{};
    for (final sale in sales) {
      if (!sale.pataTwice) continue;
      byPrice.putIfAbsent(sale.bundlePrice, SalesTotals.new).add(sale);
    }
    final prices = byPrice.keys.toList()..sort();
    return [
      for (final price in prices) (bundlePrice: price, totals: byPrice[price]!)
    ];
  }

  /// Customers whose first sale on this phone falls between [startMs] and
  /// [endMs], newest first, each with what they bought. A customer already
  /// in Clients before [startMs] (whose older sales were deleted from
  /// History) is not new.
  static Future<List<NewClient>> newClientsBetween(
      int startMs, int endMs) async {
    const day = 86400000;
    final rows = await SQLiteService().rawQueryInput('''
      SELECT t.number AS number, t.amount AS amount, t.timeStamp AS at,
             t.source AS source, c.firstName AS firstName,
             c.lastName AS lastName
      FROM transactions t
      JOIN (
        SELECT number, MIN(timeStamp) AS firstAt
        FROM transactions
        WHERE $saleStatusSql AND number IS NOT NULL
        GROUP BY number
      ) f ON t.number = f.number AND t.timeStamp = f.firstAt
      LEFT JOIN clients c ON c.phoneNumber = CAST(t.number AS TEXT)
      WHERE f.firstAt >= ? AND f.firstAt < ?
        AND $saleStatusSql
        AND (c.id IS NULL OR c.createdAt >= ?)
      GROUP BY t.number
      ORDER BY t.timeStamp DESC
    ''', [startMs, endMs, startMs - day]);

    final offers = await SQLiteService().rawQueryInput(
        'SELECT amount, offerName FROM ussdCodes ORDER BY enabled DESC, id ASC',
        const []);
    final offerByAmount = <int, String>{};
    for (final o in offers) {
      final amount = int.tryParse(o['amount']?.toString() ?? '');
      final name = o['offerName']?.toString().trim() ?? '';
      if (amount != null && name.isNotEmpty) {
        offerByAmount.putIfAbsent(amount, () => name);
      }
    }

    final clients = <NewClient>[];
    for (final row in rows) {
      final number = int.tryParse(row['number']?.toString() ?? '');
      final amount = int.tryParse(row['amount']?.toString() ?? '');
      final at = int.tryParse(row['at']?.toString() ?? '');
      if (number == null || number <= 0 || amount == null || at == null) {
        continue;
      }
      final saved = '${row['firstName'] ?? ''} ${row['lastName'] ?? ''}'
          .replaceAll(RegExp(r'\bClient$'), '')
          .trim();
      final source = row['source']?.toString().trim() ?? '';
      final fromSms = const {'manual', 'scheduled', 'unknown', 'null', ''}
              .contains(source.toLowerCase())
          ? ''
          : source;
      clients.add(NewClient(
        number: number,
        name: saved.isNotEmpty && saved != 'Unknown' ? saved : fromSms,
        amount: amount,
        offerName: offerByAmount[amount] ?? 'Ksh $amount offer',
        time: DateTime.fromMillisecondsSinceEpoch(at),
      ));
    }
    return clients;
  }

  /// New clients of [period] and of the period before it.
  static Future<({List<NewClient> current, int previous})> newClientsOf(
      Period period) async {
    final current = await newClientsBetween(
      period.start.millisecondsSinceEpoch,
      period.endExclusive.millisecondsSinceEpoch,
    );
    final previous = period.previous;
    final before = await newClientsBetween(
      previous.start.millisecondsSinceEpoch,
      previous.endExclusive.millisecondsSinceEpoch,
    );
    return (current: current, previous: before.length);
  }

  /// The sales of [period] and of the period before it, from one query.
  static Future<({List<Sale> current, List<Sale> previous})> salesOf(
      Period period) async {
    final previous = period.previous;
    // A day of margin each side: the date column, not the timestamp,
    // decides the day of a sale.
    final from = DateTime(
        previous.start.year, previous.start.month, previous.start.day - 1);
    final to = DateTime(period.endExclusive.year, period.endExclusive.month,
        period.endExclusive.day + 1);
    final sales = await salesBetween(
        from.millisecondsSinceEpoch, to.millisecondsSinceEpoch);
    return (
      current: [
        for (final s in sales)
          if (period.bucketOf(s) != null) s
      ],
      previous: [
        for (final s in sales)
          if (previous.bucketOf(s) != null) s
      ],
    );
  }

  /// The totals of each bucket of [period] (see [Period.bucketOf]).
  static List<SalesTotals> perBucket(List<Sale> sales, Period period) {
    final buckets = List.generate(period.bucketCount, (_) => SalesTotals());
    for (final sale in sales) {
      final i = period.bucketOf(sale);
      if (i != null && i < buckets.length) buckets[i].add(sale);
    }
    return buckets;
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
