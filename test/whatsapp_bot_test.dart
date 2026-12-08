// WhatsApp sales bot: the conversation, number and M-Pesa parsing, payment
// matching, and the saved flow from payment to result. Synthetic data only.
import 'package:bsat/services/shop_order_service.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/whatsapp_bot/bot_engine.dart';
import 'package:bsat/services/whatsapp_bot/bot_settings.dart';
import 'package:bsat/services/whatsapp_bot/whatsapp_bot_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/stage0_harness.dart';

void main() {
  const settings = WhatsappBotSettings(
    enabled: true,
    triggers: ' *444#, Hi ,hi',
    till: '123456',
    paymentWindowMinutes: 3,
    inactivityMinutes: 10,
  );
  const offers = [
    BotOffer(id: 1, name: '1 GB - 24HRS', price: 99),
    BotOffer(id: 2, name: '250MB - 24HRS', price: 20),
  ];
  final engine = WhatsappBotEngine(settings, offers);
  final t0 = DateTime(2026, 12, 8, 10);

  BotTurn say(BotSession? s, String text, [Duration after = Duration.zero]) =>
      engine.onMessage(
          latest: s, chatKey: 'chat1', text: text, now: t0.add(after));

  /// A session up to the payment, the way a customer gets there.
  BotSession waitingForPayment() {
    var s = say(null, 'Hi').session!;
    s = say(s, '1').session!;
    s = say(s, '0711 222 333').session!;
    s = say(s, '+254 722 333 444').session!;
    return say(s, '1').session!;
  }

  group('phone numbers', () {
    test('Kenyan numbers typed any usual way', () {
      for (final input in [
        '0712345678',
        '0712 345 678',
        '254712345678',
        '+254712345678',
        '+254 712 345 678',
        '712345678',
      ]) {
        expect(parseKenyanPhone(input), '0712345678', reason: input);
      }
      expect(parseKenyanPhone('0110 123 456'), '0110123456');
      expect(parseKenyanPhone('011012345'), isNull);
      expect(parseKenyanPhone('0812345678'), isNull);
      expect(parseKenyanPhone('my number 0712345678'), isNull);
      expect(parseKenyanPhone(''), isNull);
    });
  });

  group('conversation', () {
    test('a trigger sends the menu of the selected offers', () {
      final turn = say(null, ' hi ');
      expect(turn.session!.step, BotStep.menu);
      expect(
          turn.replies.single,
          'Welcome! Select an offer:\n1. 1 GB - 24HRS - Ksh99\n'
          '2. 250MB - 24HRS - Ksh20');
    });

    test('triggers are case-sensitive as typed', () {
      expect(say(null, 'HI').isEmpty, isTrue);
      expect(say(null, '*444#').session, isNotNull);
    });

    test('messages without a session are ignored', () {
      expect(say(null, 'hello').isEmpty, isTrue);
    });

    test('every step to the payment instructions', () {
      var turn = say(null, 'Hi');
      turn = say(turn.session, '1');
      expect(turn.replies, [
        'Selected: 1 GB - 24HRS (Ksh99)',
        'Enter the number to buy for (Target Number):',
      ]);
      turn = say(turn.session, '0711 222 333');
      expect(turn.session!.target, '0711222333');
      expect(turn.replies.single, 'Enter the paying M-Pesa number:');
      turn = say(turn.session, '254722333444');
      expect(turn.session!.payer, '0722333444');
      expect(turn.replies.single,
          'Confirm:\n1 GB - 24HRS\nTarget: 0711222333\nPay: Ksh99\n\n1. Yes\n2. No');
      turn = say(turn.session, '1', const Duration(seconds: 30));
      expect(turn.session!.step, BotStep.awaitingPayment);
      expect(
          turn.session!.deadline,
          t0
              .add(const Duration(minutes: 3, seconds: 30))
              .millisecondsSinceEpoch);
      expect(turn.replies.single, contains('Buy goods 123456'));
      expect(turn.replies.single, contains('You have 3 minutes'));
    });

    test('an invalid choice sends the menu again', () {
      final s = say(null, 'Hi').session;
      for (final bad in ['0', '3', 'one', '']) {
        final turn = say(s, bad);
        expect(turn.session!.step, BotStep.menu);
        expect(turn.replies.single, startsWith('Welcome! Select an offer:'));
      }
    });

    test('invalid numbers are asked for again', () {
      var s = say(null, 'Hi').session!;
      s = say(s, '2').session!;
      var turn = say(s, '12345');
      expect(turn.session!.step, BotStep.target);
      expect(turn.replies.single, contains('not a valid'));
      s = say(s, '0711222333').session!;
      turn = say(s, 'pay from me');
      expect(turn.session!.step, BotStep.payer);
      expect(turn.replies.single, contains('not a valid'));
    });

    test('confirm: anything but 1 or 2 asks again, 2 cancels', () {
      var s = say(null, 'Hi').session!;
      s = say(s, '2').session!;
      s = say(s, '0711222333').session!;
      s = say(s, '0722333444').session!;
      expect(say(s, 'yes').replies.single, startsWith('Confirm:'));
      final turn = say(s, '2');
      expect(turn.session!.step, BotStep.cancelled);
      expect(turn.replies.single, contains('cancelled'));
      expect(turn.replies.single, contains('Send *444# to start again'));
      expect(say(turn.session, 'hello').isEmpty, isTrue);
    });

    test('a trigger restarts, ending the open session', () {
      final s = waitingForPayment();
      final turn = say(s, 'hi');
      expect(turn.closed!.step, BotStep.cancelled);
      expect(turn.session!.step, BotStep.menu);
      expect(turn.session!.id, isNull, reason: 'a new session');
    });

    test('a session waiting for an answer ends after inactivity', () {
      final s = say(null, 'Hi').session!;
      final turn = say(s, '1', const Duration(minutes: 11));
      expect(turn.session!.step, BotStep.expired);
      expect(turn.replies.single, contains('expired'));
      // Told once.
      expect(
          say(turn.session, '1', const Duration(minutes: 12)).isEmpty, isTrue);
    });

    test('the tick ends idle sessions quietly and tells the payment timeout',
        () {
      final idle = say(null, 'Hi').session!;
      var turn = engine.onTick(idle, t0.add(const Duration(minutes: 5)));
      expect(turn.isEmpty, isTrue);
      turn = engine.onTick(idle, t0.add(const Duration(minutes: 11)));
      expect(turn.session!.step, BotStep.expired);
      expect(turn.replies, isEmpty);
      // Writing later gets the hint once.
      final hint = say(turn.session, 'hello', const Duration(minutes: 12));
      expect(hint.replies.single, contains('expired'));

      final paying = waitingForPayment();
      expect(engine.onTick(paying, t0.add(const Duration(minutes: 2))).isEmpty,
          isTrue);
      turn = engine.onTick(paying, t0.add(const Duration(minutes: 4)));
      expect(turn.session!.step, BotStep.expired);
      expect(turn.replies.single, contains('no payment was received'));
    });

    test('a message while waiting for payment is a reminder', () {
      final turn = say(waitingForPayment(), 'done?');
      expect(
          turn.replies.single, contains('waiting for your payment of Ksh99'));
      expect(turn.session!.step, BotStep.awaitingPayment);
    });

    test('no offers selected: the trigger says so and starts nothing', () {
      final empty = WhatsappBotEngine(settings, const []);
      final turn =
          empty.onMessage(latest: null, chatKey: 'c', text: 'Hi', now: t0);
      expect(turn.session, isNull);
      expect(turn.replies.single, contains('no offers'));
    });

    test('templates fill their placeholders', () {
      final s = waitingForPayment();
      expect(
          engine.fill('{offer} {price} {number} {payer} {till} {minutes}', s),
          '1 GB - 24HRS 99 0711222333 0722333444 123456 3');
    });
  });

  group('M-Pesa payments', () {
    const sms = 'TLK1A2B3C4 Confirmed. Ksh100.00 received from JANE DOE '
        '0722***444 on 8/12/26 at 10:01 AM. New Account balance is Ksh1,000.00';

    test('the payer and amount are read from a till SMS', () {
      expect(ShopOrderService.payerHintOf(sms), '0722***444');
      expect(getAmount(sms), 100);
      expect(getMpesaCode(sms), 'TLK1A2B3C4');
    });

    test('the SMS is rewritten to the target and the offer price', () {
      final s = waitingForPayment();
      final body = WhatsappBotPayments.bodyFor(sms, s);
      expect(body, contains('0711222333'));
      expect(body, isNot(contains('0722***444')));
      expect(getAmount(body), 99);
      expect(getMpesaCode(body), 'TLK1A2B3C4');
    });

    test('a payment matches its session: payer, enough money, in time', () {
      final s = waitingForPayment().copyWith(id: 1);
      BotSession? match(String payer, int amount, Duration after) =>
          WhatsappBotEngine.matchPayment([s],
              payerShown: payer, amount: amount, now: t0.add(after));

      expect(match('0722***444', 99, const Duration(minutes: 1))?.id, 1);
      expect(match('0722333444', 120, const Duration(minutes: 1))?.id, 1);
      expect(match('0722***444', 98, const Duration(minutes: 1)), isNull);
      expect(match('0733***444', 99, const Duration(minutes: 1)), isNull);
      // Paid in time, the SMS came late.
      expect(match('0722***444', 99, const Duration(minutes: 10))?.id, 1);
      expect(match('0722***444', 99, const Duration(minutes: 30)), isNull);
    });

    test('two sessions fitting one masked payer: neither is served', () {
      final a = waitingForPayment().copyWith(id: 1);
      final b = waitingForPayment().copyWith(id: 2, payer: '0722999444');
      expect(
          WhatsappBotEngine.matchPayment([a, b],
              payerShown: '0722***444', amount: 99, now: t0),
          isNull);
      // The full number tells them apart.
      expect(
          WhatsappBotEngine.matchPayment([a, b],
                  payerShown: '0722999444', amount: 99, now: t0)
              ?.id,
          2);
    });
  });

  group('saved sessions', () {
    final h = Stage0Harness();
    setUpAll(Stage0Harness.setUpAllOnce);
    tearDownAll(Stage0Harness.tearDownAllOnce);
    setUp(() async {
      await h.setUp();
      BotMpesaPush.instance = _NoPush();
    });
    tearDown(h.tearDown);

    final store = WhatsappBotStore();
    final service = WhatsappBotService.instance;

    Future<List<String>> queued() async => [
          for (final r in await (await store.db())
              .query(WhatsappBotStore.outbox, orderBy: 'id'))
            r['text'].toString(),
        ];

    Future<WhatsappBotEngine> live() async {
      await settings.copyWith(offerIds: [1]).save();
      final db = await h.db;
      await db.insert('ussdCodes', {
        'id': 1,
        'amount': 99,
        'offerName': '1 GB - 24HRS',
        'enabled': 1,
        'fromSim': -1,
        'dialSim': 0,
        'canRetry': 1,
        'isAdvanced': 0,
      });
      return WhatsappBotEngine(
          settings, await store.menuOffers(settings.copyWith(offerIds: [1])));
    }

    Future<void> chat(WhatsappBotEngine e, String text) =>
        service.handleIncoming(e, {
          'chatKey': '254722333444@s.whatsapp.net',
          'phone': '0722333444',
          'text': text
        });

    test('from trigger to payment, result and replies in order', () async {
      final e = await live();
      for (final text in ['Hi', '1', '0711222333', '0722333444', '1']) {
        await chat(e, text);
      }
      var s = (await store.latestFor('254722333444@s.whatsapp.net'))!;
      expect(s.step, BotStep.awaitingPayment);
      expect(s.phone, '0722333444');

      // The payment arrives (as TransactionController sees it).
      final now = DateTime.now();
      const sms = 'TLK1A2B3C4 Confirmed. Ksh99.00 received from JANE DOE '
          '0722***444 on 8/12/26 at 10:01 AM.';
      final claimed =
          await WhatsappBotPayments(clock: () => now).claim(sms, 'TLK1A2B3C4');
      expect(claimed?.id, s.id);
      // Claimed once only.
      expect(
          await WhatsappBotPayments(clock: () => now).claim(sms, 'TLK1A2B3C4'),
          isNull);
      expect((await queued()).last, settings.paymentReceived);

      // BSAT bought it; Safaricom confirmed.
      await (await h.db).insert('transactions', {
        'transactionId': 'TLK1A2B3C4',
        'number': 711222333,
        'amount': 99,
        'status': TransactionStatuses.doneConfirmed,
        'timeStamp': now.millisecondsSinceEpoch,
      });
      await service.watchResults(e, now: now);
      s = (await store.latestFor('254722333444@s.whatsapp.net'))!;
      expect(s.step, BotStep.completed);
      expect(
          (await queued()).last,
          'You successfully purchased an offer for 0711222333. Thank you '
          'for choosing us.');

      final stats = await store.stats(now: now);
      expect(stats.completed, 1);
      expect(stats.receivedToday, 99);
      expect(stats.successRate, 1.0);

      // Delivered in order; a chat whose reply fails waits.
      final sent = <String>[];
      var fail = false;
      await service.deliver(
        viaNotification: (chat, text) async {
          if (fail) return false;
          sent.add(text);
          return true;
        },
        viaLinkedWhatsapp: (phone, text) async => false,
      );
      expect(sent, await queued());
      fail = true;
      await chat(e, 'Hi');
      await service.deliver(
        viaNotification: (chat, text) async => false,
        viaLinkedWhatsapp: (phone, text) async => false,
      );
      final pending = await (await store.db())
          .query(WhatsappBotStore.outbox, where: 'sentAt IS NULL');
      expect(pending.single['attempts'], 1);
    });

    test('a failed purchase sends Final Failure after the grace', () async {
      final e = await live();
      for (final text in ['Hi', '1', '0711222333', '0722333444', '1']) {
        await chat(e, text);
      }
      final now = DateTime.now();
      await WhatsappBotPayments(clock: () => now).claim(
          'TLK9Z8Y7X6 Confirmed. Ksh99.00 received from JANE DOE 0722***444 '
              'on 8/12/26.',
          'TLK9Z8Y7X6');
      await (await h.db).insert('transactions', {
        'transactionId': 'TLK9Z8Y7X6',
        'status': TransactionStatuses.error,
        'timeStamp': now.millisecondsSinceEpoch,
      });
      await service.watchResults(e, now: now);
      expect((await store.latestFor('254722333444@s.whatsapp.net'))!.step,
          BotStep.buying,
          reason: 'a retry may still succeed');
      await service.watchResults(e, now: now.add(const Duration(minutes: 3)));
      expect((await store.latestFor('254722333444@s.whatsapp.net'))!.step,
          BotStep.failed);
      expect((await queued()).last,
          'The offer you purchased for 0711222333 failed. Call support.');
    });

    test('payments are not matched while the bot is off', () async {
      final e = await live();
      for (final text in ['Hi', '1', '0711222333', '0722333444', '1']) {
        await chat(e, text);
      }
      await settings.copyWith(enabled: false).save();
      expect(
          await WhatsappBotPayments().claim(
              'TLK1A2B3C4 Confirmed. Ksh99.00 received from JANE DOE '
                  '0722***444.',
              'TLK1A2B3C4'),
          isNull);
    });
  });
}

/// Online M-Pesa not set up: the Till instructions are sent.
class _NoPush extends BotMpesaPush {
  @override
  Future<String?> start(BotSession s) async => null;
}
