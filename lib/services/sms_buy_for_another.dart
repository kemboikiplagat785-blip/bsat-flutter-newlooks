import 'dart:convert';

import 'package:bsat/services/shop_order_service.dart';
import 'package:bsat/utils/forwarding_mode.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// "Buy for another number" without data: the customer texts the number the
/// bundle is for to this phone, then pays the Till as usual (*334#). The
/// M-Pesa SMS only shows the payer, so the payer's next payment is sent to
/// the texted number instead.
///
/// A request is used once and lasts [validFor]. A payment whose SMS masks
/// the payer (0712***678) is matched only when exactly one waiting request
/// fits the mask.
class SmsBuyForAnother {
  SmsBuyForAnother({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;

  static const enabledKey = 'sms_buy_for_another_enabled';
  static const _requestsKey = 'sms_buy_for_another_requests';
  static const validFor = Duration(minutes: 30);

  /// Longer texts are conversations or forwarded messages, not a request.
  static const _maxRequestLength = 80;

  static final _number = RegExp(r'(?<!\d)(?:\+?254|0)?[17]\d{8}(?!\d)');

  /// An M-Pesa code (letters and digits). A text with one is the customer
  /// naming the number for that payment, which the unmasking flow handles.
  static final _mpesaCode =
      RegExp(r'\b(?=[A-Z0-9]*[A-Z])(?=[A-Z0-9]*[0-9])[A-Z0-9]{10}\b');

  static Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getBool(enabledKey) ?? false;
  }

  static Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(enabledKey, enabled);
  }

  /// The number [body] asks the bundle to go to: the one mobile number in a
  /// short text from [sender] that is not the sender's own, as 0XXXXXXXXX.
  /// Null for anything else, such as a text with two different numbers.
  static String? recipientIn(String body, String sender) {
    final text = body.trim();
    if (text.isEmpty || text.length > _maxRequestLength) return null;
    if (_mpesaCode.hasMatch(text.toUpperCase())) return null;
    final own = normalizeKenyanMobileNumber(sender);
    final numbers = {
      for (final match in _number.allMatches(text))
        normalizeKenyanMobileNumber(match.group(0)),
    }..remove(null);
    numbers.remove(own);
    if (numbers.length != 1) return null;
    return '0${numbers.single}';
  }

  /// Saves [body] from [sender] as a request if it is one; returns the
  /// recipient. A newer request from the same payer replaces the older one.
  Future<String?> remember(String sender, String body) async {
    final payer = normalizeKenyanMobileNumber(sender);
    final recipient = recipientIn(body, sender);
    if (payer == null || recipient == null) return null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final requests = _live(_load(prefs))
      ..removeWhere((r) => r['payer'] == '0$payer')
      ..add({
        'payer': '0$payer',
        'recipient': recipient,
        'atMs': _clock().millisecondsSinceEpoch,
      });
    await prefs.setString(_requestsKey, jsonEncode(requests));
    return recipient;
  }

  /// The recipient [payer] asked for, if a request is waiting; uses it up.
  Future<String?> takeFor(String payer) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final requests = _live(_load(prefs));
    final matches = requests
        .where((r) => ShopOrderService.samePhone(payer, r['payer'] as String))
        .toList();
    // A masked payer that fits two people's requests is nobody's.
    if (matches.length != 1) {
      await prefs.setString(_requestsKey, jsonEncode(requests));
      return null;
    }
    requests.remove(matches.single);
    await prefs.setString(_requestsKey, jsonEncode(requests));
    return matches.single['recipient'] as String;
  }

  /// [mpesaBody] rewritten to the recipient its payer asked for, or null when
  /// there is no request for this payment (or the feature is off).
  Future<({String body, String payer, String recipient})?> applyTo(
      String mpesaBody) async {
    if (!await isEnabled()) return null;
    final payer = ShopOrderService.payerHintOf(mpesaBody);
    if (payer == null) return null;
    final recipient = await takeFor(payer);
    if (recipient == null) return null;
    return (
      body: ShopOrderService.replacePayerNumber(mpesaBody, payer, recipient),
      payer: payer,
      recipient: recipient,
    );
  }

  List<Map<String, dynamic>> _live(List<Map<String, dynamic>> requests) {
    final oldest = _clock().subtract(validFor).millisecondsSinceEpoch;
    return requests
        .where((r) =>
            r['payer'] is String &&
            r['recipient'] is String &&
            (r['atMs'] as num? ?? 0) >= oldest)
        .toList();
  }

  static List<Map<String, dynamic>> _load(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(_requestsKey);
      if (raw == null) return [];
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } catch (_) {
      return [];
    }
  }
}
