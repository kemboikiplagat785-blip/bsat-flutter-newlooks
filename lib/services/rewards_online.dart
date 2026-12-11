import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/lan/lan_local_identity.dart';
import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/forwarding_mode.dart';
import 'package:bsat/utils/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

/// A request a customer made on the agent's shop page.
class RewardsWebRequest {
  const RewardsWebRequest({
    required this.id,
    required this.claimToken,
    required this.kind,
    required this.number,
    this.code,
  });

  final String id;
  final String claimToken;

  /// redeem (a free bundle) or code (a friend's code).
  final String kind;

  /// The customer, 9 digits (712345678).
  final int number;
  final String? code;

  static RewardsWebRequest? fromJson(Map<String, dynamic> j) {
    final local = normalizeKenyanMobileNumber(j['phone']?.toString());
    final id = j['id']?.toString() ?? '';
    final token = j['claimToken']?.toString() ?? '';
    final kind = j['kind']?.toString() ?? '';
    if (local == null || id.isEmpty || token.isEmpty) return null;
    if (kind != 'redeem' && kind != 'code') return null;
    return RewardsWebRequest(
      id: id,
      claimToken: token,
      kind: kind,
      number: int.parse(local),
      code: j['code']?.toString(),
    );
  }
}

/// Customer rewards on the shop page, so customers check their points, get a
/// free bundle and enter a friend's code there instead of texting this phone.
///
/// This phone stays the authority for points (see [RewardsService]):
///  * it sends the server each customer's balance and code, only what changed
///    since the last time ([pushChanges]);
///  * it claims the requests customers made on the page, does each exactly as
///    a texted REDEEM or code, and sends the answer back for the page to show
///    ([handleRequests]).
///
/// Run on every background tick ([tick]); nothing happens while rewards are
/// off, except telling the server once that they are off.
class RewardsOnline {
  RewardsOnline({
    BackendService? backend,
    SQLiteService? sqlite,
    RewardsService? rewards,
    Future<String> Function()? deviceName,
    DateTime Function()? clock,
  })  : _backend = backend ?? BackendService(),
        _sqlite = sqlite ?? SQLiteService(),
        _rewards = rewards ?? RewardsService(),
        _deviceName = deviceName ?? _defaultDeviceName,
        _clock = clock ?? DateTime.now;

  final BackendService _backend;
  final SQLiteService _sqlite;
  final RewardsService _rewards;
  final Future<String> Function() _deviceName;
  final DateTime Function() _clock;
  final _log = BsatLogger(tag: 'RewardsOnline');

  static Future<String> _defaultDeviceName() async {
    final name = (await forwardingDeviceName() ?? '').trim();
    return name.isEmpty ? 'phone' : name;
  }

  static const _settingsSentKey = 'rewards_online_settings_sent';
  static const _settingsSentAtKey = 'rewards_online_settings_sent_at';
  static const _pushedAtKey = 'rewards_online_pushed_at';
  static const _fullResendAtKey = 'rewards_online_full_resend_at';
  static const _pauseUntilKey = 'rewards_online_pause_until';

  /// Settings are sent again this often even unchanged: the page trusts a
  /// phone only while it has heard from it in the last 3 days.
  static const _settingsEvery = Duration(hours: 6);

  /// Balances are compared and sent at most this often (and after requests).
  static const _pushEvery = Duration(seconds: 15);

  /// Everything is sent again once a day, in case the server lost some.
  static const _fullResendEvery = Duration(days: 1);

  /// After the server could not be reached or refused, wait this long.
  static const _pauseOnError = Duration(minutes: 10);

  static const chunkSize = 500;

  int get _now => _clock().millisecondsSinceEpoch;

  Future<Database> _db() async {
    final db = await _sqlite.database;
    await RewardsService.ensureTables(db);
    await ensureTables(db);
    return db;
  }

  static Future<void> ensureTables(DatabaseExecutor db) async {
    // What the server was last sent for each customer.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rewardsOnlinePushed (
        number INTEGER PRIMARY KEY,
        points INTEGER NOT NULL,
        code TEXT
      )
    ''');
    // Requests from the page this phone did, so one claimed again (its answer
    // did not reach the server) is answered again, never done twice.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rewardsOnlineRequests (
        id TEXT PRIMARY KEY,
        status TEXT NOT NULL,
        message TEXT,
        doneAt INTEGER NOT NULL
      )
    ''');
  }

  /// Never throws.
  Future<void> tick() async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (_now < (prefs.getInt(_pauseUntilKey) ?? 0)) return;
      final s = await _rewards.settings();
      if (!await _sendSettingsIfDue(s, prefs)) {
        await _pause(prefs);
        return;
      }
      if (!s.enabled) return;
      final handled = await handleRequests(s);
      if (handled == null) {
        await _pause(prefs);
        return;
      }
      final pushedAt = prefs.getInt(_pushedAtKey) ?? 0;
      if (handled > 0 || _now - pushedAt >= _pushEvery.inMilliseconds) {
        if (!await pushChanges()) {
          await _pause(prefs);
          return;
        }
        await prefs.setInt(_pushedAtKey, _now);
      }
    } catch (e) {
      _log.warn('Online rewards tick failed: $e');
      if (prefs != null) await _pause(prefs);
    }
  }

  Future<void> _pause(SharedPreferences prefs) =>
      prefs.setInt(_pauseUntilKey, _now + _pauseOnError.inMilliseconds);

  // ---------------------------------------------------------------- settings

  Future<Map<String, dynamic>> settingsPayload(RewardsSettings s) async {
    String? offerName;
    if (s.rewardOfferId != null) {
      final rows = await (await _db()).query('ussdCodes',
          columns: ['offerName'],
          where: 'id = ?',
          whereArgs: [s.rewardOfferId],
          limit: 1);
      offerName = rows.firstOrNull?['offerName']?.toString();
    }
    return {
      'enabled': s.enabled,
      'redeemThreshold': s.redeemThreshold,
      'pointsPerReferral': s.pointsPerReferral,
      'pointsPerPurchase': s.pointsPerPurchase,
      'minReferralAmount': s.minReferralAmount,
      if (offerName != null && offerName.trim().isNotEmpty)
        'offerName': offerName.trim(),
    };
  }

  /// Sends the settings when they changed or are getting old. False when the
  /// server could not take them.
  Future<bool> _sendSettingsIfDue(
      RewardsSettings s, SharedPreferences prefs) async {
    final payload = await settingsPayload(s);
    final text = payload.toString();
    // Rewards never turned on here: the server has nothing to forget.
    if (!s.enabled && prefs.getString(_settingsSentKey) == null) return true;
    final sentAt = prefs.getInt(_settingsSentAtKey) ?? 0;
    final changed = prefs.getString(_settingsSentKey) != text;
    // Off, and the server was told so: nothing more to say.
    if (!changed &&
        (!s.enabled || _now - sentAt < _settingsEvery.inMilliseconds)) {
      return true;
    }
    final res = await _backend.post('/api/rewards/sync', body: {
      'deviceName': await _deviceName(),
      'settings': payload,
      'customers': const [],
    });
    if (res['success'] != true) {
      _log.warn('Rewards settings not sent: ${res['message']}');
      return false;
    }
    await prefs.setString(_settingsSentKey, text);
    await prefs.setInt(_settingsSentAtKey, _now);
    return true;
  }

  // ---------------------------------------------------------------- balances

  /// Every customer's balance and code on this phone.
  Future<Map<int, ({int points, String? code})>> snapshot() async {
    final db = await _db();
    final rows = await db.rawQuery('''
      SELECT n.number AS number,
        COALESCE((SELECT SUM(points) FROM rewardPoints p
                  WHERE p.number = n.number), 0) AS points,
        (SELECT code FROM rewardCodes c WHERE c.number = n.number) AS code
      FROM (
        SELECT number FROM rewardPoints WHERE kind != '${RewardsService.deletedKind}'
        UNION SELECT number FROM rewardCodes
      ) n
    ''');
    return {
      for (final r in rows)
        if (normalizeKenyanMobileNumber('${r['number']}') != null)
          r['number'] as int: (
            points: int.tryParse(r['points']?.toString() ?? '') ?? 0,
            code: r['code']?.toString(),
          ),
    };
  }

  /// Sends the server the customers whose balance or code changed since they
  /// were last sent, and removes the ones deleted here. False on failure (the
  /// rest is sent next time).
  Future<bool> pushChanges() async {
    final db = await _db();
    final prefs = await SharedPreferences.getInstance();
    if (_now - (prefs.getInt(_fullResendAtKey) ?? 0) >=
        _fullResendEvery.inMilliseconds) {
      await db.delete('rewardsOnlinePushed');
      await prefs.setInt(_fullResendAtKey, _now);
    }
    final current = await snapshot();
    final pushed = {
      for (final r in await db.query('rewardsOnlinePushed'))
        r['number'] as int: (
          points: r['points'] as int,
          code: r['code']?.toString(),
        ),
    };
    final changes = <({int number, int points, String? code})>[
      for (final e in current.entries)
        if (pushed[e.key] != e.value)
          (number: e.key, points: e.value.points, code: e.value.code),
      for (final number in pushed.keys)
        if (!current.containsKey(number))
          (number: number, points: 0, code: null),
    ];
    if (changes.isEmpty) return true;
    final device = await _deviceName();
    for (var i = 0; i < changes.length; i += chunkSize) {
      final chunk = changes.sublist(
          i, i + chunkSize > changes.length ? changes.length : i + chunkSize);
      final res = await _backend.post('/api/rewards/sync', body: {
        'deviceName': device,
        'customers': [
          for (final c in chunk)
            {'phone': '0${c.number}', 'points': c.points, 'code': c.code},
        ],
      });
      if (res['success'] != true) {
        _log.warn('Rewards balances not sent: ${res['message']}');
        return false;
      }
      await db.transaction((txn) async {
        for (final c in chunk) {
          if (c.points <= 0 && c.code == null) {
            await txn.delete('rewardsOnlinePushed',
                where: 'number = ?', whereArgs: [c.number]);
          } else {
            await txn.insert(
              'rewardsOnlinePushed',
              {'number': c.number, 'points': c.points, 'code': c.code},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        }
      });
    }
    _log.info('Sent ${changes.length} customers\' points to the shop page');
    return true;
  }

  // ---------------------------------------------------------------- requests

  /// Claims and does the shop page's requests. Returns how many were
  /// answered, or null when the server could not be reached.
  Future<int?> handleRequests([RewardsSettings? s]) async {
    s ??= await _rewards.settings();
    final requests = await claimRequests();
    if (requests == null) return null;
    return answerAll(requests, s);
  }

  /// The shop page's open requests, now this phone's to do; null when the
  /// server could not be asked. With [waitSeconds] the server holds the
  /// answer until a customer asks (or the time is up), so requests are
  /// done within seconds of the tap.
  Future<List<RewardsWebRequest>?> claimRequests({int waitSeconds = 0}) async {
    final res = await _backend.get('/api/rewards/requests'
        '${waitSeconds > 0 ? '?wait=$waitSeconds' : ''}');
    if (res['success'] != true) {
      _log.warn('Rewards requests not fetched: ${res['message']}');
      return null;
    }
    final data = res['data'];
    final list = data is Map ? data['requests'] : null;
    if (list is! List) return const [];
    return [
      for (final raw in list)
        if (raw is Map)
          RewardsWebRequest.fromJson(Map<String, dynamic>.from(raw)),
    ].whereType<RewardsWebRequest>().toList();
  }

  /// Answers [requests]; how many answers the server took.
  Future<int> answerAll(
      List<RewardsWebRequest> requests, RewardsSettings s) async {
    var answered = 0;
    for (final request in requests) {
      if (await answer(request, s)) answered++;
    }
    return answered;
  }

  /// Whether [listen] should ask: rewards on, and no recent server error.
  Future<RewardsSettings?> listenableSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (_now < (prefs.getInt(_pauseUntilKey) ?? 0)) return null;
      final s = await _rewards.settings();
      return s.enabled ? s : null;
    } catch (_) {
      return null;
    }
  }

  /// Waits (up to [waitSeconds]) for the shop page's requests and does them
  /// with [run] around the work, so it never overlaps the background round.
  /// Returns when there was nothing, or after answering. Never throws.
  Future<void> listenOnce(
      {int waitSeconds = 20,
      required Future<void> Function(Future<void> Function() work) run}) async {
    try {
      final s = await listenableSettings();
      if (s == null) return;
      final requests = await claimRequests(waitSeconds: waitSeconds);
      if (requests == null) {
        await _pause(await SharedPreferences.getInstance());
        return;
      }
      if (requests.isEmpty) return;
      await run(() async {
        final answered = await answerAll(requests, s);
        // New balances up at once, so the page shows them.
        if (answered > 0 && await pushChanges()) {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setInt(_pushedAtKey, _now);
        }
      });
    } catch (e) {
      _log.warn('Online rewards listen failed: $e');
    }
  }

  /// Does [request] (once, even if it is claimed again) and sends the
  /// answer. Returns whether the server took the answer.
  Future<bool> answer(RewardsWebRequest request, RewardsSettings s) async {
    final db = await _db();
    final done = (await db.query('rewardsOnlineRequests',
            where: 'id = ?', whereArgs: [request.id], limit: 1))
        .firstOrNull;
    var status = done?['status']?.toString();
    var message = done?['message']?.toString();
    if (done == null) {
      final said = <String>[];
      Future<void> collect(int _, String text) async => said.add(text);
      try {
        if (request.kind == 'redeem') {
          await _rewards.redeem(request.number, s: s, reply: collect);
        } else {
          await _rewards.applyCode(request.number, request.code ?? '',
              s: s, reply: collect);
        }
        status = 'done';
        message = said.isEmpty
            ? (request.kind == 'redeem'
                ? 'You do not have enough points for a free bundle yet.'
                : 'Your request was received.')
            : said.join(' ');
      } catch (e) {
        _log.warn('Rewards request ${request.id} failed: $e');
        status = 'failed';
        message = 'Something went wrong. Your points are safe; '
            'please try again later.';
      }
      await db.insert(
        'rewardsOnlineRequests',
        {
          'id': request.id,
          'status': status,
          'message': message,
          'doneAt': _now,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
    final res = await _backend.post(
      '/api/rewards/requests/${Uri.encodeComponent(request.id)}/result',
      body: {
        'claimToken': request.claimToken,
        'status': status,
        'message': message,
        'customer': {
          'points': await _rewards.balanceOf(request.number),
          'code': await _rewards.codeIfEnabled(request.number),
        },
      },
    );
    return res['success'] == true;
  }
}
