// Sales bots without the M-Pesa push: customers pay a Till, a phone number
// (Send Money) or a PayBill. Synthetic data only.
import 'dart:convert';

import 'package:bsat/services/shop_order_service.dart';
import 'package:bsat/services/whatsapp_bot/bot_engine.dart';
import 'package:bsat/services/whatsapp_bot/bot_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const offers = [BotOffer(id: 1, name: '1 GB - 24HRS', price: 99)];
  final t0 = DateTime(2026, 12, 8, 10);

  List<String> payToConfirm(WhatsappBotSettings settings) {
    final engine = WhatsappBotEngine(settings, offers);
    BotTurn say(BotSession? s, String text) =>
        engine.onMessage(latest: s, chatKey: 'c', text: text, now: t0);
    var s = say(null, 'Hi').session!;
    s = say(s, '1').session!;
    s = say(s, '0711222333').session!;
    s = say(s, '0722333444').session!;
    final paying = say(s, '1');
    final waiting = say(paying.session, 'hello');
    return [...paying.replies, ...waiting.replies];
  }

  test('a Till: the default message says Buy goods', () {
    final replies = payToConfirm(const WhatsappBotSettings(
        enabled: true, triggers: 'Hi', till: '123456'));
    expect(replies.first, contains('Buy goods 123456'));
    expect(replies.last, contains('(Buy goods 123456)'));
  });

  test('a phone number: the same saved message says Send money', () {
    final replies = payToConfirm(const WhatsappBotSettings(
        enabled: true,
        triggers: 'Hi',
        till: '0700111222',
        payMethod: BotPayMethod.phone));
    expect(replies.first, contains('Send money to 0700111222'));
    expect(replies.first, isNot(contains('Buy goods')));
    expect(replies.last, contains('(Send money to 0700111222)'));
  });

  test('a PayBill with its account, and the placeholders', () {
    const settings = WhatsappBotSettings(
        enabled: true,
        triggers: 'Hi',
        till: '222111',
        account: '55',
        payMethod: BotPayMethod.paybill,
        paymentInstructions: 'Pay {pay}. Business {till} acc {account}.');
    final replies = payToConfirm(settings);
    expect(replies.first, 'Pay Paybill 222111 Account 55. Business 222111 acc 55.');
    expect(
        const WhatsappBotSettings(till: '222111', payMethod: BotPayMethod.paybill)
            .payText,
        'Paybill 222111');
  });

  test('the method and account are saved; old settings stay a Till', () {
    const s = WhatsappBotSettings(
        till: '0700111222', payMethod: BotPayMethod.paybill, account: 'X1');
    final back = WhatsappBotSettings.fromJson(
        Map<String, dynamic>.from(jsonDecode(jsonEncode(s.toJson())) as Map));
    expect(back.payMethod, BotPayMethod.paybill);
    expect(back.account, 'X1');
    expect(WhatsappBotSettings.fromJson({'till': '1'}).payMethod,
        BotPayMethod.till);
  });

  group('picking the method rewrites the Payment Instructions', () {
    const d = WhatsappBotSettings.defaultPaymentInstructions;

    test('Till → phone number → PayBill → Till', () {
      final phone = WhatsappBotSettings.switchPayLine(d, BotPayMethod.phone)!;
      expect(phone, contains('Go to M-Pesa\nSend money to {till}\nPin'));
      expect(phone, isNot(contains('Buy goods')));
      final paybill =
          WhatsappBotSettings.switchPayLine(phone, BotPayMethod.paybill)!;
      expect(paybill,
          contains('Go to M-Pesa\nPaybill {till}\nAccount {account}\nPin'));
      expect(WhatsappBotSettings.switchPayLine(paybill, BotPayMethod.till), d);
    });

    test('a number typed into the message and {pay} are switched too', () {
      expect(
          WhatsappBotSettings.switchPayLine(
              'Pay: Buy goods 123456 now', BotPayMethod.phone),
          'Pay: Send money to {till} now');
      expect(WhatsappBotSettings.switchPayLine('Use {pay}', BotPayMethod.till),
          'Use Buy goods {till}');
      expect(
          WhatsappBotSettings.switchPayLine(
              'Lipa kwa 0700111222', BotPayMethod.till),
          isNull,
          reason: 'own wording: left to the agent');
    });

    test('sent: PayBill with and without an account number', () {
      final text =
          WhatsappBotSettings.switchPayLine(d, BotPayMethod.paybill)!;
      const s = WhatsappBotSettings(
          till: '222111', payMethod: BotPayMethod.paybill, account: '55');
      expect(s.fillPay(text), contains('Paybill 222111\nAccount 55\nPin'));
      expect(s.copyWith(account: '').fillPay(text),
          contains('Paybill 222111\nPin'));
    });
  });

  test('a Send Money SMS names the payer, so it is matched like a Till one', () {
    const body = 'TLB1ABC2DE Confirmed.You have received Ksh99.00 from '
        'JANE DOE 0722333444 on 8/12/26 at 10:01 AM  New M-PESA balance is '
        'Ksh1,000.00.';
    expect(ShopOrderService.payerHintOf(body), '0722333444');
  });
}
