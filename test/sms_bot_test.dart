// SMS sales bot: the shorter SMS conversation, which texts are the bot's,
// the daily limit, and the saved flow from payment to result by SMS.
// Synthetic data only.
import 'package:bsat/services/whatsapp_bot/bot_engine.dart';
import 'package:bsat/services/whatsapp_bot/bot_settings.dart';
import 'package:bsat/services/whatsapp_bot/sms_bot_service.dart';
import 'package:bsat/services/whatsapp_bot/whatsapp_bot_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/stage0_harness.dart';

/// M-Pesa push for tests: [id] is the prompt's payment id (null: not set
/// up), [state] its result.
class FakePush extends BotMpesaPush {
  FakePush({this.id, this.state});
  String? id;
  String? state;
  final started = <BotSession>[];

  @override
  Future<String?> start(BotSession s) async {
    started.add(s);
    return id;
  }

  @override
  Future<String?> status(String paymentId) async => state;
}

void main() {
  const settings = WhatsappBotSettings(
    enabled: true,
    triggers: 'BUY,buy',
    till: '123456',
    paymentReceived: '',
    dailySessionLimit: 2,
  );
  const offers = [BotOffer(id: 1, name: '1 GB - 24HRS', price: 99)];
  final engine = WhatsappBotEngine(settings, offers, sms: true);
  final t0 = DateTime(2026, 12, 8, 10);
  final chatKey = BotSession.smsChatKey('0722333444');

  BotTurn say(BotSession? s, String text, [Duration after = Duration.zero]) =>
      engine.onMessage(
          latest: s,
          chatKey: chatKey,
          phone: '0722333444',
          text: text,
          now: t0.add(after));

  group('SMS conversation', () {
    test('a long menu comes in pages that each fit one SMS; 00 for more', () {
      final many = [
        for (var i = 1; i <= 14; i++)
          BotOffer(id: i, name: '${i}GB - 24HRS Bingwa', price: 50 + i),
      ];
      final e = WhatsappBotEngine(settings, many, sms: true);
      final pages = e.menuPages();
      expect(pages.length, greaterThan(1));
      expect(pages.expand((p) => p).toList(),
          List.generate(many.length, (i) => i));

      BotTurn send(BotSession? s, String text) => e.onMessage(
          latest: s,
          chatKey: chatKey,
          phone: '0722333444',
          text: text,
          now: t0);

      var turn = send(null, 'BUY');
      expect(turn.replies.single, startsWith('Welcome! Select an offer:\n1. '));
      expect(turn.replies.single, endsWith('00. More offers'));
      final seen = <String>[];
      for (var page = 0; page < pages.length; page++) {
        final text = turn.replies.single;
        expect(text.length, lessThanOrEqualTo(WhatsappBotEngine.smsLength));
        seen.add(text);
        turn = send(turn.session, '00');
      }
      expect(seen.last, endsWith('00. Back to the first offers'));
      expect(seen[1], startsWith('More offers:\n'));
      // After the last page, back to the first.
      expect(turn.replies.single, seen.first);

      // On page 2: a wrong answer repeats page 2; any number can be picked.
      turn = send(turn.session, '00');
      expect(send(turn.session, 'abc').replies.single, seen[1]);
      final picked = send(turn.session, '${many.length}');
      expect(picked.session!.offerId, many.length);
      expect(picked.session!.step, BotStep.target);
    });

    test('WhatsApp keeps the whole menu in one message', () {
      final many = [
        for (var i = 1; i <= 14; i++)
          BotOffer(id: i, name: '${i}GB - 24HRS Bingwa', price: 50 + i),
      ];
      final e = WhatsappBotEngine(settings, many);
      expect(e.menuPages(), hasLength(1));
      final menu = e
          .onMessage(latest: null, chatKey: 'c', text: 'BUY', now: t0)
          .replies
          .single;
      expect(menu, contains('14. 14GB'));
      expect(menu, isNot(contains('00.')));
    });

    test('the numbers for yesterday, today, this week and this month', () {
      final wed = DateTime(2026, 12, 9, 15); // a Wednesday
      int ms(DateTime d) => d.millisecondsSinceEpoch;
      expect(BotPeriod.yesterday.range(wed),
          (ms(DateTime(2026, 12, 8)), ms(DateTime(2026, 12, 9))));
      expect(BotPeriod.today.range(wed),
          (ms(DateTime(2026, 12, 9)), ms(DateTime(2026, 12, 10))));
      expect(BotPeriod.week.range(wed),
          (ms(DateTime(2026, 12, 7)), ms(DateTime(2026, 12, 10))));
      expect(BotPeriod.month.range(wed),
          (ms(DateTime(2026, 12, 1)), ms(DateTime(2026, 12, 10))));
    });

    test('0 buys for the sender, who pays: four replies to the payment', () {
      final menu = say(null, 'BUY');
      expect(menu.replies.single, startsWith('Welcome! Select an offer:'));
      final picked = say(menu.session, '1');
      expect(picked.replies.single,
          contains('Reply 0 to buy for this number (0722333444)'));
      final confirm = say(picked.session, '0');
      expect(confirm.session!.target, '0722333444');
      expect(confirm.session!.payer, '0722333444');
      expect(confirm.session!.step, BotStep.confirm);
      expect(confirm.replies.single, contains('Pay: Ksh99 from 0722333444'));
      final paying = say(confirm.session, '1');
      expect(paying.session!.step, BotStep.awaitingPayment);
      expect(paying.replies.single, contains('Buy goods 123456'));
    });

    test('another target, and another payer at Confirm', () {
      var s = say(say(null, 'BUY').session, '1').session!;
      s = say(s, '0711 222 333').session!;
      expect(s.target, '0711222333');
      final other = say(s, '0700111222');
      expect(other.session!.payer, '0700111222');
      expect(other.session!.step, BotStep.confirm);
      expect(other.replies.single, contains('from 0700111222'));
    });

    test('only triggers and answers in a live session are the bot\'s', () {
      expect(engine.wantsText(null, 'BUY', t0), isTrue);
      expect(engine.wantsText(null, 'BS4821', t0), isFalse);
      expect(engine.wantsText(null, '0711222333', t0), isFalse);
      final menu = say(null, 'BUY').session!;
      expect(engine.wantsText(menu, '1', t0), isTrue);
      // Quiet too long: back to BSAT's usual handling.
      expect(engine.wantsText(menu, '1', t0.add(const Duration(minutes: 11))),
          isFalse);
      // Waiting for payment: a text is not the bot's (buy for another etc.).
      var s = say(menu, '1').session!;
      s = say(s, '0').session!;
      s = say(s, '1').session!;
      expect(engine.wantsText(s, '0711222333', t0), isFalse);
    });

    test('SMS bot defaults differ from the WhatsApp bot\'s', () async {
      SharedPreferences.setMockInitialValues({});
      final sms = await WhatsappBotSettings.load(sms: true);
      expect(sms.triggers, WhatsappBotSettings.defaultSmsTriggers);
      expect(sms.paymentReceived, isEmpty);
      expect((await WhatsappBotSettings.load()).triggers,
          WhatsappBotSettings.defaultTriggers);
    });
  });

  group('saved SMS sessions', () {
    final h = Stage0Harness();
    setUpAll(Stage0Harness.setUpAllOnce);
    tearDownAll(Stage0Harness.tearDownAllOnce);
    late FakePush push;
    setUp(() async {
      await h.setUp();
      BotMpesaPush.instance = push = FakePush();
    });
    tearDown(h.tearDown);

    final store = WhatsappBotStore();
    final sent = <String>[];
    var sendWorks = true;
    late SmsBotService bot;

    Future<void> live() async {
      sent.clear();
      sendWorks = true;
      await settings.copyWith(offerIds: [1]).save(sms: true);
      await (await h.db).insert('ussdCodes', {
        'id': 1,
        'amount': 99,
        'offerName': '1 GB - 24HRS',
        'enabled': 1,
        'fromSim': -1,
        'dialSim': 0,
        'canRetry': 1,
        'isAdvanced': 0,
      });
      bot = SmsBotService(send: (phone, text) async {
        expect(phone, '0722333444');
        if (!sendWorks) return false;
        sent.add(text);
        return true;
      });
    }

    test('from BUY to the result, all by SMS', () async {
      await live();
      var i = 0;
      for (final text in ['BUY', '1', '0', '1']) {
        expect(
            await bot.handle('+254722333444', text, receivedAt: ++i), isTrue);
      }
      expect(sent, hasLength(4));
      expect(sent.first, startsWith('Welcome!'));
      expect(sent.last, contains('Buy goods 123456'));
      // Not the bot's: no session waits for input now.
      expect(await bot.handle('0722333444', '0711222333'), isFalse);

      final now = DateTime.now();
      final claimed = await WhatsappBotPayments(clock: () => now).claim(
          'TLK1A2B3C4 Confirmed. Ksh99.00 received from JANE DOE '
              '0722***444 on 8/12/26 at 10:01 AM.',
          'TLK1A2B3C4');
      expect(claimed?.isSms, isTrue);
      expect(claimed?.target, '0722333444');

      await (await h.db).insert('transactions', {
        'transactionId': 'TLK1A2B3C4',
        'number': 722333444,
        'amount': 99,
        'status': TransactionStatuses.doneConfirmed,
        'timeStamp': now.millisecondsSinceEpoch,
      });
      await bot.tick(now: now);
      expect((await store.latestFor(chatKey))!.step, BotStep.completed);
      // No Payment Received SMS (empty), then Final Success.
      expect(sent, hasLength(5));
      expect(sent.last, contains('for 0722333444'));
      expect((await store.stats(now: now, sms: true)).completed, 1);
      expect(
          (await store.stats(now: now, sms: true, period: BotPeriod.yesterday))
              .completed,
          0);
      final month =
          await store.stats(now: now, sms: true, period: BotPeriod.month);
      expect(month.completed, 1);
      expect(month.receivedToday, 99);
      expect((await store.stats(now: now)).sessions, 0,
          reason: 'WhatsApp numbers leave SMS sessions out');
    });

    test('the same SMS twice is handled once', () async {
      await live();
      await bot.handle('0722333444', 'BUY', receivedAt: 1);
      await bot.handle('0722333444', '1', receivedAt: 2);
      expect(await bot.handle('0722333444', '1', receivedAt: 2), isTrue);
      expect((await store.latestFor(chatKey))!.step, BotStep.target);
      expect(sent, hasLength(2));
    });

    test('triggers past the daily limit are ignored', () async {
      await live();
      await bot.handle('0722333444', 'BUY');
      await bot.handle('0722333444', 'buy');
      expect(sent, hasLength(2));
      expect(await bot.handle('0722333444', 'BUY'), isTrue);
      expect(sent, hasLength(2));
    });

    test('off, or from a non-phone sender: not the bot\'s', () async {
      await live();
      expect(await bot.handle('Safaricom', 'BUY'), isFalse);
      await settings.copyWith(enabled: false).save(sms: true);
      expect(await bot.handle('0722333444', 'BUY'), isFalse);
      expect(sent, isEmpty);
    });

    test('a failed send is retried later, in order', () async {
      await live();
      sendWorks = false;
      await bot.handle('0722333444', 'BUY');
      final pending = await (await store.db())
          .query(WhatsappBotStore.outbox, where: 'sentAt IS NULL');
      expect(pending.single['attempts'], 1);
      sendWorks = true;
      await bot.deliver(now: DateTime.now().add(const Duration(minutes: 1)));
      expect(sent.single, startsWith('Welcome!'));
    });

    test('M-Pesa push: the PIN prompt replaces the Till instructions',
        () async {
      await live();
      push.id = 'pay-1';
      for (final text in ['BUY', '1', '0', '1']) {
        await bot.handle('0722333444', text);
      }
      expect(push.started.single.payer, '0722333444');
      expect(push.started.single.price, 99);
      expect(
          sent.last,
          'An M-Pesa request of Ksh99 has been sent to 0722333444. Enter '
          'your M-Pesa PIN to pay. You have 3 minutes.');
      var s = (await store.latestFor(chatKey))!;
      expect(s.pushState, 'sent');
      expect(s.pushId, 'pay-1');

      // Cancelled on the phone: told how to pay by hand, once.
      push.state = 'failed';
      await bot.tick();
      s = (await store.latestFor(chatKey))!;
      expect(s.pushState, 'failed');
      expect(sent.last, startsWith('The M-Pesa request was not completed.'));
      expect(sent.last, contains('Buy goods 123456'));
      await bot.tick();
      expect(
          sent.where((t) => t.startsWith('The M-Pesa request')), hasLength(1));
    });

    test('M-Pesa push not set up: the Till instructions, as before', () async {
      await live();
      for (final text in ['BUY', '1', '0', '1']) {
        await bot.handle('0722333444', text);
      }
      expect(push.started, hasLength(1));
      expect(sent.last, contains('Buy goods 123456'));
      expect((await store.latestFor(chatKey))!.pushState, 'off');
    });

    test('M-Pesa push turned off: no prompt is asked for', () async {
      await live();
      push.id = 'pay-1';
      await settings
          .copyWith(offerIds: [1], useMpesaPush: false).save(sms: true);
      for (final text in ['BUY', '1', '0', '1']) {
        await bot.handle('0722333444', text);
      }
      expect(push.started, isEmpty);
      expect(sent.last, contains('Buy goods 123456'));
    });

    test('offers turned off on this phone are still in the menu', () async {
      await live();
      await (await h.db).insert('ussdCodes', {
        'id': 2,
        'amount': 20,
        'offerName': '250MB',
        'enabled': 0,
      });
      final offers =
          await store.menuOffers(settings.copyWith(offerIds: [1, 2]));
      expect(offers.map((o) => o.id), [2, 1]);
    });

    test('the WhatsApp bot does not send SMS sessions\' replies', () async {
      await live();
      await bot.handle('0722333444', 'BUY');
      sendWorks = false;
      // Queue one more SMS reply, then let WhatsApp's delivery run.
      final s = (await store.latestFor(chatKey))!;
      await store.queue(s, ['extra']);
      var whatsappSent = 0;
      await WhatsappBotService.instance.deliver(
        viaNotification: (chat, text) async => ++whatsappSent > 0,
        viaLinkedWhatsapp: (phone, text) async => true,
      );
      expect(whatsappSent, 0);
    });
  });
}
