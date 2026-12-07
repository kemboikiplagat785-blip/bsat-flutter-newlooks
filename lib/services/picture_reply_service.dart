import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../screens/messaging/whatsapp.dart'
    show WhatsappSendResult, whatsappService;
import '../utils/constants.dart';
import 'sqlite_service.dart';

/// Replies → Picture for customers: what to send and to whom.
class PictureReplySettings {
  static const prefsKey = 'picture_reply_settings';

  /// WhatsApp publishes no fixed number, but sending the same thing to many
  /// people who have not saved your number or replied is what gets accounts
  /// restricted, so the default stays low.
  static const defaultPerDay = 20;
  static const maxPerDay = 200;

  bool enabled;

  /// The picture as saved by BSAT (a resized JPEG), or '' for none.
  String imagePath;

  /// Changes with each new picture: every number may get each picture once.
  String pictureId;
  String caption;

  /// Statuses ([TransactionStatuses]) whose customers get the picture.
  Set<String> statuses;

  /// At most this many customers a day.
  int perDay;

  /// At most this many customers for this picture in all; 0 for no limit.
  int total;

  PictureReplySettings({
    this.enabled = false,
    this.imagePath = '',
    this.pictureId = '',
    this.caption = '',
    Set<String>? statuses,
    this.perDay = defaultPerDay,
    this.total = 0,
  }) : statuses = statuses ?? {TransactionStatuses.doneConfirmed};

  bool get hasPicture => imagePath.isNotEmpty && pictureId.isNotEmpty;

  /// The trigger conditions, in My Replies' order.
  static const conditions = {
    TransactionStatuses.doneConfirmed: 'On successful purchase (confirmed)',
    TransactionStatuses.successfulPending: 'On successful (pending)',
    TransactionStatuses.done: 'On pending purchase',
    TransactionStatuses.secondAttempt: 'On second purchase attempt',
    TransactionStatuses.unavailableOffer: 'On unavailable offer',
    TransactionStatuses.forwardedConfirmed: 'Forwarded (successful)',
    TransactionStatuses.pataMore: 'Pata More',
    TransactionStatuses.pataTwice: 'Pata Twice',
  };

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'imagePath': imagePath,
        'pictureId': pictureId,
        'caption': caption,
        'statuses': statuses.toList(),
        'perDay': perDay,
        'total': total,
      };

  String encode() => jsonEncode(toJson());

  factory PictureReplySettings.decode(String? raw) {
    final d = PictureReplySettings();
    if (raw == null || raw.isEmpty) return d;
    try {
      final j = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      int n(String k, int fallback, int min, int max) {
        final v = j[k];
        final i = v is num ? v.toInt() : null;
        return i == null || i < min ? fallback : (i > max ? max : i);
      }

      return PictureReplySettings(
        enabled: j['enabled'] == true,
        imagePath: j['imagePath'] is String ? j['imagePath'] : '',
        pictureId: j['pictureId'] is String ? j['pictureId'] : '',
        caption: j['caption'] is String ? j['caption'] : '',
        statuses: j['statuses'] is List
            ? {
                for (final s in j['statuses'] as List)
                  if (conditions.containsKey('$s')) '$s',
              }
            : null,
        perDay: n('perDay', defaultPerDay, 1, maxPerDay),
        total: n('total', 0, 0, 1000000),
      );
    } catch (_) {
      return d;
    }
  }
}

/// Where a number stands with the current picture.
enum PictureSendState { sending, sent, noWhatsapp }

/// Sends the chosen picture by WhatsApp to customers whose transaction ends
/// in one of the chosen statuses: once per number per picture (however many
/// bundles they buy), at most [PictureReplySettings.perDay] a day and
/// [PictureReplySettings.total] in all, one at a time with a pause between
/// sends. Never by SMS. Nothing here throws into its caller.
class PictureReplyService {
  PictureReplyService({
    SQLiteService? sqlite,
    Future<WhatsappSendResult> Function(String to, String caption, String path)?
        send,
    DateTime Function()? clock,
    Duration? minGap,
  })  : _sqlite = sqlite ?? SQLiteService(),
        _send = send ??
            ((to, caption, path) =>
                whatsappService.sendReply(to, caption, imagePath: path)),
        _now = clock ?? DateTime.now,
        _minGap = minGap ?? const Duration(seconds: 45);

  static final instance = PictureReplyService();

  static const table = 'pictureReplySends';
  static const _lastSentKey = 'picture_reply_last_sent_ms';

  /// A claim older than this belongs to a send that never finished (BSAT was
  /// closed): the number may be tried again.
  static const _staleClaim = Duration(minutes: 15);

  final SQLiteService _sqlite;
  final Future<WhatsappSendResult> Function(
      String to, String caption, String path) _send;
  final DateTime Function() _now;
  final Duration _minGap;
  final _random = Random();

  /// Sends run one after another, so the pause between them holds.
  Future<void> _queue = Future.value();

  static Future<PictureReplySettings> loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return PictureReplySettings.decode(
        prefs.getString(PictureReplySettings.prefsKey));
  }

  static Future<void> saveSettings(PictureReplySettings s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(PictureReplySettings.prefsKey, s.encode());
  }

  Future<void> _ensureTable() async {
    final db = await _sqlite.database;
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $table (
        pictureId TEXT NOT NULL,
        number INTEGER NOT NULL,
        state TEXT NOT NULL,
        at INTEGER NOT NULL,
        PRIMARY KEY (pictureId, number)
      )
    ''');
  }

  /// Called for every customer reply decision ([status] for the customer
  /// [number], 9 digits). Returns at once; the picture follows later.
  void onTransactionStatus(String status, int number) {
    if (number < 100000000) return;
    final next = _queue.then((_) => _maybeSend(status, number));
    _queue = next.catchError((Object e) {
      debugPrint('PICTURE REPLY: failed for 0$number: $e');
    });
  }

  /// Waits until the queued sends are done (for tests).
  @visibleForTesting
  Future<void> get idle => _queue;

  Future<void> _maybeSend(String status, int number) async {
    final settings = await loadSettings();
    if (!settings.enabled ||
        !settings.hasPicture ||
        !settings.statuses.contains(status)) {
      return;
    }
    if (!await File(settings.imagePath).exists()) {
      debugPrint('PICTURE REPLY: picture file is missing; nothing sent');
      return;
    }
    await _ensureTable();
    if (!await _claim(settings, number)) return;

    await _waitForGap();
    final result =
        await _send('254$number', settings.caption.trim(), settings.imagePath);
    final db = await _sqlite.database;
    final key = [settings.pictureId, number];
    switch (result) {
      case WhatsappSendResult.sent:
        await db.update(
            table, {'state': PictureSendState.sent.name, 'at': _nowMs},
            where: 'pictureId = ? AND number = ?', whereArgs: key);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(_lastSentKey, _nowMs);
        debugPrint('PICTURE REPLY: sent to 0$number');
      case WhatsappSendResult.notOnWhatsapp:
        // Never tried again, and not counted against the limits.
        await db.update(table, {'state': PictureSendState.noWhatsapp.name},
            where: 'pictureId = ? AND number = ?', whereArgs: key);
        debugPrint('PICTURE REPLY: 0$number has no WhatsApp');
      case WhatsappSendResult.failed:
        // WhatsApp not connected or the send failed: their next purchase
        // may try again.
        await db.delete(table,
            where: 'pictureId = ? AND number = ?', whereArgs: key);
        debugPrint('PICTURE REPLY: NOT sent to 0$number (WhatsApp not '
            'connected or the send failed)');
    }
  }

  int get _nowMs => _now().millisecondsSinceEpoch;

  int get _midnightMs {
    final n = _now();
    return DateTime(n.year, n.month, n.day).millisecondsSinceEpoch;
  }

  /// Reserves [number] for this picture, within the limits. False when it
  /// already has (or is getting) it, or a limit is reached.
  Future<bool> _claim(PictureReplySettings s, int number) async {
    final db = await _sqlite.database;
    return db.transaction((txn) async {
      await txn.delete(table, where: 'state = ? AND at < ?', whereArgs: [
        PictureSendState.sending.name,
        _nowMs - _staleClaim.inMilliseconds,
      ]);
      final had = await txn.query(table,
          where: 'pictureId = ? AND number = ?',
          whereArgs: [s.pictureId, number],
          limit: 1);
      if (had.isNotEmpty) return false;

      const counted = "state IN ('sending', 'sent')";
      final today = await txn.rawQuery(
          'SELECT COUNT(*) AS n FROM $table WHERE $counted AND at >= ?',
          [_midnightMs]);
      if (((today.first['n'] as int?) ?? 0) >= s.perDay) {
        debugPrint('PICTURE REPLY: daily limit of ${s.perDay} reached; '
            '0$number not sent');
        return false;
      }
      if (s.total > 0) {
        final all = await txn.rawQuery(
            'SELECT COUNT(*) AS n FROM $table WHERE $counted AND pictureId = ?',
            [s.pictureId]);
        if (((all.first['n'] as int?) ?? 0) >= s.total) {
          debugPrint('PICTURE REPLY: total of ${s.total} reached; '
              '0$number not sent');
          return false;
        }
      }
      await txn.insert(table, {
        'pictureId': s.pictureId,
        'number': number,
        'state': PictureSendState.sending.name,
        'at': _nowMs,
      });
      return true;
    });
  }

  /// At least [_minGap], plus up to half of it at random, since the last
  /// picture: a steady burst looks like a bulk sender.
  Future<void> _waitForGap() async {
    if (_minGap == Duration.zero) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final last = prefs.getInt(_lastSentKey) ?? 0;
    final gap = _minGap.inMilliseconds +
        _random.nextInt(_minGap.inMilliseconds ~/ 2 + 1);
    final wait = last + gap - _nowMs;
    if (wait > 0) await Future.delayed(Duration(milliseconds: wait));
  }

  /// Sent today and in all for the current picture, for the Replies page.
  Future<({int today, int total})> counts(PictureReplySettings s) async {
    await _ensureTable();
    final db = await _sqlite.database;
    final today = await db.rawQuery(
        "SELECT COUNT(*) AS n FROM $table WHERE state = 'sent' AND at >= ?",
        [_midnightMs]);
    final total = await db.rawQuery(
        "SELECT COUNT(*) AS n FROM $table WHERE state = 'sent' AND "
        'pictureId = ?',
        [s.pictureId]);
    return (
      today: (today.first['n'] as int?) ?? 0,
      total: (total.first['n'] as int?) ?? 0,
    );
  }

  /// Saves a picture the user picked as a JPEG at most 1280 px wide (a phone
  /// photo of several MB would be slow over WhatsApp Web), and returns its
  /// path and a new picture id.
  static Future<({String path, String id})> savePicture(Uint8List bytes) async {
    final jpeg = await compute(_toJpeg, bytes);
    final dir = await getApplicationDocumentsDirectory();
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final file = File('${dir.path}/picture_reply_$id.jpg');
    await file.writeAsBytes(jpeg, flush: true);
    // Earlier pictures are no longer needed.
    for (final old in dir.listSync()) {
      if (old is File &&
          old.path != file.path &&
          old.uri.pathSegments.last.startsWith('picture_reply_')) {
        try {
          old.deleteSync();
        } catch (_) {}
      }
    }
    return (path: file.path, id: id);
  }
}

Uint8List _toJpeg(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw const FormatException('not a picture');
  final upright = img.bakeOrientation(decoded);
  final resized =
      upright.width > 1280 ? img.copyResize(upright, width: 1280) : upright;
  return img.encodeJpg(resized, quality: 80);
}
