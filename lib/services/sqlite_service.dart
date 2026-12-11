import 'dart:math';

import 'package:bsat/models/code_signature.dart';
import 'package:bsat/models/transaction.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/repeat_purchase.dart';
import 'package:bsat/utils/logger.dart';
import 'package:bsat/utils/forwarding_identifiers.dart';
import 'package:bsat/utils/forwarding_delivery_retry.dart';
import 'package:bsat/utils/safaricom_retry_failure.dart';
import 'package:bsat/utils/transaction_categories.dart';
import 'package:bsat/utils/transaction_execution_safety.dart'
    show replyForOtherNumbersMark;
import 'package:bsat/utils/transaction_reply.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

class SQLiteService {
  static Database? _database;
  static Future<Database>? _databaseFuture;
  static final String _retryClaimOwner =
      '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';
  static final BsatLogger _logger = BsatLogger(tag: 'SQLiteService');
  final Database? _databaseOverride;

  SQLiteService({Database? databaseOverride})
      : _databaseOverride = databaseOverride;

  Future<Database> get database async {
    if (_databaseOverride != null) return _databaseOverride;
    if (_database != null && _database!.isOpen) {
      return _database!;
    }
    final pending = _databaseFuture ??= _initDatabase();
    try {
      _database = await pending;
      return _database!;
    } catch (_) {
      if (identical(_databaseFuture, pending)) _databaseFuture = null;
      rethrow;
    }
  }

  Future<Database> _initDatabase() async {
    final databasesPath = await getDatabasesPath();
    final path = join(databasesPath, 'bsat_app.db');
    final db = await openDatabase(
      path,
      version: 22,
      onCreate: onCreate,
      onUpgrade: onUpgrade,
      singleInstance: true,
    );
    // Unconditional safety net: some devices' schema history predates or
    // fell through gaps in the onCreate/onUpgrade version-transition logic
    // (e.g. installs that have been incrementally upgraded since long before
    // ussdCodeVariants/offerName existed). Ensure these are present on every
    // app start, independent of what version transition (if any) just ran.
    await ensureCriticalSchema(db);
    // A `claimed` retry has not crossed the durable dispatch boundary. It is
    // therefore safe to release after a process restart. `dispatching` means
    // the request may have reached the phone/Safaricom and must stay blocked.
    await recoverAbandonedTransactionRetryClaims(db);
    await backfillOrphanedUssdCodeVariants(db);
    return db;
  }

  Future<void> _addColumnIfMissing(
    DatabaseExecutor db,
    String table,
    String column,
    String definition,
  ) async {
    _validateSchemaIdentifier(table);
    _validateSchemaIdentifier(column);
    final tableRows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    );
    if (tableRows.isEmpty) return;
    final columns = await db.rawQuery('PRAGMA table_info("$table")');
    if (!columns.any((row) => row['name'] == column)) {
      try {
        await db.execute(
          'ALTER TABLE "$table" ADD COLUMN "$column" $definition',
        );
      } catch (error, stackTrace) {
        _logger.error('Failed to add schema column $table.$column', {
          'error': error,
          'stackTrace': stackTrace,
        });
        rethrow;
      }
    }
  }

  static final RegExp _schemaIdentifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  void _validateSchemaIdentifier(String value) {
    if (!_schemaIdentifier.hasMatch(value)) {
      throw ArgumentError.value(
          value, 'identifier', 'Invalid SQLite identifier');
    }
  }

  /// Adds `transactions.forwardingTransport`, the transport selected for an
  /// individual forwarding job (`online` or `lan`).
  ///
  /// Only the run that adds the column backfills it: every forwarding job
  /// that existed before (a row with a job ID or a recipient) was sent over
  /// the Internet, so it is marked `online`. Ordinary transactions stay NULL.
  /// Later opens never convert a missing value: after this migration NULL or
  /// any other value means "no usable transport" and is never sent.
  Future<void> _addForwardingJobTransportColumn(DatabaseExecutor db) async {
    final tableRows = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      ['transactions'],
    );
    if (tableRows.isEmpty) return;
    final columns = await db.rawQuery('PRAGMA table_info("transactions")');
    if (columns.any((row) => row['name'] == 'forwardingTransport')) return;
    await db.execute(
      'ALTER TABLE "transactions" ADD COLUMN "forwardingTransport" TEXT',
    );
    await db.execute('''
      UPDATE transactions
      SET forwardingTransport = 'online'
      WHERE (forwardingJobId IS NOT NULL AND forwardingJobId != '')
         OR (forwardingRecipientDeviceName IS NOT NULL
             AND forwardingRecipientDeviceName != '')
    ''');
  }

  /// Adds `forwardedSmsJobs.transport`, the transport a received job arrived
  /// over (the receiver's replies use the same one). Existing claims all
  /// arrived over the Internet; only the run that adds the column marks them.
  Future<void> _addInboundJobTransportColumn(DatabaseExecutor db) async {
    final columns = await db.rawQuery('PRAGMA table_info("forwardedSmsJobs")');
    if (columns.isEmpty || columns.any((row) => row['name'] == 'transport')) {
      return;
    }
    await db.execute(
      'ALTER TABLE "forwardedSmsJobs" ADD COLUMN "transport" TEXT',
    );
    await db.execute("UPDATE forwardedSmsJobs SET transport = 'online'");
  }

  Future<void> ensureCriticalSchema(Database db) async {
    // SQLite's write transaction serializes this repair across connections and
    // isolates. Each column check therefore observes any preceding repair.
    await db.transaction(_ensureCriticalSchema);
  }

  Future<void> _ensureCriticalSchema(DatabaseExecutor db) async {
    // What the user pays for airtime: costPer100 buys Ksh 100 of airtime,
    // from the day effectiveFrom (local midnight, ms) until the next rate.
    // Business insights reads it (lib/services/business_stats.dart).
    await db.execute('''
      CREATE TABLE IF NOT EXISTS airtimePurchaseRates (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        effectiveFrom INTEGER NOT NULL UNIQUE,
        costPer100 REAL NOT NULL,
        createdAt INTEGER NOT NULL
      )
    ''');
    // Safaricom inactive-line failures held until a transaction is found for
    // them (see lib/utils/inactive_line_failure.dart).
    await db.execute('''
      CREATE TABLE IF NOT EXISTS inactiveLineFailures (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        body TEXT NOT NULL,
        smsTimestamp INTEGER NOT NULL,
        simSubId INTEGER,
        transactionRowId INTEGER,
        resolvedAt INTEGER,
        UNIQUE(smsTimestamp, body)
      )
    ''');
    // Safaricom temporary failures held the same way, and the retries used by
    // each transaction they were given to (see
    // lib/utils/safaricom_retry_failure.dart).
    await db.execute('''
      CREATE TABLE IF NOT EXISTS safaricomRetryFailures (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        body TEXT NOT NULL,
        smsTimestamp INTEGER NOT NULL,
        simSubId INTEGER,
        transactionRowId INTEGER,
        resolvedAt INTEGER,
        UNIQUE(smsTimestamp, body)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS safaricomFailureRetries (
        transactionRowId INTEGER PRIMARY KEY,
        retriesUsed INTEGER NOT NULL DEFAULT 0,
        lastRetryAt INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS forwardingDeliveryRetries (
        forwardingJobId TEXT PRIMARY KEY,
        attempt INTEGER NOT NULL DEFAULT 0,
        nextAttemptAt INTEGER NOT NULL,
        acknowledged INTEGER NOT NULL DEFAULT 0,
        lastFailure TEXT
      )
    ''');
    await _addColumnIfMissing(
        db, 'transactions', 'retryState', "TEXT NOT NULL DEFAULT 'ready'");
    await _addColumnIfMissing(db, 'transactions', 'retryStartedAt', 'INTEGER');
    await _addColumnIfMissing(db, 'transactions', 'retryClaimOwner', 'TEXT');
    await _addColumnIfMissing(
        db, 'transactions', 'stalePendingRetries', 'INTEGER');
    // Repair legacy schema gaps on each open using SQLite metadata. The
    // transaction above serializes repair across database connections.
    for (final definition in const <String, Map<String, String>>{
      'transactions': {
        'initialMessage': 'TEXT',
        'runOn': 'TEXT',
        'firstFailedTimeStamp': 'INTEGER',
        'forwardingJobId': 'TEXT',
        'forwardingSenderDeviceName': 'TEXT',
        'forwardingRecipientDeviceName': 'TEXT',
        'awaitingTopUp': 'INTEGER NOT NULL DEFAULT 0',
        'requiredTopUp': 'INTEGER',
        'targetAmount': 'INTEGER',
        'targetOfferId': 'INTEGER',
        'parentTransactionId': 'INTEGER',
        'topUpTransactionId': 'TEXT',
        'alternativeExecuteAt': 'INTEGER',
        'alternativeRequestCode': 'TEXT',
        'alternativeRequestIsAdvanced': 'INTEGER',
        'alternativeDeliveryNextAttemptAt': 'INTEGER',
        // Phone A: the Second Attempt job on Phone B that a top-up replaced,
        // and the delivery of its "Pata More" notice once the combined
        // amount is confirmed.
        'pataMoreJobId': 'TEXT',
        'pataMoreDeviceName': 'TEXT',
        'pataMoreTransport': 'TEXT',
        'pataMoreState': 'TEXT',
        'pataMoreAttempt': 'INTEGER NOT NULL DEFAULT 0',
        'pataMoreNextAttemptAt': 'INTEGER',
        // Set when the user changed the category: the notice then carries
        // that status instead of Pata More.
        'pataMoreNoticeStatus': 'TEXT',
        // 1: a held Bingwa repeat purchase whose customer paid the repeat
        // fee. Its sale is Pata Twice, never Successful (Confirmed), until
        // the user changes its category.
        'repeatFeePaid': 'INTEGER NOT NULL DEFAULT 0',
        // The repeat fee the customer paid for this Pata Twice sale (KSh),
        // for Business insights. Null when none was paid.
        'repeatFeeAmount': 'INTEGER',
        // Phone B: when Phone A receipted this forwarded job's result. Until
        // then a confirmed result is sent to Phone A again.
        'forwardingConfirmationReceivedAt': 'INTEGER',
        // When the user was told this forwarded job's result is not getting
        // through between the phones (once per job).
        'forwardingProblemNotifiedAt': 'INTEGER',
      },
      'ussdCodeVariants': {
        'alternativeUssdCode': 'TEXT',
        'runAltOn': 'TEXT',
        'altIsAdvanced': 'INTEGER DEFAULT 0',
        'altDelayMinutes': 'INTEGER DEFAULT 0',
        'altDelaySeconds': 'INTEGER',
        // A turned-off alternative code and its settings (JSON), kept so
        // turning it on again in Edit offer shows them. Not used while off.
        'savedAlternative': 'TEXT',
      },
      'ussdCodes': {
        'offerName': 'TEXT',
        'usesBongaPoints': 'INTEGER DEFAULT 0',
        'fallbackCode': 'TEXT',
        'balanceCheckCode': 'TEXT',
        'bongaPointsPerTransaction': 'INTEGER DEFAULT 0',
        'isOneCall': 'INTEGER DEFAULT 0',
        // What the bundle really costs; the offer's amount is what the
        // customer pays. NULL: the same as the amount.
        'bundlePrice': 'INTEGER',
        // Bingwa (*180*) offers: what a customer who already bought this
        // offer today pays on top to get it again (Safaricom pays commission
        // only on the first). NULL or 0: repeats are sold as usual.
        'repeatFee': 'INTEGER',
      },
      'replies': {'targetOfferId': 'INTEGER'},
      'codeSignature': {
        'mightBeCompromised': 'INTEGER DEFAULT 0',
        'autoSwitch': 'INTEGER DEFAULT 0',
        'isActive': 'INTEGER DEFAULT 1',
      },
      'payments': {
        'plan_id': 'INTEGER DEFAULT -1',
        'amount': 'INTEGER DEFAULT 0',
        'payment_date': 'INTEGER DEFAULT 0',
        'type': "TEXT DEFAULT 'Offline'",
        'token_count': 'INTEGER DEFAULT 0',
      },
      'forwarded': {'paused': 'INTEGER DEFAULT 0'},
      'forwardingDevices': {
        'paused': 'INTEGER DEFAULT 0',
        // Per-destination forwarding transport; NULL (legacy) means online.
        'forwarding_transport': 'TEXT',
      },
      'clients': {'alternativePhoneNumber': 'TEXT'},
    }.entries) {
      for (final column in definition.value.entries) {
        await _addColumnIfMissing(db, definition.key, column.key, column.value);
      }
    }
    await _addForwardingJobTransportColumn(db);
    await db.execute('''
      INSERT OR IGNORE INTO forwardingDeliveryRetries
        (forwardingJobId, attempt, nextAttemptAt, acknowledged)
      SELECT forwardingJobId, 0, COALESCE(timeStamp, 0) + 30000, 0
      FROM transactions
      WHERE status = '${TransactionStatuses.forwardedPending}'
        AND forwardingJobId IS NOT NULL AND forwardingJobId != ''
        AND forwardingRecipientDeviceName IS NOT NULL
        AND forwardingRecipientDeviceName != ''
        AND forwardingSenderDeviceName IS NOT NULL
        AND forwardingSenderDeviceName != ''
        AND initialMessage IS NOT NULL AND initialMessage != ''
        AND COALESCE(awaitingTopUp, 0) = 0
        AND alternativeRequestCode IS NULL
        AND instr(COALESCE(ussdReply, ''), 'Receipt acknowledged by destination device') = 0
    ''');
    await db.execute('''
      UPDATE forwardingDeliveryRetries
      SET acknowledged = 1
      WHERE acknowledged = 0
        AND forwardingJobId IN (
          SELECT forwardingJobId
          FROM transactions
          WHERE status = '${TransactionStatuses.forwardedPending}'
            AND instr(
              COALESCE(ussdReply, ''),
              'Receipt acknowledged by destination device'
            ) > 0
        )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS safaricomTransactionMessages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        messageKey TEXT NOT NULL UNIQUE,
        body TEXT NOT NULL,
        smsTimestamp INTEGER NOT NULL,
        receivedAt INTEGER NOT NULL,
        resolvedAt INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS tasks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        code TEXT,
        taskName TEXT,
        taskAmount INTEGER,
        dialSim INTEGER,
        duration INTEGER,
        startDate INTEGER,
        timeOfDay TEXT,
        nextTaskDate INTEGER,
        offer TEXT,
        offerId INTEGER,
        offerVariantId INTEGER,
        amount INTEGER,
        number INTEGER,
        deleteAfterRunning INTEGER
      )
    ''');
    final taskColumns = await db.rawQuery('PRAGMA table_info(tasks)');
    final taskColumnNames = taskColumns
        .map((column) => column['name']?.toString())
        .whereType<String>()
        .toSet();
    for (final column in const ['offerId', 'offerVariantId']) {
      if (!taskColumnNames.contains(column)) {
        await db.execute('ALTER TABLE tasks ADD COLUMN $column INTEGER');
      }
    }
    await db.execute('''
      CREATE TABLE IF NOT EXISTS ussdCodeVariants (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ussdCodeId INTEGER,
        code TEXT,
        startTime TEXT,
        endTime TEXT,
        alternativeUssdCode TEXT,
        runAltOn TEXT,
        altIsAdvanced INTEGER DEFAULT 0,
        altDelayMinutes INTEGER DEFAULT 0,
        altDelaySeconds INTEGER
      )
    ''');
    final variantColumns = await db.rawQuery(
      'PRAGMA table_info(ussdCodeVariants)',
    );
    final variantColumnNames = variantColumns
        .map((column) => column['name']?.toString())
        .whereType<String>()
        .toSet();
    if (!variantColumnNames.contains('altDelayMinutes')) {
      await db.execute(
        'ALTER TABLE ussdCodeVariants ADD COLUMN altDelayMinutes INTEGER DEFAULT 0',
      );
    }
    if (!variantColumnNames.contains('altDelaySeconds')) {
      await db.execute(
        'ALTER TABLE ussdCodeVariants ADD COLUMN altDelaySeconds INTEGER',
      );
    }
    // NULL marks a legacy row. Once populated, it is never converted again.
    await db.execute('''
      UPDATE ussdCodeVariants
      SET altDelaySeconds = COALESCE(altDelayMinutes, 0) * 60
      WHERE altDelaySeconds IS NULL
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS forwardingConfirmations (
        forwardingJobId TEXT PRIMARY KEY,
        recipientDeviceName TEXT NOT NULL,
        transactionId TEXT,
        attempt INTEGER NOT NULL DEFAULT 0,
        nextAttemptAt INTEGER NOT NULL DEFAULT 0,
        resultStatus TEXT NOT NULL DEFAULT 'transaction-confirmed',
        requiredTopUp INTEGER,
        targetAmount INTEGER,
        claimedUntil INTEGER,
        onlineRejectedAt INTEGER,
        abandonedAt INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS incomingReceiptClaims (
        receiptCode TEXT PRIMARY KEY,
        localTransactionId INTEGER,
        state TEXT NOT NULL,
        updatedAt INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS forwardedSmsJobs (
        forwardingJobId TEXT PRIMARY KEY,
        sourceTransactionId TEXT,
        localTransactionId INTEGER,
        state TEXT NOT NULL,
        createdAt INTEGER NOT NULL,
        updatedAt INTEGER NOT NULL
      )
    ''');
    await _addInboundJobTransportColumn(db);
    // Devices paired for LAN forwarding. Identity is the pinned Ed25519
    // public key (fingerprint); device_name/device_id bind it to one BSAT
    // device. No secret is stored here: this device's private key is kept
    // wrapped by the Android Keystore in a no-backup file.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS lanPeers (
        fingerprint TEXT PRIMARY KEY,
        public_key TEXT NOT NULL,
        device_name TEXT NOT NULL,
        device_id TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL,
        paired_at INTEGER NOT NULL,
        revoked_at INTEGER,
        last_address TEXT,
        last_port INTEGER,
        last_connected_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS forwardingSubmissionClaims (
        forwardingJobId TEXT PRIMARY KEY,
        leaseExpiresAt INTEGER NOT NULL,
        claimToken TEXT
      )
    ''');
    await _addColumnIfMissing(
      db,
      'forwardingSubmissionClaims',
      'claimToken',
      'TEXT',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_transactions_transaction_id '
      'ON transactions(transactionId)',
    );
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_forwarding_devices_name '
      'ON forwardingDevices(device_name)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS alternativeJobs (
        forwardingJobId TEXT PRIMARY KEY,
        transactionId TEXT NOT NULL,
        localTransactionId INTEGER,
        state TEXT NOT NULL,
        ussdCode TEXT NOT NULL,
        isAdvanced INTEGER NOT NULL DEFAULT 0,
        smsMessage TEXT NOT NULL DEFAULT '',
        senderDeviceName TEXT NOT NULL DEFAULT '',
        recipientDeviceName TEXT NOT NULL DEFAULT '',
        resultStatus TEXT,
        ussdReply TEXT,
        resultDeliveryState TEXT NOT NULL DEFAULT 'none',
        resultAttempt INTEGER NOT NULL DEFAULT 0,
        resultNextAttemptAt INTEGER NOT NULL DEFAULT 0,
        executionStartedAt INTEGER,
        transport TEXT,
        createdAt INTEGER NOT NULL,
        updatedAt INTEGER NOT NULL
      )
    ''');
    final alternativeJobColumns = await db.rawQuery(
      'PRAGMA table_info(alternativeJobs)',
    );
    final existingAlternativeJobColumns = alternativeJobColumns
        .map((column) => column['name']?.toString())
        .whereType<String>()
        .toSet();
    for (final definition in const <String, String>{
      'resultDeliveryState': "TEXT NOT NULL DEFAULT 'none'",
      'resultAttempt': 'INTEGER NOT NULL DEFAULT 0',
      'resultNextAttemptAt': 'INTEGER NOT NULL DEFAULT 0',
      'executionStartedAt': 'INTEGER',
      // Transport the request arrived on; its result goes back the same
      // way. NULL (every job before LAN alternatives) is Online.
      'transport': 'TEXT',
      // A failed attempt is dialed again at retryAt instead of being
      // reported; retryAttempt counts those retries.
      'retryAttempt': 'INTEGER NOT NULL DEFAULT 0',
      'retryAt': 'INTEGER',
    }.entries) {
      if (!existingAlternativeJobColumns.contains(definition.key)) {
        await db.execute(
          'ALTER TABLE alternativeJobs ADD COLUMN '
          '${definition.key} ${definition.value}',
        );
      }
    }
    final transactionColumns = await db.rawQuery(
      'PRAGMA table_info(transactions)',
    );
    final existingTransactionColumns = transactionColumns
        .map((column) => column['name']?.toString())
        .whereType<String>()
        .toSet();
    if (!existingTransactionColumns
        .contains('alternativeConfirmationDelivered')) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN '
        'alternativeConfirmationDelivered INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!existingTransactionColumns.contains('alternativeQueueState')) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN alternativeQueueState TEXT',
      );
    }
    if (!existingTransactionColumns
        .contains('alternativeRequestSenderDeviceName')) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN '
        'alternativeRequestSenderDeviceName TEXT',
      );
    }
    await db.update(
      'transactions',
      {'alternativeQueueState': 'waiting'},
      where: 'alternativeQueueState IS NULL AND status = ? '
          'AND forwardingRecipientDeviceName IS NOT NULL '
          'AND alternativeRequestCode IS NOT NULL',
      whereArgs: ['transaction-alternative-delivery-pending'],
    );
    await db.update(
      'transactions',
      {'alternativeQueueState': 'active'},
      where: 'alternativeQueueState IS NULL AND status = ? '
          'AND forwardingRecipientDeviceName IS NOT NULL '
          'AND alternativeRequestCode IS NOT NULL',
      whereArgs: ['transaction-forwarded-pending'],
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_alternative_queue_recipient '
      'ON transactions(forwardingRecipientDeviceName, alternativeQueueState, status)',
    );
    await db.update(
      'alternativeJobs',
      {
        'resultDeliveryState': 'pending',
        'resultNextAttemptAt': 0,
      },
      where: 'resultDeliveryState = ? AND state IN (?, ?) '
          'AND resultStatus IS NOT NULL AND resultStatus != ? '
          'AND resultStatus NOT IN (?, ?) AND resultStatus != ?',
      whereArgs: [
        'none',
        'completed',
        'ambiguous',
        '',
        'successful-pending',
        'transaction-advanced-ussd',
        'unknown',
      ],
    );
    for (final column in const <String, String>{
      'resultStatus': "TEXT NOT NULL DEFAULT 'transaction-confirmed'",
      'requiredTopUp': 'INTEGER',
      'targetAmount': 'INTEGER',
      'claimedUntil': 'INTEGER',
      'onlineRejectedAt': 'INTEGER',
      'abandonedAt': 'INTEGER',
    }.entries) {
      try {
        await db.query('forwardingConfirmations',
            columns: [column.key], limit: 1);
      } catch (_) {
        await db.execute(
          'ALTER TABLE forwardingConfirmations ADD COLUMN '
          '${column.key} ${column.value}',
        );
      }
    }
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS ussdCodeVariants (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ussdCodeId INTEGER,
          code TEXT,
          startTime TEXT,
          endTime TEXT,
          alternativeUssdCode TEXT,
          runAltOn TEXT,
          altIsAdvanced INTEGER DEFAULT 0,
          altDelayMinutes INTEGER DEFAULT 0,
          altDelaySeconds INTEGER
        )
      ''');
    } catch (_) {}
  }

  /// Idempotent, unconditional backfill: copies legacy per-offer USSD data
  /// that still lives on `ussdCodes` (code / alternativeUssdCode / runAltOn /
  /// altIsAdvanced) into `ussdCodeVariants` for any `ussdCodes` row that has
  /// zero variants. Safe to call on every DB open and on every offer-list
  /// refresh:
  ///  - the INSERT is guarded with NOT EXISTS so it only ever fills in a
  ///    ussdCodes row that currently has zero variants, and never duplicates.
  ///  - the UPDATEs only ever touch NULL/empty fields, so they can't clobber
  ///    data a user has since edited via the app.
  /// This exists because onUpgrade (which used to run this same logic) is
  /// only invoked by sqflite when storedVersion < targetVersion - devices
  /// whose stored user_version was already stamped to/past the target by an
  /// earlier build never got this migration to run. New orphan rows can also
  /// be created live by CSV import (file_service.dart) and inbound FCM
  /// offer-edit pushes (firebase_messaging_service.dart), neither of which
  /// creates a matching ussdCodeVariants row - calling this again from the
  /// offers list refresh heals those within the same running session.
  Future<void> backfillOrphanedUssdCodeVariants([Database? dbOverride]) async {
    final db = dbOverride ?? await database;

    // Devices that originated from very old installs (e.g. v4.0.53) never
    // had startTime/endTime columns on ussdCodes at all (those were added at
    // a later intermediate schema, before offers moved to ussdCodeVariants).
    // Check up front rather than try-and-catch on every call: sqflite's
    // native layer logs a failed statement's error to the platform console
    // even when the Dart side catches it, so attempting a statement we
    // already know will fail on this device would spam the device log on
    // every single app start and offers-list refresh.
    bool hasLegacyStartEndTime = false;
    bool hasLegacyCode = false;

    try {
      final columns = await db.rawQuery('PRAGMA table_info(ussdCodes)');
      final columnNames = columns.map((c) => c['name']).toSet();

      hasLegacyStartEndTime =
          columnNames.contains('startTime') && columnNames.contains('endTime');

      hasLegacyCode = columnNames.contains('code');
    } catch (_) {}

    try {
      if (hasLegacyCode && hasLegacyStartEndTime) {
        await db.execute('''
      INSERT INTO ussdCodeVariants(
        ussdCodeId,
        code,
        startTime,
        endTime
      )
      SELECT
        id,
        code,
        startTime,
        endTime
      FROM ussdCodes u
      WHERE code IS NOT NULL
        AND code != ''
        AND NOT EXISTS (
          SELECT 1
          FROM ussdCodeVariants v
          WHERE v.ussdCodeId = u.id
        )
    ''');
      } else if (hasLegacyCode) {
        await db.execute('''
      INSERT INTO ussdCodeVariants(
        ussdCodeId,
        code
      )
      SELECT
        id,
        code
      FROM ussdCodes u
      WHERE code IS NOT NULL
        AND code != ''
        AND NOT EXISTS (
          SELECT 1
          FROM ussdCodeVariants v
          WHERE v.ussdCodeId = u.id
        )
    ''');
      }
    } catch (_) {}

    try {
      await db.execute('''
        UPDATE ussdCodeVariants
        SET alternativeUssdCode = (
          SELECT alternativeUssdCode FROM ussdCodes
          WHERE ussdCodes.id = ussdCodeVariants.ussdCodeId
        )
        WHERE alternativeUssdCode IS NULL OR alternativeUssdCode = ''
      ''');
    } catch (_) {}

    try {
      await db.execute('''
        UPDATE ussdCodeVariants
        SET runAltOn = (
          SELECT runAltOn FROM ussdCodes
          WHERE ussdCodes.id = ussdCodeVariants.ussdCodeId
        )
        WHERE runAltOn IS NULL OR runAltOn = ''
      ''');
    } catch (_) {}

    try {
      await db.execute('''
        UPDATE ussdCodeVariants
        SET altIsAdvanced = COALESCE((
          SELECT altIsAdvanced FROM ussdCodes
          WHERE ussdCodes.id = ussdCodeVariants.ussdCodeId
        ), 0)
        WHERE altIsAdvanced IS NULL
      ''');
    } catch (_) {}
  }

  Future<void> onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE transactions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        initialMessage TEXT,
        transactionId TEXT,
        number INTEGER,
        date TEXT,
        time TEXT,
        ussdDialed TEXT,
        ussdReply TEXT,
        amount INTEGER,
        smsDate TEXT,
        smsTime TEXT,
        status TEXT,
        simSubId INTEGER,
        source TEXT,
        timeStamp INTEGER,
        canRetry INTEGER,
        retryState TEXT NOT NULL DEFAULT 'ready',
        retryStartedAt INTEGER,
        retryClaimOwner TEXT,
        stalePendingRetries INTEGER,
        firstFailedTimeStamp INTEGER,
        forwardingJobId TEXT,
        forwardingSenderDeviceName TEXT,
        forwardingRecipientDeviceName TEXT,
        alternativeExecuteAt INTEGER,
        alternativeRequestCode TEXT,
        alternativeRequestIsAdvanced INTEGER,
        alternativeDeliveryNextAttemptAt INTEGER,
        alternativeConfirmationDelivered INTEGER NOT NULL DEFAULT 0,
        awaitingTopUp INTEGER NOT NULL DEFAULT 0,
        requiredTopUp INTEGER,
        targetAmount INTEGER,
        targetOfferId INTEGER,
        parentTransactionId INTEGER,
        topUpTransactionId TEXT
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS safaricomTransactionMessages (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        messageKey TEXT NOT NULL UNIQUE,
        body TEXT NOT NULL,
        smsTimestamp INTEGER NOT NULL,
        receivedAt INTEGER NOT NULL,
        resolvedAt INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE ussdCodes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        amount INTEGER,
        fromSim INTEGER,
        dialSim INTEGER,
        canRetry INTEGER,
        isAdvanced INTEGER,
        enabled INTEGER,
        usesBongaPoints INTEGER DEFAULT 0,
        fallbackCode TEXT,
        balanceCheckCode TEXT,
        bongaPointsPerTransaction INTEGER DEFAULT 0,
        isOneCall INTEGER DEFAULT 0,
        offerName TEXT,
        startTime TEXT,
        endTime TEXT
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS ussdCodeVariants (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ussdCodeId INTEGER,
        code TEXT,
        startTime TEXT,
        endTime TEXT,
        alternativeUssdCode TEXT,
        runAltOn TEXT,
        altIsAdvanced INTEGER DEFAULT 0,
        altDelayMinutes INTEGER DEFAULT 0,
        altDelaySeconds INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE tasks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        code TEXT,
        taskName TEXT,
        taskAmount INTEGER,
        dialSim INTEGER,
        duration INTEGER,
        startDate INTEGER,
        timeOfDay TEXT,
        nextTaskDate INTEGER,
        offer TEXT,
        offerId INTEGER,
        offerVariantId INTEGER,
        amount INTEGER,
        number INTEGER,
        deleteAfterRunning INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE replies (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        condition INTEGER,
        conditionAmount INTEGER,
        dialSim INTEGER,
        reply TEXT,
        amounts TEXT,
        targetOfferId INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE payments (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        till INTEGER,
        sim INTEGER,
        plan_id INTEGER DEFAULT -1,
        amount INTEGER DEFAULT 0,
        payment_date INTEGER DEFAULT 0,
        type TEXT DEFAULT 'subscription',
        token_count INTEGER DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE blacklist (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        number INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS forwarded (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        dialSim INTEGER,
        numberToReceive INTEGER,
        amounts TEXT,
        isActive INTEGER DEFAULT 1,
        simSlot INTEGER DEFAULT 1,
        paused INTEGER DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS processText (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        number INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS clients (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        firstName TEXT NOT NULL,
        lastName TEXT NOT NULL,
        phoneNumber TEXT NOT NULL UNIQUE,
        alternativePhoneNumber TEXT,
        createdAt INTEGER NOT NULL,
        lastBought INTEGER,
        noOfPurchases INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS whitelistedDevices (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        device_name TEXT NOT NULL,
        device_id TEXT NOT NULL,
        owner_email TEXT NOT NULL,
        user_id INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS forwardingDevices (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        device_name TEXT NOT NULL UNIQUE,
        device_id TEXT NOT NULL,
        owner_email TEXT NOT NULL,
        user_id INTEGER,
        amounts_to_forward TEXT,
        paused INTEGER DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS codeSignature (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ussdCodeId INTEGER,
        usdCode TEXT,
        acceptedProcedure TEXT,
        lastProcedure TEXT,
        importantSteps TEXT,
        mightBeCompromised INTEGER DEFAULT 0,
        autoSwitch INTEGER DEFAULT 0,
        isActive INTEGER DEFAULT 1
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS "custom codes" (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        pattern TEXT NOT NULL,
        transactionStatus TEXT NOT NULL,
        isCaseSensitive INTEGER DEFAULT 0
      )
    ''');

    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_clients_phone ON clients(phoneNumber)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_clients_name ON clients(firstName, lastName)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_clients_last_bought ON clients(lastBought)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_clients_purchases ON clients(noOfPurchases)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_whitelisted_devices_email ON whitelistedDevices(owner_email)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_whitelisted_devices_device_id ON whitelistedDevices(device_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_whitelisted_devices_user_id ON whitelistedDevices(user_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_forwarding_devices_email ON forwardingDevices(owner_email)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_forwarding_devices_device_id ON forwardingDevices(device_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_forwarding_devices_user_id ON forwardingDevices(user_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_custom_codes_pattern ON "custom codes"(pattern)',
    );
  }

  Future<void> onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion >= newVersion) {
      return;
    }

    // sqflite wraps onUpgrade in a version-change transaction; rethrowing
    // below rolls back this rebuild and the database-version update.
    if (oldVersion < 9) {
      try {
        await _rebuildWhitelistedDevices(db);
      } catch (error, stackTrace) {
        // Report which device_name values collide before sqflite rolls the
        // transaction back, so an operator can fix the records at the source.
        // Read-only and best-effort: it must never replace the original error.
        final duplicateDeviceNames = await _safeDuplicateDeviceNames(db);
        _logger.error(
          'Failed to rebuild whitelistedDevices during database upgrade',
          {
            'error': error,
            'stackTrace': stackTrace,
            if (duplicateDeviceNames.isNotEmpty)
              'duplicateDeviceNames': duplicateDeviceNames,
          },
        );
        rethrow;
      }
    }

    // Every statement below is individually try/catch-wrapped: some devices'
    // schema history predates these tables/columns in ways this linear
    // version-gated migration doesn't fully anticipate, and one unexpected
    // failure here must never prevent the rest of onUpgrade (in particular
    // ussdCodeVariants creation further down) from still running.
    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS whitelistedDevices (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          device_name TEXT NOT NULL,
          device_id TEXT NOT NULL,
          owner_email TEXT NOT NULL,
          user_id INTEGER
        )
      ''');
    } catch (_) {}

    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS clients (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          firstName TEXT NOT NULL,
          lastName TEXT NOT NULL,
          phoneNumber TEXT NOT NULL UNIQUE,
          alternativePhoneNumber TEXT,
          createdAt INTEGER NOT NULL,
          lastBought INTEGER,
          noOfPurchases INTEGER NOT NULL DEFAULT 0
        )
      ''');
    } catch (_) {}

    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS forwardingDevices (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          device_name TEXT NOT NULL UNIQUE,
          device_id TEXT NOT NULL,
          owner_email TEXT NOT NULL,
          user_id INTEGER,
          amounts_to_forward TEXT,
          paused INTEGER DEFAULT 0
        )
      ''');
    } catch (_) {}

    try {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS "custom codes" (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          pattern TEXT NOT NULL,
          transactionStatus TEXT NOT NULL,
          isCaseSensitive INTEGER DEFAULT 0
        )
      ''');
    } catch (_) {}

    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_custom_codes_pattern ON "custom codes"(pattern)',
      );
    } catch (_) {}

    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_clients_phone ON clients(phoneNumber)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_clients_name ON clients(firstName, lastName)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_clients_last_bought ON clients(lastBought)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_clients_purchases ON clients(noOfPurchases)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_whitelisted_devices_email ON whitelistedDevices(owner_email)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_whitelisted_devices_device_id ON whitelistedDevices(device_id)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_whitelisted_devices_user_id ON whitelistedDevices(user_id)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_forwarding_devices_email ON forwardingDevices(owner_email)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_forwarding_devices_device_id ON forwardingDevices(device_id)',
      );
    } catch (_) {}
    try {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_forwarding_devices_user_id ON forwardingDevices(user_id)',
      );
    } catch (_) {}

    try {
      await db.execute('''
      CREATE TABLE IF NOT EXISTS codeSignature (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ussdCodeId INTEGER,
        usdCode TEXT,
        acceptedProcedure TEXT,
        lastProcedure TEXT,
        importantSteps TEXT,
        mightBeCompromised INTEGER DEFAULT 0,
        autoSwitch INTEGER DEFAULT 0,
        isActive INTEGER DEFAULT 1
      )
    ''');
    } catch (_) {}

    try {
      await db.execute('''
      CREATE TABLE IF NOT EXISTS ussdCodeVariants (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ussdCodeId INTEGER,
        code TEXT,
        startTime TEXT,
        endTime TEXT,
        alternativeUssdCode TEXT,
        runAltOn TEXT,
        altIsAdvanced INTEGER DEFAULT 0
      )
    ''');
    } catch (_) {}

    await _addColumnIfMissing(
        db, 'ussdCodeVariants', 'alternativeUssdCode', 'TEXT');

    await _addColumnIfMissing(db, 'ussdCodeVariants', 'runAltOn', 'TEXT');

    await _addColumnIfMissing(
        db, 'ussdCodeVariants', 'altIsAdvanced', 'INTEGER DEFAULT 0');

    await _addColumnIfMissing(
        db, 'ussdCodeVariants', 'altDelayMinutes', 'INTEGER DEFAULT 0');

    await _addColumnIfMissing(
        db, 'ussdCodeVariants', 'altDelaySeconds', 'INTEGER');

    await _addColumnIfMissing(db, 'ussdCodes', 'offerName', 'TEXT');

    await _addColumnIfMissing(db, 'transactions', 'runOn', 'TEXT');

    await _addColumnIfMissing(
        db, 'transactions', 'firstFailedTimeStamp', 'INTEGER');
    await _addColumnIfMissing(
        db, 'transactions', 'alternativeExecuteAt', 'INTEGER');
    await _addColumnIfMissing(db, 'transactions', 'targetOfferId', 'INTEGER');
    await _addColumnIfMissing(db, 'replies', 'targetOfferId', 'INTEGER');

    // Legacy ussdCodes -> ussdCodeVariants data copy now lives in
    // backfillOrphanedUssdCodeVariants(), called unconditionally from
    // _initDatabase() and from the offers list refresh - it's a strict
    // superset of what used to run here (idempotent, not tied to whether
    // onUpgrade fires at all), so it's not duplicated in this callback.

    if (oldVersion < 9) {
      await _addColumnIfMissing(
          db, 'ussdCodes', 'usesBongaPoints', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(db, 'ussdCodes', 'fallbackCode', 'TEXT');

      await _addColumnIfMissing(db, 'ussdCodes', 'balanceCheckCode', 'TEXT');

      await _addColumnIfMissing(
          db, 'ussdCodes', 'bongaPointsPerTransaction', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(
          db, 'codeSignature', 'mightBeCompromised', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(
          db, 'codeSignature', 'autoSwitch', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(
          db, 'codeSignature', 'isActive', 'INTEGER DEFAULT 1');

      await _addColumnIfMissing(
          db, 'payments', 'plan_id', 'INTEGER DEFAULT -1');

      await _addColumnIfMissing(db, 'payments', 'amount', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(
          db, 'payments', 'payment_date', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(
          db, 'payments', 'type', 'TEXT DEFAULT "Offline"');

      await _addColumnIfMissing(
          db, 'payments', 'token_count', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(db, 'forwarded', 'paused', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(
          db, 'forwardingDevices', 'paused', 'INTEGER DEFAULT 0');

      await _addColumnIfMissing(
          db, 'clients', 'alternativePhoneNumber', 'TEXT');

      try {
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_forwarding_devices_name ON forwardingDevices(device_name)',
        );
      } catch (_) {}
    }

    if (oldVersion < 10) {
      await _addColumnIfMissing(
          db, 'clients', 'alternativePhoneNumber', 'TEXT');
    }
  }

  Future<void> _rebuildWhitelistedDevices(Database db) async {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('whitelistedDevices', 'whitelistedDevices_new')",
    );
    final tableNames =
        tables.map((row) => row['name']).whereType<String>().toSet();
    var hasOriginalTable = tableNames.contains('whitelistedDevices');
    final hasTemporaryTable = tableNames.contains('whitelistedDevices_new');

    if (hasTemporaryTable) {
      final rowCounts = await db.rawQuery(
        'SELECT COUNT(*) AS rowCount FROM whitelistedDevices_new',
      );
      final temporaryRowCount = rowCounts.single['rowCount'] as int;

      if (!hasOriginalTable) {
        await db.execute(
          'ALTER TABLE whitelistedDevices_new RENAME TO whitelistedDevices',
        );
        hasOriginalTable = true;
      } else if (temporaryRowCount == 0) {
        await db.execute('DROP TABLE whitelistedDevices_new');
      } else {
        throw StateError(
          'Cannot safely recover non-empty whitelistedDevices_new while '
          'whitelistedDevices also exists; both tables were preserved.',
        );
      }
    }

    if (!hasOriginalTable) {
      await db.execute('''
        CREATE TABLE whitelistedDevices (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          device_name TEXT NOT NULL,
          device_id TEXT NOT NULL,
          owner_email TEXT NOT NULL,
          user_id INTEGER
        )
      ''');
    }

    await db.execute('''
      CREATE TABLE whitelistedDevices_new (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        device_name TEXT NOT NULL UNIQUE,
        device_id TEXT NOT NULL,
        owner_email TEXT NOT NULL,
        user_id INTEGER
      )
    ''');
    await db.execute('''
      INSERT INTO whitelistedDevices_new
        (id, device_name, device_id, owner_email, user_id)
      SELECT id, device_name, device_id, owner_email, user_id
      FROM whitelistedDevices
    ''');
    await db.execute('DROP TABLE whitelistedDevices');
    await db.execute(
      'ALTER TABLE whitelistedDevices_new RENAME TO whitelistedDevices',
    );
    await db.execute(
      'CREATE INDEX idx_whitelisted_devices_email '
      'ON whitelistedDevices(owner_email)',
    );
    await db.execute(
      'CREATE INDEX idx_whitelisted_devices_device_id '
      'ON whitelistedDevices(device_id)',
    );
    await db.execute(
      'CREATE INDEX idx_whitelisted_devices_user_id '
      'ON whitelistedDevices(user_id)',
    );
  }

  /// Returns the `whitelistedDevices.device_name` values that occur more than
  /// once, formatted as `<name> (x<count>)`, ordered by name.
  ///
  /// Read-only: rows are never deleted, merged, or rewritten here. The rebuild
  /// still fails through the normal UNIQUE constraint error so sqflite rolls
  /// the whole upgrade back; this only reports the conflicting values so the
  /// failure is actionable instead of a bare `UNIQUE constraint failed` string.
  Future<List<String>> findDuplicateDeviceNames(
    DatabaseExecutor db,
  ) async {
    final rows = await db.rawQuery(
      "SELECT device_name, COUNT(*) AS occurrences "
      'FROM whitelistedDevices '
      'GROUP BY device_name '
      'HAVING COUNT(*) > 1 '
      'ORDER BY device_name',
    );
    return rows.map((row) {
      final deviceName = row['device_name']?.toString() ?? '<null>';
      final occurrences = row['occurrences'];
      return '$deviceName (x$occurrences)';
    }).toList();
  }

  /// Best-effort wrapper for [findDuplicateDeviceNames] used from the migration
  /// failure path: the transaction may already have dropped the table, and a
  /// diagnostic failure must never mask the original migration error.
  Future<List<String>> _safeDuplicateDeviceNames(
    DatabaseExecutor db,
  ) async {
    try {
      return await findDuplicateDeviceNames(db);
    } catch (_) {
      return const <String>[];
    }
  }

  Future<int> insertStuff(Map<String, dynamic> row, String table) async {
    final db = await database;
    return db.insert(table, _withTransactionReply(row, table, inserting: true));
  }

  /// Every transaction keeps a reply: a missing or blank `ussdReply` written
  /// to `transactions` is replaced by a readable fallback for its status.
  static Map<String, dynamic> _withTransactionReply(
    Map<String, dynamic> row,
    String table, {
    required bool inserting,
  }) {
    if (table != 'transactions') return row;
    if (!inserting && !row.containsKey('ussdReply')) return row;
    final reply = row['ussdReply'];
    if (reply != null && reply.toString().trim().isNotEmpty) return row;
    return {
      ...row,
      'ussdReply': transactionReplyOrFallback(reply, row['status']),
    };
  }

  /// Raw `forwarding_transport` stored on the forwarding device row matching
  /// both [deviceId] and [deviceName] (unique), or null when none is stored.
  /// Throws when the row does not exist or cannot be read, so a failed read
  /// is never mistaken for a missing (legacy) preference.
  Future<Object?> getForwardingTransportPreference({
    required String deviceId,
    required String deviceName,
  }) async {
    final db = await database;
    final rows = await db.query(
      'forwardingDevices',
      where: 'device_id = ? AND device_name = ?',
      whereArgs: [deviceId, deviceName],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw StateError('Forwarding device not found');
    }
    return rows.single['forwarding_transport'];
  }

  /// Confirms that [deviceName] is a whitelisted device with no forwarding
  /// device record: exactly one `whitelistedDevices` row has this name, its
  /// ID is [deviceId], and no `forwardingDevices` row has this ID or name.
  /// Throws otherwise, so a renamed, duplicated or unidentifiable destination
  /// is never treated as whitelist-only.
  Future<void> verifyWhitelistOnlyDestination({
    required String deviceId,
    required String deviceName,
  }) async {
    if (deviceId.trim().isEmpty || deviceName.trim().isEmpty) {
      throw StateError('Whitelisted device identity is incomplete');
    }
    final db = await database;
    await db.transaction((txn) async {
      final forwarding = await txn.query(
        'forwardingDevices',
        columns: ['id'],
        where: 'device_id = ? OR device_name = ?',
        whereArgs: [deviceId, deviceName],
        limit: 1,
      );
      if (forwarding.isNotEmpty) {
        throw StateError('Device has a forwarding device record');
      }
      final whitelisted = await txn.query(
        'whitelistedDevices',
        columns: ['device_id'],
        where: 'device_name = ?',
        whereArgs: [deviceName],
      );
      if (whitelisted.length != 1 ||
          whitelisted.single['device_id']?.toString() != deviceId) {
        throw StateError('Whitelisted device is not uniquely identified');
      }
    });
  }

  /// Stores [transport] on the single forwarding device row matching both
  /// [deviceId] and [deviceName]. Returns the number of rows updated.
  Future<int> setForwardingTransportPreference({
    required String deviceId,
    required String deviceName,
    required String transport,
  }) async {
    final db = await database;
    return db.update(
      'forwardingDevices',
      {'forwarding_transport': transport},
      where: 'device_id = ? AND device_name = ?',
      whereArgs: [deviceId, deviceName],
    );
  }

  /// All LAN pairing records (trusted and revoked).
  Future<List<Map<String, dynamic>>> getLanPeers() async {
    final db = await database;
    return db.query('lanPeers', orderBy: 'device_name ASC');
  }

  Future<Map<String, dynamic>?> getLanPeer(String fingerprint) async {
    final db = await database;
    final rows = await db.query(
      'lanPeers',
      where: 'fingerprint = ?',
      whereArgs: [fingerprint],
      limit: 1,
    );
    return rows.firstOrNull;
  }

  /// Pairing records bound to [deviceName], any status.
  Future<List<Map<String, dynamic>>> getLanPeersForDevice(
    String deviceName,
  ) async {
    final db = await database;
    return db.query(
      'lanPeers',
      where: 'device_name = ?',
      whereArgs: [deviceName],
    );
  }

  /// Stores a completed pairing. A BSAT device is bound to at most one key:
  /// older records for the same device name (an earlier installation) are
  /// removed in the same transaction.
  Future<void> saveLanPeer(Map<String, dynamic> row) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete(
        'lanPeers',
        where: 'device_name = ? AND fingerprint != ?',
        whereArgs: [row['device_name'], row['fingerprint']],
      );
      await txn.insert(
        'lanPeers',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  /// Marks a pairing revoked. Every later session with that key is refused.
  Future<int> revokeLanPeer(String fingerprint,
      {required int revokedAt}) async {
    final db = await database;
    return db.update(
      'lanPeers',
      {'status': 'revoked', 'revoked_at': revokedAt},
      where: 'fingerprint = ?',
      whereArgs: [fingerprint],
    );
  }

  Future<int> removeLanPeer(String fingerprint) async {
    final db = await database;
    return db.delete(
      'lanPeers',
      where: 'fingerprint = ?',
      whereArgs: [fingerprint],
    );
  }

  Future<int> clearLanPeers() async {
    final db = await database;
    return db.delete('lanPeers');
  }

  /// Records an authenticated connection. The address is a routing hint only.
  Future<void> recordLanPeerConnection(
    String fingerprint, {
    required String address,
    int? port,
    required int connectedAt,
  }) async {
    final db = await database;
    await db.update(
      'lanPeers',
      {
        'last_address': address,
        if (port != null) 'last_port': port,
        'last_connected_at': connectedAt,
      },
      where: "fingerprint = ? AND status = 'trusted'",
      whereArgs: [fingerprint],
    );
  }

  /// Validates and atomically replaces the local whitelist cache.
  ///
  /// The backend response contract is only known to require the fields that
  /// are non-null in the current SQLite schema. Backend-only fields, including
  /// a possible `id`, are intentionally not copied into the local row.
  Future<List<Map<String, dynamic>>?> refreshWhitelistedDevices(
    dynamic responseData, {
    Database? databaseOverride,
  }) async {
    final devices = _validateWhitelistedDevicesResponse(responseData);
    if (devices == null) return null;

    final db = databaseOverride ?? await database;
    try {
      await db.transaction((txn) async {
        await replaceWhitelistedDevicesInTransaction(txn, devices);
      });
      _logger.info('Whitelisted device cache refreshed', {
        'deviceCount': devices.length,
      });
      return devices;
    } catch (error, stackTrace) {
      _logger.error('Whitelisted device cache replacement failed', {
        'deviceCount': devices.length,
        'error': error,
        'stackTrace': stackTrace,
      });
      return null;
    }
  }

  /// Replaces the whitelist rows using the caller's transaction.
  ///
  /// This method deliberately does not catch database errors. The enclosing
  /// transaction must see the error so that deletion and prior inserts roll
  /// back together.
  Future<void> replaceWhitelistedDevicesInTransaction(
    DatabaseExecutor txn,
    List<Map<String, dynamic>> devices,
  ) async {
    await txn.delete('whitelistedDevices');
    for (final device in devices) {
      await txn.insert('whitelistedDevices', device);
    }
  }

  List<Map<String, dynamic>>? _validateWhitelistedDevicesResponse(
    dynamic responseData,
  ) {
    if (responseData is! Map) {
      _logger.warn('Malformed whitelisted device response', {
        'reason': 'response data is not an object',
      });
      return null;
    }

    final rawDevices = responseData['devices'];
    if (rawDevices is! List) {
      _logger.warn('Malformed whitelisted device response', {
        'reason': 'devices is not a collection',
      });
      return null;
    }

    final devices = <Map<String, dynamic>>[];
    final names = <String>{};
    for (var index = 0; index < rawDevices.length; index++) {
      final rawDevice = rawDevices[index];
      if (rawDevice is! Map) {
        _logger.warn('Malformed whitelisted device response', {
          'reason': 'collection item is not an object',
          'index': index,
        });
        return null;
      }

      final deviceName = rawDevice['device_name'];
      final deviceId = rawDevice['device_id'];
      final ownerEmail = rawDevice['owner_email'];
      final userId = rawDevice['user_id'];
      if (deviceName is! String ||
          deviceName.isEmpty ||
          deviceId is! String ||
          deviceId.isEmpty ||
          ownerEmail is! String ||
          ownerEmail.isEmpty ||
          (userId != null && userId is! int)) {
        _logger.warn('Malformed whitelisted device response', {
          'reason': 'required field has an invalid value',
          'index': index,
        });
        return null;
      }

      if (!names.add(deviceName)) {
        _logger.warn('Duplicate whitelisted device name detected', {
          'duplicateCount': 1,
        });
        return null;
      }

      devices.add({
        'device_name': deviceName,
        'device_id': deviceId,
        'owner_email': ownerEmail,
        'user_id': userId,
      });
    }

    return devices;
  }

  Future<bool> reserveAlternativeJob(Map<String, dynamic> row) async {
    final db = await database;
    final insertedId = await db.insert(
      'alternativeJobs',
      row,
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return insertedId != -1;
  }

  Future<Map<String, dynamic>> claimIncomingMpesaReceipt(
    String receiptCode,
  ) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    return db.transaction((txn) async {
      final transactions = await txn.query(
        'transactions',
        columns: ['id'],
        where: 'transactionId = ?',
        whereArgs: [receiptCode],
        orderBy: 'id ASC',
        limit: 1,
      );
      if (transactions.isNotEmpty) {
        final transactionId =
            int.tryParse(transactions.first['id']?.toString() ?? '');
        await txn.insert(
          'incomingReceiptClaims',
          {
            'receiptCode': receiptCode,
            'localTransactionId': transactionId,
            'state': 'completed',
            'updatedAt': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        return {
          'claimed': false,
          'localTransactionId': transactionId,
          'state': 'completed',
        };
      }

      final claims = await txn.query(
        'incomingReceiptClaims',
        where: 'receiptCode = ?',
        whereArgs: [receiptCode],
        limit: 1,
      );
      if (claims.isNotEmpty) {
        return {
          'claimed': false,
          'localTransactionId': int.tryParse(
            claims.first['localTransactionId']?.toString() ?? '',
          ),
          'state': claims.first['state'],
        };
      }

      final insertedId = await txn.insert(
        'incomingReceiptClaims',
        {
          'receiptCode': receiptCode,
          'state': 'processing',
          'updatedAt': now,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      return {
        'claimed': insertedId != -1,
        'localTransactionId': null,
        'state': 'processing',
      };
    });
  }

  /// A `processing` receipt claim older than this belongs to a run that
  /// stopped (the app was killed, or it failed) before it saved a
  /// transaction.
  static const Duration incomingReceiptProcessingLease = Duration(minutes: 10);

  /// Readies [receiptCode] for a retry from Check transactions, whose
  /// message has no transaction and none deleted from History. The receipt
  /// claim from its first run would otherwise make every retry return
  /// without doing anything. Removes the claim when that run stopped (a
  /// `processing` claim older than [incomingReceiptProcessingLease]) or saved
  /// no transaction that still exists. Returns false while the claim must
  /// stand: a run may still be processing the message, or its transaction
  /// exists.
  Future<bool> prepareIncomingReceiptRetry(
    String receiptCode, {
    DateTime? now,
  }) async {
    final code = receiptCode.trim().toUpperCase();
    if (code.isEmpty) return true;
    final db = await database;
    final at = (now ?? DateTime.now()).millisecondsSinceEpoch;
    return db.transaction((txn) async {
      final claims = await txn.query(
        'incomingReceiptClaims',
        where: 'receiptCode = ?',
        whereArgs: [code],
        limit: 1,
      );
      if (claims.isEmpty) return true;
      final claim = claims.first;
      if (claim['state'] == 'processing') {
        final updatedAt = int.tryParse(claim['updatedAt']?.toString() ?? '');
        if (updatedAt != null &&
            at - updatedAt < incomingReceiptProcessingLease.inMilliseconds) {
          return false;
        }
      } else {
        final localId =
            int.tryParse(claim['localTransactionId']?.toString() ?? '');
        if (localId != null) {
          final rows = await txn.query(
            'transactions',
            columns: ['id'],
            where: 'id = ?',
            whereArgs: [localId],
            limit: 1,
          );
          if (rows.isNotEmpty) return false;
        }
      }
      await txn.delete(
        'incomingReceiptClaims',
        where: 'receiptCode = ?',
        whereArgs: [code],
      );
      return true;
    });
  }

  Future<void> completeIncomingMpesaReceipt(
    String receiptCode, {
    int? localTransactionId,
  }) async {
    final db = await database;
    final updated = await db.update(
      'incomingReceiptClaims',
      {
        'localTransactionId': localTransactionId,
        'state': 'completed',
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'receiptCode = ?',
      whereArgs: [receiptCode],
    );
    if (updated != 1) {
      throw StateError('No receipt claim exists for $receiptCode');
    }
  }

  Future<Map<String, dynamic>> ensureForwardingIdentity({
    required int transactionId,
    required String candidateForwardingJobId,
    required String candidateRecipientDeviceName,
    required String candidateSenderDeviceName,
    String? candidateForwardingTransport,
  }) async {
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'transactions',
        columns: [
          'id',
          'forwardingJobId',
          'forwardingRecipientDeviceName',
          'forwardingSenderDeviceName',
          'forwardingTransport',
        ],
        where: 'id = ?',
        whereArgs: [transactionId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('Transaction $transactionId does not exist');
      }
      final current = rows.first;
      final existingJobId = current['forwardingJobId']?.toString() ?? '';
      final existingRecipient =
          current['forwardingRecipientDeviceName']?.toString() ?? '';
      final existingSender =
          current['forwardingSenderDeviceName']?.toString() ?? '';
      final values = <String, dynamic>{
        if (existingJobId.isEmpty) 'forwardingJobId': candidateForwardingJobId,
        if (existingRecipient.isEmpty)
          'forwardingRecipientDeviceName': candidateRecipientDeviceName,
        if (existingSender.isEmpty)
          'forwardingSenderDeviceName': candidateSenderDeviceName,
        // The job's route is established together with its recipient. A row
        // that already has a recipient keeps its persisted transport, so an
        // existing job is never rerouted by a later preference change.
        if (existingRecipient.isEmpty && candidateForwardingTransport != null)
          'forwardingTransport': candidateForwardingTransport,
      };
      if (values.isNotEmpty) {
        await txn.update(
          'transactions',
          values,
          where: 'id = ?',
          whereArgs: [transactionId],
        );
      }
      final updatedRows = await txn.query(
        'transactions',
        columns: [
          'forwardingJobId',
          'forwardingRecipientDeviceName',
          'forwardingSenderDeviceName',
          'forwardingTransport',
        ],
        where: 'id = ?',
        whereArgs: [transactionId],
        limit: 1,
      );
      return updatedRows.single;
    });
  }

  /// [transport] is the transport the job arrived over (`online` for FCM,
  /// `lan` for an authenticated LAN session). It is recorded with the first
  /// claim only; a later delivery of the same job never changes it.
  Future<Map<String, dynamic>> claimForwardedSmsJob({
    required String forwardingJobId,
    String? sourceTransactionId,
    String transport = 'online',
  }) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    return db.transaction((txn) async {
      final existingClaims = await txn.query(
        'forwardedSmsJobs',
        where: 'forwardingJobId = ?',
        whereArgs: [forwardingJobId],
        limit: 1,
      );
      if (existingClaims.isNotEmpty) {
        final existingSourceTransactionId =
            existingClaims.first['sourceTransactionId']?.toString() ?? '';
        if (sourceTransactionId != null &&
            sourceTransactionId.isNotEmpty &&
            existingSourceTransactionId.isNotEmpty &&
            sourceTransactionId != existingSourceTransactionId) {
          return {
            'claimed': false,
            'localTransactionId': int.tryParse(
              existingClaims.first['localTransactionId']?.toString() ?? '',
            ),
            'sourceTransactionId': existingSourceTransactionId,
            'state': 'identifier_mismatch',
          };
        }
        return {
          'claimed': false,
          'localTransactionId': int.tryParse(
            existingClaims.first['localTransactionId']?.toString() ?? '',
          ),
          'sourceTransactionId': existingSourceTransactionId,
          'state': existingClaims.first['state'],
        };
      }

      final existingTransactions = await txn.query(
        'transactions',
        columns: ['id'],
        where: 'forwardingJobId = ?',
        whereArgs: [forwardingJobId],
        orderBy: 'id ASC',
        limit: 1,
      );
      final existingTransactionId = existingTransactions.isEmpty
          ? null
          : int.tryParse(existingTransactions.first['id']?.toString() ?? '');
      if (existingTransactionId != null) {
        await txn.insert(
          'forwardedSmsJobs',
          {
            'forwardingJobId': forwardingJobId,
            'sourceTransactionId': sourceTransactionId,
            'localTransactionId': existingTransactionId,
            'state': 'completed',
            'transport': transport,
            'createdAt': now,
            'updatedAt': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        return {
          'claimed': false,
          'localTransactionId': existingTransactionId,
          'state': 'completed',
        };
      }

      final insertedId = await txn.insert(
        'forwardedSmsJobs',
        {
          'forwardingJobId': forwardingJobId,
          'sourceTransactionId': sourceTransactionId,
          'state': 'executing',
          'transport': transport,
          'createdAt': now,
          'updatedAt': now,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      return {
        'claimed': insertedId != -1,
        'localTransactionId': null,
        'state': 'executing',
      };
    });
  }

  /// The transport a received job arrived over: the `transport` of its
  /// `forwardedSmsJobs` claim. Null when no claim exists (a job received
  /// before claims, or by a path without one; those arrived over the
  /// Internet). Any other stored value is returned as is.
  Future<String?> getInboundForwardingTransport(String forwardingJobId) async {
    final db = await database;
    final rows = await db.query(
      'forwardedSmsJobs',
      columns: ['transport'],
      where: 'forwardingJobId = ?',
      whereArgs: [forwardingJobId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.single['transport']?.toString() ?? '';
  }

  Future<void> completeForwardedSmsJob(
    String forwardingJobId, {
    int? localTransactionId,
  }) async {
    final db = await database;
    final updated = await db.update(
      'forwardedSmsJobs',
      {
        'localTransactionId': localTransactionId,
        'state': 'completed',
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'forwardingJobId = ?',
      whereArgs: [forwardingJobId],
    );
    if (updated != 1) {
      throw StateError('No forwarding job claim exists for $forwardingJobId');
    }
  }

  Future<int> recordForwardingReceiptAcknowledgement({
    required int transactionId,
    required String forwardingJobId,
    required String note,
  }) async {
    final db = await database;
    return db.rawUpdate(
      '''
      UPDATE transactions
      SET ussdReply = CASE
        WHEN instr(COALESCE(ussdReply, ''), ?) > 0 THEN ussdReply
        WHEN COALESCE(ussdReply, '') = '' THEN ?
        ELSE ussdReply || char(10) || '•' || char(10) || ?
      END
      WHERE id = ? AND forwardingJobId = ? AND status = ?
      ''',
      [
        note,
        note,
        note,
        transactionId,
        forwardingJobId,
        TransactionStatuses.forwardedPending,
      ],
    );
  }

  Future<bool> acknowledgeForwardingDeliveryIfMatches({
    required String forwardingJobId,
    required String transactionRowId,
    required String receivedSenderDeviceName,
    required String receivedRecipientDeviceName,
    required String localDeviceName,
  }) async {
    final transactionId = int.tryParse(transactionRowId.trim());
    if (forwardingJobId.trim().isEmpty ||
        transactionId == null ||
        transactionId <= 0) {
      return false;
    }

    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'transactions',
        where: 'id = ? AND forwardingJobId = ?',
        whereArgs: [transactionId, forwardingJobId.trim()],
        limit: 1,
      );
      if (rows.length != 1) return false;

      final transaction = rows.single;
      final persistedSender =
          transaction['forwardingSenderDeviceName']?.toString().trim() ?? '';
      if (!isMatchingForwardingReceipt(
        expectedJobId: transaction['forwardingJobId']?.toString() ?? '',
        receivedJobId: forwardingJobId,
        expectedTransactionId: transaction['id']?.toString() ?? '',
        receivedTransactionId: transactionRowId,
        expectedRecipientDeviceName:
            transaction['forwardingRecipientDeviceName']?.toString() ?? '',
        receivedSenderDeviceName: receivedSenderDeviceName,
        expectedSenderDeviceName:
            persistedSender.isEmpty ? localDeviceName : persistedSender,
        receivedRecipientDeviceName: receivedRecipientDeviceName,
      )) {
        return false;
      }

      const receiptNote = 'Receipt acknowledged by destination device';
      if (transaction['status'] == TransactionStatuses.forwardedPending ||
          transaction['status'] == TransactionStatuses.error) {
        await txn.rawUpdate(
          '''
          UPDATE transactions
          SET status = ?, ussdReply = CASE
            WHEN instr(COALESCE(ussdReply, ''), ?) > 0 THEN ussdReply
            WHEN COALESCE(ussdReply, '') = '' THEN ?
            ELSE ussdReply || char(10) || '•' || char(10) || ?
          END
          WHERE id = ? AND forwardingJobId = ? AND status IN (?, ?)
          ''',
          [
            TransactionStatuses.forwardedPending,
            receiptNote,
            receiptNote,
            receiptNote,
            transactionId,
            forwardingJobId.trim(),
            TransactionStatuses.forwardedPending,
            TransactionStatuses.error,
          ],
        );
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      await txn.insert(
        'forwardingDeliveryRetries',
        {
          'forwardingJobId': forwardingJobId.trim(),
          'attempt': 0,
          'nextAttemptAt': now,
          'acknowledged': 1,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await txn.update(
        'forwardingDeliveryRetries',
        {'acknowledged': 1},
        where: 'forwardingJobId = ?',
        whereArgs: [forwardingJobId.trim()],
      );
      return true;
    });
  }

  Future<int> markForwardingSubmissionFailedIfUnacknowledged({
    required int transactionId,
    required String forwardingJobId,
    required String reply,
  }) async {
    final db = await database;
    return db.rawUpdate(
      '''
      UPDATE transactions
      SET status = ?, ussdReply = ?
      WHERE id = ? AND forwardingJobId = ? AND status = ?
        AND instr(
          COALESCE(ussdReply, ''),
          'Receipt acknowledged by destination device'
        ) = 0
        AND NOT EXISTS (
          SELECT 1 FROM forwardingDeliveryRetries
          WHERE forwardingJobId = ? AND acknowledged = 1
        )
      ''',
      [
        TransactionStatuses.error,
        reply,
        transactionId,
        forwardingJobId,
        TransactionStatuses.forwardedPending,
        forwardingJobId,
      ],
    );
  }

  Future<bool> claimForwardingSubmission(
    String forwardingJobId, {
    required int now,
    required int leaseExpiresAt,
    String? claimToken,
  }) async {
    final db = await database;
    final token = claimToken ??
        '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';
    return db.transaction((txn) async {
      final existing = await txn.query(
        'forwardingSubmissionClaims',
        columns: ['leaseExpiresAt'],
        where: 'forwardingJobId = ?',
        whereArgs: [forwardingJobId],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final expiresAt = int.tryParse(
              existing.first['leaseExpiresAt']?.toString() ?? '',
            ) ??
            0;
        if (expiresAt > now) return false;
        return await txn.update(
              'forwardingSubmissionClaims',
              {'leaseExpiresAt': leaseExpiresAt, 'claimToken': token},
              where: 'forwardingJobId = ? AND leaseExpiresAt <= ?',
              whereArgs: [forwardingJobId, now],
            ) ==
            1;
      }

      final insertedId = await txn.insert(
        'forwardingSubmissionClaims',
        {
          'forwardingJobId': forwardingJobId,
          'leaseExpiresAt': leaseExpiresAt,
          'claimToken': token,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      return insertedId != -1;
    });
  }

  Future<void> releaseForwardingSubmission(
    String forwardingJobId, {
    String? claimToken,
  }) async {
    final db = await database;
    await db.delete(
      'forwardingSubmissionClaims',
      where: claimToken == null
          ? 'forwardingJobId = ?'
          : 'forwardingJobId = ? AND claimToken = ?',
      whereArgs: claimToken == null
          ? [forwardingJobId]
          : [forwardingJobId, claimToken],
    );
  }

  Future<bool> renewForwardingSubmission(
    String forwardingJobId, {
    required String claimToken,
    required int leaseExpiresAt,
  }) async {
    final db = await database;
    return await db.update(
          'forwardingSubmissionClaims',
          {'leaseExpiresAt': leaseExpiresAt},
          where: 'forwardingJobId = ? AND claimToken = ?',
          whereArgs: [forwardingJobId, claimToken],
        ) ==
        1;
  }

  Future<void> scheduleForwardingDeliveryRetry(
    String forwardingJobId, {
    required int attempt,
    required int nextAttemptAt,
    String? lastFailure,
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert(
        'forwardingDeliveryRetries',
        {
          'forwardingJobId': forwardingJobId,
          'attempt': attempt,
          'nextAttemptAt': nextAttemptAt,
          'acknowledged': 0,
          'lastFailure': lastFailure,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await txn.update(
        'forwardingDeliveryRetries',
        {
          'attempt': attempt,
          'nextAttemptAt': nextAttemptAt,
          'lastFailure': lastFailure,
        },
        where: 'forwardingJobId = ? AND acknowledged = 0',
        whereArgs: [forwardingJobId],
      );
    });
  }

  Future<List<Map<String, dynamic>>> dueForwardingDeliveryRetries(
      int now) async {
    final db = await database;
    return db.rawQuery('''
      SELECT r.*, t.id AS transactionRowId, t.initialMessage, t.transactionId,
             t.forwardingRecipientDeviceName, t.forwardingSenderDeviceName,
             t.forwardingTransport
      FROM forwardingDeliveryRetries r
      JOIN transactions t ON t.forwardingJobId = r.forwardingJobId
      WHERE r.acknowledged = 0 AND r.attempt < ?
        AND r.nextAttemptAt <= ?
        AND t.status = ? AND COALESCE(t.awaitingTopUp, 0) = 0
        AND t.alternativeRequestCode IS NULL
        AND t.initialMessage IS NOT NULL AND t.initialMessage != ''
        AND t.forwardingRecipientDeviceName IS NOT NULL
        AND t.forwardingRecipientDeviceName != ''
        AND t.forwardingSenderDeviceName IS NOT NULL
        AND t.forwardingSenderDeviceName != ''
    ''', [
      maxForwardingDeliveryRetries,
      now,
      TransactionStatuses.forwardedPending,
    ]);
  }

  /// True when the destination's receipt for [forwardingJobId] was accepted
  /// (see [acknowledgeForwardingDeliveryIfMatches]).
  Future<bool> isForwardingDeliveryAcknowledged(String forwardingJobId) async {
    final db = await database;
    final rows = await db.query(
      'forwardingDeliveryRetries',
      columns: ['acknowledged'],
      where: 'forwardingJobId = ? AND acknowledged = 1',
      whereArgs: [forwardingJobId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> acknowledgeForwardingDelivery(String forwardingJobId) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.insert(
        'forwardingDeliveryRetries',
        {
          'forwardingJobId': forwardingJobId,
          'attempt': 0,
          'nextAttemptAt': DateTime.now().millisecondsSinceEpoch,
          'acknowledged': 1,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await txn.update(
        'forwardingDeliveryRetries',
        {'acknowledged': 1},
        where: 'forwardingJobId = ?',
        whereArgs: [forwardingJobId],
      );
    });
  }

  Future<int> deleteAlternativeJob(
    String forwardingJobId, {
    required String expectedState,
  }) async {
    final db = await database;
    return db.delete(
      'alternativeJobs',
      where: 'forwardingJobId = ? AND state = ?',
      whereArgs: [forwardingJobId, expectedState],
    );
  }

  Future<int> claimAlternativeResultDelivery({
    required String forwardingJobId,
    required int now,
    required int nextAttemptAt,
    required int attempt,
  }) async {
    final db = await database;
    return db.update(
      'alternativeJobs',
      {
        'resultAttempt': attempt,
        'resultNextAttemptAt': nextAttemptAt,
      },
      where: 'forwardingJobId = ? AND resultDeliveryState = ? '
          'AND resultNextAttemptAt <= ?',
      whereArgs: [forwardingJobId, 'pending', now],
    );
  }

  Future<Map<String, dynamic>?> claimNextAlternativeDelivery({
    required String recipientDeviceName,
    required int now,
    required int nextAttemptAt,
  }) async {
    final db = await database;
    return db.transaction<Map<String, dynamic>?>((txn) async {
      final activeRows = await txn.query(
        'transactions',
        where: 'forwardingRecipientDeviceName = ? AND '
            'alternativeRequestCode IS NOT NULL AND '
            'alternativeQueueState = ? AND status IN (?, ?, ?)',
        whereArgs: [
          recipientDeviceName,
          'active',
          'transaction-alternative-delivery-pending',
          'transaction-forwarded-pending',
          'transaction-alternative-ambiguous',
        ],
        orderBy: 'COALESCE(firstFailedTimeStamp, timeStamp) ASC, id ASC',
        limit: 1,
      );

      if (activeRows.isNotEmpty) {
        final active = Map<String, dynamic>.from(activeRows.first);
        if (active['status'] != 'transaction-alternative-delivery-pending') {
          return null;
        }

        final scheduledAt = int.tryParse(
            active['alternativeDeliveryNextAttemptAt']?.toString() ?? '');
        if (scheduledAt != null && scheduledAt > now) return null;

        final claimed = await txn.update(
          'transactions',
          {'alternativeDeliveryNextAttemptAt': nextAttemptAt},
          where: 'id = ? AND status = ? AND alternativeQueueState = ? AND '
              '(alternativeDeliveryNextAttemptAt IS NULL OR '
              'alternativeDeliveryNextAttemptAt <= ?)',
          whereArgs: [
            active['id'],
            'transaction-alternative-delivery-pending',
            'active',
            now,
          ],
        );
        if (claimed != 1) return null;
        active['alternativeDeliveryNextAttemptAt'] = nextAttemptAt;
        return active;
      }

      final waitingRows = await txn.query(
        'transactions',
        where: 'forwardingRecipientDeviceName = ? AND '
            'alternativeQueueState = ? AND status = ?',
        whereArgs: [
          recipientDeviceName,
          'waiting',
          'transaction-alternative-delivery-pending',
        ],
        orderBy: 'COALESCE(firstFailedTimeStamp, timeStamp) ASC, id ASC',
        limit: 1,
      );
      if (waitingRows.isEmpty) return null;

      final waiting = Map<String, dynamic>.from(waitingRows.first);
      final claimed = await txn.update(
        'transactions',
        {
          'alternativeQueueState': 'active',
          'alternativeDeliveryNextAttemptAt': nextAttemptAt,
        },
        where: 'id = ? AND status = ? AND alternativeQueueState = ?',
        whereArgs: [
          waiting['id'],
          'transaction-alternative-delivery-pending',
          'waiting',
        ],
      );
      if (claimed != 1) return null;
      waiting['alternativeQueueState'] = 'active';
      waiting['alternativeDeliveryNextAttemptAt'] = nextAttemptAt;
      return waiting;
    });
  }

  Future<Map<String, dynamic>?> getAlternativeJob(
    String forwardingJobId,
  ) async {
    final rows = await queryCustom(
      'alternativeJobs',
      'forwardingJobId = ?',
      [forwardingJobId],
      limit: 1,
    );
    return rows.firstOrNull;
  }

  Future<List<Map<String, dynamic>>> getAlternativeJobsByState(
    String state,
  ) async {
    return queryCustom(
      'alternativeJobs',
      'state = ?',
      [state],
    );
  }

  Future<int> updateAlternativeJob(
    String forwardingJobId,
    Map<String, dynamic> values, {
    String? expectedState,
  }) async {
    final db = await database;
    return db.update(
      'alternativeJobs',
      values,
      where: expectedState == null
          ? 'forwardingJobId = ?'
          : 'forwardingJobId = ? AND state = ?',
      whereArgs: expectedState == null
          ? [forwardingJobId]
          : [forwardingJobId, expectedState],
    );
  }

  Future<void> queueForwardingConfirmation({
    required String forwardingJobId,
    required String recipientDeviceName,
    String? transactionId,
    String resultStatus = 'transaction-confirmed',
    int? requiredTopUp,
    int? targetAmount,
  }) async {
    final db = await database;
    await db.insert(
      'forwardingConfirmations',
      {
        'forwardingJobId': forwardingJobId,
        'recipientDeviceName': recipientDeviceName,
        'transactionId': transactionId ?? '',
        'attempt': 0,
        'nextAttemptAt': 0,
        'resultStatus': resultStatus,
        'requiredTopUp': requiredTopUp,
        'targetAmount': targetAmount,
        // The caller sends it now: no retry worker may send it meanwhile.
        'claimedUntil': DateTime.now()
            .add(forwardingConfirmationClaimLease)
            .millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<bool> queueForwardingConfirmationIfAbsent({
    required String forwardingJobId,
    required String recipientDeviceName,
    String? transactionId,
    String resultStatus = 'transaction-confirmed',
    int? requiredTopUp,
    int? targetAmount,
  }) async {
    final db = await database;
    final insertedId = await db.insert(
      'forwardingConfirmations',
      {
        'forwardingJobId': forwardingJobId,
        'recipientDeviceName': recipientDeviceName,
        'transactionId': transactionId ?? '',
        'attempt': 0,
        'nextAttemptAt': 0,
        'resultStatus': resultStatus,
        'requiredTopUp': requiredTopUp,
        'targetAmount': targetAmount,
        // The caller sends it now: no retry worker may send it meanwhile.
        'claimedUntil': DateTime.now()
            .add(forwardingConfirmationClaimLease)
            .millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return insertedId != -1;
  }

  /// How long a sender owns a queued confirmation it is sending. Every
  /// isolate (app, background service, FCM and SMS handlers) runs the retry
  /// worker on the same table; the claim keeps them from sending the same
  /// confirmation at once. A sender that dies leaves it to the next worker
  /// after this lease.
  static const Duration forwardingConfirmationClaimLease = Duration(minutes: 3);

  Future<List<Map<String, dynamic>>> dueForwardingConfirmations(
    int now,
  ) async {
    final db = await database;
    return db.query(
      'forwardingConfirmations',
      where: 'nextAttemptAt <= ? AND abandonedAt IS NULL '
          'AND COALESCE(claimedUntil, 0) <= ?',
      whereArgs: [now, now],
    );
  }

  /// Claims a due confirmation for one send. False when it is no longer due,
  /// was given up, or another worker holds it.
  Future<bool> claimForwardingConfirmation(
    String forwardingJobId,
    int now,
  ) async {
    final db = await database;
    final updated = await db.update(
      'forwardingConfirmations',
      {
        'claimedUntil':
            now + forwardingConfirmationClaimLease.inMilliseconds,
      },
      where: 'forwardingJobId = ? AND nextAttemptAt <= ? '
          'AND abandonedAt IS NULL AND COALESCE(claimedUntil, 0) <= ?',
      whereArgs: [forwardingJobId, now, now],
    );
    return updated == 1;
  }

  /// Records the send and releases the claim.
  Future<void> scheduleForwardingConfirmationRetry(
    String forwardingJobId, {
    required int attempt,
    required int nextAttemptAt,
  }) async {
    final db = await database;
    await db.update(
      'forwardingConfirmations',
      {
        'attempt': attempt,
        'nextAttemptAt': nextAttemptAt,
        'claimedUntil': null,
      },
      where: 'forwardingJobId = ?',
      whereArgs: [forwardingJobId],
    );
  }

  /// The backend refused the confirmation for good (Phone A unknown online,
  /// or the phones not paired online): mostly phones paired only over LAN.
  Future<void> markForwardingConfirmationOnlineRejected(
    String forwardingJobId,
    int at,
  ) async {
    final db = await database;
    await db.update(
      'forwardingConfirmations',
      {'onlineRejectedAt': at},
      where: 'forwardingJobId = ?',
      whereArgs: [forwardingJobId],
    );
  }

  /// Stops sending a confirmation. The row stays, so the forwarding health
  /// check does not queue the same result again.
  Future<void> abandonForwardingConfirmation(
    String forwardingJobId,
    int at,
  ) async {
    final db = await database;
    await db.update(
      'forwardingConfirmations',
      {'abandonedAt': at, 'claimedUntil': null},
      where: 'forwardingJobId = ?',
      whereArgs: [forwardingJobId],
    );
  }

  Future<Map<String, dynamic>?> getForwardingConfirmation(
    String forwardingJobId,
  ) async {
    final db = await database;
    final rows = await db.query(
      'forwardingConfirmations',
      where: 'forwardingJobId = ?',
      whereArgs: [forwardingJobId],
      limit: 1,
    );
    return rows.firstOrNull;
  }

  Future<void> acknowledgeForwardingConfirmation(
    String forwardingJobId,
  ) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.update(
        'transactions',
        {
          'forwardingConfirmationReceivedAt':
              DateTime.now().millisecondsSinceEpoch,
        },
        where: 'forwardingJobId = ?',
        whereArgs: [forwardingJobId],
      );
      await txn.update(
        'transactions',
        {'alternativeConfirmationDelivered': 1},
        where: 'forwardingJobId = ? AND alternativeRequestCode IS NOT NULL',
        whereArgs: [forwardingJobId],
      );
      await txn.delete(
        'forwardingConfirmations',
        where: 'forwardingJobId = ?',
        whereArgs: [forwardingJobId],
      );
    });
  }

  /// Phone B: forwarded jobs sold here since [since] whose result Phone A
  /// has not receipted and that have no confirmation queued: the path that
  /// sold them did not tell Phone A (a merge or a redo, for example).
  Future<List<Map<String, dynamic>>> unsentForwardedResults(int since) async {
    final db = await database;
    return db.rawQuery('''
      SELECT id, forwardingJobId, forwardingSenderDeviceName, transactionId,
             status
      FROM transactions t
      WHERE forwardingJobId IS NOT NULL AND forwardingJobId != ''
        AND forwardingSenderDeviceName IS NOT NULL
        AND forwardingSenderDeviceName != ''
        AND status IN (?, ?)
        AND forwardingConfirmationReceivedAt IS NULL
        AND alternativeRequestCode IS NULL
        AND timeStamp >= ?
        AND NOT EXISTS (
          SELECT 1 FROM forwardingConfirmations c
          WHERE c.forwardingJobId = t.forwardingJobId
        )
    ''', [
      TransactionStatuses.doneConfirmed,
      TransactionStatuses.pataTwice,
      since,
    ]);
  }

  /// Phone A: jobs forwarded between [since] and [before] that the paired
  /// phone has not confirmed yet, and the user has not been told about.
  Future<List<Map<String, dynamic>>> unconfirmedForwardedJobs({
    required int since,
    required int before,
  }) =>
      queryCustom(
        'transactions',
        "status IN (?, ?, ?) AND COALESCE(awaitingTopUp, 0) = 0 "
            "AND forwardingRecipientDeviceName IS NOT NULL "
            "AND forwardingRecipientDeviceName != '' "
            'AND forwardingProblemNotifiedAt IS NULL '
            'AND timeStamp >= ? AND timeStamp <= ?',
        [
          TransactionStatuses.forwardedPending,
          TransactionStatuses.forwardedOnline,
          TransactionStatuses.forwarded,
          since,
          before,
        ],
        columns: [
          'id',
          'amount',
          'number',
          'forwardingRecipientDeviceName',
        ],
      );

  /// Phone B: queued confirmations Phone A has not receipted after
  /// [minAttempts] tries, for jobs the user has not been told about.
  Future<List<Map<String, dynamic>>> unreceiptedForwardingConfirmations(
    int minAttempts,
  ) async {
    final db = await database;
    return db.rawQuery('''
      SELECT c.forwardingJobId, c.recipientDeviceName, t.amount, t.number
      FROM forwardingConfirmations c
      JOIN transactions t ON t.forwardingJobId = c.forwardingJobId
      WHERE c.attempt >= ? AND t.forwardingProblemNotifiedAt IS NULL
      GROUP BY c.forwardingJobId
    ''', [minAttempts]);
  }

  Future<void> markForwardingProblemNotified(List<Object?> ids) async {
    if (ids.isEmpty) return;
    final db = await database;
    await db.update(
      'transactions',
      {'forwardingProblemNotifiedAt': DateTime.now().millisecondsSinceEpoch},
      where: 'id IN (${List.filled(ids.length, '?').join(', ')})',
      whereArgs: ids,
    );
  }

  Future<void> removeForwardingConfirmation(String forwardingJobId) async {
    final db = await database;
    await db.delete(
      'forwardingConfirmations',
      where: 'forwardingJobId = ?',
      whereArgs: [forwardingJobId],
    );
  }

  Future<List<Map<String, dynamic>>> getAutomaticRetryCandidates({
    required bool isAutoRetrying,
    required int retryLimit,
    required String today,
  }) async {
    return queryCustom(
      'transactions',
      '''
        ((status = ?
          AND COALESCE(retryState, 'ready') NOT IN ('claimed', 'dispatching'))
        OR
        (status = ? AND date = ? AND canRetry < ?
          AND COALESCE(retryState, 'ready') = 'ready'))
        -- Safaricom answered with other customers' notices: this dial may
        -- have gone through, and a retry would sell it twice. Only the user
        -- retries it, or Safaricom's SMS settles it.
        AND COALESCE(ussdReply, '') NOT LIKE ?
        -- An alternative this device ran for another device is retried
        -- with its alternative code by the alternative job, never here.
        AND NOT EXISTS (
          SELECT 1 FROM alternativeJobs j
          WHERE COALESCE(transactions.forwardingJobId, '') != ''
            AND j.forwardingJobId = transactions.forwardingJobId
        )
        -- After a Safaricom temporary failure, retries are spaced and limited.
        AND NOT EXISTS (
          SELECT 1 FROM safaricomFailureRetries r
          WHERE r.transactionRowId = transactions.id
            AND (r.retriesUsed >= ? OR COALESCE(r.lastRetryAt, 0) > ?)
        )
      ''',
      [
        TransactionStatuses.error,
        TransactionStatuses.timedOut,
        today,
        retryLimit,
        '%$replyForOtherNumbersMark (%',
        maxSafaricomFailureRetries,
        DateTime.now().millisecondsSinceEpoch -
            safaricomFailureRetryGap.inMilliseconds,
      ],
      columns: [
        'id',
        'ussdDialed',
        'simSubId',
        'canRetry',
        'ussdReply',
        'amount',
        'initialMessage',
        'status',
        'retryState',
        // When it was last dialed: a Bingwa (*180*) sale waits the user's
        // delay after it before it is retried by itself.
        'timeStamp',
        'retryStartedAt',
      ],
    );
  }

  /// Today's Offer Changed transactions with automatic retries left. Whether
  /// their signature allows switching is for the caller to check.
  Future<List<Map<String, dynamic>>> getOfferChangedRetryCandidates({
    required int retryLimit,
    required String today,
  }) async {
    return queryCustom(
      'transactions',
      '''
        status = ? AND date = ? AND canRetry < ?
        AND COALESCE(retryState, 'ready') = 'ready'
        AND NOT EXISTS (
          SELECT 1 FROM alternativeJobs j
          WHERE COALESCE(transactions.forwardingJobId, '') != ''
            AND j.forwardingJobId = transactions.forwardingJobId
        )
      ''',
      [TransactionStatuses.offerChanged, today, retryLimit],
      columns: [
        'id',
        'ussdDialed',
        'simSubId',
        'canRetry',
        'ussdReply',
        'amount',
        'targetOfferId',
        'status',
      ],
    );
  }

  /// Whether the offer for [amount] dialing [rawCode] (with `n` for the number)
  /// runs its code in one call through the phone's USSD dialog.
  Future<bool> isOneCallCode(int amount, String rawCode) async {
    final rows = await rawQueryInput(
      '''
      SELECT u.id
      FROM ussdCodes u
      LEFT JOIN ussdCodeVariants v ON v.ussdCodeId = u.id
      WHERE u.amount = ? AND u.isOneCall = 1
        AND (v.code = ? OR u.fallbackCode = ?)
      LIMIT 1
      ''',
      [amount, rawCode, rawCode],
    );
    return rows.isNotEmpty;
  }

  /// Transactions left in the Successful(Pending) category since before
  /// [staleBefore], last dialed no earlier than [notBefore], that still have
  /// automatic retries left.
  Future<List<Map<String, dynamic>>> getStalePendingRetryCandidates({
    required int staleBefore,
    required int notBefore,
  }) async {
    return queryCustom(
      'transactions',
      '''
        status IN (?, ?)
        AND COALESCE(retryState, 'ready') NOT IN ('claimed', 'dispatching')
        AND COALESCE(stalePendingRetries, 0) < ?
        AND MAX(COALESCE(timeStamp, 0), COALESCE(retryStartedAt, 0))
          BETWEEN ? AND ?
        AND NOT EXISTS (
          SELECT 1 FROM alternativeJobs j
          WHERE COALESCE(transactions.forwardingJobId, '') != ''
            AND j.forwardingJobId = transactions.forwardingJobId
        )
        AND NOT EXISTS (
          SELECT 1 FROM safaricomFailureRetries r
          WHERE r.transactionRowId = transactions.id
            AND r.retriesUsed >= ?
        )
      ''',
      [
        TransactionStatuses.successfulPending,
        TransactionStatuses.done,
        maxStalePendingRetries,
        notBefore,
        staleBefore,
        maxSafaricomFailureRetries,
      ],
      columns: ['id', 'amount'],
    );
  }

  /// Most automatic retries of one transaction left in Successful(Pending).
  /// Safaricom may have completed it silently, so each retry can buy again.
  static const int maxStalePendingRetries = 3;

  /// Moves a stale pending transaction to Error, where the automatic retry
  /// takes it. Confirmation or a new dial arriving first keeps it out.
  Future<bool> moveStalePendingToRetry(
    int transactionId, {
    required int staleBefore,
  }) async {
    final db = await database;
    final updated = await db.rawUpdate(
      '''
        UPDATE transactions
        SET status = ?, retryState = 'ready', retryClaimOwner = NULL,
          stalePendingRetries = COALESCE(stalePendingRetries, 0) + 1
        WHERE id = ?
          AND status IN (?, ?)
          AND COALESCE(retryState, 'ready') NOT IN ('claimed', 'dispatching')
          AND MAX(COALESCE(timeStamp, 0), COALESCE(retryStartedAt, 0)) <= ?
      ''',
      [
        TransactionStatuses.error,
        transactionId,
        TransactionStatuses.successfulPending,
        TransactionStatuses.done,
        staleBefore,
      ],
    );
    return updated == 1;
  }

  Future<List<Map<String, dynamic>>> queryAll(
    String table, {
    int? limit,
    String? orderBy,
    int? offset,
    String? where,
    List<Object?>? whereArgs,
    List<String>? columns,
  }) async {
    final db = await database;
    return db.query(
      table,
      limit: limit,
      orderBy: orderBy,
      offset: offset,
      where: where,
      whereArgs: whereArgs,
      columns: columns,
    );
  }

  static const _customerReplyRetention = Duration(days: 30);

  Future<void> _ensureSentCustomerRepliesTable(DatabaseExecutor db) =>
      db.execute('''
        CREATE TABLE IF NOT EXISTS sentCustomerReplies (
          replyKey TEXT PRIMARY KEY,
          sentAt INTEGER NOT NULL
        )
      ''');

  /// Claims the customer reply identified by [replyKey] (transaction,
  /// category and number). False when it was already claimed, so retries,
  /// repeated confirmations and other isolates never send it twice.
  Future<bool> claimCustomerReply(String replyKey) async {
    final db = await database;
    await _ensureSentCustomerRepliesTable(db);
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.delete(
      'sentCustomerReplies',
      where: 'sentAt < ?',
      whereArgs: [now - _customerReplyRetention.inMilliseconds],
    );
    final inserted = await db.rawUpdate(
      'INSERT OR IGNORE INTO sentCustomerReplies (replyKey, sentAt) '
      'VALUES (?, ?)',
      [replyKey, now],
    );
    return inserted == 1;
  }

  /// Gives back a claim whose SMS failed to send, so it can be sent later.
  Future<void> releaseCustomerReply(String replyKey) async {
    final db = await database;
    await _ensureSentCustomerRepliesTable(db);
    await db.delete(
      'sentCustomerReplies',
      where: 'replyKey = ?',
      whereArgs: [replyKey],
    );
  }

  static const _smsAutoRetryRetention = Duration(days: 7);

  Future<void> _ensureSmsAutoRetriesTable(DatabaseExecutor db) => db.execute('''
        CREATE TABLE IF NOT EXISTS smsAutoRetries (
          messageKey TEXT PRIMARY KEY,
          retriedAt INTEGER NOT NULL
        )
      ''');

  /// Claims the one automatic retry of the unprocessed SMS [messageKey].
  /// False when it was already claimed (by this or another isolate), so a
  /// message is never auto-retried twice.
  Future<bool> claimSmsAutoRetry(String messageKey) async {
    final db = await database;
    await _ensureSmsAutoRetriesTable(db);
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.delete(
      'smsAutoRetries',
      where: 'retriedAt < ?',
      whereArgs: [now - _smsAutoRetryRetention.inMilliseconds],
    );
    final inserted = await db.rawUpdate(
      'INSERT OR IGNORE INTO smsAutoRetries (messageKey, retriedAt) '
      'VALUES (?, ?)',
      [messageKey, now],
    );
    return inserted == 1;
  }

  /// When each of [messageKeys] was auto-retried; keys never auto-retried
  /// are absent.
  Future<Map<String, DateTime>> smsAutoRetryTimes(
      Iterable<String> messageKeys) async {
    final keys = messageKeys.toSet().toList();
    final result = <String, DateTime>{};
    if (keys.isEmpty) return result;
    final db = await database;
    await _ensureSmsAutoRetriesTable(db);
    for (var i = 0; i < keys.length; i += 500) {
      final chunk =
          keys.sublist(i, i + 500 < keys.length ? i + 500 : keys.length);
      final rows = await db.query(
        'smsAutoRetries',
        where: 'messageKey IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: chunk,
      );
      for (final row in rows) {
        final at = int.tryParse(row['retriedAt']?.toString() ?? '');
        if (at == null) continue;
        result[row['messageKey'].toString()] =
            DateTime.fromMillisecondsSinceEpoch(at);
      }
    }
    return result;
  }

  /// Payment SMS the user deleted from Check transactions: hidden there and
  /// never processed or auto-retried from it. The SMS stays in the inbox.
  Future<void> _ensureDismissedSmsTable(DatabaseExecutor db) => db.execute('''
        CREATE TABLE IF NOT EXISTS dismissedSms (
          messageKey TEXT PRIMARY KEY,
          dismissedAt INTEGER NOT NULL
        )
      ''');

  Future<void> dismissSms(Iterable<String> messageKeys) async {
    final db = await database;
    await _ensureDismissedSmsTable(db);
    final now = DateTime.now().millisecondsSinceEpoch;
    final batch = db.batch();
    for (final key in messageKeys.toSet()) {
      batch.rawInsert(
        'INSERT OR REPLACE INTO dismissedSms (messageKey, dismissedAt) '
        'VALUES (?, ?)',
        [key, now],
      );
    }
    await batch.commit(noResult: true);
  }

  /// Undoes [dismissSms].
  Future<void> restoreSms(Iterable<String> messageKeys) async {
    final keys = messageKeys.toSet().toList();
    if (keys.isEmpty) return;
    final db = await database;
    await _ensureDismissedSmsTable(db);
    await db.delete(
      'dismissedSms',
      where: 'messageKey IN (${List.filled(keys.length, '?').join(',')})',
      whereArgs: keys,
    );
  }

  /// Which of [messageKeys] the user deleted from Check transactions.
  Future<Set<String>> dismissedSmsKeys(Iterable<String> messageKeys) async {
    final keys = messageKeys.toSet().toList();
    final result = <String>{};
    if (keys.isEmpty) return result;
    final db = await database;
    await _ensureDismissedSmsTable(db);
    for (var i = 0; i < keys.length; i += 500) {
      final chunk =
          keys.sublist(i, i + 500 < keys.length ? i + 500 : keys.length);
      final rows = await db.query(
        'dismissedSms',
        columns: ['messageKey'],
        where: 'messageKey IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: chunk,
      );
      result.addAll(rows.map((row) => row['messageKey'].toString()));
    }
    return result;
  }

  Future<void> _ensureDeletedTransactionsTable(DatabaseExecutor db) =>
      db.execute('''
        CREATE TABLE IF NOT EXISTS deletedTransactions (
          transactionId TEXT PRIMARY KEY,
          transactionRowId INTEGER,
          number TEXT,
          amount TEXT,
          status TEXT,
          deletedAt INTEGER NOT NULL
        )
      ''');

  /// Recorded as the status of a deleted transaction that was combined with
  /// the customer's next payment (19 + 4 sold as 23): the sale has the other
  /// payment's code, and this one's SMS shows as combined, never retried.
  static const combinedTransactionStatus = 'combined';

  /// Deletes the transactions matching [where] (the user deleting them from
  /// History) and remembers each deleted M-PESA code, so Check transactions
  /// shows its SMS as deleted instead of unprocessed, and never retries
  /// (re-buys) it. [recordStatus], when given, is recorded instead of each
  /// row's status ([combinedTransactionStatus]). Returns the number of
  /// transactions deleted.
  Future<int> deleteTransactionsWhere(
    String where,
    List<dynamic> whereArgs, {
    String? recordStatus,
  }) async {
    final db = await database;
    await _ensureDeletedTransactionsTable(db);
    return db.transaction((txn) async {
      final rows = await txn.query(
        'transactions',
        columns: ['id', 'transactionId', 'number', 'amount', 'status'],
        where: where,
        whereArgs: whereArgs,
      );
      final deletedAt = DateTime.now().millisecondsSinceEpoch;
      for (final row in rows) {
        final code =
            (row['transactionId'] ?? '').toString().trim().toUpperCase();
        if (code.isEmpty) continue;
        await txn.insert(
          'deletedTransactions',
          {
            'transactionId': code,
            'transactionRowId': row['id'],
            'number': row['number']?.toString(),
            'amount': row['amount']?.toString(),
            'status': recordStatus ?? row['status']?.toString(),
            'deletedAt': deletedAt,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      return txn.delete('transactions', where: where, whereArgs: whereArgs);
    });
  }

  /// Deletes transaction [id] from History; see [deleteTransactionsWhere].
  Future<int> deleteTransaction(int id) =>
      deleteTransactionsWhere('id = ?', [id]);

  /// The deleted transactions recorded for [codes] (upper-case M-PESA
  /// codes), by code.
  Future<Map<String, Map<String, dynamic>>> deletedTransactionsByCode(
      Iterable<String> codes) async {
    final unique = codes.where((c) => c.isNotEmpty).toSet().toList();
    final result = <String, Map<String, dynamic>>{};
    if (unique.isEmpty) return result;
    final db = await database;
    await _ensureDeletedTransactionsTable(db);
    for (var i = 0; i < unique.length; i += 500) {
      final chunk = unique.sublist(
          i, i + 500 < unique.length ? i + 500 : unique.length);
      final rows = await db.query(
        'deletedTransactions',
        where:
            'transactionId IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: chunk,
      );
      for (final row in rows) {
        result[row['transactionId'].toString()] = row;
      }
    }
    return result;
  }

  /// The row of [table] with [id], or an empty map when it no longer exists
  /// (deleted or merged while a screen still pointed at it).
  Future<Map<String, dynamic>> queryOne(String table, int id) async {
    final db = await database;
    final response = await db.query(
      table,
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return response.firstOrNull ?? {};
  }

  Future<int> getCount(
    String table, {
    List? args,
    String? appendQuery,
  }) async {
    final db = await database;
    final result = await db.rawQuery(
      'SELECT COUNT(*) FROM $table ${appendQuery ?? ''}',
      args,
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  Future<List<Map<String, dynamic>>> queryDay(
    String table,
    String date, {
    int? limit,
    int? offset,
    String? orderBy,
  }) async {
    final db = await database;
    return db.query(
      table,
      orderBy: orderBy ?? 'id DESC',
      where: 'date = ?',
      whereArgs: [date],
      limit: limit,
      offset: offset,
    );
  }

  Future<List<MyTransaction>> getTransactions(
    DateTime start,
    DateTime end,
  ) async {
    final db = await database;
    final result = await db.query(
      'transactions',
      where: 'date || " " || time BETWEEN ? AND ?',
      whereArgs: [start.toIso8601String(), end.toIso8601String()],
    );
    return result.map((json) => MyTransaction.fromMap(json)).toList();
  }

  Future<List<Map<String, dynamic>>> querySearch(
    String table,
    String searchText, {
    int? limit,
    int? offset,
    String? orderBy,
  }) async {
    final db = await database;
    // SQLite rejects long LIKE patterns ("LIKE or GLOB pattern too
    // complex"), e.g. a whole pasted M-Pesa message; a prefix still matches.
    searchText = searchText.trim();
    if (searchText.length > 100) searchText = searchText.substring(0, 100);
    return db.query(
      table,
      where:
          'initialMessage LIKE ? OR number LIKE ? OR ussdReply LIKE ? OR amount LIKE ? OR transactionId LIKE ? OR status LIKE ? OR ussdDialed LIKE ?',
      whereArgs: [
        '%$searchText%',
        '%$searchText%',
        '%$searchText%',
        '%$searchText%',
        '%$searchText%',
        '%$searchText%',
        '%$searchText%',
      ],
      limit: limit,
      offset: offset,
      orderBy: orderBy,
    );
  }

  Future<List<Map<String, dynamic>>> queryCustom(
    String table,
    String query,
    List<Object> whereArgs, {
    List<String>? columns,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    final db = await database;
    return db.query(
      table,
      columns: columns,
      where: query,
      whereArgs: whereArgs,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    );
  }

  Future<int> updateStuff(
    Map<String, dynamic> row,
    String where,
    List whereArgs,
    String table,
  ) async {
    final db = await database;
    return db.update(
      table,
      _withTransactionReply(row, table, inserting: false),
      where: where,
      whereArgs: whereArgs,
    );
  }

  Future<int> updateRetryTransactionIfEligible(
    int transactionId,
    Map<String, dynamic> values,
  ) async {
    final db = await database;
    return db.update(
      'transactions',
      values,
      where: '''
        id = ?
        AND status IN (?, ?, ?, ?, ?, ?, ?, ?, ?)
        AND COALESCE(retryState, 'ready') = 'ready'
      ''',
      whereArgs: [
        transactionId,
        TransactionStatuses.error,
        TransactionStatuses.timedOut,
        TransactionStatuses.secondAttempt,
        TransactionStatuses.done,
        TransactionStatuses.advancedUssd,
        TransactionStatuses.advancedQueue,
        TransactionStatuses.paused,
        TransactionStatuses.offerChanged,
        TransactionStatuses.hasOkoa,
      ],
    );
  }

  /// The signature recorded from [code] for this offer, if any. Each code has
  /// its own, so one code's signature never applies to another.
  /// The signature for [code] on offer [ussdCodeId]. An offer with no recording
  /// of its own uses the one of another offer dialing the same code.
  Future<CodeSignature?> codeSignatureFor(int ussdCodeId, String code) async {
    final rows = await rawQueryInput(
      'SELECT * FROM codeSignature WHERE ussdCodeId = ? '
      'OR ussdCodeId IN (SELECT id FROM ussdCodes) ORDER BY id DESC',
      [ussdCodeId],
    );
    final signatures = rows
        .map(CodeSignature.fromMap)
        .where((signature) => signature.matchesCode(code))
        .toList();
    bool own(CodeSignature signature) => signature.ussdCodeId == ussdCodeId;
    return signatures.where((s) => own(s) && s.isRecorded).firstOrNull ??
        signatures.where((s) => s.isRecorded).firstOrNull ??
        signatures.where(own).firstOrNull;
  }

  /// Gives every other offer dialing [signature]'s code the same signature.
  Future<void> shareCodeSignature(CodeSignature signature) async {
    if (!signature.isRecorded) return;
    final variantRows = await queryAll(
      'ussdCodeVariants',
      columns: ['ussdCodeId', 'code'],
    );
    final offerIds = {
      for (final row in variantRows)
        if (signature.matchesCode(row['code']?.toString() ?? ''))
          row['ussdCodeId'] as int,
    }..remove(signature.ussdCodeId);

    for (final offerId in offerIds) {
      final existing = (await queryCustom(
        'codeSignature',
        'ussdCodeId = ?',
        [offerId],
      ))
          .map(CodeSignature.fromMap)
          .where((row) => row.matchesCode(signature.usdCode))
          .firstOrNull;
      final copy = signature.forOffer(offerId, rowId: existing?.id);
      if (existing == null) {
        await insertStuff(copy.sqlSavableForm(), 'codeSignature');
      } else {
        await updateStuff(
          copy.sqlSavableForm(),
          'id = ?',
          [existing.id],
          'codeSignature',
        );
      }
    }
  }

  /// The amounts in Pata More on [date], with how many transactions each has.
  Future<List<({int amount, int count})>> pataMoreAmounts(String date) =>
      categoryAmounts(TransactionCategory.pataMore, date);

  /// The amounts of [category]'s transactions on [date], with how many of
  /// each: History's sub categories (Pata More, Pata Twice).
  Future<List<({int amount, int count})>> categoryAmounts(
      TransactionCategory category, String date) async {
    final rows = await rawQueryInput(
      'SELECT amount, COUNT(*) AS total FROM transactions '
      'WHERE ${category.onDate(date)} '
      'GROUP BY amount ORDER BY amount',
      [],
    );
    return [
      for (final row in rows)
        (
          amount: int.tryParse(row['amount']?.toString() ?? '') ?? 0,
          count: row['total'] as int,
        ),
    ];
  }

  Future<int> updateTransactionUnlessSafaricomSuccess(
    int transactionId,
    Map<String, dynamic> values,
  ) async {
    final db = await database;
    return db.update(
      'transactions',
      values,
      where: '''
        id = ?
        AND status NOT IN (?, ?, ?, ?, ?)
        AND COALESCE(retryState, 'ready') != 'dispatching'
      ''',
      whereArgs: [
        transactionId,
        TransactionStatuses.successfulPending,
        TransactionStatuses.doneConfirmed,
        TransactionStatuses.pataTwice,
        TransactionStatuses.forwardedPending,
        TransactionStatuses.forwardedConfirmed,
      ],
    );
  }

  /// Records that a forwarded job was handed to the paired phone, unless the
  /// paired phone already answered it. Phone B can confirm a job (a repeat
  /// purchase held for its fee, an unavailable offer, Okoa) before the
  /// submission returns here; that answer must not be overwritten, or the
  /// fee payment no longer finds the held purchase.
  Future<int> markForwardingSubmittedUnlessAnswered(
    int transactionId,
    String forwardingJobId,
    Map<String, dynamic> values,
  ) async {
    final db = await database;
    return db.update(
      'transactions',
      values,
      where: '''
        id = ?
        AND forwardingJobId = ?
        AND COALESCE(awaitingTopUp, 0) = 0
        AND status NOT IN (?, ?, ?, ?, ?, ?, ?, ?)
        AND COALESCE(retryState, 'ready') != 'dispatching'
      ''',
      whereArgs: [
        transactionId,
        forwardingJobId,
        TransactionStatuses.successfulPending,
        TransactionStatuses.doneConfirmed,
        TransactionStatuses.pataTwice,
        TransactionStatuses.forwardedPending,
        TransactionStatuses.forwardedConfirmed,
        TransactionStatuses.secondAttempt,
        TransactionStatuses.unavailableOffer,
        TransactionStatuses.hasOkoa,
      ],
    );
  }

  Future<bool> mergeTransactionUnlessSafaricomSuccess(
    int replacedTransactionId,
    int replacementTransactionId,
    Map<String, dynamic> replacement,
  ) async {
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'transactions',
        columns: ['status', 'retryState', 'ussdReply'],
        where: 'id = ?',
        whereArgs: [replacedTransactionId],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final status = rows.first['status']?.toString();
      final retryState = rows.first['retryState']?.toString();
      final replacedReply = rows.first['ussdReply']?.toString();
      // A held repeat purchase was never dialed: a success on it can only be
      // the Safaricom confirmation of the redo that sells it, which reached
      // it while the redo was dialing. The redo still replaces it, so one
      // payment stays one row.
      final heldRepeat = isUndialedRepeatHold(replacedReply);
      if (retryState == 'claimed' ||
          retryState == 'dispatching' ||
          (!heldRepeat &&
              (status == TransactionStatuses.successfulPending ||
                  isFinalSaleStatus(status)))) {
        return false;
      }
      // [replacement] was read before this transaction; a Safaricom SMS
      // matched to the replacement row since then is kept, not overwritten
      // by the older copy.
      final current = await txn.query(
        'transactions',
        columns: ['status', 'ussdReply'],
        where: 'id = ?',
        whereArgs: [replacementTransactionId],
        limit: 1,
      );
      final currentStatus = current.firstOrNull?['status']?.toString();
      final row = Map<String, dynamic>.of(replacement);
      if ((isFinalSaleStatus(currentStatus) ||
              currentStatus == TransactionStatuses.successfulPending) &&
          !isFinalSaleStatus(row['status']?.toString())) {
        row['status'] = currentStatus;
        row['ussdReply'] = current.first['ussdReply'];
        row['canRetry'] = 0;
      }
      if (heldRepeat) {
        // The confirmation the held row took belongs to this sale.
        if (isFinalSaleStatus(status) &&
            !isFinalSaleStatus(row['status']?.toString())) {
          row['status'] = status;
          row['canRetry'] = 0;
        }
        row['ussdReply'] = soldRepeatPurchaseReply(
          row['ussdReply']?.toString(),
          replacedReply,
        );
      }
      await txn.delete(
        'transactions',
        where: 'id IN (?, ?)',
        whereArgs: [replacedTransactionId, replacementTransactionId],
      );
      await txn.insert('transactions', row);
      return true;
    });
  }

  /// Repeat purchases that earlier versions left as two rows: the held row
  /// (never dialed) that took the Safaricom confirmation of its sale, and
  /// the sale itself (its payment marked "Repeat fee paid"). One payment,
  /// so they are merged back into the held row.
  Future<List<Map<String, dynamic>>> splitRepeatPurchasePairs() async {
    final db = await database;
    return db.rawQuery('''
      SELECT h.id AS heldId, s.id AS saleId,
             s.forwardingJobId AS saleJobId, s.initialMessage AS saleMessage,
             h.forwardingSenderDeviceName AS heldSender
      FROM transactions h
      JOIN transactions s
        ON s.transactionId = h.transactionId AND s.id > h.id
      WHERE COALESCE(h.transactionId, '') != ''
        AND h.ussdReply LIKE ? AND h.ussdReply LIKE ?
        AND h.status IN (?, ?, ?)
        AND s.initialMessage LIKE ?
        AND s.status IN (?, ?, ?, ?, ?)
        AND COALESCE(s.retryState, 'ready') NOT IN ('claimed', 'dispatching')
      ORDER BY h.id
    ''', [
      '%$repeatPurchaseHoldMark%',
      '%Not dialed. Awaiting KSh%',
      TransactionStatuses.successfulPending,
      TransactionStatuses.doneConfirmed,
      TransactionStatuses.pataTwice,
      '$repeatFeePaidPrefix%',
      TransactionStatuses.done,
      TransactionStatuses.successfulPending,
      TransactionStatuses.doneConfirmed,
      TransactionStatuses.pataTwice,
      TransactionStatuses.advancedUssd,
    ]);
  }

  /// After a redo of [originalId] (same M-PESA payment, new row [redoId]) when
  /// the original already holds Safaricom success and so was not replaced:
  /// the redo row is a second copy of one payment and would stay pending
  /// next to the confirmed original. Any stronger evidence it got (Confirmed
  /// over Successful(Pending)) moves to the original, then the copy is
  /// removed. A redo that became its own forwarding job is left alone.
  Future<bool> foldRedoIntoConfirmedOriginal({
    required int originalId,
    required int redoId,
  }) async {
    if (originalId == redoId) return false;
    final db = await database;
    return db.transaction((txn) async {
      const columns = [
        'status',
        'ussdReply',
        'transactionId',
        'forwardingJobId',
        'retryState',
      ];
      final originals = await txn.query('transactions',
          columns: columns, where: 'id = ?', whereArgs: [originalId], limit: 1);
      final redos = await txn.query('transactions',
          columns: columns, where: 'id = ?', whereArgs: [redoId], limit: 1);
      if (originals.isEmpty || redos.isEmpty) return false;
      final original = originals.first;
      final redo = redos.first;
      final originalStatus = original['status']?.toString();
      if (originalStatus != TransactionStatuses.successfulPending &&
          originalStatus != TransactionStatuses.doneConfirmed) {
        return false;
      }
      final code = original['transactionId']?.toString() ?? '';
      if (code.isEmpty || redo['transactionId']?.toString() != code) {
        return false;
      }
      final redoJob = redo['forwardingJobId']?.toString() ?? '';
      if (redoJob.isNotEmpty &&
          redoJob != (original['forwardingJobId']?.toString() ?? '')) {
        return false;
      }
      if (redo['retryState'] == 'claimed' ||
          redo['retryState'] == 'dispatching') {
        return false;
      }
      if (redo['status'] == TransactionStatuses.doneConfirmed &&
          originalStatus != TransactionStatuses.doneConfirmed) {
        final redoReply = redo['ussdReply']?.toString() ?? '';
        final originalReply = original['ussdReply']?.toString() ?? '';
        await txn.update(
          'transactions',
          {
            'status': TransactionStatuses.doneConfirmed,
            'canRetry': 0,
            'ussdReply': redoReply.isEmpty || originalReply.contains(redoReply)
                ? originalReply
                : originalReply.isEmpty
                    ? redoReply
                    : '$redoReply\n•\n$originalReply',
          },
          where: 'id = ?',
          whereArgs: [originalId],
        );
      }
      await txn.delete('transactions', where: 'id = ?', whereArgs: [redoId]);
      return true;
    });
  }

  Future<void> recoverAbandonedTransactionRetryClaims(Database db) async {
    await db.update(
      'transactions',
      {'retryState': 'ready', 'retryClaimOwner': null},
      where: "retryState = 'claimed'",
    );
  }

  Future<int> releaseUndispatchedTransactionRetryClaim(
      int transactionId) async {
    final db = await database;
    return db.update(
      'transactions',
      {'retryState': 'ready', 'retryClaimOwner': null},
      where: 'id = ? AND retryState = ? AND retryClaimOwner = ?',
      whereArgs: [transactionId, 'claimed', _retryClaimOwner],
    );
  }

  Future<int> resetKnownUndispatchedTransactionRetry(int transactionId) async {
    final db = await database;
    return db.update(
      'transactions',
      {'retryState': 'claimed'},
      where: '''
        id = ? AND retryState = ? AND retryClaimOwner = ?
        AND status NOT IN (?, ?, ?)
      ''',
      whereArgs: [
        transactionId,
        'dispatching',
        _retryClaimOwner,
        TransactionStatuses.successfulPending,
        TransactionStatuses.doneConfirmed,
        TransactionStatuses.pataTwice,
      ],
    );
  }

  /// Makes [transactionId] retryable because the user asked to retry it
  /// manually, whatever its status or earlier outcome (the user accepts the
  /// risk of a second purchase). The row is put in the error state with a
  /// ready retry claim; its reply is kept. A forwarding job sent from this
  /// phone gets a new job on retry: its job ID is cleared, so its old
  /// delivery retries stop and the destination does not ignore the retry as
  /// a duplicate.
  ///
  /// A transaction being dialed right now (claimed, or dispatched less than
  /// [manualRetryDispatchLease] ago) is not unlocked, so one dial never
  /// overlaps another; a dispatch older than that is treated as stuck.
  /// Returns false when the row is missing or being dialed.
  Future<bool> unlockTransactionForManualRetry(int transactionId) async {
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'transactions',
        columns: ['status', 'retryState', 'retryStartedAt'],
        where: 'id = ?',
        whereArgs: [transactionId],
        limit: 1,
      );
      if (rows.isEmpty) return false;
      final retryState = rows.first['retryState']?.toString() ?? 'ready';
      final retryStartedAt =
          int.tryParse(rows.first['retryStartedAt']?.toString() ?? '') ?? 0;
      final dialingNow = retryState == 'claimed' ||
          (retryState == 'dispatching' &&
              DateTime.now().millisecondsSinceEpoch - retryStartedAt <
                  manualRetryDispatchLease.inMilliseconds);
      if (dialingNow) return false;
      final status = rows.first['status']?.toString() ?? '';
      const outgoingForwardStatuses = {
        TransactionStatuses.forwarded,
        TransactionStatuses.forwardedPending,
        TransactionStatuses.forwardedConfirmed,
        TransactionStatuses.forwardedOnline,
      };
      return await txn.update(
            'transactions',
            {
              'status': TransactionStatuses.error,
              'retryState': 'ready',
              'retryClaimOwner': null,
              if (outgoingForwardStatuses.contains(status))
                'forwardingJobId': null,
            },
            where: 'id = ?',
            whereArgs: [transactionId],
          ) ==
          1;
    });
  }

  /// How long a dispatched retry counts as still dialing; see
  /// [unlockTransactionForManualRetry].
  static const Duration manualRetryDispatchLease = Duration(minutes: 3);

  /// Atomically reserves a retry dispatch for one transaction. A stale queue
  /// item cannot claim a transaction after success evidence has changed it to
  /// pending or confirmed, and concurrent workers can claim only once.
  Future<int> claimTransactionRetry(int transactionId) async {
    final result = await claimTransactionRetryWithReason(transactionId);
    return result['claimed'] as int;
  }

  Future<Map<String, Object?>> claimTransactionRetryWithReason(
    int transactionId,
  ) async {
    final db = await database;
    final result = await db.transaction<Map<String, Object?>>((txn) async {
      final claimed = await txn.update(
        'transactions',
        {'retryState': 'claimed', 'retryClaimOwner': _retryClaimOwner},
        where: '''
          id = ?
          AND (
            (status = ?
              AND COALESCE(retryState, 'ready') NOT IN ('claimed', 'dispatching'))
            OR
            (status IN (?, ?, ?, ?, ?, ?, ?, ?)
              AND COALESCE(retryState, 'ready') = 'ready')
          )
        ''',
        whereArgs: [
          transactionId,
          TransactionStatuses.error,
          TransactionStatuses.timedOut,
          TransactionStatuses.secondAttempt,
          TransactionStatuses.done,
          TransactionStatuses.advancedUssd,
          TransactionStatuses.advancedQueue,
          TransactionStatuses.paused,
          TransactionStatuses.offerChanged,
          TransactionStatuses.hasOkoa,
        ],
      );
      if (claimed != 1) {
        final rows = await txn.query(
          'transactions',
          columns: ['status', 'retryState', 'retryClaimOwner'],
          where: 'id = ?',
          whereArgs: [transactionId],
          limit: 1,
        );
        if (rows.isEmpty) {
          return {'claimed': 0, 'reason': 'transaction missing'};
        }
        final row = rows.first;
        final status = row['status']?.toString() ?? '';
        final state = row['retryState']?.toString() ?? 'ready';
        final reason = switch (status) {
          TransactionStatuses.successfulPending => 'pending confirmation',
          TransactionStatuses.doneConfirmed => 'confirmed',
          TransactionStatuses.pataTwice => 'confirmed (Pata Twice)',
          _ when state == 'claimed' => 'another worker owns the claim',
          _ when state == 'dispatching' => 'another worker is dispatching',
          _ when state == 'ambiguous' =>
            'previous dispatch has an ambiguous outcome',
          _ when state == 'blocked' => 'retry is blocked',
          _ when state != 'ready' => 'invalid retry state',
          _ => 'invalid transaction status',
        };
        return {
          'claimed': 0,
          'reason': reason,
          'status': status,
          'retryState': state,
        };
      }

      return {'claimed': 1};
    });
    if (result['claimed'] != 1) {
      _logger.warn('Retry claim rejected', {
        'transactionId': transactionId,
        ...result,
      });
    }
    return result;
  }

  /// Marks the point after which a phone request may have been dispatched.
  /// The durable state remains non-retryable if the process dies from here on.
  Future<int> beginTransactionRetryDispatch(int transactionId) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'transactions',
        columns: ['status', 'retryStartedAt', 'retryClaimOwner'],
        where: 'id = ? AND retryState = ? AND retryClaimOwner = ?',
        whereArgs: [transactionId, 'claimed', _retryClaimOwner],
        limit: 1,
      );
      if (rows.isEmpty) return 0;
      final row = rows.first;
      final status = row['status']?.toString() ?? '';
      final previousRetryStartedAt =
          int.tryParse(row['retryStartedAt']?.toString() ?? '');
      const eligibleStatuses = {
        TransactionStatuses.error,
        TransactionStatuses.timedOut,
        TransactionStatuses.secondAttempt,
        TransactionStatuses.done,
        TransactionStatuses.advancedUssd,
        TransactionStatuses.advancedQueue,
        TransactionStatuses.paused,
        TransactionStatuses.offerChanged,
        TransactionStatuses.hasOkoa,
      };
      if (!eligibleStatuses.contains(status)) return 0;

      final updated = await txn.update(
        'transactions',
        {
          'retryState': 'dispatching',
          'retryStartedAt':
              previousRetryStartedAt != null && now <= previousRetryStartedAt
                  ? previousRetryStartedAt + 1
                  : now,
        },
        where:
            'id = ? AND status = ? AND retryState = ? AND retryClaimOwner = ?',
        whereArgs: [transactionId, status, 'claimed', _retryClaimOwner],
      );
      if (updated == 1) {
        await txn.rawUpdate(
          'UPDATE safaricomFailureRetries '
          'SET retriesUsed = retriesUsed + 1, lastRetryAt = ? '
          'WHERE transactionRowId = ?',
          [now, transactionId],
        );
      }
      return updated;
    });
  }

  Future<int> finishTransactionRetryClaim(
    int transactionId, {
    bool ambiguousOutcome = false,
    bool retryableOutcome = false,
  }) async {
    final db = await database;
    return db.update(
      'transactions',
      {
        'retryState': ambiguousOutcome
            ? 'ambiguous'
            : retryableOutcome
                ? 'ready'
                : 'blocked',
        'retryClaimOwner': null,
      },
      where: 'id = ? AND retryState = ? AND retryClaimOwner = ?',
      whereArgs: [transactionId, 'dispatching', _retryClaimOwner],
    );
  }

  String _safaricomMessageKey(String body, int smsTimestamp) =>
      '$smsTimestamp:${body.trim().toLowerCase()}';

  Future<void> recordUnresolvedSafaricomMessage({
    required String body,
    required int smsTimestamp,
  }) async {
    final db = await database;
    await db.insert(
      'safaricomTransactionMessages',
      {
        'messageKey': _safaricomMessageKey(body, smsTimestamp),
        'body': body,
        'smsTimestamp': smsTimestamp,
        'receivedAt': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  Future<List<Map<String, dynamic>>> getUnresolvedSafaricomMessages() async {
    final db = await database;
    return db.query(
      'safaricomTransactionMessages',
      where: 'resolvedAt IS NULL',
      orderBy: 'receivedAt ASC, id ASC',
    );
  }

  /// Marks the SMS (its timestamp and text) as applied to a transaction,
  /// recording it if it was matched on first sight, so a repeat delivery of
  /// the same SMS is not applied to a second transaction.
  Future<void> resolveSafaricomMessage({
    required String body,
    required int smsTimestamp,
  }) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final key = _safaricomMessageKey(body, smsTimestamp);
    await db.insert(
      'safaricomTransactionMessages',
      {
        'messageKey': key,
        'body': body,
        'smsTimestamp': smsTimestamp,
        'receivedAt': now,
        'resolvedAt': now,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    await db.update(
      'safaricomTransactionMessages',
      {'resolvedAt': now},
      where: 'messageKey = ? AND resolvedAt IS NULL',
      whereArgs: [key],
    );
    // A repeat comes within minutes; a week of applied SMSes is plenty.
    await db.delete(
      'safaricomTransactionMessages',
      where: 'resolvedAt IS NOT NULL AND resolvedAt < ?',
      whereArgs: [now - const Duration(days: 7).inMilliseconds],
    );
  }

  /// Whether this exact SMS (timestamp and text) was already applied.
  Future<bool> isSafaricomMessageResolved({
    required String body,
    required int smsTimestamp,
  }) async {
    final db = await database;
    final rows = await db.query(
      'safaricomTransactionMessages',
      columns: ['id'],
      where: 'messageKey = ? AND resolvedAt IS NOT NULL',
      whereArgs: [_safaricomMessageKey(body, smsTimestamp)],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Reconciles Safaricom evidence without allowing a weaker submission event
  /// to downgrade confirmed success. Retry invalidation is committed in the
  /// same SQLite transaction as the status change.
  /// Holds an inactive-line failure SMS; the same SMS seen twice is kept
  /// once.
  Future<void> recordInactiveLineFailure({
    required String body,
    required int smsTimestamp,
    int? simSubId,
  }) async {
    final db = await database;
    await db.insert(
      'inactiveLineFailures',
      {
        'body': body,
        'smsTimestamp': smsTimestamp,
        'simSubId': simSubId,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// Failures not yet given to a transaction, received after [since],
  /// oldest first.
  Future<List<Map<String, dynamic>>> unassignedInactiveLineFailures({
    required int since,
  }) async {
    final db = await database;
    return db.query(
      'inactiveLineFailures',
      where: 'transactionRowId IS NULL AND smsTimestamp >= ?',
      whereArgs: [since],
      orderBy: 'smsTimestamp ASC',
    );
  }

  /// Gives failure [failureId] to transaction [transactionId] and moves that
  /// transaction from Successful(Pending) to Okoa, with the SMS added to its
  /// reply. Both happen or neither (false: the failure was taken, or the
  /// transaction is no longer pending).
  Future<bool> assignInactiveLineFailure({
    required int failureId,
    required int transactionId,
  }) async {
    final db = await database;
    return db.transaction((txn) async {
      final failures = await txn.query(
        'inactiveLineFailures',
        columns: ['body'],
        where: 'id = ? AND transactionRowId IS NULL',
        whereArgs: [failureId],
        limit: 1,
      );
      final rows = await txn.query(
        'transactions',
        columns: ['ussdReply'],
        where: 'id = ? AND status = ?',
        whereArgs: [transactionId, TransactionStatuses.successfulPending],
        limit: 1,
      );
      if (failures.isEmpty || rows.isEmpty) return false;
      final body = failures.single['body']?.toString().trim() ?? '';
      final previousReply = rows.single['ussdReply']?.toString() ?? '';
      await txn.update(
        'transactions',
        {
          'status': TransactionStatuses.hasOkoa,
          'ussdReply':
              previousReply.isEmpty ? body : '$body\n•\n$previousReply',
          'canRetry': 0,
        },
        where: 'id = ? AND status = ?',
        whereArgs: [transactionId, TransactionStatuses.successfulPending],
      );
      await txn.update(
        'inactiveLineFailures',
        {
          'transactionRowId': transactionId,
          'resolvedAt': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [failureId],
      );
      return true;
    });
  }

  /// Holds a Safaricom temporary failure SMS; the same SMS seen twice is kept
  /// once.
  Future<void> recordSafaricomRetryFailure({
    required String body,
    required int smsTimestamp,
    int? simSubId,
  }) async {
    final db = await database;
    await db.insert(
      'safaricomRetryFailures',
      {
        'body': body,
        'smsTimestamp': smsTimestamp,
        'simSubId': simSubId,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// Temporary failures not yet given to a transaction, received between
  /// [since] and [until], oldest first.
  Future<List<Map<String, dynamic>>> unassignedSafaricomRetryFailures({
    required int since,
    required int until,
  }) async {
    final db = await database;
    return db.query(
      'safaricomRetryFailures',
      where: 'transactionRowId IS NULL AND smsTimestamp BETWEEN ? AND ?',
      whereArgs: [since, until],
      orderBy: 'smsTimestamp ASC',
    );
  }

  /// Gives temporary failure [failureId] to the Successful(Pending)
  /// [transactionId], with the SMS added to its reply. With [moveToError] the
  /// transaction moves to Error, ready for auto retry. All of it happens or
  /// none (false: the failure was taken, or the transaction is no longer
  /// pending).
  Future<bool> assignSafaricomRetryFailure({
    required int failureId,
    required int transactionId,
    required bool moveToError,
  }) async {
    final db = await database;
    return db.transaction((txn) async {
      final failures = await txn.query(
        'safaricomRetryFailures',
        columns: ['body'],
        where: 'id = ? AND transactionRowId IS NULL',
        whereArgs: [failureId],
        limit: 1,
      );
      final rows = await txn.query(
        'transactions',
        columns: ['ussdReply'],
        where: 'id = ? AND status = ?',
        whereArgs: [transactionId, TransactionStatuses.successfulPending],
        limit: 1,
      );
      if (failures.isEmpty || rows.isEmpty) return false;
      final body = failures.single['body']?.toString().trim() ?? '';
      final previousReply = rows.single['ussdReply']?.toString() ?? '';
      await txn.update(
        'transactions',
        {
          if (moveToError) 'status': TransactionStatuses.error,
          if (moveToError) 'retryState': 'ready',
          if (moveToError) 'retryClaimOwner': null,
          'ussdReply':
              previousReply.isEmpty ? body : '$body\n•\n$previousReply',
        },
        where: 'id = ? AND status = ?',
        whereArgs: [transactionId, TransactionStatuses.successfulPending],
      );
      await txn.update(
        'safaricomRetryFailures',
        {
          'transactionRowId': transactionId,
          'resolvedAt': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [failureId],
      );
      if (moveToError) {
        await txn.insert(
          'safaricomFailureRetries',
          {'transactionRowId': transactionId},
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      return true;
    });
  }

  /// Frees the failure given to [transactionId] (its purchase was confirmed
  /// after all), so it can be matched to another transaction. Returns the
  /// number of failures freed.
  Future<int> releaseInactiveLineFailureOf(int transactionId) async {
    final db = await database;
    return db.update(
      'inactiveLineFailures',
      {'transactionRowId': null, 'resolvedAt': null},
      where: 'transactionRowId = ?',
      whereArgs: [transactionId],
    );
  }

  Future<int> reconcileSafaricomTransaction({
    required int transactionId,
    required String targetStatus,
    required String message,
  }) async {
    final db = await database;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'transactions',
        columns: [
          'status',
          'ussdReply',
          'firstFailedTimeStamp',
          'retryClaimOwner',
        ],
        where: 'id = ?',
        whereArgs: [transactionId],
        limit: 1,
      );
      if (rows.isEmpty) return 0;

      final currentStatus = rows.first['status']?.toString() ?? '';
      // Pata Twice is final; only the user changes it.
      if (currentStatus == TransactionStatuses.pataTwice) return 0;
      // Confirmed changes only to Pata Twice (Safaricom said no commission).
      if (currentStatus == TransactionStatuses.doneConfirmed &&
          !isFinalSaleStatus(targetStatus)) {
        return 0;
      }

      final eligibleStatuses = <String>{
        TransactionStatuses.error,
        TransactionStatuses.secondAttempt,
        TransactionStatuses.timedOut,
        TransactionStatuses.done,
        TransactionStatuses.advancedUssd,
        TransactionStatuses.advancedQueue,
        TransactionStatuses.successfulPending,
        TransactionStatuses.alternativeExecuting,
        TransactionStatuses.doneConfirmed,
        // A confirmation proves the purchase went through, even after an
        // Okoa result (such as a misattributed inactive-line failure).
        if (isFinalSaleStatus(targetStatus)) TransactionStatuses.hasOkoa,
      };
      if (!eligibleStatuses.contains(currentStatus)) return 0;

      final previousReply = rows.first['ussdReply']?.toString() ?? '';
      final alreadyRecorded =
          message.isNotEmpty && previousReply.contains(message);
      final updatedReply = message.isEmpty || alreadyRecorded
          ? previousReply
          : previousReply.isEmpty
              ? message
              : '$message\n•\n$previousReply';
      final invalidatesRetry =
          targetStatus == TransactionStatuses.successfulPending ||
              isFinalSaleStatus(targetStatus);

      return txn.update(
        'transactions',
        {
          'status': targetStatus,
          if (invalidatesRetry) 'canRetry': 0,
          if (invalidatesRetry) 'retryState': 'blocked',
          if (invalidatesRetry) 'retryClaimOwner': null,
          if (targetStatus == TransactionStatuses.secondAttempt)
            'firstFailedTimeStamp': rows.first['firstFailedTimeStamp'] ??
                DateTime.now().millisecondsSinceEpoch,
          'ussdReply': transactionReplyOrFallback(updatedReply, targetStatus),
        },
        where: 'id = ? AND status = ?',
        whereArgs: [transactionId, currentStatus],
      );
    });
  }

  /// Persists the result of a retry while preserving stronger Safaricom
  /// evidence that may have arrived during the external USSD call.
  Future<Map<String, dynamic>?> completeTransactionRetry({
    required int transactionId,
    required String resultStatus,
    required String reply,
    required Map<String, dynamic> fields,
    bool ambiguousOutcome = false,
  }) async {
    final db = await database;
    final completion = await db.transaction<Map<String, dynamic>?>((txn) async {
      final rows = await txn.query(
        'transactions',
        columns: ['status', 'ussdReply', 'retryState', 'retryClaimOwner'],
        where: 'id = ?',
        whereArgs: [transactionId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      final currentStatus = row['status']?.toString() ?? '';
      if (row['retryState'] != 'dispatching' ||
          row['retryClaimOwner'] != _retryClaimOwner) {
        return {'status': currentStatus, 'updated': false};
      }

      final isConfirmed = isFinalSaleStatus(currentStatus);
      final isPending = currentStatus == TransactionStatuses.successfulPending;
      final preserveStrongerEvidence =
          isConfirmed || (isPending && !isFinalSaleStatus(resultStatus));
      final effectiveStatus = isConfirmed
          ? currentStatus
          : isPending && preserveStrongerEvidence
              ? TransactionStatuses.successfulPending
              : resultStatus;
      final currentReply = row['ussdReply']?.toString() ?? '';
      final replyAlreadyRecorded =
          reply.isNotEmpty && currentReply.contains(reply);
      final effectiveReply = isConfirmed || isPending
          ? (reply.isEmpty || replyAlreadyRecorded
              ? currentReply
              : currentReply.isEmpty
                  ? reply
                  : '$currentReply\n•\n$reply')
          : reply;
      final isTerminal = preserveStrongerEvidence ||
          isFinalSaleStatus(effectiveStatus) ||
          effectiveStatus == TransactionStatuses.successfulPending ||
          effectiveStatus == TransactionStatuses.done;
      final nextRetryState = isTerminal
          ? 'blocked'
          : effectiveStatus == TransactionStatuses.error || !ambiguousOutcome
              ? 'ready'
              : 'ambiguous';

      final updated = await txn.update(
        'transactions',
        {
          ...fields,
          'status': effectiveStatus,
          'ussdReply':
              transactionReplyOrFallback(effectiveReply, effectiveStatus),
          if (isFinalSaleStatus(effectiveStatus) ||
              effectiveStatus == TransactionStatuses.successfulPending)
            'canRetry': 0,
          'retryState': nextRetryState,
          'retryClaimOwner': null,
        },
        where:
            'id = ? AND retryState = ? AND status = ? AND retryClaimOwner = ?',
        whereArgs: [
          transactionId,
          'dispatching',
          currentStatus,
          _retryClaimOwner,
        ],
      );
      return {
        'status': effectiveStatus,
        'updated': updated == 1,
        'retryState': nextRetryState,
      };
    });
    if (completion?['updated'] == true &&
        completion?['retryState'] == 'ambiguous') {
      _logger.warn('Retry remains blocked pending independent confirmation', {
        'transactionId': transactionId,
        'status': completion?['status'],
        'retryState': 'ambiguous',
        'reason': 'The phone request may have been dispatched.',
      });
    }
    return completion;
  }

  Future<void> updateOnly(String query, List<dynamic> args) async {
    final db = await database;
    await db.rawUpdate(query, args);
  }

  Future<int> deleteStuff(int id, String table) async {
    final db = await database;
    return db.delete(table, where: 'id = ?', whereArgs: [id]);
  }

  Future<int> deleteWhere(
    String table,
    String where,
    List<dynamic> whereArgs,
  ) async {
    final db = await database;
    return db.delete(table, where: where, whereArgs: whereArgs);
  }

  Future<void> addColumnIfNotExists(
    String table,
    String column,
    String type, {
    dynamic defaultValue = 'NULL',
  }) async {
    final db = await database;
    try {
      await db.query(table, columns: [column], limit: 1);
    } catch (_) {
      await db.execute(
        'ALTER TABLE $table ADD COLUMN $column $type DEFAULT $defaultValue',
      );
    }
  }

  Future<void> clearTable(String table) async {
    final db = await database;
    await db.delete(table);
  }

  Future<List<Map<String, dynamic>>> getCountOfAmountsByDate() async {
    final db = await database;
    return db.rawQuery('''
      SELECT date, amount, COUNT(*) as count
      FROM transactions
      GROUP BY date, amount
      ORDER BY date DESC, amount ASC
    ''');
  }

  Future<List<Map<String, dynamic>>> rawQueryInput(
    String query,
    List<dynamic> args,
  ) async {
    final db = await database;
    return db.rawQuery(query, args);
  }

  Future<List<Map<String, dynamic>>> getCustomCodes() async {
    final db = await database;
    return db.rawQuery(
      'SELECT id, pattern, transactionStatus, isCaseSensitive FROM "custom codes" ORDER BY id DESC',
    );
  }

  Future<int> insertCustomCode({
    required String pattern,
    required String transactionStatus,
    bool isCaseSensitive = false,
  }) async {
    final db = await database;
    return db.rawInsert(
      'INSERT INTO "custom codes"(pattern, transactionStatus, isCaseSensitive) VALUES(?, ?, ?)',
      [pattern, transactionStatus, isCaseSensitive ? 1 : 0],
    );
  }

  Future<int> updateCustomCode(
    int id, {
    required String pattern,
    required String transactionStatus,
    bool isCaseSensitive = false,
  }) async {
    final db = await database;
    return db.rawUpdate(
      'UPDATE "custom codes" SET pattern = ?, transactionStatus = ?, isCaseSensitive = ? WHERE id = ?',
      [pattern, transactionStatus, isCaseSensitive ? 1 : 0, id],
    );
  }

  Future<int> deleteCustomCode(int id) async {
    final db = await database;
    return db.rawDelete('DELETE FROM "custom codes" WHERE id = ?', [id]);
  }
}
