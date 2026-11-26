import 'package:shared_preferences/shared_preferences.dart';

import 'backend_service.dart';
import 'lan/lan_peer_store.dart';
import 'sqlite_service.dart';
import 'payments.dart';
import 'shared_preferences_service.dart';
import 'shop_order_service.dart';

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
          {'planId': planId, ..._forDevice(forDeviceName)}, phone);

  /// Sends the M-Pesa PIN prompt for token pack [packId] (`kTokens` id).
  /// The server sets the price and the number of tokens.
  Future<Map<String, dynamic>> startTokens({
    required int packId,
    required String phone,
    String? forDeviceName,
  }) =>
      _start('/api/mpesa/tokens/stk',
          {'packId': packId, ..._forDevice(forDeviceName)}, phone);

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
      String endpoint, Map<String, dynamic> body, String phone) async {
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
      return {'success': true, 'paymentId': res['data']['paymentId']};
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
        if (state == MpesaPaymentState.paid && p['forAnotherDevice'] != true) {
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
