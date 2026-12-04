// Payment SMS waiting to be processed.
//
// Some tills hold their M-PESA messages back, then deliver dozens at once.
// Each one used to start its own transaction straight away, all at the same
// time; under that load some were never processed (the red cards in Check
// transactions) until their auto-retry 20 minutes later.
//
// Now a message is first written here (one quick insert), then processed by a
// few workers, [maxParallel] at a time, oldest first. A message the app could
// not start on (its isolate was stopped) is still here: the background service
// calls [drain] on every tick and picks it up.
//
// Several isolates may drain at once (the app and the background service):
// a row is claimed with one UPDATE, which only one of them can win.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';

import '../controllers/transaction_controller.dart';
import '../models/transaction_message.dart';
import 'sms_sevice.dart' show getMpesaCode;
import 'sqlite_service.dart';

class IncomingSmsQueueState {
  static const queued = 'queued';
  static const processing = 'processing';
  static const done = 'done';
  static const failed = 'failed';

  /// Claimed by an isolate that stopped before finishing. Not processed
  /// again here: it may have dialed. If it made no transaction it is red in
  /// Check transactions, and retried from there.
  static const abandoned = 'abandoned';
}

typedef IncomingSmsHandler = Future<void> Function(TransactionMessage message);

class IncomingSmsQueue {
  IncomingSmsQueue({
    SQLiteService? sqlite,
    IncomingSmsHandler? handler,
    DateTime Function()? now,
  })  : _sqlite = sqlite ?? SQLiteService(),
        _handle = handler ?? _makeTransaction,
        _now = now ?? DateTime.now;

  final SQLiteService _sqlite;
  final IncomingSmsHandler _handle;
  final DateTime Function() _now;

  /// Messages processed at the same time in one isolate. Their USSD dials
  /// still go one by one (UssdExecutionQueue); this keeps a burst from
  /// starting dozens of transactions at once.
  static const maxParallel = 3;

  /// A row claimed longer ago than this is taken as abandoned.
  static const staleAfter = Duration(minutes: 10);

  /// Finished rows are kept this long, then removed.
  static const keepFor = Duration(days: 2);

  static int _workers = 0;

  static Future<void> _makeTransaction(TransactionMessage message) async {
    await TransactionController().makeTransaction(message);
  }

  static Database? _ready;

  Future<Database> get _db async {
    final db = await _sqlite.database;
    if (identical(db, _ready)) return db;
    await db.execute('''
      CREATE TABLE IF NOT EXISTS incomingSmsQueue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        messageKey TEXT NOT NULL UNIQUE,
        body TEXT NOT NULL,
        address TEXT,
        subscriptionId INTEGER,
        smsDate INTEGER,
        state TEXT NOT NULL,
        error TEXT,
        receivedAt INTEGER NOT NULL,
        claimedAt INTEGER,
        updatedAt INTEGER NOT NULL
      )''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_incoming_sms_queue_state '
        'ON incomingSmsQueue(state, id)');
    _ready = db;
    return db;
  }

  /// One key per message: its M-PESA code when it has one.
  static String keyOf(TransactionMessage message) {
    final body = message.body ?? '';
    final code = getMpesaCode(body).trim().toUpperCase();
    return code.isNotEmpty
        ? code
        : '${message.address}|${message.date}|${body.hashCode}';
  }

  /// Saves [message] for processing and starts the workers. A message
  /// already waiting or being processed is not added twice; one finished
  /// before is queued again (the user asked to process it again: a receipt
  /// already used is still not sold twice by makeTransaction).
  Future<void> enqueue(TransactionMessage message) async {
    final db = await _db;
    final now = _now().millisecondsSinceEpoch;
    final row = {
      'messageKey': keyOf(message),
      'body': message.body ?? '',
      'address': message.address,
      'subscriptionId': message.subscriptionId,
      'smsDate': message.date,
      'state': IncomingSmsQueueState.queued,
      'error': null,
      'receivedAt': now,
      'claimedAt': null,
      'updatedAt': now,
    };
    final id = await db.insert('incomingSmsQueue', row,
        conflictAlgorithm: ConflictAlgorithm.ignore);
    if (id == 0 || id == -1) {
      await db.update(
        'incomingSmsQueue',
        row,
        where: 'messageKey = ? AND state NOT IN (?, ?)',
        whereArgs: [
          row['messageKey'],
          IncomingSmsQueueState.queued,
          IncomingSmsQueueState.processing,
        ],
      );
    }
    drain();
  }

  /// Starts workers (up to [maxParallel]) for queued messages, without
  /// waiting for them.
  void drain() {
    while (_workers < maxParallel) {
      _workers++;
      unawaited(_worker().catchError((Object e) {
        debugPrint('INCOMING SMS QUEUE: worker stopped: $e');
      }).whenComplete(() => _workers--));
    }
  }

  /// Processes queued messages until none are left. For tests and callers
  /// that want to wait.
  Future<void> drainAndWait() async {
    final workers = <Future<void>>[];
    for (var i = 0; i < maxParallel; i++) {
      workers.add(_worker());
    }
    await Future.wait(workers);
  }

  Future<void> _worker() async {
    final db = await _db;
    await _housekeeping(db);
    while (true) {
      final row = await _claimNext(db);
      if (row == null) return;
      final id = row['id'] as int;
      try {
        await _handle(TransactionMessage(
          body: row['body'] as String?,
          address: row['address'] as String?,
          subscriptionId: row['subscriptionId'] as int?,
          date: row['smsDate'] as int?,
        ));
        await _setState(db, id, IncomingSmsQueueState.done);
      } catch (e) {
        debugPrint('INCOMING SMS QUEUE: message $id failed: $e');
        final error = e.toString();
        await _setState(db, id, IncomingSmsQueueState.failed,
            error: error.length > 200 ? error.substring(0, 200) : error);
      }
    }
  }

  Future<Map<String, Object?>?> _claimNext(Database db) async {
    while (true) {
      final next = await db.query(
        'incomingSmsQueue',
        where: 'state = ?',
        whereArgs: [IncomingSmsQueueState.queued],
        orderBy: 'id',
        limit: 1,
      );
      if (next.isEmpty) return null;
      final now = _now().millisecondsSinceEpoch;
      final claimed = await db.update(
        'incomingSmsQueue',
        {
          'state': IncomingSmsQueueState.processing,
          'claimedAt': now,
          'updatedAt': now,
        },
        where: 'id = ? AND state = ?',
        whereArgs: [next.first['id'], IncomingSmsQueueState.queued],
      );
      // Another worker (or isolate) took it: try the next one.
      if (claimed == 1) return next.first;
    }
  }

  Future<void> _setState(Database db, int id, String state,
      {String? error}) async {
    await db.update(
      'incomingSmsQueue',
      {
        'state': state,
        'error': error,
        'updatedAt': _now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> _housekeeping(Database db) async {
    final now = _now();
    await db.update(
      'incomingSmsQueue',
      {
        'state': IncomingSmsQueueState.abandoned,
        'updatedAt': now.millisecondsSinceEpoch,
      },
      where: 'state = ? AND claimedAt < ?',
      whereArgs: [
        IncomingSmsQueueState.processing,
        now.subtract(staleAfter).millisecondsSinceEpoch,
      ],
    );
    await db.delete(
      'incomingSmsQueue',
      where: 'state NOT IN (?, ?) AND updatedAt < ?',
      whereArgs: [
        IncomingSmsQueueState.queued,
        IncomingSmsQueueState.processing,
        now.subtract(keepFor).millisecondsSinceEpoch,
      ],
    );
  }

  /// Messages waiting or being processed now.
  Future<int> waitingCount() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM incomingSmsQueue WHERE state IN (?, ?)',
      [IncomingSmsQueueState.queued, IncomingSmsQueueState.processing],
    );
    return (rows.first['n'] as int?) ?? 0;
  }
}
