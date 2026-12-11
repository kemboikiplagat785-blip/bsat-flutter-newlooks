import 'dart:async';
import 'dart:convert';

import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A paid order from the agent's online shop (`bingwa.bsat.co.ke/<agent>`).
class ShopOrder {
  final String id;
  final String recipient; // 07XXXXXXXX
  final String payer; // 07XXXXXXXX

  const ShopOrder({
    required this.id,
    required this.recipient,
    required this.payer,
  });

  bool get forAnotherNumber => recipient != payer;
}

/// Delivers online-shop orders to the number the customer chose, and tells
/// the shop page how the purchase went.
///
/// The bundle is bought from the M-Pesa SMS the agent's Till receives, and
/// that SMS only shows the number that *paid*. For "Buy for another number"
/// orders, [matchIncoming] asks the server which order the payment is for
/// and rewrites the SMS to the order's recipient before it is processed.
/// [reportPending] (called from the background tick) then watches that
/// transaction and sends its result to the server, which the shop page
/// shows to the customer.
class ShopOrderService {
  ShopOrderService({BackendService? backend, SQLiteService? sqlite})
      : _backend = backend ?? BackendService(),
        _sqlite = sqlite ?? SQLiteService();

  final BackendService _backend;
  final SQLiteService _sqlite;
  final _log = BsatLogger(tag: 'ShopOrders');

  static const _enabledKey = 'shop_mpesa_enabled';
  static const _enabledCheckedKey = 'shop_mpesa_enabled_checked_at';
  static const _watchKey = 'shop_order_watch';
  static const _enabledMaxAge = Duration(hours: 6);
  static const _requestTimeout = Duration(seconds: 8);

  /// How long to wait for Safaricom's payment callback to reach the server
  /// when an order with this amount is still pending there.
  static const _matchWaitLimit = Duration(seconds: 25);

  /// After the shop setting could not be checked, it is not asked again for
  /// this long; the last known value is used meanwhile.
  static const _failedCheckPause = Duration(minutes: 5);
  static DateTime? _lastFailedEnabledCheck;

  /// How long a purchase is watched for a result (covers agent retries).
  static const _watchFor = Duration(minutes: 30);

  /// A "done" purchase is reported as delivered once Safaricom confirms, or
  /// after this long without a contrary result.
  static const _doneGrace = Duration(minutes: 2);

  // ---------------------------------------------------------------- matching

  /// Records whether online M-Pesa payments are on for this agent's shop
  /// (from My Link), so phones without a shop never ask the server.
  static Future<void> rememberShopEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
    await prefs.setInt(
        _enabledCheckedKey, DateTime.now().millisecondsSinceEpoch);
  }

  /// Whether online M-Pesa payments (My Link → M-Pesa Till) are set up and
  /// on for this agent; checked with the server at most every 6 hours.
  Future<bool> shopPaymentsEnabled() => _shopEnabled();

  Future<bool> _shopEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    final checkedAt = prefs.getInt(_enabledCheckedKey) ?? 0;
    final age = DateTime.now().millisecondsSinceEpoch - checkedAt;
    if (age < _enabledMaxAge.inMilliseconds) {
      return prefs.getBool(_enabledKey) ?? false;
    }
    // Server unreachable a moment ago: every payment would wait for it
    // again (up to the timeout) before dialing.
    final failedAt = _lastFailedEnabledCheck;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < _failedCheckPause) {
      return prefs.getBool(_enabledKey) ?? false;
    }
    try {
      final res = await _backend
          .get('/api/mpesa/agent-config')
          .timeout(_requestTimeout);
      if (res['success'] == true) {
        final data = Map<String, dynamic>.from(res['data'] ?? {});
        final enabled = data['configured'] == true && data['enabled'] == true;
        await rememberShopEnabled(enabled);
        _lastFailedEnabledCheck = null;
        return enabled;
      }
    } catch (e) {
      _log.warn('Could not check the shop M-Pesa setting: $e');
    }
    _lastFailedEnabledCheck = DateTime.now();
    // Unknown (offline): use the last known value.
    return prefs.getBool(_enabledKey) ?? false;
  }

  /// For an M-Pesa payment SMS ([body], receipt [receipt]): the order it
  /// pays for, if it came from this agent's online shop, with [body]
  /// rewritten to deliver to the order's recipient. Null for ordinary
  /// payments, or if the server cannot be reached (the SMS is then
  /// processed as before).
  Future<({ShopOrder order, String body})?> matchIncoming(
    String body,
    String receipt,
  ) async {
    if (receipt.isEmpty || !await _shopEnabled()) return null;

    final amount = _amountOf(body);
    final hint = payerHintOf(body);
    final deadline = DateTime.now().add(_matchWaitLimit);

    var timeouts = 0;
    while (true) {
      Map<String, dynamic> res;
      try {
        res = await _backend.post('/api/mpesa/shop/claim', body: {
          'receipt': receipt,
          if (amount != null) 'amount': amount,
          if (hint != null) 'payerHint': hint,
        }).timeout(_requestTimeout);
      } on TimeoutException catch (e) {
        // A slow server may still claim the order after the phone stopped
        // waiting; then the phone would deliver to the payer and the order
        // stay claimed with nobody serving it. Claiming again with the same
        // receipt returns the same order, so it is asked once more.
        if (timeouts++ == 0 && DateTime.now().isBefore(deadline)) {
          _log.warn('Shop order check slow for $receipt; asking again');
          continue;
        }
        _log.warn('Shop order check failed for $receipt: $e');
        return null;
      } catch (e) {
        _log.warn('Shop order check failed for $receipt: $e');
        return null;
      }
      if (res['success'] != true) {
        _log.warn('Shop order check failed for $receipt: ${res['message']}');
        return null;
      }
      final data = Map<String, dynamic>.from(res['data'] ?? {});
      final raw = data['order'];
      if (raw is Map) {
        final order = ShopOrder(
          id: raw['id'].toString(),
          recipient: _local(raw['recipientPhone']?.toString() ?? ''),
          payer: _local(raw['payerPhone']?.toString() ?? ''),
        );
        final rewritten = order.forAnotherNumber
            ? replacePayerNumber(body, order.payer, order.recipient)
            : body;
        _log.info('SHOP ORDER ${order.id}: receipt=$receipt '
            'payer=${order.payer} recipient=${order.recipient} '
            'rewritten=${rewritten != body}');
        await _watch(order, receipt);
        return (order: order, body: rewritten);
      }
      // An order with this amount is still waiting for Safaricom's callback:
      // give it a few seconds to land, then process normally.
      if (data['waiting'] != true || DateTime.now().isAfter(deadline)) {
        return null;
      }
      await Future.delayed(const Duration(seconds: 3));
    }
  }

  static int? _amountOf(String body) {
    final m = RegExp(r'(?:Ksh|KES)\s?([\d,]+)(?:\.\d+)?', caseSensitive: false)
        .firstMatch(body);
    return m == null ? null : int.tryParse(m.group(1)!.replaceAll(',', ''));
  }

  /// Phone numbers in an M-Pesa SMS, full or masked
  /// (0712345678, 254712345678, 0712***678, 2547******678).
  static final _phoneToken =
      RegExp(r'(?<![\d*])(?:\+?254|0)[17][\d*xX]{5,10}\d(?![\d*])');

  /// 0XXXXXXXXX form of a full or masked number (masked digits kept).
  static String _local(String phone) {
    var s = phone.replaceAll(RegExp(r'[^\d*xX]'), '');
    if (s.startsWith('254')) s = '0${s.substring(3)}';
    return s;
  }

  /// The payer's number as the SMS shows it, for matching the order before
  /// Safaricom's callback reaches the server.
  static String? payerHintOf(String body) {
    final tokens = _phoneToken.allMatches(body).toList();
    if (tokens.isEmpty) return null;
    return _local(tokens.first.group(0)!);
  }

  static bool _samePhone(String shown, String full) {
    final a = _local(shown);
    final b = _local(full);
    if (a.length < 7 || b.length < 7) return false;
    final first = a.indexOf(RegExp(r'[*xX]'));
    if (first < 0) return a == b;
    // Visible digits before and after the masked part (0712***678, 07******678).
    final prefix = a.substring(0, first);
    final suffix = a.substring(a.lastIndexOf(RegExp(r'[*xX]')) + 1);
    return prefix.length + suffix.length >= 5 &&
        b.startsWith(prefix) &&
        b.endsWith(suffix);
  }

  /// Visible for tests.
  static bool samePhone(String shown, String full) => _samePhone(shown, full);

  /// [body] with the payer's number replaced by [recipient], so the bundle
  /// goes to the number the customer chose on the shop page.
  static String replacePayerNumber(
    String body,
    String payer,
    String recipient,
  ) {
    final tokens = _phoneToken.allMatches(body).toList();
    Match? target;
    for (final t in tokens) {
      if (_samePhone(t.group(0)!, payer)) {
        target = t;
        break;
      }
    }
    // The only number in the SMS is the payer's, even if it looks different.
    target ??= tokens.length == 1 ? tokens.first : null;
    if (target != null) {
      return body.replaceRange(target.start, target.end, recipient);
    }
    // No number in the SMS at all: add the recipient's.
    return '$body $recipient';
  }

  // --------------------------------------------------------------- reporting

  Future<List<Map<String, dynamic>>> _loadWatch(SharedPreferences p) async {
    try {
      final raw = p.getString(_watchKey);
      if (raw == null) return [];
      return (jsonDecode(raw) as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _watch(ShopOrder order, String receipt) async {
    final p = await SharedPreferences.getInstance();
    final list = await _loadWatch(p);
    if (list.any((e) => e['id'] == order.id)) return;
    list.add({
      'id': order.id,
      'receipt': receipt.toUpperCase(),
      'recipient': order.recipient,
      'startedAt': DateTime.now().millisecondsSinceEpoch,
    });
    await p.setString(_watchKey, jsonEncode(list));
  }

  static const _confirmed = {
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.forwardedConfirmed,
    TransactionStatuses.pataMore,
    TransactionStatuses.pataTwice,
  };
  static const _sent = {
    TransactionStatuses.done,
    TransactionStatuses.successfulPending,
  };
  static const _failedMessages = {
    TransactionStatuses.secondAttempt:
        'This number has already bought this offer today.',
    TransactionStatuses.unavailableOffer:
        'This offer is not available for this number right now.',
    TransactionStatuses.hasOkoa:
        'The receiving number has an unpaid Okoa Jahazi balance.',
    TransactionStatuses.blacklisted:
        'This number cannot receive bundles from this shop.',
    TransactionStatuses.error: 'Safaricom did not complete the purchase.',
    TransactionStatuses.timedOut: 'Safaricom did not complete the purchase.',
    TransactionStatuses.offerChanged:
        'Safaricom did not complete the purchase.',
    TransactionStatuses.alternativeFailed:
        'Safaricom did not complete the purchase.',
  };

  /// Sends the result of each watched shop purchase to the server. Called
  /// from the background tick; cheap when nothing is watched.
  Future<void> reportPending() async {
    final p = await SharedPreferences.getInstance();
    final list = await _loadWatch(p);
    if (list.isEmpty) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    final keep = <Map<String, dynamic>>[];
    for (final w in list) {
      final startedAt = (w['startedAt'] as num?)?.toInt() ?? now;
      if (now - startedAt > _watchFor.inMilliseconds) continue;

      final rows = await _sqlite.queryCustom(
        'transactions',
        'UPPER(TRIM(transactionId)) = ?',
        [w['receipt'].toString()],
        columns: ['status'],
        orderBy: 'id DESC',
        limit: 1,
      );
      final status = rows.isEmpty ? '' : rows.first['status']?.toString() ?? '';

      String state;
      String? message;
      if (_confirmed.contains(status)) {
        state = 'delivered';
      } else if (_sent.contains(status)) {
        w['doneAt'] ??= now;
        final doneFor = now - (w['doneAt'] as num).toInt();
        state = doneFor >= _doneGrace.inMilliseconds ? 'delivered' : 'processing';
        if (state == 'processing') {
          message = 'Sent to Safaricom, waiting for confirmation.';
        }
      } else if (_failedMessages.containsKey(status)) {
        state = 'failed';
        message = _failedMessages[status];
      } else {
        state = 'processing';
      }
      // A "done" that later turns into something else starts over.
      if (!_sent.contains(status)) w.remove('doneAt');

      final key = '$state|${message ?? ''}';
      if (w['reported'] != key) {
        final ok = await _report(w['id'].toString(), state, message);
        if (ok) w['reported'] = key;
      }
      // Delivered is final; a failure stays watched in case the agent
      // retries it successfully.
      if (!(state == 'delivered' && w['reported'] == key)) keep.add(w);
    }
    await p.setString(_watchKey, jsonEncode(keep));
  }

  Future<bool> _report(String orderId, String state, String? message) async {
    try {
      final res = await _backend.post(
        '/api/mpesa/shop/orders/$orderId/result',
        body: {'status': state, if (message != null) 'message': message},
      ).timeout(_requestTimeout);
      final ok = res['success'] == true;
      _log.info('SHOP ORDER $orderId reported $state: ${ok ? 'ok' : res}');
      return ok;
    } catch (e) {
      _log.warn('SHOP ORDER $orderId report failed: $e');
      return false;
    }
  }
}
