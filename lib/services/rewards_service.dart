import 'dart:math';

import 'package:bsat/controllers/transaction_controller.dart';
import 'package:bsat/services/client_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/forwarding_mode.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

/// Customer rewards (Tools → Rewards). Every customer has a short code such
/// as BS4821. A new customer who texts a friend's code to this phone earns
/// that friend points when they first buy. Every purchase that earns
/// commission gives its customer points too. With enough points a customer
/// texts REDEEM and gets a free bundle, and POINTS to see their balance.
///
/// A sale earns points on the phone that received the payment: rows a paired
/// phone dialed for this one count here, never there. Phones paired over LAN
/// then share their points and codes ([RewardsSync]), so a customer has one
/// balance and one code whichever phone they buy from.
class RewardsSettings {
  const RewardsSettings({
    this.enabled = false,
    this.pointsPerReferral = 10,
    this.pointsPerPurchase = 1,
    this.redeemThreshold = 50,
    this.rewardOfferId,
    this.expiryDays = 60,
    this.dailyReferralCap = 5,
    this.minReferralAmount = 20,
    this.shareInReplies = true,
    this.startedAtMs = 0,
  });

  final bool enabled;
  final int pointsPerReferral;
  final int pointsPerPurchase;

  /// The points a free bundle costs.
  final int redeemThreshold;

  /// The offer (ussdCodes id) dialed as the free bundle.
  final int? rewardOfferId;

  /// A customer's points are lost after this many days without earning any;
  /// 0: never.
  final int expiryDays;

  /// Referrals one customer can make in a day.
  final int dailyReferralCap;

  /// The smallest first purchase that earns the referrer points.
  final int minReferralAmount;

  /// Adds the customer's code to their successful-purchase reply (at most
  /// once a week per customer, so replies stay one SMS most of the time).
  final bool shareInReplies;

  /// When rewards were first turned on: older sales earn no points.
  final int startedAtMs;

  RewardsSettings copyWith({
    bool? enabled,
    int? pointsPerReferral,
    int? pointsPerPurchase,
    int? redeemThreshold,
    int? rewardOfferId,
    bool clearRewardOffer = false,
    int? expiryDays,
    int? dailyReferralCap,
    int? minReferralAmount,
    bool? shareInReplies,
    int? startedAtMs,
  }) =>
      RewardsSettings(
        enabled: enabled ?? this.enabled,
        pointsPerReferral: pointsPerReferral ?? this.pointsPerReferral,
        pointsPerPurchase: pointsPerPurchase ?? this.pointsPerPurchase,
        redeemThreshold: redeemThreshold ?? this.redeemThreshold,
        rewardOfferId:
            clearRewardOffer ? null : rewardOfferId ?? this.rewardOfferId,
        expiryDays: expiryDays ?? this.expiryDays,
        dailyReferralCap: dailyReferralCap ?? this.dailyReferralCap,
        minReferralAmount: minReferralAmount ?? this.minReferralAmount,
        shareInReplies: shareInReplies ?? this.shareInReplies,
        startedAtMs: startedAtMs ?? this.startedAtMs,
      );
}

/// A customer's points, as the Rewards screen lists them.
class RewardsCustomer {
  RewardsCustomer({
    required this.number,
    required this.points,
    this.code,
    this.name,
    this.referrals = 0,
    this.lastEarnedAt,
  });

  final int number;
  final int points;
  final String? code;
  final String? name;

  /// Friends whose first purchase earned this customer points.
  final int referrals;
  final DateTime? lastEarnedAt;
}

/// Where the answer to a customer's rewards request goes: an SMS to them, or
/// (for a request from the shop page) back to that page.
typedef RewardsReply = Future<void> Function(int number, String message);

/// The result of dialing a free bundle: the transaction row and its status.
typedef RewardDial = ({int? transactionId, String? status});

class RewardsService {
  RewardsService({
    SQLiteService? sqlite,
    DateTime Function()? clock,
    Future<void> Function(int number, String message)? send,
    Future<RewardDial> Function(int number, int offerId)? dial,
    Future<bool> Function(int number, int offerId)? boughtToday,
    Future<bool> Function()? canDial,
    Future<String?> Function(int number)? nameOf,
    Random? random,
  })  : _sqlite = sqlite ?? SQLiteService(),
        _clock = clock ?? DateTime.now,
        _send = send ?? _defaultSend,
        _dial = dial ?? _defaultDial,
        _boughtToday = boughtToday ?? _defaultBoughtToday,
        _canDial = canDial ?? _defaultCanDial,
        _nameOf = nameOf ?? _defaultNameOf,
        _random = random ?? Random();

  final SQLiteService _sqlite;
  final DateTime Function() _clock;
  final Future<void> Function(int number, String message) _send;
  final Future<RewardDial> Function(int number, int offerId) _dial;
  final Future<bool> Function(int number, int offerId) _boughtToday;
  final Future<bool> Function() _canDial;
  final Future<String?> Function(int number) _nameOf;
  final Random _random;

  static Future<void> _defaultSend(int number, String message) async {
    final result = await sendEvenInBackground('254$number', message,
        checkIfSimilar: false);
    if (result == 'Failed') debugPrint('REWARDS: SMS to 0$number failed');
  }

  /// The customer's first name as saved in My clients, if any.
  static Future<String?> _defaultNameOf(int number) async =>
      (await ClientService().savedNameOf(number))?.firstName;

  Future<String?> _safeNameOf(int number) async {
    try {
      final name = (await _nameOf(number))?.trim();
      return name == null || name.isEmpty ? null : _titleCase(name);
    } catch (_) {
      return null;
    }
  }

  static String _titleCase(String name) => name
      .split(RegExp(r'\s+'))
      .map((w) => w.isEmpty
          ? w
          : '${w[0].toUpperCase()}${w.substring(1).toLowerCase()}')
      .join(' ');

  /// Sends [message] to [number], greeting them by the name in My clients.
  Future<void> _sendTo(int number, String message) async {
    final name = await _safeNameOf(number);
    if (name == null || message.isEmpty) return _send(number, message);
    await _send(number,
        'Hi $name, ${message[0].toLowerCase()}${message.substring(1)}');
  }

  static Future<RewardDial> _defaultDial(int number, int offerId) =>
      TransactionController().dialReward(number, offerId);

  static Future<bool> _defaultBoughtToday(int number, int offerId) =>
      TransactionController().rewardWouldRepeat(number, offerId);

  /// Free bundles are dialed only while BSAT is running and not paused.
  static Future<bool> _defaultCanDial() async {
    final prefs = SharedPreferencesService();
    if (!(await prefs.getRunningStatus() ?? false)) return false;
    return !await prefs.isBsatPaused();
  }

  // ---------------------------------------------------------------- settings

  static const _prefix = 'rewards_';
  static const _enabledKey = '${_prefix}enabled';
  static const _perReferralKey = '${_prefix}points_per_referral';
  static const _perPurchaseKey = '${_prefix}points_per_purchase';
  static const _thresholdKey = '${_prefix}redeem_threshold';
  static const _offerKey = '${_prefix}reward_offer_id';
  static const _expiryKey = '${_prefix}expiry_days';
  static const _capKey = '${_prefix}daily_referral_cap';
  static const _minAmountKey = '${_prefix}min_referral_amount';
  static const _shareKey = '${_prefix}share_in_replies';
  static const _startedKey = '${_prefix}started_at';

  /// Every rewards setting, for settings transfer between phones.
  static const settingKeys = [
    _enabledKey,
    _perReferralKey,
    _perPurchaseKey,
    _thresholdKey,
    _offerKey,
    _expiryKey,
    _capKey,
    _minAmountKey,
    _shareKey,
  ];

  Future<RewardsSettings> settings() async {
    final prefs = await SharedPreferences.getInstance();
    // The background service and the screen are separate isolates.
    await prefs.reload();
    const d = RewardsSettings();
    return RewardsSettings(
      enabled: prefs.getBool(_enabledKey) ?? d.enabled,
      pointsPerReferral: prefs.getInt(_perReferralKey) ?? d.pointsPerReferral,
      pointsPerPurchase: prefs.getInt(_perPurchaseKey) ?? d.pointsPerPurchase,
      redeemThreshold: prefs.getInt(_thresholdKey) ?? d.redeemThreshold,
      rewardOfferId: prefs.getInt(_offerKey),
      expiryDays: prefs.getInt(_expiryKey) ?? d.expiryDays,
      dailyReferralCap: prefs.getInt(_capKey) ?? d.dailyReferralCap,
      minReferralAmount: prefs.getInt(_minAmountKey) ?? d.minReferralAmount,
      shareInReplies: prefs.getBool(_shareKey) ?? d.shareInReplies,
      startedAtMs: prefs.getInt(_startedKey) ?? 0,
    );
  }

  Future<void> saveSettings(RewardsSettings s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, s.enabled);
    await prefs.setInt(_perReferralKey, max(0, s.pointsPerReferral));
    await prefs.setInt(_perPurchaseKey, max(0, s.pointsPerPurchase));
    await prefs.setInt(_thresholdKey, max(1, s.redeemThreshold));
    if (s.rewardOfferId == null) {
      await prefs.remove(_offerKey);
    } else {
      await prefs.setInt(_offerKey, s.rewardOfferId!);
    }
    await prefs.setInt(_expiryKey, max(0, s.expiryDays));
    await prefs.setInt(_capKey, max(1, s.dailyReferralCap));
    await prefs.setInt(_minAmountKey, max(0, s.minReferralAmount));
    await prefs.setBool(_shareKey, s.shareInReplies);
    // Points are earned from the first time rewards are turned on.
    if (s.enabled && (prefs.getInt(_startedKey) ?? 0) == 0) {
      await prefs.setInt(_startedKey, _now);
    }
  }

  // ------------------------------------------------------------------ tables

  /// A rewardPoints row of 0 points: the customer was deleted at its
  /// createdAt. It tells paired phones to delete them too.
  static const deletedKind = 'deleted';

  static const pending = 'pending';
  static const credited = 'credited';
  static const rejected = 'rejected';
  static const expired = 'expired';

  static const waiting = 'waiting';
  static const dialing = 'dialing';
  static const given = 'given';
  static const failed = 'failed';
  static const cancelled = 'cancelled';

  /// How many times a free bundle is dialed before its points are returned.
  static const maxDialAttempts = 3;
  static const _retryAfter = Duration(minutes: 30);

  /// A sale earns points only once it has had time to settle (a Safaricom
  /// message can still change its category).
  static const settleDelay = Duration(minutes: 10);

  /// A referral whose friend has not bought in this time is dropped.
  static const referralValidFor = Duration(days: 30);

  /// A code texted this soon after the friend's first purchase still counts.
  static const lateCodeWindow = Duration(hours: 24);


  int get _now => _clock().millisecondsSinceEpoch;

  Future<Database> _db() async {
    final db = await _sqlite.database;
    await ensureTables(db);
    return db;
  }

  static Future<void> ensureTables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rewardCodes (
        number INTEGER PRIMARY KEY,
        code TEXT NOT NULL UNIQUE,
        createdAt INTEGER NOT NULL,
        sharedAt INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS referrals (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        referrer INTEGER NOT NULL,
        referee INTEGER NOT NULL UNIQUE,
        code TEXT,
        status TEXT NOT NULL,
        note TEXT,
        createdAt INTEGER NOT NULL,
        settledAt INTEGER,
        transactionRowId INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rewardPoints (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        number INTEGER NOT NULL,
        points INTEGER NOT NULL,
        kind TEXT NOT NULL,
        ref TEXT UNIQUE,
        note TEXT,
        createdAt INTEGER NOT NULL,
        uid TEXT,
        fromDevice TEXT
      )
    ''');
    // Added for sharing points with paired phones: uid names a row on every
    // phone; fromDevice is the phone it came from (null: this one).
    final columns = {
      for (final c in await db.rawQuery('PRAGMA table_info(rewardPoints)'))
        c['name'],
    };
    for (final column in ['uid', 'fromDevice']) {
      if (!columns.contains(column)) {
        await db.execute('ALTER TABLE rewardPoints ADD COLUMN $column TEXT');
      }
    }
    await db.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_reward_points_uid '
        'ON rewardPoints(uid)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rewardRedemptions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        number INTEGER NOT NULL,
        points INTEGER NOT NULL,
        offerId INTEGER,
        status TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        dueAt INTEGER,
        transactionRowId INTEGER,
        note TEXT,
        createdAt INTEGER NOT NULL,
        settledAt INTEGER
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_reward_points_number '
        'ON rewardPoints(number)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_referrals_referrer '
        'ON referrals(referrer)');
  }

  // ------------------------------------------------------------------- codes

  static final _codePattern =
      RegExp(r'\bBS\s?-?(\d{4,5})\b', caseSensitive: false);
  static final _pointsPattern =
      RegExp(r'^\s*(my\s+)?points?\s*[?.!]*\s*$', caseSensitive: false);
  static final _redeemPattern =
      RegExp(r'^\s*redeem\s*[.!]*\s*$', caseSensitive: false);

  /// Longer texts are conversations, not a rewards request.
  static const _maxTextLength = 60;

  /// The code in [text] (BS4821, bs 4821, BS-4821), upper-cased; null if none.
  static String? codeIn(String text) {
    final match = _codePattern.firstMatch(text);
    return match == null ? null : 'BS${match.group(1)}';
  }

  /// [number]'s code, made the first time it is asked for.
  Future<String> codeFor(int number) async {
    final db = await _db();
    final existing = await db.query('rewardCodes',
        columns: ['code'], where: 'number = ?', whereArgs: [number], limit: 1);
    if (existing.isNotEmpty) return existing.first['code'].toString();
    for (var attempt = 0; attempt < 40; attempt++) {
      // Four digits while they last, then five.
      final code = attempt < 20
          ? 'BS${1000 + _random.nextInt(9000)}'
          : 'BS${10000 + _random.nextInt(90000)}';
      final id = await db.insert(
        'rewardCodes',
        {'number': number, 'code': code, 'createdAt': _now},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      if (id > 0) return code;
      // The number got a code meanwhile (another isolate): use it.
      final raced = await db.query('rewardCodes',
          columns: ['code'], where: 'number = ?', whereArgs: [number]);
      if (raced.isNotEmpty) return raced.first['code'].toString();
    }
    throw StateError('No free rewards code for 0$number');
  }

  /// [number]'s code if they have one and rewards are on; never makes one.
  Future<String?> codeIfEnabled(int number) async {
    if (!(await settings()).enabled) return null;
    final rows = await (await _db()).query('rewardCodes',
        columns: ['code'], where: 'number = ?', whereArgs: [number], limit: 1);
    return rows.firstOrNull?['code']?.toString();
  }

  Future<int?> numberOfCode(String code) async {
    final rows = await (await _db()).query('rewardCodes',
        columns: ['number'],
        where: 'code = ?',
        whereArgs: [code.toUpperCase()],
        limit: 1);
    return int.tryParse(rows.firstOrNull?['number']?.toString() ?? '');
  }

  // ------------------------------------------------------------------ points

  Future<int> balanceOf(int number, {DatabaseExecutor? db}) async {
    final rows = await (db ?? await _db()).rawQuery(
        'SELECT COALESCE(SUM(points), 0) AS total FROM rewardPoints '
        'WHERE number = ?',
        [number]);
    return int.tryParse(rows.first['total']?.toString() ?? '') ?? 0;
  }

  /// Adds [points] (less than 0 takes them away) to [number]. With [ref] it
  /// is added once only. Returns false when [ref] was already used.
  Future<bool> addPoints(
    int number,
    int points, {
    required String kind,
    String? ref,
    String? note,
    String? uid,
    DatabaseExecutor? db,
  }) async {
    if (points == 0) return false;
    final id = await (db ?? await _db()).insert(
      'rewardPoints',
      {
        'number': number,
        'points': points,
        'kind': kind,
        'ref': ref,
        'note': note,
        'createdAt': _now,
        'uid': uid,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return id > 0;
  }

  /// The owner changes [number]'s points by hand (Rewards screen).
  Future<void> adjust(int number, int points, {String? note}) =>
      addPoints(number, points,
          kind: 'adjust', note: note?.trim().isEmpty ?? true ? null : note);

  // ------------------------------------------------------- customer texts

  /// Handles a customer's text if it is a rewards request (a code, POINTS or
  /// REDEEM) and rewards are on. Returns whether it was one.
  Future<bool> handleCustomerText(String sender, String body) async {
    final text = body.trim();
    if (text.isEmpty || text.length > _maxTextLength) return false;
    final local = normalizeKenyanMobileNumber(sender);
    if (local == null) return false;
    final number = int.parse(local);

    final isPoints = _pointsPattern.hasMatch(text);
    final isRedeem = _redeemPattern.hasMatch(text);
    final code = isPoints || isRedeem ? null : codeIn(text);
    if (!isPoints && !isRedeem && code == null) return false;

    final s = await settings();
    if (!s.enabled) return false;

    try {
      if (isPoints) {
        await _replyBalance(number, s);
      } else if (isRedeem) {
        await redeem(number, s: s);
      } else {
        await applyCode(number, code!, s: s);
      }
    } catch (e) {
      debugPrint('REWARDS: request from 0$number failed: $e');
    }
    return true;
  }

  Future<bool> _isKnownCustomer(int number) async {
    final db = await _db();
    for (final query in [
      'SELECT 1 FROM rewardPoints WHERE number = ? LIMIT 1',
      'SELECT 1 FROM rewardCodes WHERE number = ? LIMIT 1',
      'SELECT 1 FROM transactions WHERE number = ? LIMIT 1',
    ]) {
      if ((await db.rawQuery(query, [number])).isNotEmpty) return true;
    }
    return false;
  }

  Future<void> _replyBalance(int number, RewardsSettings s) async {
    // Strangers texting POINTS get nothing: no SMS spent on them.
    if (!await _isKnownCustomer(number)) return;
    final balance = await balanceOf(number);
    final code = await codeFor(number);
    final need = s.redeemThreshold - balance;
    await _sendTo(
      number,
      need <= 0
          ? 'You have $balance points. Text REDEEM to get your free bundle. '
              'Your code: $code'
          : 'You have $balance points. $need more for a free bundle. '
              'Share your code $code: you earn ${s.pointsPerReferral} points '
              'for each new friend who buys.',
    );
  }

  /// [referee] texted [code]: a referral, credited when they first buy.
  Future<void> applyCode(
    int referee,
    String code, {
    RewardsSettings? s,
    RewardsReply? reply,
  }) async {
    final answer = reply ?? _sendTo;
    s ??= await settings();
    final db = await _db();
    final referrer = await numberOfCode(code);
    if (referrer == null) {
      await answer(referee,
          'Code $code was not found. Check it with your friend and try again.');
      return;
    }
    if (referrer == referee) {
      await answer(
          referee,
          'That is your own code. Share it with friends: you earn '
          '${s.pointsPerReferral} points when they buy.');
      return;
    }
    final existing = await db.query('referrals',
        where: 'referee = ?', whereArgs: [referee], limit: 1);
    if (existing.isNotEmpty) {
      final same = existing.first['referrer'] == referrer;
      await answer(
          referee,
          same && existing.first['status'] == pending
              ? 'Code $code is already saved. Your friend earns points after '
                  'your first purchase.'
              : 'You have already used a friend\'s code. Only the first one '
                  'counts.');
      return;
    }

    // Only new customers: none bought before the late-code window.
    final earlier = await db.rawQuery(
      'SELECT 1 FROM transactions WHERE number = ? AND timeStamp < ? AND '
      '${_saleWhere(_soldStatuses)} LIMIT 1',
      [referee, _now - lateCodeWindow.inMilliseconds, ..._soldStatuses],
    );
    if (earlier.isNotEmpty) {
      await db.insert('referrals', {
        'referrer': referrer,
        'referee': referee,
        'code': code,
        'status': rejected,
        'note': 'Already a customer',
        'createdAt': _now,
        'settledAt': _now,
      });
      await answer(
          referee,
          'Thank you! Friend codes are for new customers only, but you earn '
          '${s.pointsPerPurchase} point(s) on every purchase. Text POINTS for '
          'your balance.');
      return;
    }

    final today = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM referrals WHERE referrer = ? AND '
      'createdAt >= ? AND status != ?',
      [referrer, _midnight, rejected],
    );
    final countToday = int.tryParse(today.first['n']?.toString() ?? '') ?? 0;
    if (countToday >= s.dailyReferralCap) {
      // Not saved: the customer may use it tomorrow.
      await answer(
          referee,
          'Code $code has been used enough times today. Please send it again '
          'tomorrow.');
      return;
    }

    await db.insert(
      'referrals',
      {
        'referrer': referrer,
        'referee': referee,
        'code': code,
        'status': pending,
        'createdAt': _now,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await answer(
        referee,
        'Code $code saved. Your friend earns ${s.pointsPerReferral} points '
        'after your first purchase'
        '${s.minReferralAmount > 0 ? ' of KSh ${s.minReferralAmount} or more' : ''}'
        '. You earn points on your purchases too.');
  }

  int get _midnight {
    final now = _clock();
    return DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
  }

  // -------------------------------------------------------------- settling

  /// Sales that earn loyalty points: Safaricom paid commission on them.
  static const _loyaltyStatuses = [
    TransactionStatuses.done,
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.successfulPending,
    TransactionStatuses.forwardedConfirmed,
    TransactionStatuses.pataMore,
  ];

  /// Sales that make a customer a customer (a first purchase), Pata Twice
  /// included.
  static const _soldStatuses = [
    ..._loyaltyStatuses,
    TransactionStatuses.advancedUssd,
    TransactionStatuses.pataTwice,
  ];

  /// Rows that are customers' own purchases on this phone: not dialed for a
  /// paired phone (it counts them), not free bundles, the owner's scheduled
  /// tasks or dial-pad codes.
  ///
  /// A job this phone forwarded carries this phone as its sender too, and
  /// the paired phone as its recipient: it is this phone's sale. A job a
  /// paired phone sent here has a sender and no recipient.
  static String _saleWhere(List<String> statuses) =>
      "status IN (${List.filled(statuses.length, '?').join(', ')}) "
      "AND (COALESCE(forwardingSenderDeviceName, '') = '' "
      "OR COALESCE(forwardingRecipientDeviceName, '') != '') "
      "AND COALESCE(source, '') NOT IN ('reward', 'scheduled', 'manual')";

  /// Credits what is due (purchase points, referrals), drops expired points
  /// and referrals, and dials free bundles that are due. Run on every
  /// background tick; does nothing while rewards are off.
  Future<void> tick() async {
    final s = await settings();
    if (!s.enabled) return;
    await settlePurchases(s);
    await settleReferrals(s);
    await expirePoints(s);
    await processDueRedemptions(s);
  }

  Future<int> settlePurchases([RewardsSettings? s]) async {
    s ??= await settings();
    if (s.pointsPerPurchase <= 0) return 0;
    final db = await _db();
    final rows = await db.rawQuery(
      'SELECT id, number FROM transactions t '
      'WHERE timeStamp >= ? AND timeStamp <= ? AND number > 0 AND '
      '${_saleWhere(_loyaltyStatuses)} AND NOT EXISTS ('
      "SELECT 1 FROM rewardPoints p WHERE p.ref = 'buy:' || t.id) "
      'ORDER BY id LIMIT 500',
      [s.startedAtMs, _now - settleDelay.inMilliseconds, ..._loyaltyStatuses],
    );
    var count = 0;
    for (final row in rows) {
      final number = int.tryParse(row['number']?.toString() ?? '');
      if (number == null) continue;
      if (await addPoints(number, s.pointsPerPurchase,
          kind: 'purchase', ref: 'buy:${row['id']}', db: db)) {
        count++;
      }
    }
    return count;
  }

  Future<int> settleReferrals([RewardsSettings? s]) async {
    s ??= await settings();
    final db = await _db();
    final open = await db.query('referrals',
        where: 'status = ?', whereArgs: [pending], orderBy: 'id');
    var count = 0;
    for (final referral in open) {
      final id = referral['id'] as int;
      final referee = referral['referee'] as int;
      final referrer = referral['referrer'] as int;
      final createdAt = referral['createdAt'] as int;
      final since = createdAt - lateCodeWindow.inMilliseconds;

      final before = await db.rawQuery(
        'SELECT 1 FROM transactions WHERE number = ? AND timeStamp < ? AND '
        '${_saleWhere(_soldStatuses)} LIMIT 1',
        [referee, since, ..._soldStatuses],
      );
      if (before.isNotEmpty) {
        await _closeReferral(db, id, rejected, 'Already a customer');
        continue;
      }
      final firstSale = await db.rawQuery(
        'SELECT id FROM transactions WHERE number = ? AND timeStamp >= ? AND '
        'timeStamp <= ? AND amount >= ? AND ${_saleWhere(_soldStatuses)} '
        'ORDER BY timeStamp LIMIT 1',
        [
          referee,
          since,
          _now - settleDelay.inMilliseconds,
          s.minReferralAmount,
          ..._soldStatuses,
        ],
      );
      if (firstSale.isEmpty) {
        if (_now - createdAt > referralValidFor.inMilliseconds) {
          await _closeReferral(db, id, expired, 'No purchase in 30 days');
        }
        continue;
      }
      final saleId = firstSale.first['id'] as int;
      final added = await addPoints(referrer, s.pointsPerReferral,
          kind: 'referral',
          ref: 'referral:$id',
          note: 'Friend 0$referee',
          db: db);
      await db.update(
        'referrals',
        {'status': credited, 'settledAt': _now, 'transactionRowId': saleId},
        where: 'id = ?',
        whereArgs: [id],
      );
      if (!added) continue;
      count++;
      final balance = await balanceOf(referrer, db: db);
      final need = s.redeemThreshold - balance;
      await _sendTo(
        referrer,
        'Your friend ${await _friendLabel(referee)} bought a bundle: '
        '+${s.pointsPerReferral} points. You have $balance points. '
        '${need <= 0 ? 'Text REDEEM for your free bundle.' : '$need more for a free bundle.'}',
      );
    }
    return count;
  }

  Future<void> _closeReferral(
          Database db, int id, String status, String note) =>
      db.update(
          'referrals', {'status': status, 'note': note, 'settledAt': _now},
          where: 'id = ?', whereArgs: [id]);

  /// A friend as their referrer sees them: the saved name and the masked
  /// number (0712***678), or the masked number alone.
  Future<String> _friendLabel(int number) async {
    final name = await _safeNameOf(number);
    return name == null ? _masked(number) : '$name (${_masked(number)})';
  }

  static String _masked(int number) {
    final digits = '0$number';
    return digits.length < 7
        ? digits
        : '${digits.substring(0, 4)}***${digits.substring(digits.length - 3)}';
  }

  /// A customer who earned nothing for [RewardsSettings.expiryDays] loses
  /// their points.
  Future<int> expirePoints([RewardsSettings? s]) async {
    s ??= await settings();
    if (s.expiryDays <= 0) return 0;
    final db = await _db();
    final cutoff = _now - Duration(days: s.expiryDays).inMilliseconds;
    final rows = await db.rawQuery(
      'SELECT number, SUM(points) AS balance, '
      'MAX(CASE WHEN points > 0 THEN createdAt END) AS lastEarned '
      "FROM rewardPoints WHERE kind != '$deletedKind' GROUP BY number "
      'HAVING balance > 0 AND lastEarned < ?',
      [cutoff],
    );
    var count = 0;
    for (final row in rows) {
      final number = row['number'] as int;
      final balance = int.tryParse(row['balance']?.toString() ?? '') ?? 0;
      // Not while a free bundle holds some of them.
      final open = await db.query('rewardRedemptions',
          where: 'number = ? AND status IN (?, ?)',
          whereArgs: [number, waiting, dialing],
          limit: 1);
      if (open.isNotEmpty) continue;
      final key = 'expire:$number:${row['lastEarned']}';
      if (await addPoints(number, -balance,
          kind: 'expire',
          ref: key,
          // The same on a paired phone that expires them too: shared, the
          // two count once.
          uid: key,
          note: 'No points earned in ${s.expiryDays} days',
          db: db)) {
        count++;
      }
    }
    return count;
  }

  // ------------------------------------------------------------- redeeming

  /// [number] texted REDEEM: their points pay for a free bundle, sent now,
  /// or after midnight when they already bought that bundle today (Safaricom
  /// would pay no commission on it).
  Future<void> redeem(
    int number, {
    RewardsSettings? s,
    RewardsReply? reply,
  }) async {
    final answer = reply ?? _sendTo;
    s ??= await settings();
    final db = await _db();
    final offerId = s.rewardOfferId;
    final offer = offerId == null
        ? null
        : (await db.query('ussdCodes',
                where: 'id = ?', whereArgs: [offerId], limit: 1))
            .firstOrNull;
    if (offer == null || offer['enabled'] == 0) {
      if (await _isKnownCustomer(number)) {
        await answer(
            number,
            'Free bundles are not available right now. Your points are safe; '
            'please try again later.');
      }
      return;
    }

    final threshold = s.redeemThreshold;
    final reserved = await db.transaction<int?>((txn) async {
      final open = await txn.query('rewardRedemptions',
          where: 'number = ? AND status IN (?, ?)',
          whereArgs: [number, waiting, dialing],
          limit: 1);
      if (open.isNotEmpty) return -1;
      final balance = await balanceOf(number, db: txn);
      if (balance < threshold) return null;
      final id = await txn.insert('rewardRedemptions', {
        'number': number,
        'points': threshold,
        'offerId': offerId,
        'status': waiting,
        'dueAt': _now,
        'createdAt': _now,
      });
      await addPoints(number, -threshold,
          kind: 'redeem', ref: 'redeem:$id', note: 'Free bundle', db: txn);
      return id;
    });

    if (reserved == -1) {
      await answer(number, 'Your free bundle is already on its way.');
      return;
    }
    if (reserved == null) {
      if (!await _isKnownCustomer(number)) return;
      final balance = await balanceOf(number);
      await answer(
          number,
          'You have $balance points. You need $threshold for a free bundle '
          '(${threshold - balance} more).');
      return;
    }

    if (await _boughtToday(number, offerId!)) {
      await db.update('rewardRedemptions',
          {'dueAt': _nextMidnight + const Duration(minutes: 5).inMilliseconds},
          where: 'id = ?', whereArgs: [reserved]);
      await answer(
          number,
          'You already got this bundle today, so your free one comes after '
          'midnight.');
      return;
    }
    await _processRedemption(reserved, s, reply: reply);
  }

  int get _nextMidnight {
    final now = _clock();
    return DateTime(now.year, now.month, now.day + 1).millisecondsSinceEpoch;
  }

  Future<int> processDueRedemptions([RewardsSettings? s]) async {
    s ??= await settings();
    final db = await _db();
    final due = await db.query('rewardRedemptions',
        columns: ['id'],
        where: 'status = ? AND COALESCE(dueAt, 0) <= ?',
        whereArgs: [waiting, _now],
        orderBy: 'id');
    var done = 0;
    for (final row in due) {
      if (await _processRedemption(row['id'] as int, s)) done++;
    }
    return done;
  }

  static const _givenStatuses = [
    TransactionStatuses.done,
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.successfulPending,
    TransactionStatuses.advancedUssd,
    TransactionStatuses.pataTwice,
    ..._forwardedStatuses,
  ];

  /// A free bundle handed to a paired phone by the forwarding rules: given
  /// here; the job's own retries deliver it, it is never dialed again.
  static const _forwardedStatuses = [
    TransactionStatuses.forwardedPending,
    TransactionStatuses.forwardedOnline,
    TransactionStatuses.forwarded,
    TransactionStatuses.forwardedConfirmed,
  ];

  /// Dials free bundle [id] once. Returns whether it was given.
  Future<bool> _processRedemption(
    int id,
    RewardsSettings s, {
    RewardsReply? reply,
  }) async {
    final answer = reply ?? _sendTo;
    if (!await _canDial()) return false;
    final db = await _db();
    // Claimed first: the screen and the background service never dial the
    // same free bundle twice.
    final claimed = await db.rawUpdate(
      'UPDATE rewardRedemptions SET status = ?, attempts = attempts + 1 '
      'WHERE id = ? AND status = ?',
      [dialing, id, waiting],
    );
    if (claimed != 1) return false;
    final row = (await db.query('rewardRedemptions',
            where: 'id = ?', whereArgs: [id], limit: 1))
        .first;
    final number = row['number'] as int;
    final offerId = row['offerId'] as int;
    final attempts = row['attempts'] as int;

    RewardDial result;
    try {
      result = await _dial(number, offerId);
    } catch (e) {
      debugPrint('REWARDS: free bundle $id for 0$number failed to dial: $e');
      result = (transactionId: null, status: null);
    }

    if (_givenStatuses.contains(result.status)) {
      await db.update(
        'rewardRedemptions',
        {
          'status': given,
          'transactionRowId': result.transactionId,
          'settledAt': _now,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      final balance = await balanceOf(number);
      await answer(
          number,
          _forwardedStatuses.contains(result.status)
              ? 'Your free bundle is on its way! Thank you for buying with '
                  'us. You have $balance points left.'
              : 'Enjoy your free bundle! Thank you for buying with us. You '
                  'have $balance points left.');
      return true;
    }

    if (attempts < maxDialAttempts) {
      await db.update(
        'rewardRedemptions',
        {
          'status': waiting,
          'transactionRowId': result.transactionId,
          'dueAt': _now + _retryAfter.inMilliseconds,
          'note': 'Attempt $attempts: ${result.status ?? 'not dialed'}',
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      return false;
    }
    await _refund(db, row, failed, 'Not sent after $attempts attempts');
    await answer(
        number,
        'Sorry, we could not send your free bundle. Your points are back; '
        'text REDEEM to try again later.');
    return false;
  }

  Future<void> _refund(
    Database db,
    Map<String, Object?> redemption,
    String status,
    String note,
  ) async {
    final id = redemption['id'] as int;
    await db.update(
      'rewardRedemptions',
      {'status': status, 'note': note, 'settledAt': _now},
      where: 'id = ?',
      whereArgs: [id],
    );
    await addPoints(
      redemption['number'] as int,
      redemption['points'] as int,
      kind: 'refund',
      ref: 'refund:$id',
      note: note,
      db: db,
    );
  }

  /// The owner settles a free bundle by hand (Rewards screen): [sent] marks
  /// it given; otherwise it is cancelled and the points returned.
  Future<void> settleRedemptionByHand(int id, {required bool sent}) async {
    final db = await _db();
    final row = (await db.query('rewardRedemptions',
            where: 'id = ?', whereArgs: [id], limit: 1))
        .firstOrNull;
    if (row == null) return;
    final status = row['status'];
    if (status != waiting && status != dialing) return;
    if (sent) {
      await db.update('rewardRedemptions',
          {'status': given, 'note': 'Marked sent', 'settledAt': _now},
          where: 'id = ?', whereArgs: [id]);
    } else {
      await _refund(db, row, cancelled, 'Cancelled');
    }
  }

  // ---------------------------------------------------------------- replies

  // A customer is told their code once, ever: in the first reply that has
  // room for it. Later it is only sent when they ask (POINTS) and shown on
  // the shop page, so a busy line never texts the same code again and again.

  /// Claims telling [number] their code: the claim's time the first time
  /// ever, null after. A reply that then fails gives it back with
  /// [unclaimCodeShare], so the code goes in the next one.
  Future<int?> claimCodeShare(int number) async {
    if (number <= 0) return null;
    await codeFor(number);
    final at = _now;
    final claimed = await (await _db()).rawUpdate(
      'UPDATE rewardCodes SET sharedAt = ? WHERE number = ? AND '
      'sharedAt IS NULL',
      [at, number],
    );
    return claimed == 1 ? at : null;
  }

  /// Undoes [claimCodeShare] made at [at]: the code was not sent after all.
  Future<void> unclaimCodeShare(int number, int at) async {
    await (await _db()).rawUpdate(
      'UPDATE rewardCodes SET sharedAt = NULL WHERE number = ? AND sharedAt = ?',
      [number, at],
    );
  }

  /// Whether [number] has been told their code.
  Future<bool> codeWasShared(int number) async {
    final rows = await (await _db()).query('rewardCodes',
        columns: ['sharedAt'],
        where: 'number = ? AND sharedAt IS NOT NULL',
        whereArgs: [number],
        limit: 1);
    return rows.isNotEmpty;
  }

  /// The line added to a customer's successful-purchase reply: their code,
  /// once ever, with the claim's time (for [unclaimCodeShare]). Null when
  /// rewards are off or the customer was already told.
  Future<({String line, int claimedAt})?> shareLineFor(int number) async {
    final s = await settings();
    if (!s.enabled || !s.shareInReplies || number <= 0) return null;
    final at = await claimCodeShare(number);
    if (at == null) return null;
    final code = await codeFor(number);
    return (
      line: 'Share code $code: get ${s.pointsPerReferral} pts for every new '
          'friend who buys. Text POINTS for your balance.',
      claimedAt: at,
    );
  }

  /// A placeholder like fnam? or amnt? does not end a sentence.
  static final _refcSentence = RegExp(
      r'[ \t]*(?:[^.!?\n]|(?<=[a-z]{4})\?)*refc\?(?:[^.!?\n]|(?<=[a-z]{4})\?)*[.!?]*');

  /// [template] without the sentences that hold refc?.
  static String withoutCodeSentences(String template) => [
        for (final line in template.split('\n'))
          if (!line.contains('refc?'))
            line
          else if (line.replaceAll(_refcSentence, '').trim().isNotEmpty)
            line.replaceAll(_refcSentence, '').trimRight(),
      ].join('\n').trim();

  /// [template] with the rewards placeholders filled: refc? (the customer's
  /// code) and pnts? (their points). The code is filled the first time
  /// only ([claimedAt] is then set); after that, sentences with refc? are
  /// left out.
  Future<({String text, int? claimedAt})> fillPlaceholders(
      String template, int number) async {
    if (!template.contains('refc?') && !template.contains('pnts?')) {
      return (text: template, claimedAt: null);
    }
    if (number <= 0) {
      return (
        text: withoutCodeSentences(template).replaceAll('pnts?', ''),
        claimedAt: null,
      );
    }
    var text = template;
    int? claimedAt;
    if (text.contains('refc?')) {
      claimedAt = await claimCodeShare(number);
      text = claimedAt == null
          ? withoutCodeSentences(text)
          : text.replaceAll('refc?', await codeFor(number));
    }
    return (
      text: text.replaceAll('pnts?', (await balanceOf(number)).toString()),
      claimedAt: claimedAt,
    );
  }

  // ----------------------------------------------------------------- screen

  Future<List<RewardsCustomer>> customers() async {
    final db = await _db();
    final rows = await db.rawQuery('''
      SELECT n.number AS number,
        COALESCE((SELECT SUM(points) FROM rewardPoints p
                  WHERE p.number = n.number), 0) AS points,
        (SELECT code FROM rewardCodes c WHERE c.number = n.number) AS code,
        (SELECT COUNT(*) FROM referrals r
          WHERE r.referrer = n.number AND r.status = '$credited') AS referrals,
        (SELECT MAX(createdAt) FROM rewardPoints p
          WHERE p.number = n.number AND p.points > 0) AS lastEarned
      FROM (
        SELECT number FROM rewardPoints WHERE kind != '$deletedKind'
        UNION SELECT number FROM rewardCodes
        UNION SELECT referrer FROM referrals
      ) n
      ORDER BY points DESC, lastEarned DESC
    ''');
    final names = <int, String>{};
    try {
      for (final c in await db.query('clients',
          columns: ['phoneNumber', 'firstName', 'lastName'])) {
        final local = normalizeKenyanMobileNumber(c['phoneNumber']?.toString());
        if (local == null) continue;
        names[int.parse(local)] =
            '${c['firstName'] ?? ''} ${c['lastName'] ?? ''}'.trim();
      }
    } catch (_) {}
    return [
      for (final row in rows)
        RewardsCustomer(
          number: row['number'] as int,
          points: int.tryParse(row['points']?.toString() ?? '') ?? 0,
          code: row['code']?.toString(),
          name: names[row['number']],
          referrals: int.tryParse(row['referrals']?.toString() ?? '') ?? 0,
          lastEarnedAt: row['lastEarned'] == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(row['lastEarned'] as int),
        ),
    ];
  }

  Future<List<Map<String, Object?>>> referrals() async =>
      (await _db()).query('referrals', orderBy: 'createdAt DESC');

  Future<List<Map<String, Object?>>> activity({int? number}) async =>
      (await _db()).query('rewardPoints',
          where: number == null ? 'kind != ?' : 'kind != ? AND number = ?',
          whereArgs: number == null ? [deletedKind] : [deletedKind, number],
          orderBy: 'createdAt DESC, id DESC',
          limit: 500);

  Future<List<Map<String, Object?>>> redemptions() async =>
      (await _db()).query('rewardRedemptions', orderBy: 'createdAt DESC');

  Future<void> deleteReferrals(Iterable<int> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return;
    await (await _db()).delete('referrals',
        where: 'id IN (${List.filled(list.length, '?').join(', ')})',
        whereArgs: list);
  }

  /// Removes customers' codes, points and referrals (Rewards screen), here
  /// and, through a [deletedKind] row, on paired phones.
  Future<void> deleteCustomers(Iterable<int> numbers) async {
    final list = numbers.toList();
    if (list.isEmpty) return;
    final db = await _db();
    await db.transaction((txn) async {
      for (final number in list) {
        await deleteCustomerUpTo(txn, number, _now);
        await txn.insert('rewardPoints', {
          'number': number,
          'points': 0,
          'kind': deletedKind,
          'createdAt': _now,
        });
      }
    });
  }

  /// Deletes what [number] had on this phone at [atMs] (or earlier).
  static Future<void> deleteCustomerUpTo(
      DatabaseExecutor db, int number, int atMs) async {
    await db.delete('rewardPoints',
        where: 'number = ? AND createdAt <= ?', whereArgs: [number, atMs]);
    await db.delete('rewardCodes',
        where: 'number = ? AND createdAt <= ?', whereArgs: [number, atMs]);
    await db.delete('referrals',
        where: 'referrer = ? AND createdAt <= ?', whereArgs: [number, atMs]);
  }

  /// Totals for the Rewards screen header.
  Future<({int outstanding, int bundlesGiven, int referralsCredited})>
      summary() async {
    final db = await _db();
    int count(List<Map<String, Object?>> rows) =>
        int.tryParse(rows.first['n']?.toString() ?? '') ?? 0;
    return (
      outstanding: count(await db
          .rawQuery('SELECT COALESCE(SUM(points), 0) AS n FROM rewardPoints')),
      bundlesGiven: count(await db.rawQuery(
          'SELECT COUNT(*) AS n FROM rewardRedemptions WHERE status = ?',
          [given])),
      referralsCredited: count(await db.rawQuery(
          'SELECT COUNT(*) AS n FROM referrals WHERE status = ?', [credited])),
    );
  }
}
