import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'backend_service.dart';
import 'lan/lan_peer_store.dart';
import 'sqlite_service.dart';
import 'payments.dart';
import 'shared_preferences_service.dart';
import 'shop_order_service.dart';
import 'subscription_move_service.dart';

/// Final state of an M-Pesa STK push, as reported by the BSAT server
/// (server/mpesa). `timeout` means M-Pesa had not answered yet.
enum MpesaPaymentState { pending, paid, cancelled, failed, timeout }

class MpesaPaymentResult {
  final MpesaPaymentState state;
  final String? message;
  final String? receipt;

  const MpesaPaymentResult(this.state, {this.message, this.receipt});
}

/// A paired phone a plan or token pack can be bought for.
class PayablePhone {
  /// Its BSAT Online device name, which identifies it (unique across all
  /// accounts; the device ID is the Android build number, shared by phones).
  final String name;

  /// Paired over LAN (true) or Online (false).
  final bool lan;

  const PayablePhone({required this.name, required this.lan});
}

/// A plan or token pack this phone paid for another phone, as last seen on
/// the server: whether M-Pesa took the money and whether that phone has
/// applied it yet.
class GiftPurchase {
  final String paymentId;

  /// The phone it was bought for.
  final String deviceName;

  /// `subscription` or `tokens`.
  final String purpose;
  final int createdAtMillis;
  final MpesaPaymentState state;

  /// The other phone applied it (claimed it on the server).
  final bool claimed;

  /// When it was claimed; null on servers that do not report it.
  final int? claimedAtMillis;
  final int? amount;
  final int? tokens;
  final String? tier;
  final int? days;
  final String? receipt;

  const GiftPurchase({
    required this.paymentId,
    required this.deviceName,
    required this.purpose,
    required this.createdAtMillis,
    this.state = MpesaPaymentState.pending,
    this.claimed = false,
    this.claimedAtMillis,
    this.amount,
    this.tokens,
    this.tier,
    this.days,
    this.receipt,
  });

  bool get isTokens => purpose == 'tokens';

  /// Paid and not yet applied by the other phone: worth checking again.
  bool get awaitingDelivery =>
      !claimed &&
      (state == MpesaPaymentState.pending || state == MpesaPaymentState.paid);

  /// "Online · 7 days", "250 tokens", or a plain fallback before the
  /// server has answered.
  String get label {
    if (isTokens) return tokens != null ? '$tokens tokens' : 'Tokens';
    if (tier != null && days != null) {
      return '$tier · $days ${days == 1 ? 'day' : 'days'}';
    }
    return 'Plan';
  }

  /// This entry updated from the server's view of the payment.
  GiftPurchase withServerView(Map<String, dynamic> p) {
    int? asInt(Object? v) => v is num ? v.toInt() : null;
    final claimedNow = p['claimed'] == true;
    return GiftPurchase(
      paymentId: paymentId,
      deviceName: deviceName,
      purpose: p['purpose']?.toString() ?? purpose,
      createdAtMillis: createdAtMillis,
      state: MpesaService._stateOf(p['status']),
      claimed: claimedNow,
      claimedAtMillis: claimedNow
          ? asInt(p['claimedAt']) ?? claimedAtMillis
          : null,
      amount: asInt(p['amount']) ?? amount,
      tokens: asInt(p['tokens']) ?? tokens,
      tier: p['tier']?.toString() ?? tier,
      days: asInt(p['days']) ?? days,
      receipt: p['receipt']?.toString() ?? receipt,
    );
  }

  Map<String, dynamic> toJson() => {
        'paymentId': paymentId,
        'deviceName': deviceName,
        'purpose': purpose,
        'createdAt': createdAtMillis,
        'state': state.name,
        'claimed': claimed,
        if (claimedAtMillis != null) 'claimedAt': claimedAtMillis,
        if (amount != null) 'amount': amount,
        if (tokens != null) 'tokens': tokens,
        if (tier != null) 'tier': tier,
        if (days != null) 'days': days,
        if (receipt != null) 'receipt': receipt,
      };

  static GiftPurchase? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['paymentId'];
    final name = json['deviceName'];
    if (id is! String || name is! String) return null;
    int? asInt(Object? v) => v is num ? v.toInt() : null;
    return GiftPurchase(
      paymentId: id,
      deviceName: name,
      purpose: json['purpose']?.toString() ?? 'subscription',
      createdAtMillis: asInt(json['createdAt']) ?? 0,
      state: MpesaPaymentState.values.firstWhere(
          (s) => s.name == json['state'],
          orElse: () => MpesaPaymentState.pending),
      claimed: json['claimed'] == true,
      claimedAtMillis: asInt(json['claimedAt']),
      amount: asInt(json['amount']),
      tokens: asInt(json['tokens']),
      tier: json['tier']?.toString(),
      days: asInt(json['days']),
      receipt: json['receipt']?.toString(),
    );
  }
}

/// Pays for BSAT subscriptions and token packs with M-Pesa (STK push to
/// BSAT's Till) and manages the agent's own Till for their online shop.
class MpesaService {
  final BackendService _backend;

  MpesaService({BackendService? backend})
      : _backend = backend ?? BackendService();

  static const _appliedKey = 'mpesa_applied_payment_ids';
  static const _lastPhoneKey = 'mpesa_last_phone';

  /// Safaricom numbers: 07XXXXXXXX, 01XXXXXXXX, 2547..., +2547... -> 2547XXXXXXXX.
  static String? normalizePhone(String input) {
    final s = input.replaceAll(RegExp(r'[\s-]'), '');
    RegExpMatch? m;
    if ((m = RegExp(r'^0([17]\d{8})$').firstMatch(s)) != null) {
      return '254${m!.group(1)}';
    }
    if ((m = RegExp(r'^\+?254([17]\d{8})$').firstMatch(s)) != null) {
      return '254${m!.group(1)}';
    }
    if ((m = RegExp(r'^([17]\d{8})$').firstMatch(s)) != null) {
      return '254${m!.group(1)}';
    }
    return null;
  }

  Future<String?> lastUsedPhone() async =>
      (await SharedPreferences.getInstance()).getString(_lastPhoneKey);

  /// Saves the number that gets M-Pesa prompts (also used by auto-renew).
  /// Returns false if it is not a Safaricom number.
  Future<bool> setPhone(String phone) async {
    final normalized = normalizePhone(phone);
    if (normalized == null) return false;
    await (await SharedPreferences.getInstance())
        .setString(_lastPhoneKey, '0${normalized.substring(3)}');
    return true;
  }

  // ------------------------------------------------- subscriptions & tokens

  /// Sends the M-Pesa PIN prompt for [planId] to [phone].
  /// Returns `{success, paymentId}` or `{success: false, message}`.
  /// With [forDeviceName] the plan is for that paired phone, not this one.
  Future<Map<String, dynamic>> startSubscription({
    required int planId,
    required String phone,
    String? forDeviceName,
  }) =>
      _start('/api/mpesa/subscription/stk',
          {'planId': planId, ..._forDevice(forDeviceName)}, phone,
          purpose: 'subscription');

  /// Sends the M-Pesa PIN prompt for token pack [packId] (`kTokens` id).
  /// The server sets the price and the number of tokens.
  Future<Map<String, dynamic>> startTokens({
    required int packId,
    required String phone,
    String? forDeviceName,
  }) =>
      _start('/api/mpesa/tokens/stk',
          {'packId': packId, ..._forDevice(forDeviceName)}, phone,
          purpose: 'tokens');

  static Map<String, dynamic> _forDevice(String? deviceName) =>
      (deviceName ?? '').trim().isEmpty
          ? {}
          : {'forDeviceName': deviceName!.trim()};

  /// This phone's Online paired phones, and its LAN paired phones that are
  /// registered with BSAT Online: the ones a plan can be bought for. Each
  /// phone once, this phone excluded.
  Future<List<PayablePhone>> payablePhones() async {
    final own = await _ownDeviceName();
    final phones = <String, PayablePhone>{};
    void add(String? name, {required bool lan}) {
      final label = (name ?? '').trim();
      if (label.isEmpty || label == own || phones.containsKey(label)) return;
      phones[label] = PayablePhone(name: label, lan: lan);
    }

    final sqlite = SQLiteService();
    try {
      final res = await _backend.get('/api/device/whitelisted');
      if (res['success'] == true) {
        await sqlite.refreshWhitelistedDevices(res['data']);
      }
    } catch (_) {
      // Offline: the list last fetched is used.
    }
    try {
      for (final row in await sqlite.queryAll('whitelistedDevices')) {
        add(row['device_name']?.toString(), lan: false);
      }
    } catch (_) {}
    try {
      for (final peer in await LanPeerStore().all()) {
        // A LAN-only phone (no Online device ID) has no account to pay into.
        if (peer.isTrusted && peer.deviceId.trim().isNotEmpty) {
          add(peer.deviceName, lan: true);
        }
      }
    } catch (_) {}
    final list = phones.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  Future<Map<String, dynamic>> _start(
      String endpoint, Map<String, dynamic> body, String phone,
      {required String purpose}) async {
    final normalized = normalizePhone(phone);
    if (normalized == null) {
      return {
        'success': false,
        'message': 'Enter a valid Safaricom number, e.g. 0712 345 678.'
      };
    }
    final res =
        await _backend.post(endpoint, body: {...body, 'phone': normalized});
    if (res['success'] == true) {
      (await SharedPreferences.getInstance())
          .setString(_lastPhoneKey, '0${normalized.substring(3)}');
      final paymentId = res['data']['paymentId'];
      final forDevice = body['forDeviceName'];
      if (forDevice is String && paymentId != null) {
        await _saveGift(GiftPurchase(
          paymentId: paymentId.toString(),
          deviceName: forDevice,
          purpose: purpose,
          createdAtMillis: DateTime.now().millisecondsSinceEpoch,
        ));
      }
      return {'success': true, 'paymentId': paymentId};
    }
    return {'success': false, 'message': _friendlyError(res)};
  }

  /// Polls the server until M-Pesa answers or [timeout] passes.
  Future<MpesaPaymentResult> waitForPayment(
    String paymentId, {
    Duration timeout = const Duration(minutes: 2),
    Duration interval = const Duration(seconds: 4),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      await Future.delayed(interval);
      final res = await _backend.get('/api/mpesa/payments/$paymentId');
      if (res['success'] != true) continue;
      final p = res['data']['payment'] as Map<String, dynamic>;
      final state = _stateOf(p['status']);
      if (state != MpesaPaymentState.pending) {
        // A plan bought for another phone is applied there, not here.
        if (p['forAnotherDevice'] == true) {
          await _updateGift(paymentId, p);
        } else if (state == MpesaPaymentState.paid) {
          await _apply(p);
        }
        return MpesaPaymentResult(state,
            message: p['message'], receipt: p['receipt']);
      }
    }
    return const MpesaPaymentResult(MpesaPaymentState.timeout);
  }

  /// Applies plans and token packs that were paid but never applied on this
  /// phone (e.g. the app was closed while waiting). Returns how many.
  /// Also applies the ones another phone bought for this one.
  Future<int> applyPaidSubscriptions() async {
    final deviceName = await _ownDeviceName();
    final res = await _backend.get(deviceName.isEmpty
        ? '/api/mpesa/subscription/unclaimed'
        : '/api/mpesa/subscription/unclaimed'
            '?deviceName=${Uri.encodeQueryComponent(deviceName)}');
    if (res['success'] != true) return 0;
    int applied = 0;
    for (final p in (res['data']['payments'] as List)) {
      if (await _apply(Map<String, dynamic>.from(p))) applied++;
    }
    return applied;
  }

  /// Records a paid plan or token pack locally exactly once, then tells the
  /// server. The local id list guards against applying twice if the claim
  /// call fails.
  Future<bool> _apply(Map<String, dynamic> p) async {
    final id = p['id']?.toString();
    final purpose = p['purpose'];
    if (id == null || (purpose != 'subscription' && purpose != 'tokens')) {
      return false;
    }
    final prefs = await SharedPreferences.getInstance();
    final applied = prefs.getStringList(_appliedKey) ?? <String>[];
    bool didApply = false;
    if (!applied.contains(id)) {
      if (purpose == 'tokens') {
        final ok = await PaymentOps().recordTokens(
          tokens: (p['tokens'] as num).toInt(),
          amount: (p['amount'] as num).toInt(),
          packId: (p['planId'] as num?)?.toInt() ?? -1,
        );
        if (!ok) return false;
      } else {
        final ok = await PaymentOps().recordSubscription(
          amount: (p['amount'] as num).toInt(),
          days: (p['days'] as num).toInt(),
          planId: (p['planId'] as num).toInt(),
          tier: p['tier'] as String,
        );
        if (!ok) return false;
        // Auto-renew buys the same plan again next time.
        await SharedPreferencesService()
            .setAutoRenewPlan((p['planId'] as num).toInt(), -1);
      }
      applied.add(id);
      // Keep the list short; the server stops listing claimed payments.
      await prefs.setStringList(
          _appliedKey,
          applied.length > 200
              ? applied.sublist(applied.length - 200)
              : applied);
      didApply = true;
    }
    final deviceName = await _ownDeviceName();
    await _backend.post('/api/mpesa/payments/$id/claim',
        body: deviceName.isEmpty ? null : {'deviceName': deviceName});
    return didApply;
  }

  // ------------------------------------------- bought for other phones

  static const _giftPurchasesKey = 'mpesa_gift_purchases';

  /// How many purchases for other phones are kept, newest first.
  static const maxGiftPurchases = 30;

  /// Plans and token packs this phone bought for other phones, newest first,
  /// as last checked. No network.
  Future<List<GiftPurchase>> giftPurchases() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_giftPurchasesKey);
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      return [
        for (final item in list)
          if (GiftPurchase.fromJson(item) case final gift?) gift
      ];
    } catch (_) {
      return [];
    }
  }

  Future<void> _storeGifts(List<GiftPurchase> gifts) async {
    final prefs = await SharedPreferences.getInstance();
    final kept = gifts.length > maxGiftPurchases
        ? gifts.sublist(0, maxGiftPurchases)
        : gifts;
    await prefs.setString(
        _giftPurchasesKey, jsonEncode([for (final g in kept) g.toJson()]));
  }

  Future<void> _saveGift(GiftPurchase gift) async {
    final gifts = await giftPurchases()
      ..removeWhere((g) => g.paymentId == gift.paymentId);
    await _storeGifts([gift, ...gifts]);
  }

  Future<void> _updateGift(String paymentId, Map<String, dynamic> p) async {
    final gifts = await giftPurchases();
    final i = gifts.indexWhere((g) => g.paymentId == paymentId);
    if (i < 0) return;
    gifts[i] = gifts[i].withServerView(p);
    await _storeGifts(gifts);
  }

  /// Asks the server about every purchase for another phone that is not yet
  /// applied there, and saves the answers. [complete] is false when any could
  /// not be checked (offline); the list then holds the last known state.
  Future<({List<GiftPurchase> gifts, bool complete})>
      refreshGiftPurchases() async {
    final gifts = await giftPurchases();
    var complete = true;
    var changed = false;
    for (var i = 0; i < gifts.length; i++) {
      if (!gifts[i].awaitingDelivery) continue;
      Map<String, dynamic> res;
      try {
        res = await _backend.get('/api/mpesa/payments/${gifts[i].paymentId}');
      } catch (_) {
        complete = false;
        continue;
      }
      if (res['success'] != true) {
        complete = false;
        continue;
      }
      final p = res['data']?['payment'];
      if (p is! Map) {
        complete = false;
        continue;
      }
      gifts[i] = gifts[i].withServerView(Map<String, dynamic>.from(p));
      changed = true;
    }
    if (changed) await _storeGifts(gifts);
    return (gifts: gifts, complete: complete);
  }

  static const _giftCheckKey = 'mpesa_gift_checked_at_ms';
  static const giftCheckEvery = Duration(minutes: 30);

  /// From the background tick: picks up plans and token packs another phone
  /// bought for this one, at most every [giftCheckEvery]. Only phones
  /// registered with BSAT Online can be bought for. Never throws.
  Future<void> applyGiftsIfDue() async {
    try {
      // Registered with BSAT Online: it has an Online device ID.
      final deviceId = await SharedPreferencesService().getDeviceId() ?? '';
      if (deviceId.trim().isEmpty || (await _ownDeviceName()).isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final now = DateTime.now().millisecondsSinceEpoch;
      final last = prefs.getInt(_giftCheckKey) ?? 0;
      if (now - last < giftCheckEvery.inMilliseconds) return;
      await prefs.setInt(_giftCheckKey, now);
      await applyPaidSubscriptions();
      // Moves to/from this phone, and what it holds, for "Move from my old
      // phone" (subscription_move_service.dart).
      await SubscriptionMoveService().sync();
    } catch (_) {}
  }

  static Future<String> _ownDeviceName() async =>
      (await SharedPreferencesService().getDeviceName() ?? '').trim();

  static MpesaPaymentState _stateOf(dynamic status) {
    switch (status) {
      case 'paid':
        return MpesaPaymentState.paid;
      case 'cancelled':
        return MpesaPaymentState.cancelled;
      case 'failed':
        return MpesaPaymentState.failed;
      default:
        return MpesaPaymentState.pending;
    }
  }

  String _friendlyError(Map<String, dynamic> res) {
    final code = res['statusCode'];
    if (code == 401) {
      return 'Sign in under Online Management first to pay with M-Pesa.';
    }
    if (code == 404) {
      return 'M-Pesa payments are not available yet. Please update the app and try again.';
    }
    final msg = res['message']?.toString() ?? '';
    if (msg.startsWith('Network error') || msg.startsWith('Failed to parse')) {
      return 'Could not reach BSAT. Check your internet connection and try again.';
    }
    return msg.isEmpty ? 'Payment could not be started.' : msg;
  }

  // ---------------------------------------------- agent's shop Till settings

  /// `{configured, enabled, tillNumber, storeNumber, hasKeys}`.
  /// Customers always pay the agent's own Till; Daraja keys are never returned.
  Future<Map<String, dynamic>> getAgentConfig() async {
    final res = await _backend.get('/api/mpesa/agent-config');
    if (res['success'] != true) {
      return {'success': false, 'message': _friendlyError(res)};
    }
    final data = Map<String, dynamic>.from(res['data']);
    await _rememberShop(data);
    return {'success': true, ...data};
  }

  /// The customer care number shown on the agent's shop page:
  /// `{careNumber: '07…' or null, custom: bool}` (custom false = the phone
  /// number the agent signed up with).
  Future<Map<String, dynamic>> getShopProfile() async {
    final res = await _backend.get('/api/mpesa/shop/profile');
    if (res['success'] != true) {
      return {'success': false, 'message': _friendlyError(res)};
    }
    return {'success': true, ...Map<String, dynamic>.from(res['data'])};
  }

  /// Sets the shop page's customer care number; empty goes back to the
  /// sign-up phone number.
  Future<Map<String, dynamic>> saveShopProfile(String careNumber) async {
    final res = await _backend.put('/api/mpesa/shop/profile',
        body: {'careNumber': careNumber.trim()});
    if (res['success'] != true) {
      return {'success': false, 'message': _friendlyError(res)};
    }
    return {'success': true, ...Map<String, dynamic>.from(res['data'])};
  }

  /// Lets incoming payments know whether to check for shop orders.
  Future<void> _rememberShop(Map<String, dynamic> config) =>
      ShopOrderService.rememberShopEnabled(
          config['configured'] == true && config['enabled'] == true);

  /// Customers pay the agent's own Till with the agent's Daraja keys.
  /// Empty key fields keep the keys already saved on the server.
  Future<Map<String, dynamic>> saveAgentConfig({
    required String tillNumber,
    required String storeNumber,
    String? consumerKey,
    String? consumerSecret,
    String? passkey,
    bool enabled = true,
  }) {
    String? orNull(String? v) =>
        (v == null || v.trim().isEmpty) ? null : v.trim();
    return _putConfig({
      'mode': 'own',
      'tillNumber': tillNumber.trim(),
      'storeNumber': storeNumber.trim(),
      if (orNull(consumerKey) != null) 'consumerKey': orNull(consumerKey),
      if (orNull(consumerSecret) != null)
        'consumerSecret': orNull(consumerSecret),
      if (orNull(passkey) != null) 'passkey': orNull(passkey),
      'enabled': enabled,
    });
  }

  Future<Map<String, dynamic>> _putConfig(Map<String, dynamic> body) async {
    final res = await _backend.put('/api/mpesa/agent-config', body: body);
    if (res['success'] != true) {
      return {'success': false, 'message': _friendlyError(res)};
    }
    final data = Map<String, dynamic>.from(res['data']);
    await _rememberShop(data);
    return {'success': true, ...data};
  }
}
