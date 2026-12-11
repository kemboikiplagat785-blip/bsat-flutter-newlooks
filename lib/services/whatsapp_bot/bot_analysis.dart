import 'bot_engine.dart';

/// One day of bot sessions.
class BotDay {
  BotDay(this.day);

  /// Midnight that starts the day.
  final DateTime day;
  final sessions = <BotSession>[];
  int paid = 0;
  int revenue = 0;
}

/// An offer's sales in the period.
class BotOfferSales {
  BotOfferSales(this.name);
  final String name;
  int sales = 0;
  int revenue = 0;
}

/// What the bot did in a period, worked out from its sessions.
class BotAnalysis {
  BotAnalysis._(this.sessions);

  final List<BotSession> sessions;

  /// Distinct customers (WhatsApp chats or SMS numbers).
  int customers = 0;

  /// Sessions whose payment arrived.
  int paid = 0;
  int completed = 0;
  int failed = 0;

  /// Ended before paying: cancelled, or the time to pay ran out.
  int dropped = 0;

  /// Still going: choosing, waiting for payment or buying.
  int open = 0;
  int revenue = 0;

  /// Newest day first.
  final days = <BotDay>[];

  /// Most sold first.
  final offers = <BotOfferSales>[];

  /// The hour (0–23) most sessions started in; null without sessions.
  int? busiestHour;

  /// Customers who started more than one session in the period.
  int repeatCustomers = 0;

  /// Paid out of all sessions; null without sessions.
  double? get conversion => sessions.isEmpty ? null : paid / sessions.length;

  /// Completed out of those with a result; null when none has one.
  double? get successRate =>
      completed + failed == 0 ? null : completed / (completed + failed);

  int? get averageSale => paid == 0 ? null : (revenue / paid).round();

  static const _openSteps = {
    BotStep.menu,
    BotStep.target,
    BotStep.payer,
    BotStep.confirm,
    BotStep.awaitingPayment,
    BotStep.buying,
  };

  factory BotAnalysis.of(Iterable<BotSession> all) {
    final list = all.toList()
      ..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    final a = BotAnalysis._(list);
    final perCustomer = <String, int>{};
    final perHour = <int, int>{};
    final perDay = <DateTime, BotDay>{};
    final perOffer = <String, BotOfferSales>{};
    for (final s in list) {
      final who = s.phone?.isNotEmpty == true ? s.phone! : s.chatKey;
      perCustomer[who] = (perCustomer[who] ?? 0) + 1;
      final t = DateTime.fromMillisecondsSinceEpoch(s.startedAt);
      perHour[t.hour] = (perHour[t.hour] ?? 0) + 1;
      final day = perDay.putIfAbsent(DateTime(t.year, t.month, t.day),
          () => BotDay(DateTime(t.year, t.month, t.day)));
      day.sessions.add(s);
      final wasPaid = s.paidAt != null || (s.amountPaid ?? 0) > 0;
      if (wasPaid) {
        final amount = s.amountPaid ?? s.price ?? 0;
        a.paid++;
        a.revenue += amount;
        day.paid++;
        day.revenue += amount;
        final name = s.offerName ?? 'Ksh ${s.price ?? amount} offer';
        final o = perOffer.putIfAbsent(name, () => BotOfferSales(name));
        o.sales++;
        o.revenue += amount;
      }
      switch (s.step) {
        case BotStep.completed:
          a.completed++;
        case BotStep.failed:
          a.failed++;
        case BotStep.cancelled || BotStep.expired:
          if (!wasPaid) a.dropped++;
        default:
          if (_openSteps.contains(s.step)) a.open++;
      }
    }
    a.customers = perCustomer.length;
    a.repeatCustomers = perCustomer.values.where((n) => n > 1).length;
    if (perHour.isNotEmpty) {
      a.busiestHour = (perHour.entries.toList()
            ..sort((x, y) => y.value != x.value
                ? y.value.compareTo(x.value)
                : x.key.compareTo(y.key)))
          .first
          .key;
    }
    a.days
        .addAll(perDay.values.toList()..sort((x, y) => y.day.compareTo(x.day)));
    a.offers.addAll(perOffer.values.toList()
      ..sort((x, y) => y.sales != x.sales
          ? y.sales.compareTo(x.sales)
          : y.revenue.compareTo(x.revenue)));
    return a;
  }
}
