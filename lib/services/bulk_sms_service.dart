// Bulk SMS from the agent's own line: one message to their New clients, their
// Old/daily clients, or both, sent in chunks (e.g. 50 every 10 minutes) so the
// line looks less like a spammer to Safaricom. It can still be blocked; the
// screen says so before anything is sent.
//
// Bulk WhatsApp is the same, sent through the WhatsApp account linked to BSAT
// (Replies → WhatsApp) instead of the SIM: a job's channel says which.
//
// A send is a job in SQLite with one row per recipient, so it survives the app
// closing: the background service calls tick() every 20 s, and the screen calls
// it too while it is open. Both may run in different isolates, so:
//  * a chunk is claimed by moving the job's nextChunkAt forward in one UPDATE
//    (only one caller can win it), and
//  * each recipient is marked sent in one UPDATE before its SMS goes out, so
//    nobody gets the same message twice.
import 'dart:async';

import 'package:another_telephony/telephony.dart';
import 'package:sqflite/sqflite.dart';

import '../screens/messaging/whatsapp.dart'
    show WhatsappSendResult, whatsappService;
import '../utils/forwarding_mode.dart';
import '../utils/sms_segments.dart';
import 'sqlite_service.dart';

/// How a job's messages go out.
class BulkChannel {
  /// SMS from the agent's own SIM.
  static const sms = 'sms';

  /// WhatsApp, through the account linked to BSAT.
  static const whatsapp = 'whatsapp';
}

/// How one WhatsApp message went.
enum BulkSendOutcome {
  sent,

  /// It will never go: the number has no WhatsApp account.
  notOnWhatsapp,

  /// Not sent now (WhatsApp not connected, or the send failed): try again
  /// later.
  retryLater,
}

/// Who a message goes to.
class BulkSmsAudience {
  /// Clients who bought once, first seen in the last [kNewClientDays] days.
  static const newClients = 'new';

  /// Repeat buyers (2+ purchases), and anyone first seen before that.
  static const oldClients = 'old';
  static const both = 'both';

  static String label(String audience) => switch (audience) {
        newClients => 'New clients',
        oldClients => 'Old/daily clients',
        _ => 'All clients',
      };
}

class BulkSmsStatus {
  static const running = 'running';
  static const paused = 'paused';
  static const done = 'done';
  static const cancelled = 'cancelled';
}

/// A client counts as new for this many days after BSAT first saw them.
const kNewClientDays = 30;

/// SMS go out only between these hours (phone's local time), end exclusive.
const kBulkSmsStartHour = 8;
const kBulkSmsEndHour = 20;

const kBulkSmsChunkSizes = [50, 100];
const kBulkSmsIntervalMinutes = [5, 10, 15, 30];

/// WhatsApp bans numbers that message many people quickly, so its chunks are
/// smaller.
const kBulkWhatsappChunkSizes = [20, 50];

/// A WhatsApp message not sent is tried this many times in all before it
/// counts as failed.
const kBulkWhatsappMaxAttempts = 3;

/// Replaced by each client's first name.
const kBulkSmsNameTag = '{name}';

class BulkSmsJob {
  BulkSmsJob.fromMap(Map<String, dynamic> m)
      : id = m['id'] as int,
        message = m['message'] as String,
        audience = m['audience'] as String,
        subscriptionId = m['subscriptionId'] as int,
        simLabel = m['simLabel'] as String? ?? '',
        chunkSize = m['chunkSize'] as int,
        intervalMinutes = m['intervalMinutes'] as int,
        total = m['total'] as int,
        sent = (m['sent'] as int?) ?? 0,
        failed = (m['failed'] as int?) ?? 0,
        status = m['status'] as String,
        channel = (m['channel'] as String?) ?? BulkChannel.sms,
        createdAt = DateTime.fromMillisecondsSinceEpoch(m['createdAt'] as int),
        nextChunkAt =
            DateTime.fromMillisecondsSinceEpoch(m['nextChunkAt'] as int);

  final int id;
  final String message;
  final String audience;
  final int subscriptionId;
  final String simLabel;
  final int chunkSize;
  final int intervalMinutes;
  final int total;
  final int sent;
  final int failed;
  final String status;

  /// [BulkChannel.sms] or [BulkChannel.whatsapp].
  final String channel;
  final DateTime createdAt;
  final DateTime nextChunkAt;

  bool get isWhatsapp => channel == BulkChannel.whatsapp;

  int get remaining => total - sent - failed;
  bool get active =>
      status == BulkSmsStatus.running || status == BulkSmsStatus.paused;
}

class BulkSmsRecipient {
  const BulkSmsRecipient(this.phone, this.name);

  /// 07XXXXXXXX / 01XXXXXXXX
  final String phone;
  final String name;
}

class AudienceCounts {
  const AudienceCounts(this.newClients, this.oldClients);
  final int newClients;
  final int oldClients;
  int get all => newClients + oldClients;
  int of(String audience) => switch (audience) {
        BulkSmsAudience.newClients => newClients,
        BulkSmsAudience.oldClients => oldClients,
        _ => all,
      };
}

typedef SmsSender = Future<void> Function(
    String to, String message, int subscriptionId);

/// Sends one WhatsApp message to [to] (07XXXXXXXX).
typedef WhatsappSender = Future<BulkSendOutcome> Function(
    String to, String message);

class BulkSmsService {
  BulkSmsService({
    SQLiteService? sqlite,
    SmsSender? sender,
    WhatsappSender? whatsappSender,
    DateTime Function()? now,
    this.gap = const Duration(seconds: 4),
    this.whatsappGap = const Duration(seconds: 8),
  })  : _sqlite = sqlite ?? SQLiteService(),
        _send = sender ?? _sendWithTelephony,
        _sendWhatsapp = whatsappSender ?? _sendWithWhatsapp,
        _now = now ?? DateTime.now;

  final SQLiteService _sqlite;
  final SmsSender _send;
  final WhatsappSender _sendWhatsapp;
  final DateTime Function() _now;

  /// Pause between two SMS in a chunk, so they don't all leave at once.
  final Duration gap;

  /// Pause between two WhatsApp messages in a chunk.
  final Duration whatsappGap;

  /// Through BSAT's WhatsApp (in the app's main isolate, from any isolate).
  static Future<BulkSendOutcome> _sendWithWhatsapp(
      String to, String message) async {
    final result = await whatsappService.sendReply('254${to.substring(1)}',
        message);
    return switch (result) {
      WhatsappSendResult.sent => BulkSendOutcome.sent,
      WhatsappSendResult.notOnWhatsapp => BulkSendOutcome.notOnWhatsapp,
      WhatsappSendResult.failed => BulkSendOutcome.retryLater,
    };
  }

  /// A claimed chunk holds the job this long; if the app dies mid-chunk the
  /// job carries on after it. Longer than any interval, so the screen can
  /// tell "sending a chunk" from "waiting for the next one".
  static const _lease = Duration(minutes: 45);

  /// One chunk at a time in this isolate.
  static bool _chunkRunning = false;

  static Future<void> _sendWithTelephony(
      String to, String message, int subscriptionId) {
    return Telephony.instance.sendSms(
      to: to,
      message: message,
      isMultipart: countSms(message).parts > 1,
      subscriptionId: subscriptionId,
    );
  }

  /// The database whose tables this isolate has already made.
  static Database? _ready;

  Future<Database> get _db async {
    final db = await _sqlite.database;
    if (identical(db, _ready)) return db;
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulkSmsJobs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        message TEXT NOT NULL,
        audience TEXT NOT NULL,
        subscriptionId INTEGER NOT NULL,
        simLabel TEXT,
        chunkSize INTEGER NOT NULL,
        intervalMinutes INTEGER NOT NULL,
        total INTEGER NOT NULL,
        sent INTEGER NOT NULL DEFAULT 0,
        failed INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL,
        createdAt INTEGER NOT NULL,
        nextChunkAt INTEGER NOT NULL,
        updatedAt INTEGER NOT NULL
      )''');
    // status: pending -> sent | failed; cancelled when the job is cancelled.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulkSmsRecipients (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        jobId INTEGER NOT NULL,
        phone TEXT NOT NULL,
        name TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL,
        error TEXT,
        sentAt INTEGER
      )''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_bulk_sms_recipients_job '
        'ON bulkSmsRecipients(jobId, status)');
    // Added with Bulk WhatsApp: a job's channel (NULL: SMS) and how often a
    // recipient's message was tried.
    Future<void> addColumn(String table, String column, String type) async {
      final columns = await db.rawQuery('PRAGMA table_info($table)');
      if (columns.any((c) => c['name'] == column)) return;
      try {
        await db.execute('ALTER TABLE $table ADD COLUMN $column $type');
      } catch (_) {
        // Added meanwhile by another isolate.
      }
    }

    await addColumn('bulkSmsJobs', 'channel', 'TEXT');
    await addColumn('bulkSmsRecipients', 'attempts', 'INTEGER NOT NULL DEFAULT 0');
    // Numbers that asked not to get these messages.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulkSmsStopList (
        phone TEXT PRIMARY KEY,
        createdAt INTEGER NOT NULL
      )''');
    _ready = db;
    return db;
  }

  // ------------------------------------------------------------ recipients

  /// 07XXXXXXXX form, or null if it is not a Kenyan mobile number.
  static String? localNumber(String? phone) {
    final nine = normalizeKenyanMobileNumber(phone);
    return nine == null ? null : '0$nine';
  }

  static String personalize(String message, String name) {
    final first = name.trim().split(RegExp(r'\s+')).first;
    return message.replaceAll(
        kBulkSmsNameTag, first.isEmpty ? 'Customer' : _titleCase(first));
  }

  static String _titleCase(String s) =>
      s[0].toUpperCase() + s.substring(1).toLowerCase();

  /// Clients in [audience], one per number, without numbers on the stop list.
  Future<List<BulkSmsRecipient>> recipientsFor(String audience) async {
    final db = await _db;
    final cutoff = _now()
        .subtract(const Duration(days: kNewClientDays))
        .millisecondsSinceEpoch;
    // Old/daily: bought 2+ times (a daily buyer may be new to BSAT), or
    // first seen more than kNewClientDays ago.
    const isOld = '(COALESCE(noOfPurchases, 0) >= 2 OR createdAt < ?)';
    final where = switch (audience) {
      BulkSmsAudience.newClients => 'WHERE NOT $isOld',
      BulkSmsAudience.oldClients => 'WHERE $isOld',
      _ => '',
    };
    final rows = await db.rawQuery(
      'SELECT firstName, phoneNumber FROM clients $where ORDER BY createdAt DESC',
      where.isEmpty ? [] : [cutoff],
    );
    final stop = (await db.query('bulkSmsStopList', columns: ['phone']))
        .map((r) => r['phone'] as String)
        .toSet();
    // A number saved twice counts as old/daily if either record is: New
    // leaves it out.
    if (audience == BulkSmsAudience.newClients) {
      stop.addAll((await recipientsFor(BulkSmsAudience.oldClients))
          .map((r) => r.phone));
    }
    final seen = <String>{};
    final out = <BulkSmsRecipient>[];
    for (final r in rows) {
      final phone = localNumber(r['phoneNumber']?.toString());
      if (phone == null || stop.contains(phone) || !seen.add(phone)) continue;
      out.add(BulkSmsRecipient(phone, (r['firstName'] as String?) ?? ''));
    }
    return out;
  }

  Future<AudienceCounts> audienceCounts() async {
    return AudienceCounts(
      (await recipientsFor(BulkSmsAudience.newClients)).length,
      (await recipientsFor(BulkSmsAudience.oldClients)).length,
    );
  }

  // ------------------------------------------------------------------ jobs

  /// Creates a send and returns its id. The first chunk goes out at the next
  /// tick (if within sending hours).
  Future<int> createJob({
    required String message,
    required String audience,
    required int subscriptionId,
    String simLabel = '',
    required int chunkSize,
    required int intervalMinutes,
    String channel = BulkChannel.sms,
  }) async {
    // WhatsApp takes any character; SMS are kept to plain ones (cheaper).
    final text = channel == BulkChannel.whatsapp
        ? message.trim()
        : plainSmsText(message).trim();
    if (text.isEmpty) throw ArgumentError('Type a message.');
    final recipients = await recipientsFor(audience);
    if (recipients.isEmpty) throw StateError('No clients to send to.');
    final db = await _db;
    final now = _now().millisecondsSinceEpoch;
    return db.transaction((txn) async {
      final id = await txn.insert('bulkSmsJobs', {
        'message': text,
        'audience': audience,
        'subscriptionId': subscriptionId,
        'simLabel': simLabel,
        'chunkSize': chunkSize,
        'intervalMinutes': intervalMinutes,
        'total': recipients.length,
        'status': BulkSmsStatus.running,
        'channel': channel,
        'createdAt': now,
        'nextChunkAt': now,
        'updatedAt': now,
      });
      final batch = txn.batch();
      for (final r in recipients) {
        batch.insert('bulkSmsRecipients', {
          'jobId': id,
          'phone': r.phone,
          'name': r.name,
          'status': 'pending',
        });
      }
      await batch.commit(noResult: true);
      return id;
    });
  }

  /// The latest sends, of [channel] only when given.
  Future<List<BulkSmsJob>> jobs({int limit = 30, String? channel}) async {
    final db = await _db;
    final rows = await db.query(
      'bulkSmsJobs',
      where: channel == null
          ? null
          : channel == BulkChannel.sms
              ? 'COALESCE(channel, ?) = ?'
              : 'channel = ?',
      whereArgs: channel == null
          ? null
          : channel == BulkChannel.sms
              ? [BulkChannel.sms, BulkChannel.sms]
              : [channel],
      orderBy: 'id DESC',
      limit: limit,
    );
    return rows.map(BulkSmsJob.fromMap).toList();
  }

  Future<void> pause(int jobId) async {
    final db = await _db;
    await db.update(
      'bulkSmsJobs',
      {
        'status': BulkSmsStatus.paused,
        'updatedAt': _now().millisecondsSinceEpoch
      },
      where: 'id = ? AND status = ?',
      whereArgs: [jobId, BulkSmsStatus.running],
    );
  }

  Future<void> resume(int jobId) async {
    final db = await _db;
    final now = _now().millisecondsSinceEpoch;
    await db.update(
      'bulkSmsJobs',
      {'status': BulkSmsStatus.running, 'nextChunkAt': now, 'updatedAt': now},
      where: 'id = ? AND status = ?',
      whereArgs: [jobId, BulkSmsStatus.paused],
    );
  }

  /// Stops a send for good: clients not yet texted are not texted.
  Future<void> cancel(int jobId) async {
    final db = await _db;
    await db.update(
      'bulkSmsJobs',
      {
        'status': BulkSmsStatus.cancelled,
        'updatedAt': _now().millisecondsSinceEpoch
      },
      where: 'id = ? AND status IN (?, ?)',
      whereArgs: [jobId, BulkSmsStatus.running, BulkSmsStatus.paused],
    );
    await db.update('bulkSmsRecipients', {'status': 'cancelled'},
        where: 'jobId = ? AND status = ?', whereArgs: [jobId, 'pending']);
  }

  Future<void> delete(int jobId) async {
    final db = await _db;
    await db
        .delete('bulkSmsRecipients', where: 'jobId = ?', whereArgs: [jobId]);
    await db.delete('bulkSmsJobs',
        where: 'id = ? AND status NOT IN (?, ?)',
        whereArgs: [jobId, BulkSmsStatus.running, BulkSmsStatus.paused]);
  }

  // ------------------------------------------------------------- stop list

  Future<List<String>> stopList() async {
    final db = await _db;
    final rows = await db.query('bulkSmsStopList', orderBy: 'createdAt DESC');
    return rows.map((r) => r['phone'] as String).toList();
  }

  /// Returns false if [phone] is not a Kenyan mobile number.
  Future<bool> addToStopList(String phone) async {
    final p = localNumber(phone);
    if (p == null) return false;
    final db = await _db;
    await db.insert(
      'bulkSmsStopList',
      {'phone': p, 'createdAt': _now().millisecondsSinceEpoch},
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    // Not in sends that are still going.
    await db.rawUpdate(
      "UPDATE bulkSmsRecipients SET status = 'cancelled' WHERE phone = ? AND status = 'pending'",
      [p],
    );
    return true;
  }

  Future<void> removeFromStopList(String phone) async {
    final db = await _db;
    await db.delete('bulkSmsStopList', where: 'phone = ?', whereArgs: [phone]);
  }

  // ---------------------------------------------------------------- sending

  bool withinSendingHours([DateTime? at]) {
    final h = (at ?? _now()).hour;
    return h >= kBulkSmsStartHour && h < kBulkSmsEndHour;
  }

  /// Starts the next due chunk without waiting for it (it takes minutes).
  void tick() {
    unawaited(runDueChunk().catchError((_) => false));
  }

  /// Sends one due chunk, if any. True if a chunk was sent.
  Future<bool> runDueChunk() async {
    if (_chunkRunning || !withinSendingHours()) return false;
    _chunkRunning = true;
    try {
      final db = await _db;
      final now = _now().millisecondsSinceEpoch;
      final due = await db.query(
        'bulkSmsJobs',
        where: 'status = ? AND nextChunkAt <= ?',
        whereArgs: [BulkSmsStatus.running, now],
        orderBy: 'id',
        limit: 1,
      );
      if (due.isEmpty) return false;
      final job = BulkSmsJob.fromMap(due.first);
      // Claim the chunk: only one caller (in any isolate) gets this update.
      final claimed = await db.update(
        'bulkSmsJobs',
        {'nextChunkAt': now + _lease.inMilliseconds, 'updatedAt': now},
        where: 'id = ? AND status = ? AND nextChunkAt = ?',
        whereArgs: [
          job.id,
          BulkSmsStatus.running,
          job.nextChunkAt.millisecondsSinceEpoch
        ],
      );
      if (claimed != 1) return false;
      await _sendChunk(db, job);
      return true;
    } finally {
      _chunkRunning = false;
    }
  }

  Future<void> _sendChunk(Database db, BulkSmsJob job) async {
    final rows = await db.query(
      'bulkSmsRecipients',
      where: 'jobId = ? AND status = ?',
      whereArgs: [job.id, 'pending'],
      orderBy: 'id',
      limit: job.chunkSize,
    );
    if (job.isWhatsapp) return _sendWhatsappChunk(db, job, rows);
    for (var i = 0; i < rows.length; i++) {
      // Paused, cancelled, or outside sending hours: stop here.
      final current = await db.query('bulkSmsJobs',
          columns: ['status'], where: 'id = ?', whereArgs: [job.id]);
      if (current.isEmpty ||
          current.first['status'] != BulkSmsStatus.running ||
          !withinSendingHours()) {
        break;
      }
      final r = rows[i];
      // Mark first, so a second caller can never send it again.
      final mine = await db.update(
        'bulkSmsRecipients',
        {'status': 'sent', 'sentAt': _now().millisecondsSinceEpoch},
        where: 'id = ? AND status = ?',
        whereArgs: [r['id'], 'pending'],
      );
      if (mine != 1) continue;
      try {
        await _send(r['phone'] as String,
            personalize(job.message, r['name'] as String), job.subscriptionId);
      } catch (e) {
        final error = e.toString();
        await db.update(
          'bulkSmsRecipients',
          {
            'status': 'failed',
            'error': error.length > 200 ? error.substring(0, 200) : error,
          },
          where: 'id = ?',
          whereArgs: [r['id']],
        );
      }
      if (i < rows.length - 1 && gap > Duration.zero) await Future.delayed(gap);
    }
    await _finishChunk(db, job);
  }

  /// Like the SMS chunk, but a message WhatsApp did not send goes back to
  /// pending for a later chunk ([kBulkWhatsappMaxAttempts] tries in all).
  /// Three misses in a row end the chunk: WhatsApp is most likely not
  /// connected, and the next chunk tries again.
  Future<void> _sendWhatsappChunk(
      Database db, BulkSmsJob job, List<Map<String, Object?>> rows) async {
    var missesInARow = 0;
    for (var i = 0; i < rows.length; i++) {
      final current = await db.query('bulkSmsJobs',
          columns: ['status'], where: 'id = ?', whereArgs: [job.id]);
      if (current.isEmpty ||
          current.first['status'] != BulkSmsStatus.running ||
          !withinSendingHours()) {
        break;
      }
      final r = rows[i];
      // Mark first, so a second caller can never send it again.
      final mine = await db.update(
        'bulkSmsRecipients',
        {'status': 'sent', 'sentAt': _now().millisecondsSinceEpoch},
        where: 'id = ? AND status = ?',
        whereArgs: [r['id'], 'pending'],
      );
      if (mine != 1) continue;
      var outcome = BulkSendOutcome.retryLater;
      String? error;
      try {
        outcome = await _sendWhatsapp(r['phone'] as String,
            personalize(job.message, r['name'] as String));
      } catch (e) {
        error = e.toString();
      }
      switch (outcome) {
        case BulkSendOutcome.sent:
          missesInARow = 0;
        case BulkSendOutcome.notOnWhatsapp:
          missesInARow = 0;
          await db.update(
            'bulkSmsRecipients',
            {'status': 'failed', 'error': 'Not on WhatsApp'},
            where: 'id = ?',
            whereArgs: [r['id']],
          );
        case BulkSendOutcome.retryLater:
          missesInARow++;
          final attempts = ((r['attempts'] as int?) ?? 0) + 1;
          final giveUp = attempts >= kBulkWhatsappMaxAttempts;
          error ??= 'WhatsApp did not send it (not connected?)';
          await db.update(
            'bulkSmsRecipients',
            {
              'status': giveUp ? 'failed' : 'pending',
              'attempts': attempts,
              'sentAt': null,
              'error': error.length > 200 ? error.substring(0, 200) : error,
            },
            where: 'id = ?',
            whereArgs: [r['id']],
          );
      }
      if (missesInARow >= 3) break;
      if (i < rows.length - 1 && whatsappGap > Duration.zero) {
        await Future.delayed(whatsappGap);
      }
    }
    await _finishChunk(db, job);
  }

  Future<void> _finishChunk(Database db, BulkSmsJob job) async {
    final counts = await db.rawQuery(
      'SELECT status, COUNT(*) AS n FROM bulkSmsRecipients WHERE jobId = ? GROUP BY status',
      [job.id],
    );
    int count(String s) =>
        (counts.where((c) => c['status'] == s).firstOrNull?['n'] as int?) ?? 0;
    final now = _now().millisecondsSinceEpoch;
    final pending = count('pending');
    await db.rawUpdate(
      '''UPDATE bulkSmsJobs SET sent = ?, failed = ?, updatedAt = ?,
           status = CASE WHEN ? = 0 AND status = ? THEN ? ELSE status END,
           nextChunkAt = ?
         WHERE id = ?''',
      [
        count('sent'),
        count('failed'),
        now,
        pending,
        BulkSmsStatus.running,
        BulkSmsStatus.done,
        now + Duration(minutes: job.intervalMinutes).inMilliseconds,
        job.id,
      ],
    );
  }
}
