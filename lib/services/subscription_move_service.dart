import 'package:shared_preferences/shared_preferences.dart';

import 'backend_service.dart';
import 'payments.dart';
import 'shared_preferences_service.dart';
import 'sqlite_service.dart';

/// A plan moved with a subscription: [till] is when it ended on the old phone.
class MovedPlan {
  final String tier;
  final int planId;
  final int till;

  const MovedPlan({required this.tier, required this.planId, required this.till});

  static MovedPlan? fromJson(dynamic json) {
    if (json is! Map) return null;
    final tier = json['tier']?.toString() ?? '';
    final till = (json['till'] as num?)?.toInt() ?? 0;
    if (tier.isEmpty || till <= 0) return null;
    return MovedPlan(
      tier: tier,
      planId: (json['planId'] as num?)?.toInt() ?? -1,
      till: till,
    );
  }

  Map<String, dynamic> toJson() => {'tier': tier, 'planId': planId, 'till': till};
}

/// One of the account's other phones, as it last reported its subscription.
class MovablePhone {
  final String deviceName;
  final String model;
  final List<MovedPlan> plans;
  final int tokens;
  final int reportedAt;

  const MovablePhone({
    required this.deviceName,
    required this.model,
    required this.plans,
    required this.tokens,
    required this.reportedAt,
  });
}

/// Moving a subscription to a new phone (server/mpesa/transfer.js).
///
/// Plans and tokens live on the phone, so each phone reports what it holds
/// ([sync], every 30 minutes and on the Subscription screen). A new phone of
/// the same account takes over an old phone's last report ([move]); the old
/// phone removes its copy the next time it reports.
class SubscriptionMoveService {
  final BackendService _backend;
  final SQLiteService _sqlite;
  final SharedPreferencesService _prefsService;

  SubscriptionMoveService({
    BackendService? backend,
    SQLiteService? sqlite,
    SharedPreferencesService? prefs,
  })  : _backend = backend ?? BackendService(),
        _sqlite = sqlite ?? SQLiteService(),
        _prefsService = prefs ?? SharedPreferencesService();

  static const _appliedMovesKey = 'subscription_applied_move_ids';
  static const _clearedMovesKey = 'subscription_cleared_move_ids';

  Future<String> _deviceName() async =>
      (await _prefsService.getDeviceName() ?? '').trim();

  /// Running plans on this phone (the latest end per tier) and its tokens.
  Future<({List<MovedPlan> plans, int tokens})> localSnapshot() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final rows = await _sqlite.queryCustom(
      'payments',
      "till > ? AND type <> 'token'",
      [now],
      columns: ['type', 'plan_id', 'till'],
    );
    final byTier = <String, MovedPlan>{};
    for (final row in rows) {
      final tier = row['type']?.toString() ?? '';
      final till = int.tryParse(row['till']?.toString() ?? '') ?? 0;
      if (tier.isEmpty || tier == 'Free') continue;
      final current = byTier[tier];
      if (current == null || till > current.till) {
        byTier[tier] = MovedPlan(
          tier: tier,
          planId: int.tryParse(row['plan_id']?.toString() ?? '') ?? -1,
          till: till,
        );
      }
    }
    return (
      plans: byTier.values.toList(),
      tokens: await _prefsService.getDeliveryTokens() ?? 0,
    );
  }

  /// Applies moves to this phone not yet applied, then reports what this
  /// phone holds (or clears what was moved away from it). Only for phones
  /// registered with BSAT Online. Never throws.
  Future<void> sync() async {
    try {
      if ((await _deviceName()).isEmpty) return;
      await applyPendingMoves();
      await report();
    } catch (_) {}
  }

  /// Tells the server what this phone holds. When the server answers that
  /// it was moved to another phone, clears it here instead. Returns true when
  /// this phone's subscription was cleared.
  Future<bool> report() async {
    final deviceName = await _deviceName();
    if (deviceName.isEmpty) return false;
    final snapshot = await localSnapshot();
    final res = await _backend.post('/api/mpesa/subscription/entitlement', body: {
      'deviceName': deviceName,
      'plans': snapshot.plans.map((p) => p.toJson()).toList(),
      'tokens': snapshot.tokens,
    });
    if (res['success'] != true) return false;
    final movedOut = (res['data'] as Map?)?['movedOut'];
    if (movedOut is! Map) return false;
    await clearMovedOut(Map<String, dynamic>.from(movedOut));
    return true;
  }

  /// Removes from this phone what was moved to another one: the moved tiers'
  /// plans bought before the move, and the moved tokens. A plan or tokens
  /// bought here after the move stay. Done once per move, then confirmed.
  Future<void> clearMovedOut(Map<String, dynamic> move) async {
    final id = move['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final cleared = prefs.getStringList(_clearedMovesKey) ?? <String>[];
    if (!cleared.contains(id)) {
      final movedAt = (move['movedAt'] as num?)?.toInt() ??
          DateTime.now().millisecondsSinceEpoch;
      final plans = ((move['plans'] as List?) ?? const [])
          .map(MovedPlan.fromJson)
          .whereType<MovedPlan>();
      for (final plan in plans) {
        await _sqlite.deleteWhere(
          'payments',
          'type = ? AND payment_date <= ?',
          [plan.tier, movedAt],
        );
      }
      final movedTokens = (move['tokens'] as num?)?.toInt() ?? 0;
      if (movedTokens > 0) {
        final balance = await _prefsService.getDeliveryTokens() ?? 0;
        await _prefsService.setDeliveryTokens(
            balance > movedTokens ? balance - movedTokens : 0);
      }
      await PaymentOps().setLastUsableTime();
      cleared.add(id);
      await prefs.setStringList(_clearedMovesKey, _lastFifty(cleared));
    }
    await _backend.post('/api/mpesa/subscription/entitlement/cleared', body: {
      'deviceName': await _deviceName(),
      'moveId': id,
    });
  }

  /// The account's other phones that hold a running plan or tokens, and when
  /// the next move is allowed (null: now). Throws a readable message.
  Future<({List<MovablePhone> phones, DateTime? nextMoveAt})>
      movablePhones() async {
    final deviceName = await _deviceName();
    if (deviceName.isEmpty) {
      throw 'Register this phone under Online Management first, signed in '
          'with the same account as your old phone.';
    }
    final res = await _backend.get('/api/mpesa/subscription/movable'
        '?deviceName=${Uri.encodeQueryComponent(deviceName)}');
    if (res['success'] != true) throw _message(res);
    final data = Map<String, dynamic>.from(res['data'] as Map);
    final phones = [
      for (final p in (data['phones'] as List? ?? const []))
        if (p is Map)
          MovablePhone(
            deviceName: p['deviceName']?.toString() ?? '',
            model: p['model']?.toString() ?? '',
            plans: ((p['plans'] as List?) ?? const [])
                .map(MovedPlan.fromJson)
                .whereType<MovedPlan>()
                .toList(),
            tokens: (p['tokens'] as num?)?.toInt() ?? 0,
            reportedAt: (p['reportedAt'] as num?)?.toInt() ?? 0,
          ),
    ];
    final next = (data['nextMoveAt'] as num?)?.toInt();
    return (
      phones: phones,
      nextMoveAt: next == null || next <= DateTime.now().millisecondsSinceEpoch
          ? null
          : DateTime.fromMillisecondsSinceEpoch(next),
    );
  }

  /// Moves [fromDeviceName]'s subscription to this phone and applies it.
  /// Throws a readable message.
  Future<void> move(String fromDeviceName) async {
    final res = await _backend.post('/api/mpesa/subscription/move', body: {
      'fromDeviceName': fromDeviceName,
      'toDeviceName': await _deviceName(),
    });
    if (res['success'] != true) throw _message(res);
    final move = (res['data'] as Map?)?['move'];
    if (move is! Map) throw 'BSAT did not return the moved subscription.';
    await _applyMove(Map<String, dynamic>.from(move));
    await report();
  }

  /// Applies moves to this phone the app did not finish applying.
  Future<int> applyPendingMoves() async {
    final deviceName = await _deviceName();
    if (deviceName.isEmpty) return 0;
    final res = await _backend.get('/api/mpesa/subscription/moves/pending'
        '?deviceName=${Uri.encodeQueryComponent(deviceName)}');
    if (res['success'] != true) return 0;
    var applied = 0;
    for (final m in ((res['data'] as Map?)?['moves'] as List? ?? const [])) {
      if (m is Map && await _applyMove(Map<String, dynamic>.from(m))) {
        applied++;
      }
    }
    return applied;
  }

  /// Adds a move's plans (the time left on each, after any time this phone
  /// already has on that tier) and tokens to this phone, once, then confirms.
  Future<bool> _applyMove(Map<String, dynamic> move) async {
    final id = move['id']?.toString() ?? '';
    if (id.isEmpty) return false;
    final prefs = await SharedPreferences.getInstance();
    final applied = prefs.getStringList(_appliedMovesKey) ?? <String>[];
    var didApply = false;
    if (!applied.contains(id)) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final plans = ((move['plans'] as List?) ?? const [])
          .map(MovedPlan.fromJson)
          .whereType<MovedPlan>();
      for (final plan in plans) {
        final left = plan.till - now;
        if (left <= 0) continue;
        final current = (await Payment.getPaymentByTier(plan.tier)).till;
        await _sqlite.insertStuff(
          {
            'sim': -1,
            'till': (current > now ? current : now) + left,
            'plan_id': plan.planId,
            'amount': 0,
            'type': plan.tier,
            'payment_date': now,
          },
          'payments',
        );
      }
      final tokens = (move['tokens'] as num?)?.toInt() ?? 0;
      if (tokens > 0) {
        await PaymentOps().recordTokens(tokens: tokens, amount: 0);
      }
      await PaymentOps().setLastUsableTime();
      applied.add(id);
      await prefs.setStringList(_appliedMovesKey, _lastFifty(applied));
      didApply = true;
    }
    await _backend.post('/api/mpesa/subscription/moves/$id/applied',
        body: {'deviceName': await _deviceName()});
    return didApply;
  }

  static List<String> _lastFifty(List<String> ids) =>
      ids.length > 50 ? ids.sublist(ids.length - 50) : ids;

  static String _message(Map<String, dynamic> res) {
    if (res['statusCode'] == 401) {
      return 'Sign in under Online Management first.';
    }
    if (res['statusCode'] == 404 && res['error'] is! Map) {
      return 'Moving a subscription is not available yet. Please try again later.';
    }
    final msg = res['message']?.toString() ?? '';
    if (msg.startsWith('Network error') || msg.startsWith('Failed to parse')) {
      return 'Could not reach BSAT. Check your internet connection and try again.';
    }
    return msg.isEmpty ? 'Something went wrong. Please try again.' : msg;
  }
}
