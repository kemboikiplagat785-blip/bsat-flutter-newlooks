import 'dart:convert';
import 'dart:math';

import 'package:bsat/services/lan/lan_data_transfer.dart';
import 'package:bsat/services/lan/lan_forwarding_service.dart';
import 'package:bsat/services/lan/lan_local_identity.dart';
import 'package:bsat/services/lan/lan_messages.dart';
import 'package:bsat/services/lan/lan_peer_store.dart';
import 'package:bsat/services/rewards_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

/// The result of syncing rewards with one paired phone.
class RewardsSyncResult {
  const RewardsSyncResult(this.deviceName, {this.added = 0, this.error});

  final String deviceName;

  /// Points rows and codes this phone did not have yet.
  final int added;
  final String? error;

  bool get ok => error == null;
}

/// Keeps customer rewards the same on phones paired over LAN.
///
/// Points are a ledger: rows are only ever added (a purchase, a referral, a
/// free bundle, an expiry...), and a balance is their sum. So each phone
/// downloads from each paired phone the rows it has not seen yet, and adds
/// them. Every row has an id that is the same on all phones (its uid), so a
/// row is added once only, even when it comes back through a third phone.
///
/// Codes are shared too, so a friend's code works whichever phone the new
/// customer texts. A code is added only when the customer has none here and
/// no other customer here has it.
///
/// Deleting a customer adds a [RewardsService.deletedKind] row: paired phones
/// delete what they had of them up to then.
///
/// A sale earns points on one phone only (see [RewardsService]), so sharing
/// never counts a sale twice.
class RewardsSync {
  RewardsSync({
    SQLiteService? sqlite,
    Future<String> Function()? ownDeviceName,
    Future<String> Function()? installId,
  })  : _sqlite = sqlite ?? SQLiteService(),
        _ownDeviceName = ownDeviceName ?? _defaultOwnDeviceName,
        _installId = installId;

  final SQLiteService _sqlite;
  final Future<String> Function() _ownDeviceName;
  final Future<String> Function()? _installId;

  static Future<String> _defaultOwnDeviceName() async =>
      (await forwardingDeviceName() ?? '').trim();

  /// Rows sent in one download; the phone asks again while there are more.
  static const pageSize = 2000;
  static const _maxPages = 50;

  /// How often the main isolate syncs on its own.
  static const interval = Duration(minutes: 3);

  static const _idKey = 'rewards_sync_id';
  static const _cursorPrefix = 'rewards_sync_cursor_';
  static const _lastSyncKey = 'rewards_last_sync_at';

  Future<Database> _db() async {
    final db = await _sqlite.database;
    await RewardsService.ensureTables(db);
    return db;
  }

  /// This phone's id in uids: random, made once.
  Future<String> installId() async {
    if (_installId != null) return _installId();
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final existing = prefs.getString(_idKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final random = Random.secure();
    final id =
        List.generate(12, (_) => random.nextInt(36).toRadixString(36)).join();
    await prefs.setString(_idKey, id);
    return id;
  }

  /// When this phone last synced with a paired phone, or null.
  static Future<DateTime?> lastSyncAt() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final ms = prefs.getInt(_lastSyncKey);
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  static ({int points, int codes}) _parseCursor(String? since) {
    final parts = (since ?? '').split(',');
    return (
      points: int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 0,
      codes: int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0,
    );
  }

  // ------------------------------------------------------------------ serving

  /// What a paired phone asks for: the rows after [since] (from the last
  /// download's cursor; null: everything), as JSON.
  Future<String> exportSince(String? since) async {
    final db = await _db();
    final cursor = _parseCursor(since);
    final myId = await installId();
    final myName = await _ownDeviceName();

    final rows = await db.query('rewardPoints',
        where: 'id > ?',
        whereArgs: [cursor.points],
        orderBy: 'id',
        limit: pageSize + 1);
    final more = rows.length > pageSize;
    final page = more ? rows.sublist(0, pageSize) : rows;

    // Codes are few: all those added since the last download, at once.
    final codes = await db.query('rewardCodes',
        columns: ['number', 'code', 'createdAt'],
        where: 'createdAt > ?',
        whereArgs: [cursor.codes],
        orderBy: 'createdAt');

    final lastPoint = page.isEmpty ? cursor.points : page.last['id'] as int;
    final lastCode =
        codes.isEmpty ? cursor.codes : codes.last['createdAt'] as int;
    return jsonEncode({
      'id': myId,
      'points': [
        for (final r in page)
          {
            'u': r['uid'] ?? '$myId:${r['id']}',
            'n': r['number'],
            'p': r['points'],
            'k': r['kind'],
            't': r['note'],
            'c': r['createdAt'],
            'd': r['fromDevice'] ?? myName,
          },
      ],
      'codes': [
        for (final c in codes) [c['number'], c['code']],
      ],
      'cursor': '$lastPoint,$lastCode',
      'more': more,
    });
  }

  // ---------------------------------------------------------------- importing

  /// Adds what [json] (from [exportSince] on [deviceName]) has that this
  /// phone has not. Returns how many rows and codes were added, and where the
  /// next download starts.
  Future<({int added, String cursor, bool more})> importFrom(
    String json,
    String deviceName,
  ) async {
    final decoded = jsonDecode(json);
    if (decoded is! Map) throw const FormatException('not an object');
    final points = decoded['points'];
    final codes = decoded['codes'];
    if (points is! List || codes is! List) {
      throw const FormatException('no points or codes');
    }
    final myId = await installId();
    final db = await _db();
    final now = DateTime.now().millisecondsSinceEpoch;
    var added = 0;

    await db.transaction((txn) async {
      for (final item in points.whereType<Map>()) {
        final uid = item['u']?.toString() ?? '';
        final number = int.tryParse(item['n']?.toString() ?? '');
        final value = int.tryParse(item['p']?.toString() ?? '');
        final kind = item['k']?.toString() ?? '';
        final createdAt = int.tryParse(item['c']?.toString() ?? '');
        if (uid.isEmpty ||
            number == null ||
            value == null ||
            kind.isEmpty ||
            createdAt == null) {
          continue;
        }
        // This phone's own rows, coming back through the other phone.
        if (uid.startsWith('$myId:')) continue;
        if (await _isDeletedAfter(txn, number, createdAt)) continue;
        if (kind == RewardsService.deletedKind) {
          await RewardsService.deleteCustomerUpTo(txn, number, createdAt);
        }
        final id = await txn.insert(
          'rewardPoints',
          {
            'number': number,
            'points': value,
            'kind': kind,
            'ref': 'peer:$uid',
            'note': item['t']?.toString(),
            'createdAt': createdAt,
            'uid': uid,
            'fromDevice': item['d']?.toString() ?? deviceName,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        if (id > 0) added++;
      }

      for (final item in codes.whereType<List>()) {
        if (item.length < 2) continue;
        final number = int.tryParse(item[0]?.toString() ?? '');
        final code = item[1]?.toString().toUpperCase() ?? '';
        if (number == null || RewardsService.codeIn(code) != code) continue;
        // Kept when the customer has a code here, or another customer has
        // this one: the number and the code are each unique. The phone that
        // made it tells the customer, so this one never texts it again.
        final id = await txn.insert(
          'rewardCodes',
          {'number': number, 'code': code, 'createdAt': now, 'sharedAt': now},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        if (id > 0) added++;
      }
    });

    return (
      added: added,
      cursor: decoded['cursor']?.toString() ?? '',
      more: decoded['more'] == true,
    );
  }

  /// Whether [number] was deleted at [atMs] or later: older rows that arrive
  /// afterwards stay deleted.
  static Future<bool> _isDeletedAfter(
      DatabaseExecutor db, int number, int atMs) async {
    final rows = await db.rawQuery(
      'SELECT 1 FROM rewardPoints WHERE number = ? AND kind = ? AND '
      'createdAt >= ? LIMIT 1',
      [number, RewardsService.deletedKind, atMs],
    );
    return rows.isNotEmpty;
  }

  // ------------------------------------------------------------------ syncing

  /// Downloads from [deviceName] what this phone has not seen yet.
  Future<int> syncWith({
    required LanForwardingClient client,
    required String ownDeviceName,
    required String deviceName,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final cursorKey = '$_cursorPrefix$deviceName';
    var added = 0;
    for (var page = 0; page < _maxPages; page++) {
      await prefs.reload();
      final since = prefs.getString(cursorKey) ?? '0,0';
      final result = await client.exchange(
        recipientDeviceName: deviceName,
        data: {
          'type': lanDataRequestType,
          'dataset': LanDataSets.rewards,
          'since': since,
          'forwardingJobId': 'rewards_${newLanRequestId()}',
          'senderDeviceName': ownDeviceName,
          'recipientDeviceName': deviceName,
        },
        isFinalReply: (reply) =>
            reply.kind == LanMessageKind.dataChunk &&
            int.parse(reply.data['part']!) ==
                int.parse(reply.data['totalParts']!) - 1,
        onReply: (_, __) async {},
      );
      if (result.outcome != LanExchangeOutcome.completed) {
        throw StateError(_failure(result, deviceName));
      }
      final json = joinLanDataChunks(result.replies, LanDataSets.rewards);
      if (json == null) {
        throw StateError('The rewards from $deviceName arrived incomplete.');
      }
      final imported = await importFrom(json, deviceName);
      added += imported.added;
      if (imported.cursor.isNotEmpty) {
        await prefs.setString(cursorKey, imported.cursor);
      }
      if (!imported.more) break;
    }
    await prefs.setInt(_lastSyncKey, DateTime.now().millisecondsSinceEpoch);
    return added;
  }

  static Future<List<RewardsSyncResult>>? _running;

  /// Syncs with every phone paired over LAN. Main isolate only (it owns the
  /// LAN service); elsewhere, or with rewards off, it does nothing. Calls
  /// made while one runs share its result.
  static Future<List<RewardsSyncResult>> syncAll({RewardsSync? sync}) {
    return _running ??= () async {
      try {
        return await (sync ?? RewardsSync())._syncAll();
      } finally {
        _running = null;
      }
    }();
  }

  Future<List<RewardsSyncResult>> _syncAll() async {
    final client = LanForwardingService.instance;
    if (client == null) return const [];
    if (!(await RewardsService().settings()).enabled) return const [];
    final own = await _ownDeviceName();
    if (own.isEmpty) return const [];
    final peers = (await LanPeerStore().all()).where((p) => p.isTrusted);
    final results = <RewardsSyncResult>[];
    for (final peer in peers) {
      try {
        final added = await syncWith(
            client: client, ownDeviceName: own, deviceName: peer.deviceName);
        results.add(RewardsSyncResult(peer.deviceName, added: added));
      } catch (e) {
        debugPrint('REWARDS SYNC: ${peer.deviceName}: $e');
        results.add(RewardsSyncResult(peer.deviceName,
            error: e is StateError ? e.message : '$e'));
      }
    }
    return results;
  }

  static String _failure(LanExchangeResult result, String deviceName) =>
      switch (result.outcome) {
        LanExchangeOutcome.refused ||
        LanExchangeOutcome.noReply =>
          'Update BSAT on $deviceName to share rewards.',
        LanExchangeOutcome.unreachable =>
          '$deviceName is not reachable on this network right now.',
        LanExchangeOutcome.revoked =>
          'The LAN pairing with $deviceName was revoked.',
        LanExchangeOutcome.authenticationFailed =>
          'Could not verify $deviceName. Pair the phones again.',
        _ => 'Could not sync with $deviceName.',
      };
}
