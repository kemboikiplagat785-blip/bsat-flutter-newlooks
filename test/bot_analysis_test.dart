// Bot sessions by day, with the period's figures. Synthetic data only.
import 'package:bsat/services/whatsapp_bot/bot_analysis.dart';
import 'package:bsat/services/whatsapp_bot/bot_engine.dart';
import 'package:bsat/services/whatsapp_bot/whatsapp_bot_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  BotSession s(
    DateTime at,
    BotStep step, {
    String chat = 'c1',
    int? paid,
    String offer = '1GB',
  }) =>
      BotSession(
        chatKey: chat,
        step: step,
        offerName: offer,
        price: paid ?? 20,
        startedAt: at.millisecondsSinceEpoch,
        lastActivityAt: at.millisecondsSinceEpoch,
        amountPaid: paid,
        paidAt: paid == null ? null : at.millisecondsSinceEpoch,
      );

  test('figures, days newest first, top offers and the busiest hour', () {
    final mon = DateTime(2026, 12, 7);
    final tue = DateTime(2026, 12, 8);
    final a = BotAnalysis.of([
      s(mon.add(const Duration(hours: 9)), BotStep.completed, paid: 20),
      s(mon.add(const Duration(hours: 9, minutes: 5)), BotStep.expired,
          chat: 'c2'),
      s(tue.add(const Duration(hours: 18)), BotStep.completed,
          paid: 99, offer: '5GB'),
      s(tue.add(const Duration(hours: 9)), BotStep.failed, paid: 20),
      s(tue.add(const Duration(hours: 10)), BotStep.awaitingPayment,
          chat: 'c3'),
      s(tue.add(const Duration(hours: 11)), BotStep.cancelled, chat: 'c3'),
    ]);

    expect(a.sessions.length, 6);
    expect(a.paid, 3);
    expect(a.revenue, 139);
    expect(a.completed, 2);
    expect(a.failed, 1);
    expect(a.dropped, 2);
    expect(a.open, 1);
    expect(a.customers, 3);
    expect(a.repeatCustomers, 2, reason: 'c1 three times, c3 twice');
    expect(a.conversion, 0.5);
    expect(a.averageSale, 46);
    expect(a.busiestHour, 9);
    expect([for (final d in a.days) d.day], [tue, mon]);
    expect(a.days.first.sessions.length, 4);
    expect(a.days.first.revenue, 119);
    expect(a.offers.first.name, '1GB');
    expect(a.offers.first.sales, 2);
  });

  test('no sessions: nothing to divide', () {
    final a = BotAnalysis.of(const []);
    expect(a.conversion, isNull);
    expect(a.averageSale, isNull);
    expect(a.busiestHour, isNull);
  });

  test('yesterday, today, this week and this month', () {
    final now = DateTime(2026, 12, 10, 15); // a Thursday
    int ms(DateTime d) => d.millisecondsSinceEpoch;
    expect(BotPeriod.yesterday.range(now),
        (ms(DateTime(2026, 12, 9)), ms(DateTime(2026, 12, 10))));
    expect(BotPeriod.week.range(now).$1, ms(DateTime(2026, 12, 7)));
    expect(BotPeriod.month.range(now).$1, ms(DateTime(2026, 12, 1)));
  });
}
