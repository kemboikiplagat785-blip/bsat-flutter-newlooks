import 'package:bsat/services/shop_order_service.dart';
import 'package:bsat/services/whatsapp_bot/bot_settings.dart';
import 'package:bsat/utils/forwarding_mode.dart';

/// Where a WhatsApp bot session is.
enum BotStep {
  /// The menu was sent; waiting for the offer's number.
  menu,

  /// Waiting for the number the bundle is for.
  target,

  /// Waiting for the M-Pesa number that pays.
  payer,

  /// Waiting for 1 (Yes) or 2 (No).
  confirm,

  /// Confirmed: waiting for the M-Pesa payment.
  awaitingPayment,

  /// Paid: BSAT is buying the offer.
  buying,
  completed,
  failed,
  cancelled,
  expired,
}

extension BotStepInfo on BotStep {
  /// Steps that wait for the customer to type something.
  bool get waitsForInput =>
      this == BotStep.menu ||
      this == BotStep.target ||
      this == BotStep.payer ||
      this == BotStep.confirm;

  /// The session is still going (a trigger replaces it, except once paid).
  bool get isOpen => waitsForInput || this == BotStep.awaitingPayment;

  bool get isFinal =>
      this == BotStep.completed ||
      this == BotStep.failed ||
      this == BotStep.cancelled ||
      this == BotStep.expired;
}

/// An offer in the bot's menu.
class BotOffer {
  const BotOffer({required this.id, required this.name, required this.price});

  final int id;

  /// The offer's name ("1 GB - 24HRS"); "Ksh 99 offer" when it has none.
  final String name;
  final int price;
}

/// One customer's conversation with the bot, from trigger to result.
class BotSession {
  const BotSession({
    this.id,
    required this.chatKey,
    this.phone,
    this.name,
    required this.step,
    this.offerId,
    this.offerName,
    this.price,
    this.target,
    this.payer,
    required this.startedAt,
    required this.lastActivityAt,
    this.deadline,
    this.receipt,
    this.amountPaid,
    this.paidAt,
    this.transactionRowId,
    this.resultStatus,
    this.note,
    this.finishedAt,
    this.pushId,
    this.pushState,
    this.menuPage,
  });

  final int? id;

  /// The WhatsApp chat (its JID, or its title), or for the SMS bot
  /// "sms:07XXXXXXXX".
  final String chatKey;

  /// The chat's own number (07...), when WhatsApp shows it.
  final String? phone;
  final String? name;
  final BotStep step;
  final int? offerId;
  final String? offerName;
  final int? price;

  /// The number the bundle is for (07... / 01...).
  final String? target;

  /// The M-Pesa number that pays.
  final String? payer;
  final int startedAt;
  final int lastActivityAt;

  /// When the payment window closes.
  final int? deadline;
  final String? receipt;
  final int? amountPaid;
  final int? paidAt;
  final int? transactionRowId;

  /// The transaction's category when the result was sent.
  final String? resultStatus;
  final String? note;
  final int? finishedAt;

  /// The M-Pesa PIN prompt (STK push) sent for this session, if any: the
  /// server's payment id, and [pushState]: requested (to send), sent, paid,
  /// failed, or off (not set up; the Till instructions were sent).
  final String? pushId;
  final String? pushState;

  /// SMS bot: the menu page the customer last got (0 the first).
  final int? menuPage;

  static const smsPrefix = 'sms:';

  /// The SMS bot's chat key for [phone] (07...).
  static String smsChatKey(String phone) => '$smsPrefix$phone';

  /// A session of the SMS bot (else of the WhatsApp bot).
  bool get isSms => chatKey.startsWith(smsPrefix);

  BotSession copyWith({
    int? id,
    BotStep? step,
    int? offerId,
    String? offerName,
    int? price,
    String? target,
    String? payer,
    int? lastActivityAt,
    int? deadline,
    String? receipt,
    int? amountPaid,
    int? paidAt,
    int? transactionRowId,
    String? resultStatus,
    String? note,
    int? finishedAt,
    String? pushId,
    String? pushState,
    int? menuPage,
  }) =>
      BotSession(
        id: id ?? this.id,
        chatKey: chatKey,
        phone: phone,
        name: name,
        step: step ?? this.step,
        offerId: offerId ?? this.offerId,
        offerName: offerName ?? this.offerName,
        price: price ?? this.price,
        target: target ?? this.target,
        payer: payer ?? this.payer,
        startedAt: startedAt,
        lastActivityAt: lastActivityAt ?? this.lastActivityAt,
        deadline: deadline ?? this.deadline,
        receipt: receipt ?? this.receipt,
        amountPaid: amountPaid ?? this.amountPaid,
        paidAt: paidAt ?? this.paidAt,
        transactionRowId: transactionRowId ?? this.transactionRowId,
        resultStatus: resultStatus ?? this.resultStatus,
        note: note ?? this.note,
        finishedAt: finishedAt ?? this.finishedAt,
        pushId: pushId ?? this.pushId,
        pushState: pushState ?? this.pushState,
        menuPage: menuPage ?? this.menuPage,
      );

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'chatKey': chatKey,
        'phone': phone,
        'name': name,
        'step': step.name,
        'offerId': offerId,
        'offerName': offerName,
        'price': price,
        'target': target,
        'payer': payer,
        'startedAt': startedAt,
        'lastActivityAt': lastActivityAt,
        'deadline': deadline,
        'receipt': receipt,
        'amountPaid': amountPaid,
        'paidAt': paidAt,
        'transactionRowId': transactionRowId,
        'resultStatus': resultStatus,
        'note': note,
        'finishedAt': finishedAt,
        'pushId': pushId,
        'pushState': pushState,
        'menuPage': menuPage,
      };

  factory BotSession.fromMap(Map<String, Object?> m) {
    int? i(String k) => int.tryParse(m[k]?.toString() ?? '');
    String? s(String k) => m[k]?.toString();
    return BotSession(
      id: i('id'),
      chatKey: s('chatKey') ?? '',
      phone: s('phone'),
      name: s('name'),
      step: BotStep.values.firstWhere((v) => v.name == m['step'],
          orElse: () => BotStep.cancelled),
      offerId: i('offerId'),
      offerName: s('offerName'),
      price: i('price'),
      target: s('target'),
      payer: s('payer'),
      startedAt: i('startedAt') ?? 0,
      lastActivityAt: i('lastActivityAt') ?? 0,
      deadline: i('deadline'),
      receipt: s('receipt'),
      amountPaid: i('amountPaid'),
      paidAt: i('paidAt'),
      transactionRowId: i('transactionRowId'),
      resultStatus: s('resultStatus'),
      note: s('note'),
      finishedAt: i('finishedAt'),
      pushId: s('pushId'),
      pushState: s('pushState'),
      menuPage: i('menuPage'),
    );
  }
}

/// What the bot does with one message or tick: the session to save (new or
/// changed), an earlier session it ended, and the messages to send.
class BotTurn {
  const BotTurn({this.session, this.closed, this.replies = const []});

  final BotSession? session;
  final BotSession? closed;
  final List<String> replies;

  bool get isEmpty => session == null && closed == null && replies.isEmpty;
}

/// 07XXXXXXXX / 01XXXXXXXX for a Kenyan mobile number typed any usual way
/// (0712 345 678, 254712345678, +254 712 345678, 712345678); null for
/// anything else, including text around the number.
String? parseKenyanPhone(String text) {
  final t = text.trim();
  if (t.isEmpty || !RegExp(r'^[\d\s+()\-.]+$').hasMatch(t)) return null;
  final local = normalizeKenyanMobileNumber(t);
  return local == null ? null : '0$local';
}

/// The sales bot's conversation, without any I/O: given the chat's latest
/// session and a message (or the time, for [onTick]), what to save and what
/// to answer. [offers] are the menu's offers, in order.
///
/// With [sms] (the SMS bot) each reply is an SMS the agent pays for, and the
/// sender's number is known, so there are fewer: the offer's reply asks for
/// the number (0 for the sender's own), and the sender pays unless they send
/// another number at Confirm.
class WhatsappBotEngine {
  WhatsappBotEngine(this.settings, this.offers, {this.sms = false});

  final WhatsappBotSettings settings;
  final List<BotOffer> offers;
  final bool sms;

  /// Late M-Pesa SMS: a payment this soon after the window closed is still
  /// the session's (the customer paid in time; the SMS was slow).
  static const latePaymentGrace = Duration(minutes: 15);

  String get _restartHint => 'Send ${settings.firstTrigger} to start again.';

  /// One SMS holds this many characters; a longer one arrives in parts.
  static const smsLength = 160;

  /// What the customer sends for the next page of the SMS menu.
  static const nextPage = '00';

  static const _firstHeader = 'Welcome! Select an offer:';
  static const _nextHeader = 'More offers:';
  static const _moreLine = '$nextPage. More offers';
  static const _backLine = '$nextPage. Back to the first offers';

  String _offerLine(int i) =>
      '${i + 1}. ${offers[i].name} - ${ksh(offers[i].price)}';

  /// The SMS menu's pages: offer indexes, as many as fit in one SMS with the
  /// page's header and its "00" line. Numbers run on across pages, so any
  /// number can be picked from any page. WhatsApp's menu is one page.
  List<List<int>> menuPages() {
    if (!sms) return [List.generate(offers.length, (i) => i)];
    final pages = <List<int>>[];
    var page = <int>[];
    var length = _firstHeader.length;
    for (var i = 0; i < offers.length; i++) {
      final line = 1 + _offerLine(i).length;
      // Room for the longer of the two "00" lines.
      if (page.isNotEmpty && length + line + 1 + _backLine.length > smsLength) {
        pages.add(page);
        page = [];
        length = _nextHeader.length;
      }
      page.add(i);
      length += line;
    }
    pages.add(page);
    return pages;
  }

  String _menu([int page = 0]) {
    final pages = menuPages();
    final p = page.clamp(0, pages.length - 1);
    return [
      p == 0 ? _firstHeader : _nextHeader,
      for (final i in pages[p]) _offerLine(i),
      if (pages.length > 1) p == pages.length - 1 ? _backLine : _moreLine,
    ].join('\n');
  }

  static String ksh(int? price) => 'Ksh${price ?? 0}';

  String _confirm(BotSession s) => sms
      ? 'Confirm:\n${s.offerName}\nTarget: ${s.target}\n'
          'Pay: ${ksh(s.price)} from ${s.payer}\n\n1. Yes\n2. No\n'
          'Or send another M-Pesa number to pay from.'
      : 'Confirm:\n${s.offerName}\n'
          'Target: ${s.target}\nPay: ${ksh(s.price)}\n\n1. Yes\n2. No';

  /// [template] with {number}, {offer}, {price}, {till}, {payer} and
  /// {minutes} filled for [s].
  String fill(String template, BotSession s) => template
      .replaceAll('{number}', s.target ?? '')
      .replaceAll('{offer}', s.offerName ?? '')
      .replaceAll('{price}', '${s.price ?? ''}')
      .replaceAll('{till}', settings.till.trim())
      .replaceAll('{payer}', s.payer ?? '')
      .replaceAll('{minutes}', '${settings.paymentWindow.inMinutes}');

  bool isTrigger(String text) => settings.triggerList.contains(text.trim());

  /// Whether [text] is for the bot: a trigger, or an answer in a session
  /// that waits for one and has not gone quiet. Other texts (SMS bot) go on
  /// to BSAT's usual handling.
  bool wantsText(BotSession? latest, String text, DateTime now) =>
      isTrigger(text) ||
      (latest != null &&
          latest.step.waitsForInput &&
          now.millisecondsSinceEpoch - latest.lastActivityAt <=
              settings.inactivity.inMilliseconds);

  BotTurn onMessage({
    required BotSession? latest,
    required String chatKey,
    String? phone,
    String? name,
    required String text,
    required DateTime now,
  }) {
    final t = text.trim();
    final ms = now.millisecondsSinceEpoch;

    if (isTrigger(t)) {
      if (offers.isEmpty) {
        return const BotTurn(
            replies: ['Sorry, no offers are available right now.']);
      }
      final closed = latest != null && latest.step.isOpen
          ? latest.copyWith(
              step: BotStep.cancelled,
              note: 'Restarted by a trigger',
              finishedAt: ms)
          : null;
      return BotTurn(
        closed: closed,
        session: BotSession(
          chatKey: chatKey,
          phone: phone,
          name: name,
          step: BotStep.menu,
          startedAt: ms,
          lastActivityAt: ms,
          menuPage: 0,
        ),
        replies: [_menu()],
      );
    }

    if (latest == null) return const BotTurn();
    var s = latest;

    // Quiet for too long: the session ended.
    if (s.step.waitsForInput &&
        ms - s.lastActivityAt > settings.inactivity.inMilliseconds) {
      return BotTurn(
        session: s.copyWith(
            step: BotStep.expired,
            note: 'Expired (no reply), hinted',
            finishedAt: ms),
        replies: ['Your session has expired. $_restartHint'],
      );
    }

    s = s.copyWith(lastActivityAt: ms);
    switch (s.step) {
      case BotStep.menu:
        final page = s.menuPage ?? 0;
        if (sms && t == nextPage) {
          final next = (page + 1) % menuPages().length;
          return BotTurn(
              session: s.copyWith(menuPage: next), replies: [_menu(next)]);
        }
        final choice = int.tryParse(t);
        if (choice == null || choice < 1 || choice > offers.length) {
          return BotTurn(session: s, replies: [_menu(page)]);
        }
        final offer = offers[choice - 1];
        if (sms) {
          return BotTurn(
            session: s.copyWith(
              step: BotStep.target,
              offerId: offer.id,
              offerName: offer.name,
              price: offer.price,
            ),
            replies: [
              'Selected: ${offer.name} (${ksh(offer.price)}).\n'
                  'Reply 0 to buy for this number'
                  '${s.phone == null ? '' : ' (${s.phone})'}, or send the '
                  'number to buy for:',
            ],
          );
        }
        return BotTurn(
          session: s.copyWith(
            step: BotStep.target,
            offerId: offer.id,
            offerName: offer.name,
            price: offer.price,
          ),
          replies: [
            'Selected: ${offer.name} (${ksh(offer.price)})',
            'Enter the number to buy for (Target Number):',
          ],
        );
      case BotStep.target:
        final target =
            sms && t == '0' && s.phone != null ? s.phone : parseKenyanPhone(t);
        if (target == null) {
          return BotTurn(session: s, replies: [
            'That is not a valid Safaricom number. Enter the number to buy '
                'for (Target Number), e.g. 0712345678:',
          ]);
        }
        if (sms && s.phone != null) {
          // The sender pays, unless they send another number at Confirm.
          s = s.copyWith(step: BotStep.confirm, target: target, payer: s.phone);
          return BotTurn(session: s, replies: [_confirm(s)]);
        }
        return BotTurn(
          session: s.copyWith(step: BotStep.payer, target: target),
          replies: ['Enter the paying M-Pesa number:'],
        );
      case BotStep.payer:
        final payer = parseKenyanPhone(t);
        if (payer == null) {
          return BotTurn(session: s, replies: [
            'That is not a valid M-Pesa number. Enter the paying M-Pesa '
                'number, e.g. 0712345678:',
          ]);
        }
        s = s.copyWith(step: BotStep.confirm, payer: payer);
        return BotTurn(session: s, replies: [_confirm(s)]);
      case BotStep.confirm:
        if (t == '1') {
          s = s.copyWith(
            step: BotStep.awaitingPayment,
            deadline: ms + settings.paymentWindow.inMilliseconds,
            // The service sends the PIN prompt, or these instructions.
            pushState: settings.useMpesaPush ? 'requested' : null,
          );
          return BotTurn(
              session: s, replies: [fill(settings.paymentInstructions, s)]);
        }
        if (t == '2') {
          return BotTurn(
            session: s.copyWith(
                step: BotStep.cancelled,
                note: 'Cancelled by the customer',
                finishedAt: ms),
            replies: ['Your order has been cancelled. $_restartHint'],
          );
        }
        final otherPayer = sms ? parseKenyanPhone(t) : null;
        if (otherPayer != null) s = s.copyWith(payer: otherPayer);
        return BotTurn(session: s, replies: [_confirm(s)]);
      case BotStep.awaitingPayment:
        if (ms > (s.deadline ?? 0)) {
          return BotTurn(
            session: _expirePayment(s, ms),
            replies: [_paymentExpired()],
          );
        }
        return BotTurn(session: s, replies: [
          'We are waiting for your payment of ${ksh(s.price)}'
              '${settings.till.trim().isEmpty ? '' : ' to Buy goods ${settings.till.trim()}'}.',
        ]);
      case BotStep.buying:
        return BotTurn(session: s, replies: [
          'Your payment was received. The offer is being '
              'processed.'
        ]);
      case BotStep.expired:
        // Told once that the session ended; quiet after that.
        if ((latest.note ?? '').contains('hinted')) return const BotTurn();
        return BotTurn(
          session: latest.copyWith(note: '${latest.note ?? 'Expired'}, hinted'),
          replies: ['Your session has expired. $_restartHint'],
        );
      case BotStep.completed:
      case BotStep.failed:
      case BotStep.cancelled:
        return const BotTurn();
    }
  }

  String _paymentExpired() =>
      'Your session has expired: no payment was received in time. '
      '$_restartHint';

  BotSession _expirePayment(BotSession s, int ms) => s.copyWith(
      step: BotStep.expired,
      note: 'Expired (no payment), hinted',
      finishedAt: ms);

  /// Ends [s] if its time is up: the payment window (the customer is told)
  /// or the inactivity limit (quietly; told if they write again).
  BotTurn onTick(BotSession s, DateTime now) {
    final ms = now.millisecondsSinceEpoch;
    if (s.step == BotStep.awaitingPayment && ms > (s.deadline ?? 0)) {
      return BotTurn(
        session: _expirePayment(s, ms),
        replies: [_paymentExpired()],
      );
    }
    if (s.step.waitsForInput &&
        ms - s.lastActivityAt > settings.inactivity.inMilliseconds) {
      return BotTurn(
        session: s.copyWith(
            step: BotStep.expired, note: 'Expired (no reply)', finishedAt: ms),
      );
    }
    return const BotTurn();
  }

  /// The session an M-Pesa payment of [amount] from [payerShown] (as the
  /// SMS shows it, possibly masked: 0712***678) pays for: one waiting for
  /// payment, or whose window closed within [latePaymentGrace], from that
  /// payer, for at most [amount]. Null when none, or when more than one fits
  /// a masked number: the wrong customer is never served.
  static BotSession? matchPayment(
    Iterable<BotSession> sessions, {
    required String payerShown,
    required int amount,
    required DateTime now,
  }) {
    final ms = now.millisecondsSinceEpoch;
    final fits = sessions.where((s) {
      final waiting = s.step == BotStep.awaitingPayment ||
          (s.step == BotStep.expired && (s.note ?? '').contains('no payment'));
      return waiting &&
          s.payer != null &&
          s.price != null &&
          amount >= s.price! &&
          (s.deadline ?? 0) + latePaymentGrace.inMilliseconds >= ms &&
          ShopOrderService.samePhone(payerShown, s.payer!);
    }).toList();
    if (fits.length <= 1) return fits.firstOrNull;

    // Several: the one asking for exactly this amount, if only one does.
    final exact = fits.where((s) => s.price == amount).toList();
    if (exact.length == 1) return exact.single;
    // The same full number paying twice is one customer: the oldest first.
    final masked = RegExp(r'[*xX]').hasMatch(payerShown);
    if (masked) return null;
    final pool = exact.isEmpty ? fits : exact;
    pool.sort((a, b) => (a.deadline ?? 0).compareTo(b.deadline ?? 0));
    final waitingFirst =
        pool.where((s) => s.step == BotStep.awaitingPayment).toList();
    return (waitingFirst.isEmpty ? pool : waitingFirst).first;
  }
}
