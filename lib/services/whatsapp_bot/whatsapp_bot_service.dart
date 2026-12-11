import 'dart:async';
import 'dart:convert';

import 'package:bsat/screens/messaging/whatsapp.dart';
import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/shop_order_service.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/services/whatsapp_bot/bot_engine.dart';
import 'package:bsat/services/whatsapp_bot/bot_settings.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/forwarding_mode.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:sqflite/sqflite.dart';

/// The periods the bot screens show numbers for.
enum BotPeriod {
  yesterday('Yesterday'),
  today('Today'),
  week('This week'),
  month('This month');

  const BotPeriod(this.label);
  final String label;

  /// [from, to) in ms for this period around [now]; weeks start on Monday.
  (int, int) range(DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    final (from, to) = switch (this) {
      BotPeriod.yesterday => (
          today.subtract(const Duration(days: 1)),
          today,
        ),
      BotPeriod.today => (today, today.add(const Duration(days: 1))),
      BotPeriod.week => (
          today.subtract(Duration(days: today.weekday - 1)),
          today.add(const Duration(days: 1)),
        ),
      BotPeriod.month => (
          DateTime(now.year, now.month),
          today.add(const Duration(days: 1)),
        ),
    };
    return (from.millisecondsSinceEpoch, to.millisecondsSinceEpoch);
  }
}

/// A bot's numbers for one period, for its screen.
class WhatsappBotStats {
  const WhatsappBotStats({
    this.sessions = 0,
    this.completed = 0,
    this.failed = 0,
    this.receivedToday = 0,
  });

  final int sessions;
  final int completed;
  final int failed;
  final int receivedToday;

  /// Completed out of those with a result; null when none has one yet.
  double? get successRate =>
      completed + failed == 0 ? null : completed / (completed + failed);
}

/// The bot's saved sessions and the messages waiting to be sent. Usable
/// from any isolate (the payment SMS may be processed in the background
/// service's).
class WhatsappBotStore {
  WhatsappBotStore({SQLiteService? sqlite})
      : _sqlite = sqlite ?? SQLiteService();

  final SQLiteService _sqlite;

  static const sessions = 'whatsappBotSessions';
  static const outbox = 'whatsappBotOutbox';

  Future<Database> db() async {
    final db = await _sqlite.database;
    await ensureTables(db);
    return db;
  }

  static bool _pushColumnsChecked = false;

  static Future<void> ensureTables(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $sessions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        chatKey TEXT NOT NULL,
        phone TEXT,
        name TEXT,
        step TEXT NOT NULL,
        offerId INTEGER,
        offerName TEXT,
        price INTEGER,
        target TEXT,
        payer TEXT,
        startedAt INTEGER NOT NULL,
        lastActivityAt INTEGER NOT NULL,
        deadline INTEGER,
        receipt TEXT,
        amountPaid INTEGER,
        paidAt INTEGER,
        transactionRowId INTEGER,
        resultStatus TEXT,
        note TEXT,
        finishedAt INTEGER,
        pushId TEXT,
        pushState TEXT,
        menuPage INTEGER
      )
    ''');
    // Tables made by earlier versions; checked once per run.
    if (!_pushColumnsChecked) {
      _pushColumnsChecked = true;
      final columns = await db.rawQuery('PRAGMA table_info($sessions)');
      final names = {for (final c in columns) c['name']};
      const added = {
        'pushId': 'TEXT',
        'pushState': 'TEXT',
        'menuPage': 'INTEGER',
      };
      for (final column in added.entries) {
        if (!names.contains(column.key)) {
          await db.execute('ALTER TABLE $sessions '
              'ADD COLUMN ${column.key} ${column.value}');
        }
      }
    }
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $outbox (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        sessionId INTEGER,
        chatKey TEXT NOT NULL,
        phone TEXT,
        text TEXT NOT NULL,
        createdAt INTEGER NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        nextAttemptAt INTEGER,
        sentAt INTEGER,
        via TEXT
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_bot_sessions_chat '
        'ON $sessions(chatKey, id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_bot_sessions_step '
        'ON $sessions(step)');
  }

  /// SQL for the sessions (or outbox rows) of the SMS bot, or with
  /// [sms] false of the WhatsApp bot.
  static String channelWhere(bool sms) =>
      sms ? "chatKey LIKE 'sms:%'" : "chatKey NOT LIKE 'sms:%'";

  Future<BotSession?> latestFor(String chatKey) async {
    final rows = await (await db()).query(sessions,
        where: 'chatKey = ?',
        whereArgs: [chatKey],
        orderBy: 'id DESC',
        limit: 1);
    return rows.isEmpty ? null : BotSession.fromMap(rows.first);
  }

  Future<BotSession> save(BotSession s) async {
    final d = await db();
    if (s.id == null) {
      final id = await d.insert(sessions, s.toMap());
      return s.copyWith(id: id);
    }
    await d.update(sessions, s.toMap(), where: 'id = ?', whereArgs: [s.id]);
    return s;
  }

  Future<List<BotSession>> inSteps(List<BotStep> steps,
      {int? finishedSince}) async {
    final marks = List.filled(steps.length, '?').join(', ');
    final rows = await (await db()).query(
      sessions,
      where: 'step IN ($marks)'
          '${finishedSince == null ? '' : ' AND COALESCE(finishedAt, startedAt) >= ?'}',
      whereArgs: [
        ...steps.map((s) => s.name),
        if (finishedSince != null) finishedSince,
      ],
      orderBy: 'id',
    );
    return rows.map(BotSession.fromMap).toList();
  }

  Future<void> queue(BotSession s, Iterable<String> texts, {int? now}) async {
    final d = await db();
    final at = now ?? DateTime.now().millisecondsSinceEpoch;
    for (final text in texts) {
      if (text.trim().isEmpty) continue;
      await d.insert(outbox, {
        'sessionId': s.id,
        'chatKey': s.chatKey,
        'phone': s.phone,
        'text': text,
        'createdAt': at,
      });
    }
  }

  /// Saves what [turn] changed and queues its replies. A session that just
  /// confirmed gets the M-Pesa PIN prompt when it can be sent: the prompt's
  /// message replaces the Till instructions.
  Future<void> apply(BotTurn turn, {WhatsappBotEngine? engine}) async {
    if (turn.closed != null) await save(turn.closed!);
    if (engine != null && turn.session?.pushState == 'requested') {
      turn = await BotMpesaPush.instance.startFor(turn, engine);
    }
    var session = turn.session;
    if (session != null) session = await save(session);
    if (turn.replies.isNotEmpty && session != null) {
      await queue(session, turn.replies);
    } else if (turn.replies.isNotEmpty && turn.closed != null) {
      await queue(turn.closed!, turn.replies);
    }
  }

  /// Sessions [chatKey] started since [since] (ms).
  Future<int> startedSince(String chatKey, int since) async {
    final rows = await (await db()).rawQuery(
        'SELECT COUNT(*) AS n FROM $sessions WHERE chatKey = ? '
        'AND startedAt >= ?',
        [chatKey, since]);
    return int.tryParse(rows.first['n']?.toString() ?? '') ?? 0;
  }

  /// The newest sessions of the WhatsApp bot, or with [sms] of the SMS bot.
  Future<List<BotSession>> recent({int limit = 100, bool sms = false}) async {
    final rows = await (await db()).query(sessions,
        where: channelWhere(sms), orderBy: 'id DESC', limit: limit);
    return rows.map(BotSession.fromMap).toList();
  }

  /// Sessions started in [period] (every session when null), newest first.
  Future<List<BotSession>> sessionsIn(BotPeriod? period,
      {bool sms = false, DateTime? now}) async {
    final where = [channelWhere(sms)];
    final args = <Object>[];
    if (period != null) {
      final (from, to) = period.range(now ?? DateTime.now());
      where.add('startedAt >= ? AND startedAt < ?');
      args.addAll([from, to]);
    }
    final rows = await (await db()).query(sessions,
        where: where.join(' AND '), whereArgs: args, orderBy: 'startedAt DESC');
    return rows.map(BotSession.fromMap).toList();
  }

  Future<void> deleteSessions(Iterable<int> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return;
    await (await db()).delete(sessions,
        where: 'id IN (${List.filled(list.length, '?').join(', ')})',
        whereArgs: list);
  }

  /// The WhatsApp bot's numbers (with [sms], the SMS bot's) for [period].
  Future<WhatsappBotStats> stats({
    DateTime? now,
    bool sms = false,
    BotPeriod period = BotPeriod.today,
  }) async {
    final (from, to) = period.range(now ?? DateTime.now());
    final rows = await (await db()).rawQuery('''
      SELECT
        SUM(CASE WHEN startedAt >= ? AND startedAt < ? THEN 1 ELSE 0 END)
            AS sessions,
        SUM(CASE WHEN step = 'completed' AND COALESCE(finishedAt, 0) >= ?
            AND COALESCE(finishedAt, 0) < ? THEN 1 ELSE 0 END) AS completed,
        SUM(CASE WHEN step = 'failed' AND COALESCE(finishedAt, 0) >= ?
            AND COALESCE(finishedAt, 0) < ? THEN 1 ELSE 0 END) AS failed,
        SUM(CASE WHEN COALESCE(paidAt, 0) >= ? AND COALESCE(paidAt, 0) < ?
            THEN COALESCE(amountPaid, 0) ELSE 0 END) AS received
      FROM $sessions WHERE ${channelWhere(sms)}
    ''', [from, to, from, to, from, to, from, to]);
    int n(String k) => int.tryParse(rows.first[k]?.toString() ?? '') ?? 0;
    return WhatsappBotStats(
      sessions: n('sessions'),
      completed: n('completed'),
      failed: n('failed'),
      receivedToday: n('received'),
    );
  }

  /// The menu's offers: every [WhatsappBotSettings.offerIds] that still
  /// exists, in the offers list's order. One turned off on this phone is
  /// still sold: a phone that forwards payments keeps its offers off.
  Future<List<BotOffer>> menuOffers(WhatsappBotSettings settings) async {
    if (settings.offerIds.isEmpty) return const [];
    final rows = await allOffers();
    final selected = settings.offerIds.toSet();
    return [
      for (final row in rows)
        if (selected.contains(row['id'])) offerOf(row),
    ];
  }

  /// Every offer, in the order the bot's checklist and menu use.
  Future<List<Map<String, Object?>>> allOffers() async =>
      (await db()).query('ussdCodes', orderBy: 'amount ASC, id ASC');

  static BotOffer offerOf(Map<String, Object?> row) {
    final price = int.tryParse(row['amount']?.toString() ?? '') ?? 0;
    final name = row['offerName']?.toString().trim() ?? '';
    return BotOffer(
      id: row['id'] as int,
      name: name.isEmpty ? 'Ksh $price offer' : name,
      price: price,
    );
  }
}

/// Matches incoming M-Pesa payments to bot sessions. Called by
/// TransactionController for each new M-Pesa receipt, in whichever isolate
/// processes it.
class WhatsappBotPayments {
  WhatsappBotPayments({WhatsappBotStore? store, DateTime Function()? clock})
      : _store = store ?? WhatsappBotStore(),
        _clock = clock ?? DateTime.now;

  final WhatsappBotStore _store;
  final DateTime Function() _clock;

  /// If [body] pays for a bot session: claims it (now Buying), queues the
  /// Payment Received message, and returns the session. The caller buys
  /// the offer for [BotSession.target].
  Future<BotSession?> claim(String body, String receipt) async {
    final whatsapp = await WhatsappBotSettings.load();
    final smsBot = await WhatsappBotSettings.load(sms: true);
    if (!whatsapp.enabled && !smsBot.enabled) return null;
    final payer = ShopOrderService.payerHintOf(body);
    final amount = getAmount(body);
    if (payer == null || amount <= 0) return null;
    final now = _clock();
    final window = whatsapp.paymentWindow > smsBot.paymentWindow
        ? whatsapp.paymentWindow
        : smsBot.paymentWindow;
    final candidates = (await _store.inSteps(
      [BotStep.awaitingPayment, BotStep.expired],
      finishedSince: now
          .subtract(WhatsappBotEngine.latePaymentGrace)
          .subtract(window)
          .millisecondsSinceEpoch,
    ))
        .where((s) => s.isSms ? smsBot.enabled : whatsapp.enabled);
    final match = WhatsappBotEngine.matchPayment(candidates,
        payerShown: payer, amount: amount, now: now);
    if (match == null) return null;

    final ms = now.millisecondsSinceEpoch;
    final d = await _store.db();
    // Claimed once, even if two isolates see the same SMS.
    final claimed = await d.rawUpdate(
      'UPDATE ${WhatsappBotStore.sessions} SET step = ?, receipt = ?, '
      'amountPaid = ?, paidAt = ?, lastActivityAt = ?, finishedAt = NULL '
      'WHERE id = ? AND step IN (?, ?)',
      [
        BotStep.buying.name,
        receipt.toUpperCase(),
        amount,
        ms,
        ms,
        match.id,
        BotStep.awaitingPayment.name,
        BotStep.expired.name,
      ],
    );
    if (claimed != 1) return null;
    final session = match.copyWith(
        step: BotStep.buying, receipt: receipt, amountPaid: amount, paidAt: ms);
    final settings = session.isSms ? smsBot : whatsapp;
    final engine = WhatsappBotEngine(settings, const []);
    await _store
        .queue(session, [engine.fill(settings.paymentReceived, session)]);
    debugPrint(
        '${session.isSms ? 'SMS' : 'WHATSAPP'} BOT: payment $receipt (Ksh $amount) is session '
        '${session.id}: buying ${session.offerName} for ${session.target}');
    return session;
  }

  /// [body] made to buy [s]'s offer for its target: the target's number in
  /// place of the payer's, and the offer's price as the amount.
  static String bodyFor(String body, BotSession s) {
    final payer = ShopOrderService.payerHintOf(body) ?? '';
    var out = ShopOrderService.replacePayerNumber(body, payer, s.target!);
    if (s.price != null && getAmount(out) != s.price) {
      out = out.replaceFirst(
        RegExp(
          r'(?:(((K?)sh(s?)[\s:]?)|kes[\s:]?)(\d{1,6}(?:,\d{3})*(?:\.\d+)?))|(\d{1,6}(?:,\d{3})*(?:\.\d+)?)[\s:]?((K?)sh(s?)|kes)',
          caseSensitive: false,
        ),
        'Ksh${s.price}.00',
      );
    }
    return out;
  }
}

/// Runs the WhatsApp bot in BSAT's main isolate: takes the messages the
/// notification listener queued, answers them, expires sessions, sends the
/// purchase results and delivers the queued replies.
class WhatsappBotService {
  WhatsappBotService._();

  static final instance = WhatsappBotService._();

  static const channel = MethodChannel('com.bsat.app/whatsapp_bot');

  final _store = WhatsappBotStore();
  // Held for the app's lifetime.
  // ignore: unused_field
  Timer? _timer;
  Future<void> _running = Future.value();
  bool _started = false;

  static const _tickEvery = Duration(seconds: 5);

  /// A purchase that reported Successful is confirmed after this long
  /// without a contrary result; a failure waits this long for a retry.
  static const _resultGrace = Duration(minutes: 2);

  /// Results are watched this long after the payment.
  static const _watchFor = Duration(hours: 24);

  static const _maxSendAttempts = 5;

  void start() {
    if (_started) return;
    _started = true;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'messagesWaiting') _schedule();
      return null;
    });
    // ignore: discarded_futures
    _syncNative();
    _timer = Timer.periodic(_tickEvery, (_) => _schedule());
  }

  Future<void> _syncNative() async {
    try {
      final settings = await WhatsappBotSettings.load();
      await channel.invokeMethod('setEnabled', {'enabled': settings.enabled});
      await channel.invokeMethod('ready');
      _schedule();
    } on MissingPluginException {
      // Not on Android's main engine (tests, other isolates).
    } catch (e) {
      debugPrint('WHATSAPP BOT: could not reach the listener: $e');
    }
  }

  /// Saves [settings] and tells the listener whether to read WhatsApp.
  Future<void> saveSettings(WhatsappBotSettings settings) async {
    await settings.save();
    try {
      await channel.invokeMethod('setEnabled', {'enabled': settings.enabled});
    } catch (e) {
      debugPrint('WHATSAPP BOT: listener not told: $e');
    }
  }

  void _schedule() {
    _running = _running.then((_) => _tick()).catchError((Object e) {
      debugPrint('WHATSAPP BOT: tick failed: $e');
    });
  }

  @visibleForTesting
  Future<void> tickNow() => _tick();

  Future<void> _tick() async {
    final settings = await WhatsappBotSettings.load();
    final incoming = await _drainNative();
    if (!settings.enabled) return;
    final engine =
        WhatsappBotEngine(settings, await _store.menuOffers(settings));
    for (final message in incoming) {
      await handleIncoming(engine, message);
    }
    await expire(engine);
    await watchPushes(engine);
    await watchResults(engine);
    await deliver();
  }

  Future<List<Map<String, dynamic>>> _drainNative() async {
    try {
      final raw = await channel.invokeMethod<String>('drain');
      if (raw == null || raw.isEmpty) return const [];
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } on MissingPluginException {
      return const [];
    }
  }

  /// One WhatsApp message from a customer.
  @visibleForTesting
  Future<void> handleIncoming(
      WhatsappBotEngine engine, Map<String, dynamic> message,
      {DateTime? now}) async {
    final chatKey = message['chatKey']?.toString() ?? '';
    final text = message['text']?.toString() ?? '';
    if (chatKey.isEmpty || text.trim().isEmpty) return;
    final phone = message['phone']?.toString();
    final turn = engine.onMessage(
      latest: await _store.latestFor(chatKey),
      chatKey: chatKey,
      phone: phone == null || phone == 'null'
          ? null
          : '0${normalizeKenyanMobileNumber(phone) ?? ''}',
      name: message['name']?.toString(),
      text: text,
      now: now ?? DateTime.now(),
    );
    await _store.apply(turn, engine: engine);
  }

  /// Ends the sessions of [engine]'s bot (WhatsApp, or SMS) whose time is up.
  Future<void> expire(WhatsappBotEngine engine, {DateTime? now}) async {
    final open =
        await _store.inSteps(BotStep.values.where((s) => s.isOpen).toList());
    for (final s in open) {
      if (s.isSms != engine.sms) continue;
      final turn = engine.onTick(s, now ?? DateTime.now());
      if (!turn.isEmpty) await _store.apply(turn);
    }
  }

  static const _confirmed = {
    TransactionStatuses.doneConfirmed,
    TransactionStatuses.forwardedConfirmed,
    TransactionStatuses.pataMore,
    TransactionStatuses.pataTwice,
  };
  static const _sent = {
    TransactionStatuses.done,
    TransactionStatuses.successfulPending,
    TransactionStatuses.advancedUssd,
  };
  static const _failed = {
    TransactionStatuses.error,
    TransactionStatuses.timedOut,
    TransactionStatuses.secondAttempt,
    TransactionStatuses.unavailableOffer,
    TransactionStatuses.hasOkoa,
    TransactionStatuses.blacklisted,
    TransactionStatuses.offerChanged,
    TransactionStatuses.alternativeFailed,
  };

  /// PIN prompts the customer cancelled, or that failed: the Till
  /// instructions are sent so they can still pay by hand.
  Future<void> watchPushes(WhatsappBotEngine engine, {DateTime? now}) async {
    final waiting = await _store.inSteps([BotStep.awaitingPayment]);
    for (final s in waiting) {
      if (s.isSms != engine.sms || s.pushState != 'sent' || s.pushId == null) {
        continue;
      }
      final state = await BotMpesaPush.instance.status(s.pushId!);
      if (state == 'paid') {
        await _store.save(s.copyWith(pushState: 'paid'));
      } else if (state == 'failed') {
        final next = s.copyWith(pushState: 'failed');
        await _store.save(next);
        await _store.queue(next, [
          'The M-Pesa request was not completed. You can still pay by hand:'
              '\n${engine.fill(engine.settings.paymentInstructions, next)}',
        ]);
      }
    }
  }

  /// Sends Final Success or Final Failure for paid sessions once their
  /// purchase has a result. A failure the agent later retries successfully
  /// gets the success message too.
  Future<void> watchResults(WhatsappBotEngine engine, {DateTime? now}) async {
    final ms = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final watched = await _store.inSteps([BotStep.buying, BotStep.failed],
        finishedSince: ms - _watchFor.inMilliseconds);
    final d = await _store.db();
    for (final s in watched) {
      if (s.isSms != engine.sms) continue;
      final paidAt = s.paidAt;
      final receipt = s.receipt;
      if (paidAt == null || receipt == null) continue;
      if (ms - paidAt > _watchFor.inMilliseconds) continue;
      final rows = await d.query('transactions',
          columns: ['id', 'status'],
          where: 'UPPER(TRIM(transactionId)) = ?',
          whereArgs: [receipt.toUpperCase()],
          orderBy: 'id DESC',
          limit: 1);
      if (rows.isEmpty) continue;
      final status = rows.first['status']?.toString() ?? '';
      final rowId = rows.first['id'] as int?;
      final settled = ms - paidAt >= _resultGrace.inMilliseconds;

      final success =
          _confirmed.contains(status) || (_sent.contains(status) && settled);
      if (success) {
        final done = s.copyWith(
            step: BotStep.completed,
            resultStatus: status,
            transactionRowId: rowId,
            finishedAt: ms);
        await _store.save(done);
        await _store
            .queue(done, [engine.fill(engine.settings.finalSuccess, done)]);
        continue;
      }
      if (s.step == BotStep.buying && _failed.contains(status) && settled) {
        final failed = s.copyWith(
            step: BotStep.failed,
            resultStatus: status,
            transactionRowId: rowId,
            finishedAt: ms);
        await _store.save(failed);
        await _store
            .queue(failed, [engine.fill(engine.settings.finalFailure, failed)]);
      }
    }
  }

  /// Sends the queued replies, in order per chat: through the chat's
  /// WhatsApp notification, else BSAT's linked WhatsApp (when connected and
  /// the chat's number is known). Kept and retried when neither works.
  @visibleForTesting
  Future<void> deliver({
    Future<bool> Function(String chatKey, String text)? viaNotification,
    Future<bool> Function(String phone, String text)? viaLinkedWhatsapp,
    DateTime? now,
  }) async {
    final d = await _store.db();
    final ms = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final rows = await d.query(WhatsappBotStore.outbox,
        // The SMS bot sends its own.
        where: 'sentAt IS NULL AND attempts < ? AND '
            'COALESCE(nextAttemptAt, 0) <= ? AND '
            '${WhatsappBotStore.channelWhere(false)}',
        whereArgs: [_maxSendAttempts, ms],
        orderBy: 'id');
    final blocked = <String>{};
    for (final row in rows) {
      final chatKey = row['chatKey'].toString();
      // A chat's next message waits until the one before it is sent.
      if (blocked.contains(chatKey)) continue;
      final text = row['text'].toString();
      final phone = row['phone']?.toString();
      var via = '';
      if (await (viaNotification ?? _replyByNotification)(chatKey, text)) {
        via = 'notification';
      } else if (phone != null &&
          phone.isNotEmpty &&
          await (viaLinkedWhatsapp ?? _replyByLinkedWhatsapp)(phone, text)) {
        via = 'linked';
      }
      if (via.isNotEmpty) {
        await d.update(WhatsappBotStore.outbox, {'sentAt': ms, 'via': via},
            where: 'id = ?', whereArgs: [row['id']]);
        // WhatsApp keeps quick replies in order.
        if (viaNotification == null) {
          await Future<void>.delayed(const Duration(milliseconds: 700));
        }
        continue;
      }
      blocked.add(chatKey);
      final attempts = (row['attempts'] as int? ?? 0) + 1;
      await d.update(
        WhatsappBotStore.outbox,
        {'attempts': attempts, 'nextAttemptAt': ms + attempts * 15000},
        where: 'id = ?',
        whereArgs: [row['id']],
      );
      if (attempts >= _maxSendAttempts) {
        debugPrint('WHATSAPP BOT: a reply to $chatKey could not be sent');
      }
    }
  }

  Future<bool> _replyByNotification(String chatKey, String text) async {
    try {
      return await channel.invokeMethod<bool>(
              'reply', {'chatKey': chatKey, 'text': text}) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _replyByLinkedWhatsapp(String phone, String text) async {
    if (!whatsappService.isConnected) return false;
    final local = normalizeKenyanMobileNumber(phone);
    if (local == null) return false;
    try {
      return await whatsappService.sendReply('254$local', text) ==
          WhatsappSendResult.sent;
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------------ settings UI

  static Future<Map<String, dynamic>> listenerStatus() async {
    try {
      final status = await channel.invokeMethod<Map>('status');
      return Map<String, dynamic>.from(status ?? const {});
    } catch (_) {
      return const {};
    }
  }

  static Future<void> openPermission() =>
      channel.invokeMethod('openPermission');

  static Future<void> openWhatsappNotifications(String package) =>
      channel.invokeMethod('openWhatsappNotifications', {'package': package});
}

/// The M-Pesa PIN prompt (STK push) for bot sessions, to the agent's own
/// Till set up online (My Link → M-Pesa Till), through BSAT's server. The
/// payment then arrives as the usual Till SMS and is matched as any other.
class BotMpesaPush {
  BotMpesaPush({BackendService? backend, ShopOrderService? shop})
      : _backend = backend ?? BackendService(),
        _shop = shop ?? ShopOrderService();

  final BackendService _backend;
  final ShopOrderService _shop;

  /// Replaceable in tests.
  static BotMpesaPush instance = BotMpesaPush();

  static const _timeout = Duration(seconds: 15);

  /// Sends the prompt for [s]; its payment id, or null when online M-Pesa
  /// is not set up or the prompt could not be sent.
  Future<String?> start(BotSession s) async {
    if (s.payer == null || s.price == null) return null;
    if (!await _shop.shopPaymentsEnabled()) return null;
    final res = await _backend.post('/api/mpesa/bot/stk', body: {
      'payerPhone': s.payer,
      'recipientPhone': s.target,
      'amount': s.price,
      'offerName': s.offerName,
      'channel': s.isSms ? 'sms' : 'whatsapp',
    }).timeout(_timeout);
    final data = res['data'];
    if (res['success'] == true && data is Map && data['success'] == true) {
      return data['paymentId']?.toString();
    }
    debugPrint('BOT M-PESA PUSH: not sent: ${res['message'] ?? data}');
    return null;
  }

  /// pending, paid or failed; null when the server cannot be reached.
  Future<String?> status(String paymentId) async {
    try {
      final res = await _backend
          .get('/api/mpesa/payments/$paymentId')
          .timeout(_timeout);
      final data = res['data'];
      if (res['success'] != true || data is! Map) return null;
      final payment = data['payment'];
      return payment is Map ? payment['status']?.toString() : null;
    } catch (_) {
      return null;
    }
  }

  /// [turn] (a session that just confirmed) with the prompt sent: its
  /// message instead of the Till instructions. Unchanged but for the
  /// session's state when the prompt cannot be sent.
  Future<BotTurn> startFor(BotTurn turn, WhatsappBotEngine engine) async {
    final s = turn.session!;
    String? id;
    try {
      id = await start(s);
    } catch (e) {
      debugPrint('BOT M-PESA PUSH: failed: $e');
    }
    if (id == null) {
      return BotTurn(
          session: s.copyWith(pushState: 'off'),
          closed: turn.closed,
          replies: turn.replies);
    }
    final sent = s.copyWith(pushState: 'sent', pushId: id);
    return BotTurn(
        session: sent,
        closed: turn.closed,
        replies: [engine.fill(engine.settings.pushSent, sent)]);
  }
}
