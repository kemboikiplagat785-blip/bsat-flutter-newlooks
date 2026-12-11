import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// How customers pay a bot without the M-Pesa push.
enum BotPayMethod { till, phone, paybill }

/// Sales bot settings: the WhatsApp bot's (Tools → WhatsApp Bot) or, saved
/// apart with their own defaults, the SMS bot's (Tools → SMS Bot).
class WhatsappBotSettings {
  const WhatsappBotSettings({
    this.enabled = false,
    this.triggers = defaultTriggers,
    this.offerIds = const [],
    this.till = '',
    this.payMethod = BotPayMethod.till,
    this.account = '',
    this.paymentInstructions = defaultPaymentInstructions,
    this.paymentReceived = defaultPaymentReceived,
    this.finalSuccess = defaultFinalSuccess,
    this.finalFailure = defaultFinalFailure,
    this.paymentWindowMinutes = 3,
    this.inactivityMinutes = 10,
    this.dailySessionLimit = 5,
    this.useMpesaPush = true,
    this.pushSent = defaultPushSent,
  });

  static const defaultPushSent =
      'An M-Pesa request of Ksh{price} has been sent to {payer}. Enter your '
      'M-Pesa PIN to pay. You have {minutes} minutes.';

  /// The SMS bot's defaults: words customers can text, and no Payment
  /// Received message (every reply is an SMS the agent pays for).
  static const smsDefaults = WhatsappBotSettings(
    triggers: defaultSmsTriggers,
    paymentReceived: '',
  );

  static const defaultSmsTriggers = 'BUY,Buy,buy,MENU,Menu,menu';

  static const defaultTriggers = '*444#,*544#,Hi,hi,*100#';
  static const defaultPaymentInstructions =
      'Your session is active proceed to pay\nGo to M-Pesa\nBuy goods {till}\n'
      'Pin\nYou have {minutes} minutes to complete your transaction.';
  static const defaultPaymentReceived =
      'We have received your payment. The offer is being processed.';
  static const defaultFinalSuccess =
      'You successfully purchased an offer for {number}. Thank you for '
      'choosing us.';
  static const defaultFinalFailure =
      'The offer you purchased for {number} failed. Call support.';

  final bool enabled;

  /// Comma-separated; a message equal to one of them (trimmed, case as
  /// typed) starts a session.
  final String triggers;

  /// The offers (ussdCodes ids) in the bot's menu.
  final List<int> offerIds;

  /// The number customers pay, for {till}: the Buy Goods till, the
  /// M-Pesa phone number (Send Money) or the PayBill number, per [payMethod].
  final String till;

  /// How customers pay when there is no M-Pesa push.
  final BotPayMethod payMethod;

  /// PayBill only: the account number, for {account}.
  final String account;

  /// The M-Pesa menu path, for {pay}: "Buy goods 123456",
  /// "Send money to 0712345678" or "Paybill 222111 Account 55".
  String get payText {
    final number = till.trim();
    switch (payMethod) {
      case BotPayMethod.phone:
        return 'Send money to $number';
      case BotPayMethod.paybill:
        final acc = account.trim();
        return 'Paybill $number${acc.isEmpty ? '' : ' Account $acc'}';
      case BotPayMethod.till:
        return 'Buy goods $number';
    }
  }

  /// [template] with the payment placeholders filled. A message saved
  /// before the method was picked ("Buy goods {till}") follows the method.
  String fillPay(String template) {
    var text = template;
    if (payMethod != BotPayMethod.till) {
      text = text.replaceAll(
          RegExp(r'Buy goods \{till\}', caseSensitive: false), payText);
    }
    if (account.trim().isEmpty) {
      // PayBill without an account number: no empty "Account" line.
      text = text.replaceAll(
          RegExp(r'[ \t]*\n?[ \t]*Account[ \t]*\{account\}'), '');
    }
    return text
        .replaceAll('{pay}', payText)
        .replaceAll('{account}', account.trim())
        .replaceAll('{till}', till.trim());
  }

  /// The Payment Instructions line for [method].
  static String payLineFor(BotPayMethod method) => switch (method) {
        BotPayMethod.till => 'Buy goods {till}',
        BotPayMethod.phone => 'Send money to {till}',
        BotPayMethod.paybill => 'Paybill {till}\nAccount {account}',
      };

  static final _payLine = RegExp(
      r'(Buy goods|Send money to|Pay ?bill)[ \t]*(\{till\}|\{pay\}|\d+)'
      r'([ \t]*\n?[ \t]*Account(?: no\.?)?[ \t]*(\{account\}|\S+))?'
      r'|\{pay\}',
      caseSensitive: false);

  /// [message] with its payment line ("Buy goods ...", "Send money to ...",
  /// "Paybill ... Account ..." or {pay}) changed to [method]'s, or null when
  /// it has none (a message the agent wrote their own way).
  static String? switchPayLine(String message, BotPayMethod method) {
    if (!_payLine.hasMatch(message)) return null;
    return message.replaceAll(_payLine, payLineFor(method));
  }

  final String paymentInstructions;
  final String paymentReceived;
  final String finalSuccess;
  final String finalFailure;

  /// How long the customer has to pay after confirming.
  final int paymentWindowMinutes;

  /// A session nobody answers for this long ends.
  final int inactivityMinutes;

  /// SMS bot: sessions one number can start in a day; triggers past it are
  /// ignored, so nobody can run up the SMS bill.
  final int dailySessionLimit;

  /// Send the customer an M-Pesa PIN prompt (STK push) to the Till set up
  /// online (My Link → M-Pesa Till). When it is not set up or the prompt
  /// fails, the Payment Instructions are sent instead.
  final bool useMpesaPush;

  /// Sent in place of the Payment Instructions when the PIN prompt was sent.
  final String pushSent;

  List<String> get triggerList => [
        for (final t in triggers.split(','))
          if (t.trim().isNotEmpty) t.trim(),
      ];

  /// The trigger shown in "send ... to start again".
  String get firstTrigger => triggerList.isEmpty ? 'Hi' : triggerList.first;

  Duration get paymentWindow =>
      Duration(minutes: paymentWindowMinutes < 1 ? 1 : paymentWindowMinutes);
  Duration get inactivity =>
      Duration(minutes: inactivityMinutes < 1 ? 1 : inactivityMinutes);

  WhatsappBotSettings copyWith({
    bool? enabled,
    String? triggers,
    List<int>? offerIds,
    String? till,
    BotPayMethod? payMethod,
    String? account,
    String? paymentInstructions,
    String? paymentReceived,
    String? finalSuccess,
    String? finalFailure,
    int? paymentWindowMinutes,
    int? inactivityMinutes,
    int? dailySessionLimit,
    bool? useMpesaPush,
    String? pushSent,
  }) =>
      WhatsappBotSettings(
        enabled: enabled ?? this.enabled,
        triggers: triggers ?? this.triggers,
        offerIds: offerIds ?? this.offerIds,
        till: till ?? this.till,
        payMethod: payMethod ?? this.payMethod,
        account: account ?? this.account,
        paymentInstructions: paymentInstructions ?? this.paymentInstructions,
        paymentReceived: paymentReceived ?? this.paymentReceived,
        finalSuccess: finalSuccess ?? this.finalSuccess,
        finalFailure: finalFailure ?? this.finalFailure,
        paymentWindowMinutes: paymentWindowMinutes ?? this.paymentWindowMinutes,
        inactivityMinutes: inactivityMinutes ?? this.inactivityMinutes,
        dailySessionLimit: dailySessionLimit ?? this.dailySessionLimit,
        useMpesaPush: useMpesaPush ?? this.useMpesaPush,
        pushSent: pushSent ?? this.pushSent,
      );

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'triggers': triggers,
        'offerIds': offerIds,
        'till': till,
        'payMethod': payMethod.name,
        'account': account,
        'paymentInstructions': paymentInstructions,
        'paymentReceived': paymentReceived,
        'finalSuccess': finalSuccess,
        'finalFailure': finalFailure,
        'paymentWindowMinutes': paymentWindowMinutes,
        'inactivityMinutes': inactivityMinutes,
        'dailySessionLimit': dailySessionLimit,
        'useMpesaPush': useMpesaPush,
        'pushSent': pushSent,
      };

  factory WhatsappBotSettings.fromJson(Map<String, dynamic> json,
      {WhatsappBotSettings d = const WhatsappBotSettings()}) {
    String text(String key, String fallback) {
      final value = json[key];
      return value is String ? value : fallback;
    }

    int number(String key, int fallback) =>
        int.tryParse(json[key]?.toString() ?? '') ?? fallback;

    return WhatsappBotSettings(
      enabled: json['enabled'] == true,
      triggers: text('triggers', d.triggers),
      offerIds: [
        for (final id in (json['offerIds'] as List? ?? const []))
          if (int.tryParse(id.toString()) != null) int.parse(id.toString()),
      ],
      till: text('till', d.till),
      payMethod: BotPayMethod.values.firstWhere(
          (m) => m.name == json['payMethod'],
          orElse: () => d.payMethod),
      account: text('account', d.account),
      paymentInstructions: text('paymentInstructions', d.paymentInstructions),
      paymentReceived: text('paymentReceived', d.paymentReceived),
      finalSuccess: text('finalSuccess', d.finalSuccess),
      finalFailure: text('finalFailure', d.finalFailure),
      paymentWindowMinutes:
          number('paymentWindowMinutes', d.paymentWindowMinutes),
      inactivityMinutes: number('inactivityMinutes', d.inactivityMinutes),
      dailySessionLimit: number('dailySessionLimit', d.dailySessionLimit),
      useMpesaPush: json['useMpesaPush'] is bool
          ? json['useMpesaPush'] as bool
          : d.useMpesaPush,
      pushSent: text('pushSent', d.pushSent),
    );
  }

  static const prefsKey = 'whatsapp_bot_settings';
  static const smsPrefsKey = 'sms_bot_settings';

  /// The WhatsApp bot's settings, or with [sms] the SMS bot's.
  static Future<WhatsappBotSettings> load({bool sms = false}) async {
    final defaults = sms ? smsDefaults : const WhatsappBotSettings();
    final prefs = await SharedPreferences.getInstance();
    // The screen and the bot can be in different isolates.
    await prefs.reload();
    final raw = prefs.getString(sms ? smsPrefsKey : prefsKey);
    if (raw == null) return defaults;
    try {
      return WhatsappBotSettings.fromJson(
          Map<String, dynamic>.from(jsonDecode(raw) as Map),
          d: defaults);
    } catch (_) {
      return defaults;
    }
  }

  Future<void> save({bool sms = false}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(sms ? smsPrefsKey : prefsKey, jsonEncode(toJson()));
  }
}
